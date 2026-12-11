const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const extent_ondisk = @import("extent_ondisk.zig");
const raid56 = @import("raid56.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const alloc_mod = @import("allocator.zig");
const SpaceAllocator = alloc_mod.SpaceAllocator;
const Interval = alloc_mod.Interval;
const BgState = alloc_mod.BgState;
const cow_mod = @import("btree_cow.zig");
const CowTree = cow_mod.CowTree;
const quota = @import("quota.zig");
const metrics = @import("metrics.zig");
const staged_map_mod = @import("staged_map.zig");
const worker_pool = @import("worker_pool.zig");

pub const DelayedRefKind = enum(u8) {
    tree_alloc,
    tree_ref_add,
    tree_free,
    tree_set_full_backref,
    shared_block_ref_add,
    shared_block_ref_free,
    data_alloc,
    data_free,
    shared_data_ref_add,
    shared_data_ref_free,
};

pub const BlockRefInfo = struct {
    refs: u64 = 0,
    full_backref: bool = false,
};

pub const SubvolCommitOp = union(enum) {
    add: struct {
        subvol_id: u64,
        root_item: ondisk.RootItem,
        parent_subvol: u64,
        parent_dir_ino: u64,
        name: []u8,
    },
    delete: struct {
        subvol_id: u64,
        parent_subvol: u64,
        parent_dir_ino: u64,
        name: []u8,
    },
    set_flags: struct {
        subvol_id: u64,
        flags: u64,
    },
    set_last_snapshot: struct {
        subvol_id: u64,
        last_snapshot: u64,
    },
};

pub const DelayedRef = struct {
    kind: DelayedRefKind,
    bytenr: u64,
    length: u64,
    owner: u64,
    level: u8 = 0,
    first_key: ondisk.DiskKey = .{},
    orig_gen: u64 = 0,
    data_objid: u64 = 0,
    data_offset: u64 = 0,
};

pub const CsumWrite = struct {
    logical: u64,
    csums: []u8,
};

pub const DataWrite = struct {
    logical: u64,
    data: []const u8,
};

pub const DirCacheOp = struct {
    subvol_id: u64,
    dir_ino: u64,
    name: []u8,
    is_add: bool,
};

pub const CommitDurability = enum {
    /// Follow `fs.post_sb_sync` policy (`always` syncs after SB; `on_flush` skips post-SB sync and pins gen).
    flush_policy,
    /// Unconditionally execute the post-superblock device sync barrier and retire pins up to `self.gen`.
    durable,

    pub inline fn fromBool(do_sync: bool) CommitDurability {
        return if (do_sync) .durable else .flush_policy;
    }
};

pub const CommitState = enum {
    uncommitted,
    uncertain,
    written_unsynced,
    committed,

    pub inline fn isPublished(self: CommitState) bool {
        return self == .written_unsynced or self == .committed;
    }
};

pub const TreeSnapshot = struct {
    owner: u64,
    root: u64,
    level: u8,
    bytes_used: u64,
    dirty: bool,
};

pub const OpUndoState = struct {
    active: bool = false,
    delayed_refs_len: usize = 0,
    csum_writes_len: usize = 0,
    csum_removes_len: usize = 0,
    rst_writes_len: usize = 0,
    rst_removes_len: usize = 0,
    pending_data_io_len: usize = 0,
    dir_cache_ops_len: usize = 0,
    subvol_ops_len: usize = 0,
    incompat_flags_or: u64 = 0,
    compat_ro_flags_or: u64 = 0,
    clear_log_root: bool = false,
    chunk_tree_dirty: bool = false,
    saved_trees: std.ArrayList(TreeSnapshot) = .empty,
    touched_nodes: std.ArrayList(u64) = .empty,
    freed_nodes: std.ArrayList(u64) = .empty,
    new_nodes: std.AutoHashMapUnmanaged(u64, void) = .empty,
    saved_nodes: std.AutoHashMapUnmanaged(u64, *btree.TreeNode) = .empty,
};

pub const TxError = error{
    CommitConvergenceFailed,
    MissingExtentItem,
    MissingExtentRef,
    MissingRootItem,
};

/// Atomic single-device Copy-on-Write transaction at generation `fs.sb.generation + 1`.
/// Uses a dedicated ArenaAllocator for all in-tx COW nodes and temporary buffers (O(1) teardown)
/// and reuses the FS-resident incremental SpaceAllocator (zero per-tx EXTENT_TREE rescan).
pub const Tx = struct {
    arena: std.heap.ArenaAllocator,
    allocator: std.mem.Allocator = undefined,
    fs: *FS,
    gen: u64,
    space: *SpaceAllocator,
    orig_dev_bytes_used: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    dirty_nodes: std.AutoHashMapUnmanaged(u64, *btree.TreeNode) = .empty,
    trees: std.AutoHashMapUnmanaged(u64, *CowTree) = .empty,

    delayed_refs: std.ArrayList(DelayedRef) = .empty,
    csum_writes: std.ArrayList(CsumWrite) = .empty,
    csum_removes: std.ArrayList(Interval) = .empty,
    rst_writes: std.ArrayList(Interval) = .empty,
    rst_removes: std.ArrayList(Interval) = .empty,
    pending_data_io: std.ArrayList(DataWrite) = .empty,
    dir_cache_ops: std.ArrayList(DirCacheOp) = .empty,
    subvol_ops: std.ArrayList(SubvolCommitOp) = .empty,
    freed_dev_extents: std.ArrayList(fs_mod.PendingDevExtent) = .empty,

    force_meta_profile: ?u64 = null,
    force_data_profile: ?u64 = null,
    force_sys_profile: ?u64 = null,
    allow_ro_subvol_write: bool = false,
    relocating_meta_bg: ?Interval = null,
    relocating_data_bg: ?Interval = null,
    relocating_sys_bg: ?Interval = null,
    excluded_devid: ?u64 = null,
    dev_max_bytes_id: ?u64 = null,
    dev_max_bytes_limit: u64 = 0,
    override_num_devices: ?u64 = null,
    override_total_bytes: ?u64 = null,
    priority_first_sb_devid: ?u64 = null,
    force_commit: bool = false,

    incompat_flags_or: u64 = 0,
    compat_ro_flags_or: u64 = 0,
    clear_log_root: bool = false,
    label_override: ?[256]u8 = null,
    chunk_tree_dirty: bool = false,
    is_dirty_flush: bool = false,
    defer_data_io: bool = false,
    suppress_non_empty_leaf_merge: bool = false,
    last_commit_iters: usize = 0,
    trigger: metrics.WritebackTrigger = .explicit_flush,
    batch_dirty_bytes: u64 = 0,
    batch_files: usize = 0,
    commit_state: CommitState = .uncommitted,
    dir_cache_ops_applied: usize = 0,
    op_undo: OpUndoState = .{},

    // Simple quota (squota) transaction state (zero allocations when simple_quota_enabled == false).
    quota_deltas: std.AutoHashMapUnmanaged(u64, i64) = .empty,
    pending_quota_alloc: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    quota_info_updates: std.AutoHashMapUnmanaged(u64, quota.QgroupInfo) = .empty,
    quota_limit_updates: std.AutoHashMapUnmanaged(u64, quota.QgroupLimit) = .empty,
    quota_root_created: ?ondisk.RootItem = null,
    quota_status_override: ?quota.QgroupStatus = null,
    enable_simple_quota: bool = false,
    quota_status_synced: bool = false,

    pub fn begin(fs: *FS) !*Tx {
        return beginWithGen(fs, null);
    }

    pub fn beginWithGen(fs: *FS, gen_override: ?u64) !*Tx {
        if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
        const space = try fs.ensureSpaceAllocatorLocked();

        const gen = if (gen_override) |g| @max(fs.sb.generation + 1, g) else fs.sb.generation + 1;
        const self = try fs.allocator.create(Tx);
        errdefer fs.allocator.destroy(self);
        self.* = .{
            .arena = std.heap.ArenaAllocator.init(fs.allocator),
            .fs = fs,
            .gen = gen,
            .space = space,
        };
        errdefer self.arena.deinit();
        self.allocator = self.arena.allocator();
        for (fs.devices.items) |slot| {
            try self.orig_dev_bytes_used.put(self.allocator, slot.devid, slot.dev_item.bytes_used);
        }
        return self;
    }

    pub fn deinit(self: *Tx) void {
        const backing = self.fs.allocator;
        switch (self.commit_state) {
            .uncommitted => {
                // Safe to roll back in-memory allocator/chunk state only before any superblock write began.
                self.fs.invalidateSpaceAllocatorLocked();
                if (self.chunk_tree_dirty) {
                    for (self.fs.devices.items) |*slot| {
                        if (self.orig_dev_bytes_used.get(slot.devid)) |orig| {
                            slot.dev_item.bytes_used = orig;
                        }
                    }
                    if (self.fs.devices.items.len > 0) {
                        self.fs.sb.dev_item = self.fs.devices.items[0].dev_item;
                    }
                    self.fs.chunks.clear();
                    self.fs.chunks.loadSysChunkArray(self.fs.sb.sys_chunk_array[0..self.fs.sb.sys_chunk_array_size]) catch {};
                    self.fs.loadChunkTreeLocked() catch {};
                }
            },
            .uncertain => {
                // ZIG-TX-PUBLISH: Once any superblock write was attempted, NEVER roll back to stale roots
                // or permit subsequent writes! Latch forced read-only & sticky error and require reopen.
                self.fs.invalidateSpaceAllocatorLocked();
                if (!self.fs.read_only_forced) {
                    self.fs.setForcedReadOnlyFmt("uncertain superblock publish at gen {d}; reopen required", .{self.gen});
                }
                if (self.fs.sticky_write_err == null) {
                    self.fs.recordWriteErrorLocked(error.IoFailed);
                }
            },
            .written_unsynced, .committed => {},
        }
        self.arena.deinit();
        backing.destroy(self);
    }

    /// Captures O(touched) incremental undo watermarks for a single metadata op inside a staged Tx.
    pub fn beginOpUndo(self: *Tx) std.mem.Allocator.Error!void {
        self.op_undo.active = true;
        self.op_undo.delayed_refs_len = self.delayed_refs.items.len;
        self.op_undo.csum_writes_len = self.csum_writes.items.len;
        self.op_undo.csum_removes_len = self.csum_removes.items.len;
        self.op_undo.rst_writes_len = self.rst_writes.items.len;
        self.op_undo.rst_removes_len = self.rst_removes.items.len;
        self.op_undo.pending_data_io_len = self.pending_data_io.items.len;
        self.op_undo.dir_cache_ops_len = self.dir_cache_ops.items.len;
        self.op_undo.subvol_ops_len = self.subvol_ops.items.len;
        self.op_undo.incompat_flags_or = self.incompat_flags_or;
        self.op_undo.compat_ro_flags_or = self.compat_ro_flags_or;
        self.op_undo.clear_log_root = self.clear_log_root;
        self.op_undo.chunk_tree_dirty = self.chunk_tree_dirty;

        self.op_undo.saved_trees.clearRetainingCapacity();
        var tit = self.trees.iterator();
        while (tit.next()) |e| {
            const ct = e.value_ptr.*;
            try self.op_undo.saved_trees.append(self.allocator, .{
                .owner = e.key_ptr.*,
                .root = ct.root,
                .level = ct.level,
                .bytes_used = ct.bytes_used,
                .dirty = ct.dirty,
            });
        }
        self.op_undo.touched_nodes.clearRetainingCapacity();
        self.op_undo.freed_nodes.clearRetainingCapacity();
        self.op_undo.new_nodes.clearRetainingCapacity();
        self.op_undo.saved_nodes.clearRetainingCapacity();
        self.space.beginOpUndo();
    }

    pub fn recordOpAddDirtyNode(self: *Tx, bytenr: u64) std.mem.Allocator.Error!void {
        if (!self.op_undo.active) return;
        try self.op_undo.new_nodes.put(self.allocator, bytenr, {});
        try self.op_undo.touched_nodes.append(self.allocator, bytenr);
    }

    pub fn recordOpModifyDirtyNode(self: *Tx, bytenr: u64, existing: *btree.TreeNode) std.mem.Allocator.Error!void {
        if (!self.op_undo.active) return;
        if (!self.op_undo.new_nodes.contains(bytenr) and !self.op_undo.saved_nodes.contains(bytenr)) {
            const snap = try existing.clone(self.allocator);
            try self.op_undo.saved_nodes.put(self.allocator, bytenr, snap);
            try self.op_undo.touched_nodes.append(self.allocator, bytenr);
        }
    }

    pub fn recordOpRemoveDirtyNode(self: *Tx, bytenr: u64, removed: *btree.TreeNode) std.mem.Allocator.Error!void {
        if (!self.op_undo.active) return;
        if (!self.op_undo.new_nodes.contains(bytenr) and !self.op_undo.saved_nodes.contains(bytenr)) {
            try self.op_undo.saved_nodes.put(self.allocator, bytenr, removed);
        }
        try self.op_undo.freed_nodes.append(self.allocator, bytenr);
    }

    pub fn commitOpUndo(self: *Tx) void {
        self.op_undo.active = false;
        self.space.commitOpUndo();
    }

    /// Reverts all in-memory B-tree, delayed-ref, and space-allocator mutations made since `beginOpUndo()`.
    /// Returns true if incremental rollback succeeded cleanly, false if caller should fall back.
    pub fn rollbackOpUndo(self: *Tx) bool {
        if (!self.op_undo.active) return true;
        self.op_undo.active = false;

        // 1. Remove newly created dirty nodes and restore pre-op clones of modified/removed dirty nodes.
        var nit = self.op_undo.new_nodes.keyIterator();
        while (nit.next()) |k| {
            _ = self.dirty_nodes.remove(k.*);
        }
        var sit = self.op_undo.saved_nodes.iterator();
        while (sit.next()) |e| {
            self.dirty_nodes.put(self.allocator, e.key_ptr.*, e.value_ptr.*) catch return false;
        }

        // 2. Restore CowTree descriptors (removing any CowTrees opened during this failed op).
        var to_remove: [16]u64 = undefined;
        var rem_len: usize = 0;
        var tit = self.trees.keyIterator();
        while (tit.next()) |k| {
            var found = false;
            for (self.op_undo.saved_trees.items) |st| {
                if (st.owner == k.*) {
                    found = true;
                    break;
                }
            }
            if (!found and rem_len < to_remove.len) {
                to_remove[rem_len] = k.*;
                rem_len += 1;
            }
        }
        for (to_remove[0..rem_len]) |owner| _ = self.trees.remove(owner);
        for (self.op_undo.saved_trees.items) |st| {
            if (self.trees.get(st.owner)) |ct| {
                ct.root = st.root;
                ct.level = st.level;
                ct.bytes_used = st.bytes_used;
                ct.dirty = st.dirty;
            }
        }

        // 3. Truncate append-only transaction queues back to pre-op watermarks.
        self.delayed_refs.shrinkRetainingCapacity(self.op_undo.delayed_refs_len);
        self.csum_writes.shrinkRetainingCapacity(self.op_undo.csum_writes_len);
        self.csum_removes.shrinkRetainingCapacity(self.op_undo.csum_removes_len);
        self.rst_writes.shrinkRetainingCapacity(self.op_undo.rst_writes_len);
        self.rst_removes.shrinkRetainingCapacity(self.op_undo.rst_removes_len);
        self.pending_data_io.shrinkRetainingCapacity(self.op_undo.pending_data_io_len);
        self.dir_cache_ops.shrinkRetainingCapacity(self.op_undo.dir_cache_ops_len);
        self.subvol_ops.shrinkRetainingCapacity(self.op_undo.subvol_ops_len);
        self.incompat_flags_or = self.op_undo.incompat_flags_or;
        self.compat_ro_flags_or = self.op_undo.compat_ro_flags_or;
        self.clear_log_root = self.op_undo.clear_log_root;
        self.chunk_tree_dirty = self.op_undo.chunk_tree_dirty;

        self.op_undo.touched_nodes.clearRetainingCapacity();
        self.op_undo.freed_nodes.clearRetainingCapacity();
        self.op_undo.new_nodes.clearRetainingCapacity();
        self.op_undo.saved_nodes.clearRetainingCapacity();

        return self.space.rollbackOpUndo();
    }

    pub fn tree(self: *Tx, owner: u64) !*CowTree {
        if (self.trees.get(owner)) |ct| return ct;

        var root: u64 = 0;
        var level: u8 = 0;
        var bytes_used: u64 = 0;

        switch (owner) {
            c.root_tree_objectid => {
                root = self.fs.sb.root;
                level = self.fs.sb.root_level;
            },
            c.chunk_tree_objectid => {
                root = self.fs.sb.chunk_root;
                level = self.fs.sb.chunk_root_level;
            },
            c.extent_tree_objectid => {
                root = self.fs.extent_root.bytenr;
                level = self.fs.extent_root.level;
                bytes_used = self.fs.extent_root.bytes_used;
            },
            c.dev_tree_objectid => {
                root = self.fs.dev_root.bytenr;
                level = self.fs.dev_root.level;
                bytes_used = self.fs.dev_root.bytes_used;
            },
            c.csum_tree_objectid => {
                root = self.fs.csum_root.bytenr;
                level = self.fs.csum_root.level;
                bytes_used = self.fs.csum_root.bytes_used;
            },
            c.quota_tree_objectid => {
                if (self.quota_root_created) |qr| {
                    root = qr.bytenr;
                    level = qr.level;
                    bytes_used = qr.bytes_used;
                } else {
                    if (!self.fs.has_quota_tree) return fs_mod.FsError.Unsupported;
                    root = self.fs.quota_root.bytenr;
                    level = self.fs.quota_root.level;
                    bytes_used = self.fs.quota_root.bytes_used;
                }
            },
            c.free_space_tree_objectid => {
                if (!self.fs.has_free_space) return fs_mod.FsError.Unsupported;
                root = self.fs.free_space_root.bytenr;
                level = self.fs.free_space_root.level;
                bytes_used = self.fs.free_space_root.bytes_used;
            },
            c.block_group_tree_objectid => {
                if (!self.fs.has_block_group) return fs_mod.FsError.Unsupported;
                root = self.fs.block_group_root.bytenr;
                level = self.fs.block_group_root.level;
                bytes_used = self.fs.block_group_root.bytes_used;
            },
            c.uuid_tree_objectid => {
                if (!self.fs.has_uuid_tree) return fs_mod.FsError.Unsupported;
                root = self.fs.uuid_root.bytenr;
                level = self.fs.uuid_root.level;
                bytes_used = self.fs.uuid_root.bytes_used;
            },
            c.raid_stripe_tree_objectid => {
                if (!self.fs.has_raid_stripe) return fs_mod.FsError.Unsupported;
                root = self.fs.raid_stripe_root.bytenr;
                level = self.fs.raid_stripe_root.level;
                bytes_used = self.fs.raid_stripe_root.bytes_used;
            },
            else => {
                const ri = self.fs.subvols.get(owner) orelse return fs_mod.FsError.NotFound;
                if (!self.allow_ro_subvol_write and (ri.flags & c.root_subvol_readonly) != 0) return fs_mod.FsError.ReadOnlyFs;
                root = ri.bytenr;
                level = ri.level;
                bytes_used = ri.bytes_used;
            },
        }

        const ct = try self.allocator.create(CowTree);
        errdefer self.allocator.destroy(ct);
        ct.* = .{
            .tx = self,
            .owner = owner,
            .root = root,
            .level = level,
            .bytes_used = bytes_used,
        };
        try self.trees.put(self.allocator, owner, ct);
        return ct;
    }

    pub fn allocTreeBlock(self: *Tx, owner: u64) anyerror!u64 {
        const node_size: u64 = self.fs.sb.nodesize;
        const req_type: u64 = if (owner == c.chunk_tree_objectid) c.block_group_system else c.block_group_metadata;
        const req_prof: ?u64 = if (req_type == c.block_group_metadata) self.force_meta_profile else self.force_sys_profile;
        return self.space.allocRangeWithProfile(req_type, req_prof, node_size, node_size) catch |err| {
            if (err == fs_mod.FsError.NoSpace) {
                // Before allocating a new chunk, try retiring durable awaiting-sync pins via a device sync barrier!
                if (self.space.hasPinnedAwaitingSync() and !self.fs.in_flight_commit_active.load(.acquire)) {
                    try self.fs.syncAllDevices();
                    if (self.space.allocRangeWithProfile(req_type, req_prof, node_size, node_size)) |addr| {
                        return addr;
                    } else |err2| {
                        if (err2 != fs_mod.FsError.NoSpace) return err2;
                    }
                }
                if (req_type == c.block_group_metadata or req_type == c.block_group_system) {
                    try self.allocateNewChunkWithProfile(req_type, req_prof);
                    return self.space.allocRangeWithProfile(req_type, req_prof, node_size, node_size);
                }
            }
            return err;
        };
    }

    pub fn allocDataRange(self: *Tx, length: u64) !u64 {
        const sector_size: u64 = self.fs.sb.sectorsize;
        return self.space.allocRangeWithProfile(c.block_group_data, self.force_data_profile, length, sector_size) catch |err| blk: {
            if (err == fs_mod.FsError.NoSpace) {
                if (self.space.hasPinnedAwaitingSync() and !self.fs.in_flight_commit_active.load(.acquire)) {
                    try self.fs.syncAllDevices();
                    if (self.space.allocRangeWithProfile(c.block_group_data, self.force_data_profile, length, sector_size)) |addr| {
                        break :blk addr;
                    } else |err2| {
                        if (err2 != fs_mod.FsError.NoSpace) return err2;
                    }
                }
                try self.allocateNewChunkWithProfile(c.block_group_data, self.force_data_profile);
                break :blk try self.space.allocRangeWithProfile(c.block_group_data, self.force_data_profile, length, sector_size);
            }
            return err;
        };
    }

    pub fn ensureZonedTreeHeadroom(self: *Tx, owner: u64) anyerror!void {
        if (!self.fs.is_zoned) return;
        const need: u64 = 8 * @as(u64, self.fs.sb.nodesize);
        if (owner == c.chunk_tree_objectid) {
            if (!self.space.hasHeadroom(c.block_group_system, null, need)) {
                try self.allocateNewChunkWithProfile(c.block_group_system, null);
            }
        } else {
            if (!self.space.hasHeadroom(c.block_group_metadata, self.force_meta_profile, need)) {
                try self.allocateNewChunkWithProfile(c.block_group_metadata, self.force_meta_profile);
            }
        }
    }

    pub fn writeDataLogicalWithMetrics(self: *Tx, logical: u64, data: []const u8) !void {
        const t0 = metrics.monotonicNs();
        if (self.fs.is_zoned) {
            try @import("zoned.zig").writeLogicalZonedAware(self.fs, logical, data);
        } else {
            const pool = self.fs.devicePool();
            const is_r56 = blk: {
                self.fs.chunks.lock.lockShared();
                defer self.fs.chunks.lock.unlockShared();
                const ch = try self.fs.chunks.findChunk(logical, data.len);
                break :blk raid56.isRaid56Profile(ch.chunk_type);
            };
            if (is_r56) {
                const items = [_]raid56.WriteItem{.{ .logical = logical, .data = data }};
                try raid56.writeBatch(self.fs.allocator, pool, &self.fs.chunks, &items, .{ .metrics = &self.fs.metrics });
            } else {
                try self.fs.chunks.writeLogical(pool, logical, data);
            }
        }
        const dt = metrics.elapsedNs(t0);
        _ = self.fs.metrics.data_write_ns.fetchAdd(dt, .monotonic);
        _ = self.fs.metrics.data_write_calls.fetchAdd(1, .monotonic);
        _ = self.fs.metrics.data_write_bytes.fetchAdd(data.len, .monotonic);
    }

    /// Registers an already-compressed extent (with precomputed csums) and returns its allocated logical address.
    /// Caller writes the compressed bytes via `writeDataLogicalWithMetrics` (supporting coalesced multi-extent writes).
    pub fn registerPreparedCompressedExtent(
        self: *Tx,
        disk_num_bytes: u64,
        algo: u8,
        precomputed_csums: ?[]u8,
        owner: u64,
        ino: u64,
        orig_offset: u64,
    ) !u64 {
        try quota.checkQuotaLimitLocked(self.fs, self, owner, disk_num_bytes);
        const addr = try self.allocDataRange(disk_num_bytes);
        if (self.fs.simple_quota_enabled and quota.isSubvolOwner(owner)) {
            const gop = try self.pending_quota_alloc.getOrPut(self.allocator, owner);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += disk_num_bytes;
        }
        if (self.fs.has_raid_stripe) {
            try self.rst_writes.append(self.allocator, .{ .start = addr, .end = addr + disk_num_bytes });
        }
        if (precomputed_csums) |cs| {
            try self.csum_writes.append(self.allocator, .{ .logical = addr, .csums = cs });
        }
        try self.delayed_refs.append(self.allocator, .{
            .kind = .data_alloc,
            .bytenr = addr,
            .length = disk_num_bytes,
            .owner = owner,
            .data_objid = ino,
            .data_offset = orig_offset,
        });
        if (algo == c.compress_zstd) {
            self.setIncompatFlag(c.incompat_compress_zstd);
        } else if (algo == c.compress_lzo) {
            self.setIncompatFlag(c.incompat_compress_lzo);
        }
        return addr;
    }

    /// Allocates a new DATA extent (writes data directly or defers to `pending_data_io` for coalesced lock-free
    /// Phase-3 writes, queues CSUM_TREE and RAID_STRIPE_TREE) WITHOUT adding an EXTENT_DATA_REF.
    pub fn allocDataExtentNoRef(self: *Tx, data: []const u8, with_csum: bool) !u64 {
        return self.allocDataExtentNoRefPrepared(data, null, with_csum, false);
    }

    pub fn allocDataExtentNoRefExt(self: *Tx, data: []const u8, with_csum: bool, borrow_data: bool) !u64 {
        return self.allocDataExtentNoRefPrepared(data, null, with_csum, borrow_data);
    }

    pub fn allocDataExtentNoRefPrepared(
        self: *Tx,
        data: []const u8,
        precomputed_csums: ?[]const u8,
        with_csum: bool,
        borrow_data: bool,
    ) !u64 {
        const sector_size: u64 = self.fs.sb.sectorsize;
        const length = alloc_mod.alignUp(data.len, sector_size);
        const addr = try self.allocDataRange(length);

        // Zero-copy fast path when data is already sector-aligned and either written immediately or borrowed safely.
        const write_slice: []const u8 = if (data.len == length) blk: {
            if (self.defer_data_io and !borrow_data) {
                break :blk try self.allocator.dupe(u8, data);
            }
            break :blk data;
        } else blk: {
            const padded = try self.allocator.alloc(u8, @intCast(length));
            @memcpy(padded[0..data.len], data);
            @memset(padded[data.len..], 0);
            break :blk padded;
        };

        if (with_csum) {
            const csum_sz = try csum.csumSize(self.fs.sb.csum_type);
            const num_sectors: usize = @intCast(length / sector_size);
            const need_csum_bytes = num_sectors * csum_sz;
            if (precomputed_csums != null and data.len == length and precomputed_csums.?.len == need_csum_bytes) {
                const csums = try self.allocator.dupe(u8, precomputed_csums.?);
                try self.csum_writes.append(self.allocator, .{ .logical = addr, .csums = csums });
            } else {
                const ct0 = metrics.monotonicNs();
                const csums = try self.allocator.alloc(u8, need_csum_bytes);
                try csum.computeSectorCsumsParallel(self.fs.sb.csum_type, write_slice, @intCast(sector_size), csums);
                const cdt = metrics.elapsedNs(ct0);
                _ = self.fs.metrics.csum_ns.fetchAdd(cdt, .monotonic);
                _ = self.fs.metrics.csum_bytes.fetchAdd(write_slice.len, .monotonic);
                try self.csum_writes.append(self.allocator, .{ .logical = addr, .csums = csums });
            }
        }

        if (self.defer_data_io) {
            try self.pending_data_io.append(self.allocator, .{ .logical = addr, .data = write_slice });
        } else {
            // Direct write to uncommitted COW logical address (zero extra RAM buffering).
            try self.writeDataLogicalWithMetrics(addr, write_slice);
        }

        if (self.fs.has_raid_stripe) {
            try self.rst_writes.append(self.allocator, .{ .start = addr, .end = addr + length });
        }

        return addr;
    }

    pub fn allocDataExtent(self: *Tx, data: []const u8, owner: u64, ino: u64, orig_offset: u64, with_csum: bool) !u64 {
        return self.allocDataExtentPrepared(data, null, owner, ino, orig_offset, with_csum, false);
    }

    pub fn allocDataExtentExt(self: *Tx, data: []const u8, owner: u64, ino: u64, orig_offset: u64, with_csum: bool, borrow_data: bool) !u64 {
        return self.allocDataExtentPrepared(data, null, owner, ino, orig_offset, with_csum, borrow_data);
    }

    pub fn allocDataExtentPrepared(
        self: *Tx,
        data: []const u8,
        precomputed_csums: ?[]const u8,
        owner: u64,
        ino: u64,
        orig_offset: u64,
        with_csum: bool,
        borrow_data: bool,
    ) !u64 {
        const sector_size: u64 = self.fs.sb.sectorsize;
        const length = alloc_mod.alignUp(data.len, sector_size);
        try quota.checkQuotaLimitLocked(self.fs, self, owner, length);
        const addr = try self.allocDataExtentNoRefPrepared(data, precomputed_csums, with_csum, borrow_data);
        if (self.fs.simple_quota_enabled and quota.isSubvolOwner(owner)) {
            const gop = try self.pending_quota_alloc.getOrPut(self.allocator, owner);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += length;
        }
        try self.delayed_refs.append(self.allocator, .{
            .kind = .data_alloc,
            .bytenr = addr,
            .length = length,
            .owner = owner,
            .data_objid = ino,
            .data_offset = orig_offset,
        });
        return addr;
    }

    pub fn queueDataFree(self: *Tx, bytenr: u64, length: u64, owner: u64, ino: u64, orig_offset: u64) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .data_free,
            .bytenr = bytenr,
            .length = length,
            .owner = owner,
            .data_objid = ino,
            .data_offset = orig_offset,
        });
    }

    pub fn queueDataRefAdd(self: *Tx, bytenr: u64, length: u64, owner: u64, ino: u64, orig_offset: u64) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .data_alloc,
            .bytenr = bytenr,
            .length = length,
            .owner = owner,
            .data_objid = ino,
            .data_offset = orig_offset,
        });
    }

    pub fn setIncompatFlag(self: *Tx, flag: u64) void {
        self.incompat_flags_or |= flag;
    }

    pub fn setCompatRoFlag(self: *Tx, flag: u64) void {
        self.compat_ro_flags_or |= flag;
    }

    pub fn addQuotaDelta(self: *Tx, subvol_id: u64, delta: i64) !void {
        if (!self.fs.simple_quota_enabled or delta == 0 or !quota.isSubvolOwner(subvol_id)) return;
        const gop = try self.quota_deltas.getOrPut(self.allocator, subvol_id);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += delta;
    }

    pub fn queueRawDataWrite(self: *Tx, logical: u64, data: []const u8) !void {
        const dup = try self.allocator.dupe(u8, data);
        try self.pending_data_io.append(self.allocator, .{ .logical = logical, .data = dup });
    }

    /// Queues a zero-copy borrowed data slice whose backing storage is guaranteed to outlive Phase-3 `flushPendingDataIO()`.
    pub fn queueBorrowedDataWrite(self: *Tx, logical: u64, data: []const u8) !void {
        try self.pending_data_io.append(self.allocator, .{ .logical = logical, .data = data });
    }

    pub fn queueRawCsumWrite(self: *Tx, logical: u64, csums: []const u8) !void {
        const dup = try self.allocator.dupe(u8, csums);
        try self.csum_writes.append(self.allocator, .{ .logical = logical, .csums = dup });
    }

    pub fn queueCsumRemove(self: *Tx, start: u64, end: u64) !void {
        if (end > start) {
            try self.csum_removes.append(self.allocator, .{ .start = start, .end = end });
        }
    }

    pub fn queueTreeAlloc(self: *Tx, bytenr: u64, owner: u64, level: u8, first_key: ondisk.DiskKey) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .tree_alloc,
            .bytenr = bytenr,
            .length = self.fs.sb.nodesize,
            .owner = owner,
            .level = level,
            .first_key = first_key,
        });
    }

    pub fn queueTreeRefAdd(self: *Tx, bytenr: u64, owner: u64, level: u8) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .tree_ref_add,
            .bytenr = bytenr,
            .length = self.fs.sb.nodesize,
            .owner = owner,
            .level = level,
        });
    }

    pub fn queueTreeSetFullBackref(self: *Tx, bytenr: u64) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .tree_set_full_backref,
            .bytenr = bytenr,
            .length = self.fs.sb.nodesize,
            .owner = 0,
        });
    }

    pub fn queueSharedBlockRefAdd(self: *Tx, bytenr: u64, parent_bytenr: u64, level: u8) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .shared_block_ref_add,
            .bytenr = bytenr,
            .length = self.fs.sb.nodesize,
            .owner = parent_bytenr,
            .level = level,
        });
    }

    pub fn queueSharedBlockRefFree(self: *Tx, bytenr: u64, parent_bytenr: u64, level: u8, orig_gen: u64) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .shared_block_ref_free,
            .bytenr = bytenr,
            .length = self.fs.sb.nodesize,
            .owner = parent_bytenr,
            .level = level,
            .orig_gen = orig_gen,
        });
    }

    pub fn queueSharedDataRefAdd(self: *Tx, bytenr: u64, length: u64, parent_bytenr: u64) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .shared_data_ref_add,
            .bytenr = bytenr,
            .length = length,
            .owner = parent_bytenr,
        });
    }

    pub fn queueSharedDataRefFree(self: *Tx, bytenr: u64, length: u64, parent_bytenr: u64) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .shared_data_ref_free,
            .bytenr = bytenr,
            .length = length,
            .owner = parent_bytenr,
        });
    }

    pub fn queueTreeFree(self: *Tx, bytenr: u64, owner: u64, level: u8, orig_gen: u64) !void {
        try self.delayed_refs.append(self.allocator, .{
            .kind = .tree_free,
            .bytenr = bytenr,
            .length = self.fs.sb.nodesize,
            .owner = owner,
            .level = level,
            .orig_gen = orig_gen,
        });
    }

    /// Queries the live reference count and BLOCK_FLAG_FULL_BACKREF status of tree block `bytenr`,
    /// combining committed EXTENT_TREE state with all pending in-tx `delayed_refs`.
    pub fn queryBlockRefInfo(self: *Tx, bytenr: u64) !BlockRefInfo {
        var info: BlockRefInfo = .{};
        const node_size: u64 = self.fs.sb.nodesize;
        if (self.trees.get(c.extent_tree_objectid)) |ext_tree| {
            if (try findExtentItem(self.allocator, ext_tree, bytenr, node_size)) |found| {
                info.refs = found.ei.refs;
                info.full_backref = (found.ei.flags & c.block_flag_full_backref) != 0;
            }
        } else {
            const Ctx = struct {
                alloc: std.mem.Allocator,
                node_size: u64,
                out: *BlockRefInfo,
                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    if (item.key.key_type != c.extent_item_key and item.key.key_type != c.metadata_item_key) return;
                    const ei = try extent_ondisk.ExtentItem.parse(ctx.alloc, item.key, item.data, ctx.node_size);
                    ctx.out.refs = ei.refs;
                    ctx.out.full_backref = (ei.flags & c.block_flag_full_backref) != 0;
                    return fs_mod.ScanError.StopScan;
                }
            };
            var ctx: Ctx = .{ .alloc = self.allocator, .node_size = node_size, .out = &info };
            try self.fs.scanRange(
                self.fs.extent_root.bytenr,
                .{ .objectid = bytenr, .key_type = c.extent_item_key, .offset = 0 },
                .{ .objectid = bytenr, .key_type = c.metadata_item_key, .offset = std.math.maxInt(u64) },
                &ctx,
                Ctx.onItem,
            );
        }

        for (self.delayed_refs.items) |dr| {
            if (dr.bytenr != bytenr) continue;
            switch (dr.kind) {
                .tree_alloc => {
                    info.refs = 1;
                    info.full_backref = false;
                },
                .tree_ref_add, .shared_block_ref_add => info.refs += 1,
                .tree_free, .shared_block_ref_free => info.refs -|= 1,
                .tree_set_full_backref => info.full_backref = true,
                else => {},
            }
        }
        return info;
    }

    /// Queries the live reference count of a data extent `(bytenr, length)` across EXTENT_TREE + pending delayed_refs.
    pub fn queryDataExtentRefs(self: *Tx, bytenr: u64, length: u64) !u64 {
        var refs: u64 = 0;
        const key: ondisk.DiskKey = .{ .objectid = bytenr, .key_type = c.extent_item_key, .offset = length };
        const node_size: u64 = self.fs.sb.nodesize;
        if (self.trees.get(c.extent_tree_objectid)) |ext_tree| {
            if (try ext_tree.get(key)) |hit| {
                defer hit.deinit();
                const ei = try extent_ondisk.ExtentItem.parse(self.allocator, key, hit.data, node_size);
                refs = ei.refs;
            }
        } else {
            if (try self.fs.search(self.fs.extent_root.bytenr, key)) |hit| {
                defer hit.deinit();
                const ei = try extent_ondisk.ExtentItem.parse(self.allocator, key, hit.data, node_size);
                refs = ei.refs;
            }
        }

        for (self.delayed_refs.items) |dr| {
            if (dr.bytenr != bytenr) continue;
            switch (dr.kind) {
                .data_alloc, .shared_data_ref_add => refs += 1,
                .data_free, .shared_data_ref_free => refs -|= 1,
                else => {},
            }
        }
        return refs;
    }

    pub fn recordSubvolAdded(self: *Tx, subvol_id: u64, ri: ondisk.RootItem, parent_subvol: u64, parent_dir_ino: u64, name: []const u8) !void {
        try self.subvol_ops.append(self.allocator, .{ .add = .{
            .subvol_id = subvol_id,
            .root_item = ri,
            .parent_subvol = parent_subvol,
            .parent_dir_ino = parent_dir_ino,
            .name = try self.allocator.dupe(u8, name),
        } });
    }

    pub fn recordSubvolDeleted(self: *Tx, subvol_id: u64, parent_subvol: u64, parent_dir_ino: u64, name: []const u8) !void {
        try self.subvol_ops.append(self.allocator, .{ .delete = .{
            .subvol_id = subvol_id,
            .parent_subvol = parent_subvol,
            .parent_dir_ino = parent_dir_ino,
            .name = try self.allocator.dupe(u8, name),
        } });
    }

    pub fn recordSubvolFlagsChanged(self: *Tx, subvol_id: u64, flags: u64) !void {
        try self.subvol_ops.append(self.allocator, .{ .set_flags = .{
            .subvol_id = subvol_id,
            .flags = flags,
        } });
    }

    pub fn recordSubvolLastSnapshot(self: *Tx, subvol_id: u64, last_snapshot: u64) !void {
        try self.subvol_ops.append(self.allocator, .{ .set_last_snapshot = .{
            .subvol_id = subvol_id,
            .last_snapshot = last_snapshot,
        } });
    }

    pub fn recordDirCacheOp(self: *Tx, subvol_id: u64, dir_ino: u64, name: []const u8, is_add: bool) !void {
        const dup = try self.allocator.dupe(u8, name);
        try self.dir_cache_ops.append(self.allocator, .{
            .subvol_id = subvol_id,
            .dir_ino = dir_ino,
            .name = dup,
            .is_add = is_add,
        });
    }

    /// Dynamically allocates a fresh DATA or METADATA chunk across single or multiple member devices
    /// supporting SINGLE, DUP, RAID0, RAID1, RAID10, RAID1C3, and RAID1C4.
    pub fn allocateNewChunkWithProfile(self: *Tx, kind: u64, profile_override: ?u64) anyerror!void {
        if (self.fs.is_zoned) {
            return self.allocateNewZonedChunkWithProfile(kind, profile_override);
        }
        const dev_tree = try self.tree(c.dev_tree_objectid);
        const chunk_tree = try self.tree(c.chunk_tree_objectid);

        // Determine target RAID profile: explicit override or inherit from existing chunks of same kind.
        var profile: u64 = 0;
        if (profile_override) |po| {
            profile = po & c.block_group_profile_mask;
        } else {
            // Prefer the most recent chunk of the same kind.
            var idx = self.fs.chunks.chunks.items.len;
            while (idx > 0) {
                idx -= 1;
                const ch = self.fs.chunks.chunks.items[idx];
                if ((ch.chunk_type & kind) != 0) {
                    profile = ch.chunk_type & c.block_group_profile_mask;
                    break;
                }
            }
        }
        const is_mixed = (self.fs.sb.incompat_flags & c.incompat_mixed_groups) != 0 and
            (kind == c.block_group_data or kind == c.block_group_metadata);
        const eff_kind: u64 = if (is_mixed) (c.block_group_data | c.block_group_metadata) else kind;
        const chunk_type: u64 = eff_kind | profile;

        const one_mib: u64 = 1024 * 1024;
        var max_dev_total: u64 = 0;
        for (self.fs.devices.items) |slot| {
            if (slot.dev_item.total_bytes > max_dev_total) max_dev_total = slot.dev_item.total_bytes;
        }
        const desired_stripe: u64 = if (eff_kind == c.block_group_system)
            8 * one_mib
        else if (is_mixed)
            std.math.clamp(((max_dev_total / 64) / one_mib) * one_mib, 8 * one_mib, 32 * one_mib)
        else if ((eff_kind & c.block_group_metadata) != 0 and (eff_kind & c.block_group_data) == 0)
            std.math.clamp(((max_dev_total / 128) / one_mib) * one_mib, 16 * one_mib, 64 * one_mib)
        else
            std.math.clamp(((max_dev_total / 32) / one_mib) * one_mib, 16 * one_mib, 256 * one_mib);
        const min_stripe: u64 = 4 * one_mib;

        const findBestGap = struct {
            fn call(used: []const Interval, dev_tot: u64, target_len: u64) ?struct { off: u64, len: u64 } {
                var cur: u64 = one_mib;
                var best_off: u64 = 0;
                var best_len: u64 = 0;
                for (used) |iv| {
                    if (iv.start > cur) {
                        const gap_start = alloc_mod.alignUp(cur, one_mib);
                        if (iv.start > gap_start) {
                            const gap_len = ((iv.start - gap_start) / one_mib) * one_mib;
                            if (gap_len >= target_len) return .{ .off = gap_start, .len = target_len };
                            if (gap_len > best_len) {
                                best_off = gap_start;
                                best_len = gap_len;
                            }
                        }
                    }
                    if (iv.end > cur) cur = iv.end;
                }
                const gap_start = alloc_mod.alignUp(cur, one_mib);
                if (dev_tot > gap_start) {
                    const gap_len = ((dev_tot - gap_start) / one_mib) * one_mib;
                    if (gap_len >= target_len) return .{ .off = gap_start, .len = target_len };
                    if (gap_len > best_len) {
                        best_off = gap_start;
                        best_len = gap_len;
                    }
                }
                if (best_len >= min_stripe) return .{ .off = best_off, .len = best_len };
                return null;
            }
        }.call;

        // Gather used DEV_EXTENT intervals and largest contiguous free gap for every member device.
        const DevCand = struct {
            slot_idx: usize,
            devid: u64,
            dev_uuid: [16]u8,
            total_bytes: u64,
            free_bytes: u64,
            used: std.ArrayList(Interval) = .empty,
            best_off: u64 = 0,
            best_len: u64 = 0,
        };
        var cands_list: std.ArrayList(DevCand) = .empty;
        for (self.fs.devices.items, 0..) |slot, i| {
            if (self.excluded_devid) |ex_id| {
                if (slot.devid == ex_id) continue;
            }
            var eff_total: u64 = @min(slot.dev_item.total_bytes, slot.dev.size());
            if (self.dev_max_bytes_id) |lim_id| {
                if (slot.devid == lim_id and self.dev_max_bytes_limit < eff_total) {
                    eff_total = self.dev_max_bytes_limit;
                }
            }
            var cand: DevCand = .{
                .slot_idx = i,
                .devid = slot.devid,
                .dev_uuid = slot.dev_item.uuid,
                .total_bytes = eff_total,
                .free_bytes = if (eff_total > slot.dev_item.bytes_used)
                    eff_total - slot.dev_item.bytes_used
                else
                    0,
            };
            try alloc_mod.insertInterval(self.allocator, &cand.used, .{ .start = 0, .end = one_mib });

            const ScanCtx = struct {
                alloc: std.mem.Allocator,
                list: *std.ArrayList(Interval),
                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    const de = try extent_ondisk.DevExtent.parse(item.data);
                    try alloc_mod.insertInterval(ctx.alloc, ctx.list, .{
                        .start = item.key.offset,
                        .end = item.key.offset + de.length,
                    });
                }
            };
            var sctx: ScanCtx = .{ .alloc = self.allocator, .list = &cand.used };
            try dev_tree.scanRange(
                .{ .objectid = slot.devid, .key_type = c.dev_extent_key, .offset = 0 },
                .{ .objectid = slot.devid, .key_type = c.dev_extent_key, .offset = std.math.maxInt(u64) },
                &sctx,
                ScanCtx.onItem,
            );
            // Isolate physical DEV_EXTENT stripes freed in this tx or prior unsynced Balance removals
            // so a new chunk can NEVER overwrite stripes still referenced by the last durable Superblock!
            for (self.fs.pending_freed_dev_extents.items) |pde| {
                if (pde.devid == slot.devid) {
                    try alloc_mod.insertInterval(self.allocator, &cand.used, .{ .start = pde.start, .end = pde.end });
                }
            }
            for (self.freed_dev_extents.items) |fde| {
                if (fde.devid == slot.devid) {
                    try alloc_mod.insertInterval(self.allocator, &cand.used, .{ .start = fde.start, .end = fde.end });
                }
            }
            if (findBestGap(cand.used.items, eff_total, desired_stripe)) |g| {
                cand.best_off = g.off;
                cand.best_len = g.len;
            }
            try cands_list.append(self.allocator, cand);
        }
        const cands = cands_list.items;

        // Sort candidates by most free space descending (balances space across member devices!).
        std.mem.sort(DevCand, cands, {}, struct {
            fn lt(_: void, a: DevCand, b: DevCand) bool {
                if (a.best_len != b.best_len) return a.best_len > b.best_len;
                if (a.free_bytes != b.free_bytes) return a.free_bytes > b.free_bytes;
                return a.devid < b.devid;
            }
        }.lt);

        var usable_count: usize = 0;
        for (cands) |cand| {
            if (cand.best_len >= min_stripe) usable_count += 1;
        }
        if (usable_count == 0) return fs_mod.FsError.NoSpace;

        var stripes_list: std.ArrayList(ondisk.Stripe) = .empty;
        var stripe_size: u64 = 0;
        var chunk_len: u64 = 0;
        var sub_stripes: u16 = 1;

        switch (profile) {
            0 => { // SINGLE: 1 stripe on disk with most free space
                const d = &cands[0];
                stripe_size = d.best_len;
                chunk_len = stripe_size;
                try stripes_list.append(self.allocator, .{ .devid = d.devid, .offset = d.best_off, .dev_uuid = d.dev_uuid });
            },
            c.block_group_dup => { // DUP: 2 non-overlapping stripes on the same disk
                var placed = false;
                for (cands[0..usable_count]) |*d| {
                    var used_copy: std.ArrayList(Interval) = .empty;
                    try used_copy.appendSlice(self.allocator, d.used.items);
                    const f1 = findBestGap(used_copy.items, d.total_bytes, desired_stripe) orelse continue;
                    try alloc_mod.insertInterval(self.allocator, &used_copy, .{ .start = f1.off, .end = f1.off + f1.len });
                    if (findBestGap(used_copy.items, d.total_bytes, f1.len)) |g2| {
                        stripe_size = @min(f1.len, g2.len);
                        chunk_len = stripe_size;
                        try stripes_list.append(self.allocator, .{ .devid = d.devid, .offset = f1.off, .dev_uuid = d.dev_uuid });
                        try stripes_list.append(self.allocator, .{ .devid = d.devid, .offset = g2.off, .dev_uuid = d.dev_uuid });
                        placed = true;
                        break;
                    }
                    // Retry splitting a single large contiguous gap into two equal halves
                    const half = ((f1.len / 2) / one_mib) * one_mib;
                    if (half >= min_stripe) {
                        used_copy.clearRetainingCapacity();
                        try used_copy.appendSlice(self.allocator, d.used.items);
                        try alloc_mod.insertInterval(self.allocator, &used_copy, .{ .start = f1.off, .end = f1.off + half });
                        if (findBestGap(used_copy.items, d.total_bytes, half)) |g2_half| {
                            stripe_size = @min(half, g2_half.len);
                            chunk_len = stripe_size;
                            try stripes_list.append(self.allocator, .{ .devid = d.devid, .offset = f1.off, .dev_uuid = d.dev_uuid });
                            try stripes_list.append(self.allocator, .{ .devid = d.devid, .offset = g2_half.off, .dev_uuid = d.dev_uuid });
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) return fs_mod.FsError.NoSpace;
            },
            c.block_group_raid1, c.block_group_raid1c3, c.block_group_raid1c4 => {
                const need: usize = switch (profile) {
                    c.block_group_raid1 => 2,
                    c.block_group_raid1c3 => 3,
                    c.block_group_raid1c4 => 4,
                    else => unreachable,
                };
                if (usable_count < need) return fs_mod.FsError.NoSpace;
                var min_len = cands[0].best_len;
                for (cands[1..need]) |d| min_len = @min(min_len, d.best_len);
                stripe_size = min_len;
                chunk_len = stripe_size;
                for (cands[0..need]) |d| {
                    try stripes_list.append(self.allocator, .{ .devid = d.devid, .offset = d.best_off, .dev_uuid = d.dev_uuid });
                }
                if (profile == c.block_group_raid1c3 or profile == c.block_group_raid1c4) {
                    self.setIncompatFlag(c.incompat_raid1c34);
                }
            },
            c.block_group_raid0 => {
                if (usable_count < 2) return fs_mod.FsError.NoSpace;
                const n_devs = usable_count;
                var min_len = cands[0].best_len;
                for (cands[1..n_devs]) |d| min_len = @min(min_len, d.best_len);
                stripe_size = min_len;
                chunk_len = stripe_size * n_devs;
                for (cands[0..n_devs]) |d| {
                    try stripes_list.append(self.allocator, .{ .devid = d.devid, .offset = d.best_off, .dev_uuid = d.dev_uuid });
                }
            },
            c.block_group_raid10 => {
                const n_devs = usable_count - (usable_count % 2);
                if (n_devs < 4) return fs_mod.FsError.NoSpace;
                sub_stripes = 2;
                var min_len = cands[0].best_len;
                for (cands[1..n_devs]) |d| min_len = @min(min_len, d.best_len);
                stripe_size = min_len;
                chunk_len = stripe_size * (n_devs / 2);
                for (cands[0..n_devs]) |d| {
                    try stripes_list.append(self.allocator, .{ .devid = d.devid, .offset = d.best_off, .dev_uuid = d.dev_uuid });
                }
            },
            c.block_group_raid5, c.block_group_raid6 => {
                if (self.fs.has_raid_stripe or (self.fs.sb.incompat_flags & c.incompat_raid_stripe_tree) != 0) {
                    return fs_mod.FsError.Unsupported;
                }
                const nr_parity = raid56.parityCount(profile);
                const min_devs = nr_parity + 1;
                if (usable_count < min_devs) return fs_mod.FsError.NoSpace;
                var n_devs = usable_count;
                if (nr_parity == 2 and n_devs - nr_parity > raid56.raid6_max_data) {
                    n_devs = raid56.raid6_max_data + nr_parity;
                }
                var min_len = cands[0].best_len;
                for (cands[1..n_devs]) |d| min_len = @min(min_len, d.best_len);
                stripe_size = (min_len / 65536) * 65536;
                if (stripe_size < 65536) return fs_mod.FsError.NoSpace;
                sub_stripes = 1;
                chunk_len = stripe_size * (n_devs - nr_parity);
                for (cands[0..n_devs]) |d| {
                    try stripes_list.append(self.allocator, .{ .devid = d.devid, .offset = d.best_off, .dev_uuid = d.dev_uuid });
                }
                self.setIncompatFlag(c.incompat_raid56);
            },
            else => return fs_mod.FsError.Unsupported,
        }

        var new_logical: u64 = one_mib;
        for (self.fs.chunks.chunks.items) |ch| {
            const end = ch.logical + ch.length;
            if (end > new_logical) new_logical = alloc_mod.alignUp(end, one_mib);
        }

        // owned_stripes transfers to fs.chunks (outlives Tx arena), so allocate with fs.allocator!
        // ZIG-CHUNK-OWNERSHIP: disarm local errdefer immediately once ownership transfers to fs.chunks!
        const owned_stripes = try self.fs.allocator.dupe(ondisk.Stripe, stripes_list.items);
        var stripes_transferred = false;
        errdefer if (!stripes_transferred) self.fs.allocator.free(owned_stripes);

        const new_chunk: ondisk.ChunkItem = .{
            .logical = new_logical,
            .length = chunk_len,
            .owner = c.extent_tree_objectid,
            .stripe_len = 65536,
            .chunk_type = chunk_type,
            .io_align = 65536,
            .io_width = 65536,
            .sector_size = self.fs.sb.sectorsize,
            .num_stripes = @intCast(owned_stripes.len),
            .sub_stripes = sub_stripes,
            .stripes = owned_stripes,
        };

        // Register chunk & block group in ChunkMap + SpaceAllocator BEFORE mutating DEV_TREE/CHUNK_TREE,
        // so COWing DEV_TREE during a metadata chunk allocation can allocate directly from the new chunk without recursing!
        const chunk_bytes = try extent_ondisk.marshalChunkItem(self.allocator, new_chunk);
        try self.fs.chunks.addOwned(new_chunk);
        stripes_transferred = true;
        self.chunk_tree_dirty = true;
        _ = try self.space.addBg(.{
            .start = new_logical,
            .length = chunk_len,
            .used = 0,
            .chunk_objectid = c.first_chunk_tree_objectid,
            .flags = chunk_type,
        });

        try chunk_tree.put(.{
            .objectid = c.first_chunk_tree_objectid,
            .key_type = c.chunk_item_key,
            .offset = new_logical,
        }, chunk_bytes);

        // Update DEV_ITEM.bytes_used and DEV_EXTENT for every involved stripe!
        for (owned_stripes) |s| {
            const slot = self.fs.getDeviceSlot(s.devid) orelse return fs_mod.FsError.MissingDevice;
            slot.dev_item.bytes_used += stripe_size;
            try self.fs.all_dev_items.put(self.fs.allocator, s.devid, slot.dev_item);

            const de: extent_ondisk.DevExtent = .{
                .chunk_tree = c.chunk_tree_objectid,
                .chunk_objectid = c.first_chunk_tree_objectid,
                .chunk_offset = new_logical,
                .length = stripe_size,
                .chunk_tree_uuid = self.fs.chunk_tree_uuid,
            };
            const de_bytes = de.toBytes();
            try dev_tree.put(.{
                .objectid = s.devid,
                .key_type = c.dev_extent_key,
                .offset = s.offset,
            }, &de_bytes);
        }

        // Write updated DEV_ITEMs into CHUNK_TREE (deduped per devid in case of DUP).
        for (self.fs.devices.items) |slot| {
            var dev_buf: [c.dev_item_size]u8 = undefined;
            slot.dev_item.write(&dev_buf);
            try chunk_tree.put(.{
                .objectid = c.dev_items_objectid,
                .key_type = c.dev_item_key,
                .offset = slot.devid,
            }, &dev_buf);
        }
        if (self.fs.devices.items.len > 0) {
            self.fs.sb.dev_item = self.fs.devices.items[0].dev_item;
        }
    }

    fn allocateNewZonedChunkWithProfile(self: *Tx, kind: u64, profile_override: ?u64) anyerror!void {
        const zoned_ops = @import("zoned.zig");
        const zd_mod = @import("../zoned_dev.zig");

        // Pre-ensure METADATA/SYSTEM headroom BEFORE touching DEV_TREE/CHUNK_TREE to prevent CowNode re-entrancy!
        const headroom: u64 = 8 * @as(u64, self.fs.sb.nodesize);
        if ((kind & c.block_group_metadata) == 0 and !self.space.hasHeadroom(c.block_group_metadata, self.force_meta_profile, headroom)) {
            try self.allocateNewZonedChunkWithProfile(c.block_group_metadata, self.force_meta_profile);
        }
        if (kind != c.block_group_system and !self.space.hasHeadroom(c.block_group_system, null, headroom)) {
            try self.allocateNewZonedChunkWithProfile(c.block_group_system, null);
        }

        var profile: u64 = 0;
        if (profile_override) |po| {
            profile = po & c.block_group_profile_mask;
        } else {
            var idx = self.fs.chunks.chunks.items.len;
            while (idx > 0) {
                idx -= 1;
                const ch = self.fs.chunks.chunks.items[idx];
                if ((ch.chunk_type & kind) != 0) {
                    profile = ch.chunk_type & c.block_group_profile_mask;
                    break;
                }
            }
        }
        const chunk_type = kind | profile;
        if (!zoned_ops.profileSupported(chunk_type, self.fs.has_raid_stripe)) return fs_mod.FsError.Unsupported;

        const dev_tree = try self.tree(c.dev_tree_objectid);
        const chunk_tree = try self.tree(c.chunk_tree_objectid);
        const zone_size = self.fs.zone_size;

        const ZonedDevCand = struct {
            slot_idx: usize,
            devid: u64,
            uuid: [16]u8,
            free_zones: std.ArrayList(zd_mod.ZoneInfo) = .empty,
        };
        const cands = try self.allocator.alloc(ZonedDevCand, self.fs.devices.items.len);
        defer {
            for (cands) |*cd| cd.free_zones.deinit(self.allocator);
            self.allocator.free(cands);
        }

        for (self.fs.devices.items, 0..) |slot, i| {
            cands[i] = .{
                .slot_idx = i,
                .devid = slot.devid,
                .uuid = slot.dev_item.uuid,
            };
            var used_set: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer used_set.deinit(self.allocator);

            const ScanCtx = struct {
                alloc: std.mem.Allocator,
                set: *std.AutoHashMapUnmanaged(u64, void),
                zs: u64,
                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    if (item.key.key_type != c.dev_extent_key) return;
                    const de = try extent_ondisk.DevExtent.parse(item.data);
                    var off = item.key.offset;
                    while (off < item.key.offset + de.length) : (off += ctx.zs) {
                        try ctx.set.put(ctx.alloc, (off / ctx.zs) * ctx.zs, {});
                    }
                }
            };
            var sctx: ScanCtx = .{ .alloc = self.allocator, .set = &used_set, .zs = zone_size };
            try dev_tree.scanRange(
                .{ .objectid = slot.devid, .key_type = c.dev_extent_key, .offset = 0 },
                .{ .objectid = slot.devid, .key_type = c.dev_extent_key, .offset = std.math.maxInt(u64) },
                &sctx,
                ScanCtx.onItem,
            );
            for (self.fs.pending_freed_dev_extents.items) |pde| {
                if (pde.devid == slot.devid) {
                    var off = pde.start;
                    while (off < pde.end) : (off += zone_size) try used_set.put(self.allocator, (off / zone_size) * zone_size, {});
                }
            }
            for (self.freed_dev_extents.items) |fde| {
                if (fde.devid == slot.devid) {
                    var off = fde.start;
                    while (off < fde.end) : (off += zone_size) try used_set.put(self.allocator, (off / zone_size) * zone_size, {});
                }
            }

            const zi = slot.dev.zonedInfo() orelse return fs_mod.FsError.Unsupported;
            const all_zones = try slot.dev.reportZones(self.allocator, 0, zi.num_zones);
            defer self.allocator.free(all_zones);
            for (all_zones) |z| {
                if (z.length != zone_size or z.start % zone_size != 0) continue;
                if (zoned_ops.isReservedZone(z.start, zone_size) or used_set.contains(z.start)) continue;
                if (z.condition == .read_only or z.condition == .offline) continue;
                if (z.zone_type.isSequential() and (z.condition != .empty or z.write_pointer != z.start)) continue;
                try cands[i].free_zones.append(self.allocator, z);
            }
        }

        std.mem.sort(ZonedDevCand, cands, {}, struct {
            fn lt(_: void, a: ZonedDevCand, b: ZonedDevCand) bool {
                if (a.free_zones.items.len != b.free_zones.items.len) return a.free_zones.items.len > b.free_zones.items.len;
                return a.devid < b.devid;
            }
        }.lt);

        var stripes_list: std.ArrayList(ondisk.Stripe) = .empty;
        defer stripes_list.deinit(self.allocator);
        const stripe_size = zone_size;
        var logical_len: u64 = zone_size;
        var sub_stripes: u16 = 1;

        switch (profile) {
            0 => {
                if (cands.len < 1 or cands[0].free_zones.items.len < 1) return fs_mod.FsError.NoSpace;
                logical_len = zone_size;
                try stripes_list.append(self.allocator, .{
                    .devid = cands[0].devid,
                    .offset = cands[0].free_zones.items[0].start,
                    .dev_uuid = cands[0].uuid,
                });
            },
            c.block_group_dup => {
                var chosen: ?*const ZonedDevCand = null;
                for (cands) |*cd| {
                    if (cd.free_zones.items.len >= 2) {
                        chosen = cd;
                        break;
                    }
                }
                const ch_dev = chosen orelse return fs_mod.FsError.NoSpace;
                logical_len = zone_size;
                try stripes_list.append(self.allocator, .{ .devid = ch_dev.devid, .offset = ch_dev.free_zones.items[0].start, .dev_uuid = ch_dev.uuid });
                try stripes_list.append(self.allocator, .{ .devid = ch_dev.devid, .offset = ch_dev.free_zones.items[1].start, .dev_uuid = ch_dev.uuid });
            },
            c.block_group_raid0 => {
                var usable_cnt: usize = 0;
                for (cands) |cd| {
                    if (cd.free_zones.items.len >= 1) usable_cnt += 1;
                }
                if (usable_cnt < 2) return fs_mod.FsError.NoSpace;
                logical_len = zone_size * @as(u64, usable_cnt);
                for (cands) |cd| {
                    if (cd.free_zones.items.len >= 1) {
                        try stripes_list.append(self.allocator, .{ .devid = cd.devid, .offset = cd.free_zones.items[0].start, .dev_uuid = cd.uuid });
                    }
                }
            },
            c.block_group_raid1, c.block_group_raid1c3, c.block_group_raid1c4 => {
                const need: usize = if (profile == c.block_group_raid1c3) 3 else if (profile == c.block_group_raid1c4) 4 else 2;
                var usable_cnt: usize = 0;
                for (cands) |cd| {
                    if (cd.free_zones.items.len >= 1) usable_cnt += 1;
                }
                if (usable_cnt < need) return fs_mod.FsError.NoSpace;
                logical_len = zone_size;
                var taken: usize = 0;
                for (cands) |cd| {
                    if (cd.free_zones.items.len >= 1 and taken < need) {
                        try stripes_list.append(self.allocator, .{ .devid = cd.devid, .offset = cd.free_zones.items[0].start, .dev_uuid = cd.uuid });
                        taken += 1;
                    }
                }
                if (profile == c.block_group_raid1c3 or profile == c.block_group_raid1c4) {
                    self.incompat_flags_or |= c.incompat_raid1c34;
                }
            },
            c.block_group_raid10 => {
                var usable_cnt: usize = 0;
                for (cands) |cd| {
                    if (cd.free_zones.items.len >= 1) usable_cnt += 1;
                }
                if (usable_cnt < 4) return fs_mod.FsError.NoSpace;
                const cnt = usable_cnt - (usable_cnt % 2);
                sub_stripes = 2;
                logical_len = zone_size * @as(u64, cnt / 2);
                var taken: usize = 0;
                for (cands) |cd| {
                    if (cd.free_zones.items.len >= 1 and taken < cnt) {
                        try stripes_list.append(self.allocator, .{ .devid = cd.devid, .offset = cd.free_zones.items[0].start, .dev_uuid = cd.uuid });
                        taken += 1;
                    }
                }
            },
            else => return fs_mod.FsError.Unsupported,
        }

        var new_logical: u64 = @max(2 * zone_size, self.fs.high_water_logical);
        for (self.fs.chunks.chunks.items) |existing| {
            const end = existing.logical + existing.length;
            if (end > new_logical) new_logical = alloc_mod.alignUp(end, zone_size);
        }
        new_logical = alloc_mod.alignUp(new_logical, zone_size);
        self.fs.high_water_logical = new_logical + logical_len;

        const stripes_owned = try self.fs.allocator.dupe(ondisk.Stripe, stripes_list.items);
        var stripes_transferred = false;
        errdefer if (!stripes_transferred) self.fs.allocator.free(stripes_owned);
        const new_chunk: ondisk.ChunkItem = .{
            .logical = new_logical,
            .length = logical_len,
            .owner = c.extent_tree_objectid,
            .stripe_len = 65536,
            .chunk_type = chunk_type,
            .io_align = 65536,
            .io_width = 65536,
            .sector_size = self.fs.sb.sectorsize,
            .num_stripes = @intCast(stripes_owned.len),
            .sub_stripes = sub_stripes,
            .stripes = stripes_owned,
        };

        try self.fs.chunks.addOwned(new_chunk);
        stripes_transferred = true;
        self.chunk_tree_dirty = true;
        _ = try self.space.addBg(.{
            .start = new_logical,
            .length = logical_len,
            .used = 0,
            .chunk_objectid = c.first_chunk_tree_objectid,
            .flags = chunk_type,
        });

        const chunk_bytes = try extent_ondisk.marshalChunkItem(self.allocator, new_chunk);
        try chunk_tree.put(.{
            .objectid = c.first_chunk_tree_objectid,
            .key_type = c.chunk_item_key,
            .offset = new_logical,
        }, chunk_bytes);

        for (new_chunk.stripes) |s| {
            if (self.fs.getDeviceSlot(s.devid)) |slot| {
                slot.dev_item.bytes_used += stripe_size;
                var dev_buf: [c.dev_item_size]u8 = undefined;
                slot.dev_item.write(&dev_buf);
                try chunk_tree.put(.{
                    .objectid = c.dev_items_objectid,
                    .key_type = c.dev_item_key,
                    .offset = slot.devid,
                }, &dev_buf);
            }
            const de: extent_ondisk.DevExtent = .{
                .chunk_tree = c.chunk_tree_objectid,
                .chunk_objectid = c.first_chunk_tree_objectid,
                .chunk_offset = new_logical,
                .length = stripe_size,
                .chunk_tree_uuid = self.fs.chunk_tree_uuid,
            };
            const de_buf = de.toBytes();
            try dev_tree.put(.{
                .objectid = s.devid,
                .key_type = c.dev_extent_key,
                .offset = s.offset,
            }, &de_buf);
        }
        if (self.fs.devices.items.len > 0) {
            self.fs.sb.dev_item = self.fs.devices.items[0].dev_item;
        }
    }

    /// Removes a completely empty Block Group + Chunk + DevExtents + FreeSpaceTree entries (used by balance).
    /// Strictly refuses to remove any block group that still has live allocations OR pinned extents!
    pub fn removeEmptyBlockGroupTx(self: *Tx, bg_start: u64, bg_len: u64) !void {
        if (self.space.findBg(bg_start)) |bg| {
            if (bg.item.used != 0 or bg.hasAnyPins()) return fs_mod.FsError.Unsupported;
        }
        const ch = try self.fs.chunks.findChunk(bg_start, bg_len);
        const stripes_copy = try self.allocator.dupe(ondisk.Stripe, ch.stripes);
        const profile = ch.chunk_type & c.block_group_profile_mask;
        const stripe_disk_len: u64 = switch (profile) {
            c.block_group_raid0 => ch.length / stripes_copy.len,
            c.block_group_raid10 => blk: {
                const sub: u64 = if (ch.sub_stripes >= 2) ch.sub_stripes else 2;
                break :blk ch.length / (stripes_copy.len / sub);
            },
            c.block_group_raid5 => ch.length / (stripes_copy.len - 1),
            c.block_group_raid6 => ch.length / (stripes_copy.len - 2),
            else => ch.length,
        };

        // Remove from SpaceAllocator FIRST so COWing EXTENT/BGT/FST/DEV/CHUNK trees below never allocates back into this BG!
        if (bg_start + bg_len > self.fs.high_water_logical) {
            self.fs.high_water_logical = bg_start + bg_len;
        }
        _ = self.space.removeBg(bg_start);

        const has_bgt = (self.fs.sb.compat_ro_flags & c.compat_ro_block_group_tree) != 0 and self.fs.has_block_group;
        const bg_tree = try self.tree(if (has_bgt) c.block_group_tree_objectid else c.extent_tree_objectid);
        _ = try bg_tree.delete(.{
            .objectid = bg_start,
            .key_type = c.block_group_item_key,
            .offset = bg_len,
        });

        const has_fst = (self.fs.sb.compat_ro_flags & c.compat_ro_free_space_tree) != 0 and
            (self.fs.sb.compat_ro_flags & c.compat_ro_free_space_tree_valid) != 0 and
            self.fs.has_free_space;
        if (has_fst) {
            const fst = try self.tree(c.free_space_tree_objectid);
            var to_del: std.ArrayList(ondisk.DiskKey) = .empty;
            const ScanCtx = struct {
                alloc: std.mem.Allocator,
                list: *std.ArrayList(ondisk.DiskKey),
                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    switch (item.key.key_type) {
                        c.free_space_info_key, c.free_space_extent_key, c.free_space_bitmap_key => {
                            try ctx.list.append(ctx.alloc, item.key);
                        },
                        else => {},
                    }
                }
            };
            var sctx: ScanCtx = .{ .alloc = self.allocator, .list = &to_del };
            try fst.scanRange(
                .{ .objectid = bg_start, .key_type = 0, .offset = 0 },
                .{ .objectid = bg_start + bg_len - 1, .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
                &sctx,
                ScanCtx.onItem,
            );
            for (to_del.items) |k| {
                _ = try fst.delete(k);
            }
        }

        const chunk_tree = try self.tree(c.chunk_tree_objectid);
        const dev_tree = try self.tree(c.dev_tree_objectid);
        _ = try chunk_tree.delete(.{
            .objectid = c.first_chunk_tree_objectid,
            .key_type = c.chunk_item_key,
            .offset = bg_start,
        });

        for (stripes_copy) |s| {
            _ = try dev_tree.delete(.{
                .objectid = s.devid,
                .key_type = c.dev_extent_key,
                .offset = s.offset,
            });
            try self.freed_dev_extents.append(self.allocator, .{
                .devid = s.devid,
                .start = s.offset,
                .end = s.offset + stripe_disk_len,
                .gen = self.gen,
            });
            if (self.fs.getDeviceSlot(s.devid)) |slot| {
                slot.dev_item.bytes_used -|= stripe_disk_len;
                try self.fs.all_dev_items.put(self.fs.allocator, s.devid, slot.dev_item);
            } else if (self.fs.all_dev_items.getPtr(s.devid)) |di| {
                // Missing device during degraded `device remove missing` chunk evacuation.
                di.bytes_used -|= stripe_disk_len;
            }
        }
        var dit = self.fs.all_dev_items.iterator();
        while (dit.next()) |e| {
            var dev_buf: [c.dev_item_size]u8 = undefined;
            e.value_ptr.*.write(&dev_buf);
            try chunk_tree.put(.{
                .objectid = c.dev_items_objectid,
                .key_type = c.dev_item_key,
                .offset = e.key_ptr.*,
            }, &dev_buf);
        }
        if (self.fs.devices.items.len > 0) {
            self.fs.sb.dev_item = self.fs.devices.items[0].dev_item;
        }

        _ = self.fs.chunks.removeChunk(bg_start);
        self.chunk_tree_dirty = true;
    }

    /// Executes the full COW commit pipeline across single or multiple member devices:
    ///   1. Write new data extents to disk (all stripes & mirrors).
    ///   2. Flush CSUM_TREE & RAID_STRIPE_TREE additions.
    ///   3. Convergence loop: EXTENT_TREE -> CSUM_TREE/RST removals -> optional metadata BG relocation -> BLOCK_GROUP_TREE -> FREE_SPACE_TREE -> ROOT_TREE.
    ///   4. Serialize dirty tree blocks into zero-copy BlockNodes & write to disk (all stripes & mirrors).
    ///   5. Barrier sync on ALL member devices (`do_sync`).
    ///   6. Write per-device Superblocks (each with its own `dev_item`) to all valid superblock offsets on ALL member devices.
    ///   7. Final barrier sync on ALL member devices (`do_sync`).
    ///   8. Incrementally update in-memory FS roots, subvols, SpaceAllocator, and ShardedNodeCache.
    fn flushPendingDataIO(self: *Tx) !void {
        if (self.pending_data_io.items.len == 0) return;
        const items = self.pending_data_io.items;
        if (items.len > 1) {
            std.sort.block(DataWrite, items, {}, struct {
                fn lt(_: void, a: DataWrite, b: DataWrite) bool {
                    return a.logical < b.logical;
                }
            }.lt);
        }
        const max_coalesced_bytes: usize = 8 * 1024 * 1024;
        var batch_buf: ?[]u8 = null;
        defer if (batch_buf) |bb| self.fs.allocator.free(bb);
        var r56_items: std.ArrayList(raid56.WriteItem) = .empty;
        defer r56_items.deinit(self.fs.allocator);
        var r56_bytes: u64 = 0;

        var i: usize = 0;
        while (i < items.len) {
            const run_start = items[i].logical;
            var run_len: usize = items[i].data.len;
            const is_r56 = blk: {
                self.fs.chunks.lock.lockShared();
                defer self.fs.chunks.lock.unlockShared();
                const ch = try self.fs.chunks.findChunk(run_start, run_len);
                break :blk raid56.isRaid56Profile(ch.chunk_type);
            };
            if (is_r56) {
                try r56_items.append(self.fs.allocator, .{ .logical = run_start, .data = items[i].data });
                r56_bytes += run_len;
                i += 1;
                continue;
            }
            const cr = try self.fs.chunks.findChunkRange(run_start, run_len);
            const run_chunk_end = cr.logical + cr.length;
            var j: usize = i + 1;
            while (j < items.len) {
                const next = items[j];
                if (next.logical != run_start + run_len or
                    run_start + run_len + next.data.len > run_chunk_end or
                    run_len + next.data.len > max_coalesced_bytes)
                {
                    break;
                }
                run_len += next.data.len;
                j += 1;
            }
            if (j - i == 1) {
                try self.writeDataLogicalWithMetrics(run_start, items[i].data);
            } else {
                if (batch_buf == null or batch_buf.?.len < run_len) {
                    if (batch_buf) |old| self.fs.allocator.free(old);
                    batch_buf = try self.fs.allocator.alloc(u8, run_len);
                }
                const dst = batch_buf.?[0..run_len];
                var off: usize = 0;
                for (i..j) |k| {
                    @memcpy(dst[off .. off + items[k].data.len], items[k].data);
                    off += items[k].data.len;
                }
                try self.writeDataLogicalWithMetrics(run_start, dst);
            }
            i = j;
        }
        if (r56_items.items.len > 0) {
            const dw_t0 = metrics.monotonicNs();
            try raid56.writeBatch(self.fs.allocator, self.fs.devicePool(), &self.fs.chunks, r56_items.items, .{ .metrics = &self.fs.metrics });
            _ = self.fs.metrics.data_write_ns.fetchAdd(metrics.elapsedNs(dw_t0), .monotonic);
            _ = self.fs.metrics.data_write_calls.fetchAdd(r56_items.items.len, .monotonic);
            _ = self.fs.metrics.data_write_bytes.fetchAdd(r56_bytes, .monotonic);
        }
        self.pending_data_io.clearRetainingCapacity();
    }

    pub fn commit(self: *Tx, do_sync: bool) !void {
        return self.commitLocked(CommitDurability.fromBool(do_sync));
    }

    /// Commits the transaction while holding `fs.lock` exclusively across all phases.
    pub fn commitLocked(self: *Tx, durability: CommitDurability) !void {
        const commit_t0 = metrics.monotonicNs();
        var prep = try self.prepareCommit(durability, false);
        defer prep.deinit();

        var timings: PersistTimings = .{};
        prep.persistToDisk(false, &timings) catch |err| {
            if (self.commit_state == .uncertain) {
                prep.latchUncertainLocked("partial superblock commit", err);
            }
            return err;
        };

        prep.applyInMemoryState(prep.effective_sync);
        prep.finalizePublishedLocked(false);
        prep.recordMetrics(commit_t0, timings);
    }

    /// Commits the transaction with decoupled `fs.lock` (caller holds `fs.commit_lock` and `fs.lock` exclusively).
    /// Releases `fs.lock` during Phase-3 disk I/O & sync barriers and always reacquires `fs.lock` before returning.
    pub fn commitDecoupled(self: *Tx, durability: CommitDurability) !void {
        const commit_t0 = metrics.monotonicNs();
        var prep = try self.prepareCommit(durability, true);
        defer prep.deinit();

        try prep.publishProvisionalForDecoupled();

        // Phase 3: release fs.lock across all disk writes & barriers (still serialized by fs.commit_lock).
        self.fs.lock.unlockExclusive();
        var timings: PersistTimings = .{};
        const disk_res = prep.persistToDisk(true, &timings);

        // Phase 4: reacquire fs.lock before returning so caller's defer unlock stays strictly balanced.
        self.fs.lock.lockExclusive();
        self.fs.in_flight_commit_active.store(false, .release);

        // Fail-closed if forced read-only latched during Phase 3 (never mark published or retire pins).
        const final_res: anyerror!void = if (disk_res) |_| blk: {
            if (self.fs.isReadOnlyForcedAtomic()) {
                break :blk self.fs.hasStickyErrorAtomic() orelse fs_mod.FsError.ReadOnlyFs;
            }
            break :blk {};
        } else |err| err;

        if (final_res) |_| {
            prep.finalizePublishedLocked(true);
            prep.recordMetrics(commit_t0, timings);
        } else |err| {
            if (self.commit_state == .uncertain or self.fs.staged_tx != null or prep.had_acked_staged_ops) {
                // Keep in_flight_nodes and provisional roots intact so acknowledged staged metadata
                // and active/subsequent read-only readers remain consistent under forced read-only!
                prep.latchUncertainLocked("decoupled commit failed", err);
            } else {
                prep.rollbackDecoupledPrePublishLocked();
            }
            return err;
        }
    }

    const StagedBlock = struct { bytenr: u64, blk: *btree.BlockNode };
    const PreparedSubvolAdd = struct { op_idx: usize, name_dup: []u8 };
    const DevSbSnap = struct {
        dev: @import("../blockdev.zig").Device,
        dev_item: ondisk.DevItem,
    };
    const PersistTimings = struct {
        tree_write_ns: u64 = 0,
        pre_sb_ns: u64 = 0,
        sb_write_ns: u64 = 0,
        post_sb_ns: u64 = 0,
    };
    const RollbackSnapshot = struct {
        sb: ondisk.Superblock,
        extent_root: ondisk.RootItem,
        dev_root: ondisk.RootItem,
        csum_root: ondisk.RootItem,
        free_space_root: ondisk.RootItem,
        block_group_root: ondisk.RootItem,
        uuid_root: ondisk.RootItem,
        raid_stripe_root: ondisk.RootItem,
        quota_root: ondisk.RootItem,
        subvols: std.AutoHashMapUnmanaged(u64, ondisk.RootItem),
    };

    /// Owns all staged blocks, pre-allocated subvol name buffers, immutable superblock/device snapshots,
    /// and decoupled rollback/in-flight state across the commit lifecycle so every exit path cleans up uniformly.
    const PreparedCommit = struct {
        tx: *Tx,
        node_size: usize,
        effective_sync: bool,
        had_acked_staged_ops: bool,
        dirty_count: usize,
        total_delayed_refs: u64,
        converge_ns: u64,
        new_sb: ondisk.Superblock,
        staged: std.ArrayList(StagedBlock) = .empty,
        prepared_sv_adds: std.ArrayList(PreparedSubvolAdd) = .empty,
        sv_adds_transferred: bool = false,
        applied_quota_deltas: std.AutoHashMapUnmanaged(u64, i64) = .empty,
        dev_snaps: []DevSbSnap,
        rollback_snap: ?RollbackSnapshot = null,
        flight_map: ?staged_map_mod.StagedNodeMap = null,

        fn deinit(self: *PreparedCommit) void {
            for (self.staged.items) |sb_item| sb_item.blk.release();
            self.staged.clearRetainingCapacity();
            if (!self.sv_adds_transferred) {
                for (self.prepared_sv_adds.items) |pa| self.tx.fs.allocator.free(pa.name_dup);
                self.sv_adds_transferred = true;
            }
            if (self.flight_map) |*fm| {
                fm.deinit();
                self.flight_map = null;
            }
        }

        fn applyInMemoryState(self: *PreparedCommit, sb_synced_now: bool) void {
            const tx = self.tx;
            var sb_pub = self.new_sb;
            sb_pub.bytenr = c.superblock_offset_0;
            if (tx.fs.devices.items.len > 0) sb_pub.dev_item = tx.fs.devices.items[0].dev_item;
            tx.fs.sb = sb_pub;

            self.sv_adds_transferred = true;
            var add_cursor: usize = 0;
            for (tx.subvol_ops.items, 0..) |op, idx| {
                switch (op) {
                    .add => |a| {
                        std.debug.assert(add_cursor < self.prepared_sv_adds.items.len and self.prepared_sv_adds.items[add_cursor].op_idx == idx);
                        const name_dup = self.prepared_sv_adds.items[add_cursor].name_dup;
                        add_cursor += 1;
                        tx.fs.subvols.putAssumeCapacity(a.subvol_id, a.root_item);
                        tx.fs.putSubvolLinkAssumeCapacityLocked(a.parent_subvol, a.parent_dir_ino, name_dup, a.subvol_id);
                    },
                    .delete => |d| {
                        _ = tx.fs.subvols.remove(d.subvol_id);
                        tx.fs.removeSubvolLinkLocked(d.parent_subvol, d.parent_dir_ino, d.name);
                    },
                    .set_flags => |sf| {
                        if (tx.fs.subvols.getPtr(sf.subvol_id)) |sv| {
                            sv.flags = sf.flags;
                            if (sv.is_v2) sv.ctransid = tx.gen;
                        }
                    },
                    .set_last_snapshot => |ls| {
                        if (tx.fs.subvols.getPtr(ls.subvol_id)) |sv| {
                            sv.last_snapshot = ls.last_snapshot;
                        }
                    },
                }
            }

            var root_it = tx.trees.iterator();
            while (root_it.next()) |e| {
                const owner = e.key_ptr.*;
                const ct = e.value_ptr.*;
                if (!ct.dirty) continue;
                switch (owner) {
                    c.root_tree_objectid, c.chunk_tree_objectid => {},
                    c.extent_tree_objectid => applyRootUpdate(&tx.fs.extent_root, ct, tx.gen, false),
                    c.dev_tree_objectid => applyRootUpdate(&tx.fs.dev_root, ct, tx.gen, false),
                    c.csum_tree_objectid => applyRootUpdate(&tx.fs.csum_root, ct, tx.gen, false),
                    c.quota_tree_objectid => {
                        if (tx.quota_root_created) |qri| {
                            tx.fs.quota_root = qri;
                            tx.fs.has_quota_tree = true;
                        }
                        applyRootUpdate(&tx.fs.quota_root, ct, tx.gen, false);
                    },
                    c.free_space_tree_objectid => applyRootUpdate(&tx.fs.free_space_root, ct, tx.gen, false),
                    c.block_group_tree_objectid => applyRootUpdate(&tx.fs.block_group_root, ct, tx.gen, false),
                    c.uuid_tree_objectid => applyRootUpdate(&tx.fs.uuid_root, ct, tx.gen, false),
                    c.raid_stripe_tree_objectid => applyRootUpdate(&tx.fs.raid_stripe_root, ct, tx.gen, false),
                    else => {
                        if (tx.fs.subvols.getPtr(owner)) |sv| {
                            applyRootUpdate(sv, ct, tx.gen, true);
                        }
                    },
                }
            }

            if (tx.quota_root_created) |qri| {
                if (!tx.fs.has_quota_tree) {
                    tx.fs.quota_root = qri;
                    tx.fs.has_quota_tree = true;
                }
            }
            if (tx.enable_simple_quota) tx.fs.simple_quota_enabled = true;
            if (tx.quota_status_override) |st| {
                tx.fs.quota_status = st;
            } else if (tx.quota_status_synced) {
                tx.fs.quota_status.version = 1;
                tx.fs.quota_status.generation = tx.gen;
                tx.fs.quota_status.flags = c.qgroup_status_flag_on | c.qgroup_status_flag_simple_mode;
            }
            var qi_it = tx.quota_info_updates.iterator();
            while (qi_it.next()) |e| tx.fs.qgroup_infos.putAssumeCapacity(e.key_ptr.*, e.value_ptr.*);
            var ql_it = tx.quota_limit_updates.iterator();
            while (ql_it.next()) |e| tx.fs.qgroup_limits.putAssumeCapacity(e.key_ptr.*, e.value_ptr.*);
            var qa_it = self.applied_quota_deltas.iterator();
            while (qa_it.next()) |e| {
                const id = e.key_ptr.*;
                const delta = e.value_ptr.*;
                const base = tx.fs.qgroup_infos.get(id) orelse quota.QgroupInfo{};
                var updated = base;
                updated.generation = tx.gen;
                updated.referenced = quota.applySignedDelta(base.referenced, delta);
                updated.exclusive = quota.applySignedDelta(base.exclusive, delta);
                tx.fs.qgroup_infos.putAssumeCapacity(id, updated);
                if (!tx.fs.qgroup_limits.contains(id)) tx.fs.qgroup_limits.putAssumeCapacity(id, .{});
            }

            for (tx.dir_cache_ops.items[tx.dir_cache_ops_applied..]) |op| {
                if (op.is_add) {
                    tx.fs.dirCaseCacheOnAddLocked(op.subvol_id, op.dir_ino, op.name);
                } else {
                    tx.fs.dirCaseCacheOnRemoveLocked(op.subvol_id, op.dir_ino, op.name);
                }
            }
            tx.dir_cache_ops_applied = tx.dir_cache_ops.items.len;

            if (tx.fs.staged_tx == tx) {
                tx.fs.clearStagedStateLocked(false);
            }

            if (tx.freed_dev_extents.items.len > 0 and (!sb_synced_now or tx.fs.is_zoned)) {
                for (tx.freed_dev_extents.items) |fde| {
                    tx.fs.pending_freed_dev_extents.appendAssumeCapacity(fde);
                }
            }
            tx.space.onTxCommittedWithGen(tx.gen, sb_synced_now);
        }

        fn publishProvisionalForDecoupled(self: *PreparedCommit) !void {
            const tx = self.tx;
            const flight_puts = try tx.allocator.alloc(staged_map_mod.StagedNodeMap.Entry, self.staged.items.len);
            for (self.staged.items, 0..) |sb_item, i| {
                _ = sb_item.blk.acquire();
                flight_puts[i] = .{ .key = sb_item.bytenr, .node = sb_item.blk };
            }
            const flight_map = staged_map_mod.StagedNodeMap.empty().withUpdates(tx.fs.allocator, flight_puts, &.{}) catch |err| {
                for (flight_puts) |fp| fp.node.release();
                return err;
            };
            for (flight_puts) |fp| fp.node.release();
            self.flight_map = flight_map;

            self.rollback_snap = .{
                .sb = tx.fs.sb,
                .extent_root = tx.fs.extent_root,
                .dev_root = tx.fs.dev_root,
                .csum_root = tx.fs.csum_root,
                .free_space_root = tx.fs.free_space_root,
                .block_group_root = tx.fs.block_group_root,
                .uuid_root = tx.fs.uuid_root,
                .raid_stripe_root = tx.fs.raid_stripe_root,
                .quota_root = tx.fs.quota_root,
                .subvols = try tx.fs.subvols.clone(tx.allocator),
            };

            // Infallible handoff into fs.in_flight_nodes & provisional memory roots under fs.lock.
            var old_flight = tx.fs.in_flight_nodes;
            tx.fs.in_flight_nodes = self.flight_map.?;
            self.flight_map = null;
            old_flight.deinit();
            tx.fs.has_in_flight_nodes_atomic.store(true, .release);
            tx.fs.in_flight_commit_active.store(true, .release);
            self.applyInMemoryState(false);
        }

        fn persistToDisk(self: *PreparedCommit, run_data_io: bool, timings: *PersistTimings) !void {
            const tx = self.tx;
            if (run_data_io) {
                try tx.flushPendingDataIO();
            }

            const tw_t0 = metrics.monotonicNs();
            if (self.staged.items.len > 0) {
                const max_coalesce_bytes: usize = 1024 * 1024;
                const max_nodes_per_run = @max(@as(usize, 1), max_coalesce_bytes / self.node_size);
                var coal_buf: ?[]u8 = null;
                defer if (coal_buf) |cb| tx.fs.allocator.free(cb);
                var r56_tree_items: std.ArrayList(raid56.WriteItem) = .empty;
                defer r56_tree_items.deinit(tx.fs.allocator);

                var i_node: usize = 0;
                while (i_node < self.staged.items.len) {
                    const run_start = self.staged.items[i_node].bytenr;
                    const is_r56 = blk: {
                        tx.fs.chunks.lock.lockShared();
                        defer tx.fs.chunks.lock.unlockShared();
                        const ch = try tx.fs.chunks.findChunk(run_start, self.node_size);
                        break :blk raid56.isRaid56Profile(ch.chunk_type);
                    };
                    if (is_r56) {
                        try r56_tree_items.append(tx.fs.allocator, .{ .logical = run_start, .data = self.staged.items[i_node].blk.rawBuf() });
                        i_node += 1;
                        continue;
                    }
                    const cr = try tx.fs.chunks.findChunkRange(run_start, self.node_size);
                    const run_chunk_end = cr.logical + cr.length;
                    var run_cnt: usize = 1;
                    while (i_node + run_cnt < self.staged.items.len and
                        run_cnt < max_nodes_per_run and
                        self.staged.items[i_node + run_cnt].bytenr == run_start + @as(u64, run_cnt) * @as(u64, self.node_size) and
                        run_start + @as(u64, run_cnt + 1) * @as(u64, self.node_size) <= run_chunk_end)
                    {
                        run_cnt += 1;
                    }

                    if (run_cnt == 1) {
                        try @import("zoned.zig").writeLogicalZonedAware(tx.fs, run_start, self.staged.items[i_node].blk.rawBuf());
                    } else {
                        const run_bytes = run_cnt * self.node_size;
                        if (coal_buf == null or coal_buf.?.len < run_bytes) {
                            if (coal_buf) |old| tx.fs.allocator.free(old);
                            coal_buf = try tx.fs.allocator.alloc(u8, @max(run_bytes, @min(max_coalesce_bytes, self.staged.items.len * self.node_size)));
                        }
                        const dst = coal_buf.?[0..run_bytes];
                        for (0..run_cnt) |k| {
                            @memcpy(dst[k * self.node_size .. (k + 1) * self.node_size], self.staged.items[i_node + k].blk.rawBuf());
                        }
                        try @import("zoned.zig").writeLogicalZonedAware(tx.fs, run_start, dst);
                    }
                    i_node += run_cnt;
                }
                if (r56_tree_items.items.len > 0) {
                    const dev_pool = tx.fs.devicePool();
                    try raid56.writeBatch(tx.fs.allocator, dev_pool, &tx.fs.chunks, r56_tree_items.items, .{ .metrics = &tx.fs.metrics });
                }
            }
            timings.tree_write_ns = metrics.elapsedNs(tw_t0);
            _ = tx.fs.metrics.tree_write_ns.fetchAdd(timings.tree_write_ns, .monotonic);

            // Mandatory pre-superblock barrier sync; abort before touching any SB if forced-RO latched.
            if (tx.fs.isReadOnlyForcedAtomic()) return fs_mod.FsError.ReadOnlyFs;
            const ps_t0 = metrics.monotonicNs();
            try tx.fs.syncAllDevicesBarrier();
            timings.pre_sb_ns = metrics.elapsedNs(ps_t0);
            _ = tx.fs.metrics.pre_sb_sync_ns.fetchAdd(timings.pre_sb_ns, .monotonic);
            tx.fs.metrics.pre_sb_sync_latency.recordNs(timings.pre_sb_ns);

            if (tx.fs.isReadOnlyForcedAtomic()) return fs_mod.FsError.ReadOnlyFs;

            const sw_t0 = metrics.monotonicNs();
            var raw_sb: [c.superblock_size]u8 = undefined;
            const writeSnapSuperblocks = struct {
                fn call(tx_ptr: *Tx, base_sb: ondisk.Superblock, snap: DevSbSnap, buf: *[c.superblock_size]u8) !void {
                    var dev_sb = base_sb;
                    dev_sb.dev_item = snap.dev_item;
                    if (tx_ptr.fs.is_zoned) {
                        tx_ptr.commit_state = .uncertain;
                        try @import("zoned.zig").writeSuperblock(tx_ptr.fs.allocator, snap.dev, dev_sb, &tx_ptr.fs.metrics, tx_ptr.fs.event_log);
                        return;
                    }
                    const dev_limit: u64 = if (snap.dev_item.total_bytes > 0)
                        @min(snap.dev.size(), snap.dev_item.total_bytes)
                    else
                        snap.dev.size();
                    for (c.superblock_offsets) |sb_off| {
                        if (sb_off + c.superblock_size > dev_limit) continue;
                        try dev_sb.marshal(sb_off, buf);
                        tx_ptr.commit_state = .uncertain;
                        _ = try snap.dev.writeAt(buf, sb_off);
                    }
                }
            }.call;

            // When adding a new device, write & sync the new member's superblock FIRST before updating
            // existing members so a torn crash never leaves existing members declaring NumDevices=N+1
            // while the new member has no superblock.
            if (tx.priority_first_sb_devid) |prio_id| {
                for (self.dev_snaps) |snap| {
                    if (snap.dev_item.devid != prio_id) continue;
                    try writeSnapSuperblocks(tx, self.new_sb, snap, &raw_sb);
                    try snap.dev.sync();
                }
            }
            for (self.dev_snaps) |snap| {
                if (tx.priority_first_sb_devid) |prio_id| {
                    if (snap.dev_item.devid == prio_id) continue;
                }
                try writeSnapSuperblocks(tx, self.new_sb, snap, &raw_sb);
            }
            if (tx.fs.is_zoned) {
                @import("zoned.zig").refreshActiveZones(tx.fs);
            }
            timings.sb_write_ns = metrics.elapsedNs(sw_t0);
            _ = tx.fs.metrics.sb_write_ns.fetchAdd(timings.sb_write_ns, .monotonic);
            tx.fs.last_written_sb_gen.store(tx.gen, .release);

            if (self.effective_sync) {
                const post_t0 = metrics.monotonicNs();
                try tx.fs.syncAllDevicesBarrier();
                timings.post_sb_ns = metrics.elapsedNs(post_t0);
                _ = tx.fs.metrics.post_sb_sync_ns.fetchAdd(timings.post_sb_ns, .monotonic);
            } else {
                _ = tx.fs.metrics.post_sb_sync_skipped.fetchAdd(1, .monotonic);
            }
            if (tx.fs.isReadOnlyForcedAtomic()) return fs_mod.FsError.ReadOnlyFs;
        }

        fn finalizePublishedLocked(self: *PreparedCommit, clear_in_flight: bool) void {
            const tx = self.tx;
            for (tx.fs.devices.items) |*slot| slot.sb_gen = tx.gen;
            for (self.staged.items) |sb_item| {
                tx.fs.node_cache.put(sb_item.bytenr, sb_item.blk) catch {};
                sb_item.blk.release();
            }
            self.staged.clearRetainingCapacity();

            if (clear_in_flight) {
                tx.fs.has_in_flight_nodes_atomic.store(false, .release);
                tx.fs.in_flight_nodes.deinit();
                tx.fs.in_flight_nodes = staged_map_mod.StagedNodeMap.empty();
            }

            if (self.effective_sync) {
                tx.fs.retireDurablePinsLocked(tx.gen);
                tx.commit_state = .committed;
            } else {
                // pre_sb_sync succeeded -> all generations <= tx.gen - 1 are durable and safe to retire.
                if (tx.gen > 0) tx.fs.retireDurablePinsLocked(tx.gen - 1);
                tx.commit_state = .written_unsynced;
            }
        }

        fn rollbackDecoupledPrePublishLocked(self: *PreparedCommit) void {
            const tx = self.tx;
            const snap = self.rollback_snap.?;
            tx.fs.sb = snap.sb;
            tx.fs.extent_root = snap.extent_root;
            tx.fs.dev_root = snap.dev_root;
            tx.fs.csum_root = snap.csum_root;
            tx.fs.free_space_root = snap.free_space_root;
            tx.fs.block_group_root = snap.block_group_root;
            tx.fs.uuid_root = snap.uuid_root;
            tx.fs.raid_stripe_root = snap.raid_stripe_root;
            tx.fs.quota_root = snap.quota_root;
            tx.fs.subvols.clearRetainingCapacity();
            var svit = snap.subvols.iterator();
            while (svit.next()) |e| {
                tx.fs.subvols.put(tx.fs.allocator, e.key_ptr.*, e.value_ptr.*) catch {};
            }
            tx.fs.has_in_flight_nodes_atomic.store(false, .release);
            tx.fs.in_flight_nodes.deinit();
            tx.fs.in_flight_nodes = staged_map_mod.StagedNodeMap.empty();
            tx.fs.invalidateSpaceAllocatorLocked();
        }

        fn latchUncertainLocked(self: *PreparedCommit, reason_prefix: []const u8, err: anyerror) void {
            const tx = self.tx;
            tx.commit_state = .uncertain;
            tx.fs.setForcedReadOnlyFmt("{s} at gen {d} ({s})", .{ reason_prefix, tx.gen, @errorName(err) });
            tx.fs.recordWriteErrorLocked(err);
        }

        fn recordMetrics(self: *const PreparedCommit, commit_t0: u64, timings: PersistTimings) void {
            const tx = self.tx;
            const commit_total_ns = metrics.elapsedNs(commit_t0);
            tx.fs.metrics.commit_total_latency.recordNs(commit_total_ns);
            _ = tx.fs.metrics.commits_total.fetchAdd(1, .monotonic);
            if (tx.fs.event_log) |log| {
                log.logSlowCommitIfExceeded(
                    tx.trigger,
                    tx.batch_dirty_bytes,
                    tx.batch_files,
                    tx.last_commit_iters,
                    metrics.nsToMsF64(commit_total_ns),
                    metrics.nsToMsF64(self.converge_ns),
                    metrics.nsToMsF64(timings.tree_write_ns),
                    metrics.nsToMsF64(timings.pre_sb_ns),
                    metrics.nsToMsF64(timings.sb_write_ns),
                    metrics.nsToMsF64(timings.post_sb_ns),
                    self.dirty_count,
                    self.total_delayed_refs,
                );
            }
        }
    };

    fn prepareCommit(self: *Tx, durability: CommitDurability, defer_data_io: bool) !PreparedCommit {
        try self.fs.checkStickyErrorLocked();
        const effective_sync = (durability == .durable) or (self.fs.post_sb_sync == .always);
        if (!defer_data_io) {
            try self.flushPendingDataIO();
        }

        const converge_t0 = metrics.monotonicNs();
        try self.flushCsumWrites();
        try self.flushRstWrites();

        if (self.force_commit) {
            const rt = try self.tree(c.root_tree_objectid);
            const rn = try rt.cowNode(rt.root);
            rt.root = rn.header.bytenr;
        }

        const max_iters: usize = 64;
        const is_skinny = (self.fs.sb.incompat_flags & c.incompat_skinny_metadata) != 0;
        const has_fst = (self.fs.sb.compat_ro_flags & c.compat_ro_free_space_tree) != 0 and
            (self.fs.sb.compat_ro_flags & c.compat_ro_free_space_tree_valid) != 0 and
            self.fs.has_free_space;
        const has_bgt = (self.fs.sb.compat_ro_flags & c.compat_ro_block_group_tree) != 0 and
            self.fs.has_block_group;

        const RootSnap = struct { bytenr: u64, level: u8, bytes_used: u64 };
        var written_roots: std.AutoHashMapUnmanaged(u64, RootSnap) = .empty;
        var written_bg_used: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        var written_non_skinny_fk: std.AutoHashMapUnmanaged(u64, ondisk.DiskKey) = .empty;
        var written_fst: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        var applied_quota_deltas: std.AutoHashMapUnmanaged(u64, i64) = .empty;
        var iter_trace: std.ArrayList([]const u8) = .empty;
        var total_delayed_refs: u64 = 0;
        self.pending_quota_alloc.clearRetainingCapacity();

        const prev_suppress = self.suppress_non_empty_leaf_merge;
        defer self.suppress_non_empty_leaf_merge = prev_suppress;

        for (0..max_iters) |iter| {
            if (iter >= 4) self.suppress_non_empty_leaf_merge = true;

            var changed = false;
            var iter_refs: usize = 0;
            var iter_csum_rems: usize = 0;
            var iter_rst_rems: usize = 0;
            var iter_quota: usize = 0;
            var iter_bgt_upd: usize = 0;
            var iter_fst_upd: usize = 0;
            var iter_fst_puts: usize = 0;
            var iter_fst_dels: usize = 0;
            var iter_root_upd: usize = 0;

            // Phase A: EXTENT_TREE + CSUM/RST removals + metadata relocation + non-skinny first-key + quota.
            if (self.delayed_refs.items.len > 0) {
                const refs = try self.delayed_refs.toOwnedSlice(self.allocator);
                iter_refs = refs.len;
                total_delayed_refs += refs.len;
                try self.applyDelayedRefs(refs, is_skinny, &written_non_skinny_fk);
                changed = true;
            }

            if (self.csum_removes.items.len > 0) {
                const rems = try self.csum_removes.toOwnedSlice(self.allocator);
                iter_csum_rems = rems.len;
                try self.applyCsumRemoves(rems);
                changed = true;
            }

            if (self.rst_removes.items.len > 0) {
                const rrems = try self.rst_removes.toOwnedSlice(self.allocator);
                iter_rst_rems = rrems.len;
                try self.applyRstRemoves(rrems);
                changed = true;
            }

            if (self.relocating_meta_bg) |rbg| {
                const moved = try self.relocateAllMetadataInRange(rbg.start, rbg.end);
                if (moved > 0) changed = true;
            }
            if (self.relocating_sys_bg) |sbg| {
                const ct = try self.tree(c.chunk_tree_objectid);
                const moved = try ct.relocateBlocksInRange(sbg.start, sbg.end);
                if (moved > 0) {
                    self.chunk_tree_dirty = true;
                    changed = true;
                }
            }

            if (!is_skinny) {
                const ext_tree = try self.tree(c.extent_tree_objectid);
                const node_size_u64: u64 = self.fs.sb.nodesize;
                var to_fix: std.ArrayList(struct { bytenr: u64, fk: ondisk.DiskKey }) = .empty;
                var nit = self.dirty_nodes.iterator();
                while (nit.next()) |e| {
                    const fk = e.value_ptr.*.firstKey();
                    if (written_non_skinny_fk.get(e.key_ptr.*)) |prev_fk| {
                        if (!prev_fk.eql(fk)) {
                            try to_fix.append(self.allocator, .{ .bytenr = e.key_ptr.*, .fk = fk });
                        }
                    }
                }
                for (to_fix.items) |fix| {
                    const key: ondisk.DiskKey = .{ .objectid = fix.bytenr, .key_type = c.extent_item_key, .offset = node_size_u64 };
                    if (try ext_tree.get(key)) |hit| {
                        defer hit.deinit();
                        var ei = try extent_ondisk.ExtentItem.parse(self.allocator, key, hit.data, node_size_u64);
                        ei.first_key = fix.fk;
                        const m = try ei.marshal(self.allocator);
                        try ext_tree.put(m.key, m.data);
                        try written_non_skinny_fk.put(self.allocator, fix.bytenr, fix.fk);
                        changed = true;
                    }
                }
            }

            if (self.fs.simple_quota_enabled and self.fs.has_quota_tree) {
                if (try self.syncQuotaTreeTx(&applied_quota_deltas)) {
                    iter_quota += 1;
                    changed = true;
                }
            }

            if (self.delayed_refs.items.len > 0 or self.csum_removes.items.len > 0 or self.rst_removes.items.len > 0) {
                const line = std.fmt.allocPrint(
                    self.allocator,
                    "i{d}[A]:refs={d}->+{d},csumR={d},rstR={d},q={d},dirty={d},bgs={d}",
                    .{ iter, iter_refs, self.delayed_refs.items.len, iter_csum_rems, iter_rst_rems, iter_quota, self.dirty_nodes.count(), self.space.groups.items.len },
                ) catch "";
                if (line.len > 0) iter_trace.append(self.allocator, line) catch {};
                if (iter == max_iters - 1) {
                    self.logConvergenceFailure(max_iters, iter_trace.items);
                    return TxError.CommitConvergenceFailed;
                }
                continue;
            }

            // Phase B: BLOCK_GROUP_ITEMs and incremental-diff FREE_SPACE_TREE sync.
            const bg_tree_id: u64 = if (has_bgt) c.block_group_tree_objectid else c.extent_tree_objectid;
            const bg_snap = try self.allocator.dupe(*alloc_mod.BgState, self.space.groups.items);
            for (bg_snap) |bg| {
                if (!bg.dirty) continue;
                if (written_bg_used.get(bg.item.start)) |prev_used| {
                    if (prev_used == bg.item.used) continue;
                }
                const bg_tree = try self.tree(bg_tree_id);
                const bg_bytes = bg.item.toBytes();
                try bg_tree.put(.{
                    .objectid = bg.item.start,
                    .key_type = c.block_group_item_key,
                    .offset = bg.item.length,
                }, &bg_bytes);
                try written_bg_used.put(self.allocator, bg.item.start, bg.item.used);
                iter_bgt_upd += 1;
                changed = true;
            }

            if (has_fst) {
                const fst_bg_snap = try self.allocator.dupe(*alloc_mod.BgState, self.space.groups.items);
                for (fst_bg_snap) |bg| {
                    if (!bg.dirty) continue;
                    const free_ivs = try alloc_mod.freeSpaceIntervals(self.allocator, bg);
                    const fp = intervalsHash(free_ivs);
                    if (written_fst.get(bg.item.start)) |prev_fp| {
                        if (prev_fp == fp) continue;
                    }
                    const stats = try self.syncFreeSpaceTreeForBg(bg, free_ivs);
                    try written_fst.put(self.allocator, bg.item.start, fp);
                    iter_fst_upd += 1;
                    iter_fst_puts += stats.puts;
                    iter_fst_dels += stats.deletes;
                    changed = true;
                }
            }

            if (self.delayed_refs.items.len > 0 or self.csum_removes.items.len > 0 or self.rst_removes.items.len > 0) {
                const line = std.fmt.allocPrint(
                    self.allocator,
                    "i{d}[B]:refs={d},bgt={d},fst={d}(+{d}/-{d})->+{d},dirty={d},bgs={d}",
                    .{ iter, iter_refs, iter_bgt_upd, iter_fst_upd, iter_fst_puts, iter_fst_dels, self.delayed_refs.items.len, self.dirty_nodes.count(), self.space.groups.items.len },
                ) catch "";
                if (line.len > 0) iter_trace.append(self.allocator, line) catch {};
                if (iter == max_iters - 1) {
                    self.logConvergenceFailure(max_iters, iter_trace.items);
                    return TxError.CommitConvergenceFailed;
                }
                continue;
            }

            // Phase C: ROOT_TREE updates once child & space trees are quiescent.
            var dirty_owners: std.ArrayList(u64) = .empty;
            var tit = self.trees.iterator();
            while (tit.next()) |e| {
                const owner = e.key_ptr.*;
                if (!e.value_ptr.*.dirty or owner == c.root_tree_objectid or owner == c.chunk_tree_objectid) continue;
                try dirty_owners.append(self.allocator, owner);
            }
            std.mem.sort(u64, dirty_owners.items, {}, std.sort.asc(u64));

            for (dirty_owners.items) |owner| {
                const ct = self.trees.get(owner).?;
                const snap: RootSnap = .{ .bytenr = ct.root, .level = ct.level, .bytes_used = ct.bytes_used };
                if (written_roots.get(owner)) |prev| {
                    if (prev.bytenr == snap.bytenr and prev.level == snap.level and prev.bytes_used == snap.bytes_used) continue;
                }
                try self.updateRootItem(owner, ct);
                try written_roots.put(self.allocator, owner, snap);
                iter_root_upd += 1;
                changed = true;
            }

            const root_ct = try self.tree(c.root_tree_objectid);
            if (!root_ct.dirty) {
                try root_ct.touchRoot();
                changed = true;
            }

            const line = std.fmt.allocPrint(
                self.allocator,
                "i{d}[C]:refs={d},bgt={d},fst={d}(+{d}/-{d}),roots={d}->+{d},dirty={d},bgs={d}",
                .{ iter, iter_refs, iter_bgt_upd, iter_fst_upd, iter_fst_puts, iter_fst_dels, iter_root_upd, self.delayed_refs.items.len, self.dirty_nodes.count(), self.space.groups.items.len },
            ) catch "";
            if (line.len > 0) iter_trace.append(self.allocator, line) catch {};

            if (!changed and self.delayed_refs.items.len == 0 and self.csum_removes.items.len == 0 and self.rst_removes.items.len == 0) {
                if (self.relocating_data_bg) |dbg| {
                    if (self.space.findBg(dbg.start)) |bg| {
                        if (bg.item.used == 0 and !bg.hasAnyPins()) {
                            try self.removeEmptyBlockGroupTx(dbg.start, dbg.end - dbg.start);
                            self.relocating_data_bg = null;
                            continue;
                        }
                    }
                    self.relocating_data_bg = null;
                }
                if (self.relocating_meta_bg) |rbg| {
                    if (self.space.findBg(rbg.start)) |bg| {
                        if (bg.item.used == 0 and !bg.hasAnyPins()) {
                            try self.removeEmptyBlockGroupTx(rbg.start, rbg.end - rbg.start);
                            self.relocating_meta_bg = null;
                            continue;
                        }
                    }
                    self.relocating_meta_bg = null;
                }
                self.last_commit_iters = iter + 1;
                break;
            }
            if (iter == max_iters - 1) {
                self.logConvergenceFailure(max_iters, iter_trace.items);
                return TxError.CommitConvergenceFailed;
            }
        }

        const converge_ns = metrics.elapsedNs(converge_t0);
        _ = self.fs.metrics.btree_converge_ns.fetchAdd(converge_ns, .monotonic);
        _ = self.fs.metrics.btree_delayed_refs_total.fetchAdd(total_delayed_refs, .monotonic);
        _ = self.fs.metrics.btree_dirty_nodes_total.fetchAdd(self.dirty_nodes.count(), .monotonic);
        if (self.fs.event_log) |log| {
            log.logConvergenceHighItersIfExceeded(
                self.last_commit_iters,
                self.dirty_nodes.count(),
                total_delayed_refs,
                self.space.groups.items.len,
                iter_trace.items,
            );
        }

        const node_size: usize = self.fs.sb.nodesize;
        const csum_type = self.fs.sb.csum_type;
        const dirty_count = self.dirty_nodes.count();

        var new_sb = self.fs.sb;
        new_sb.generation = self.gen;
        new_sb.bytes_used = self.space.totalUsedBytes();
        new_sb.incompat_flags |= self.incompat_flags_or;
        new_sb.compat_ro_flags |= self.compat_ro_flags_or;
        var total_bytes_sum: u64 = 0;
        for (self.fs.devices.items) |slot| total_bytes_sum += slot.dev_item.total_bytes;
        if (total_bytes_sum > 0 and self.fs.devices.items.len == new_sb.num_devices) {
            new_sb.total_bytes = total_bytes_sum;
        }
        if (self.override_num_devices) |nd| new_sb.num_devices = nd;
        if (self.override_total_bytes) |tb| new_sb.total_bytes = tb;
        if (self.fs.devices.items.len > 0) {
            if (self.fs.getDeviceSlot(new_sb.dev_item.devid)) |s| {
                new_sb.dev_item = s.dev_item;
            } else {
                new_sb.dev_item = self.fs.devices.items[0].dev_item;
            }
        }
        if (self.chunk_tree_dirty) {
            try self.rebuildSysChunkArray(&new_sb);
        }
        if (self.clear_log_root) {
            new_sb.log_root = 0;
            new_sb.log_root_transid = 0;
            new_sb.log_root_level = 0;
        }
        if (self.label_override) |lbl| new_sb.label = lbl;
        if (self.trees.get(c.root_tree_objectid)) |rt| {
            if (rt.dirty) {
                new_sb.root = rt.root;
                new_sb.root_level = rt.level;
            }
        }
        if (self.trees.get(c.chunk_tree_objectid)) |ct| {
            if (ct.dirty) {
                new_sb.chunk_root = ct.root;
                new_sb.chunk_root_level = ct.level;
                new_sb.chunk_root_generation = self.gen;
            }
        }
        if (self.trees.get(c.uuid_tree_objectid)) |ut| {
            if (ut.dirty) new_sb.uuid_tree_generation = self.gen;
        }
        if (!has_fst) new_sb.cache_generation = 0;
        self.updateSuperRoots(&new_sb);

        const dev_snaps = try self.allocator.alloc(DevSbSnap, self.fs.devices.items.len);
        for (self.fs.devices.items, 0..) |slot, i| {
            dev_snaps[i] = .{ .dev = slot.dev, .dev_item = slot.dev_item };
        }

        var prep: PreparedCommit = .{
            .tx = self,
            .node_size = node_size,
            .effective_sync = effective_sync,
            .had_acked_staged_ops = (self.fs.staged_tx == self and self.fs.staged_ops > 0),
            .dirty_count = dirty_count,
            .total_delayed_refs = total_delayed_refs,
            .converge_ns = converge_ns,
            .new_sb = new_sb,
            .applied_quota_deltas = applied_quota_deltas,
            .dev_snaps = dev_snaps,
        };
        errdefer prep.deinit();

        // Parallel-marshal all dirty tree blocks into immutable zero-copy BlockNodes owned by `prep.staged`.
        if (dirty_count > 0) {
            const SortedDirty = struct { bytenr: u64, node: *btree.TreeNode };
            const sorted = try self.allocator.alloc(SortedDirty, dirty_count);
            var idx: usize = 0;
            var nit = self.dirty_nodes.iterator();
            while (nit.next()) |e| {
                sorted[idx] = .{ .bytenr = e.key_ptr.*, .node = e.value_ptr.* };
                idx += 1;
            }
            if (sorted.len > 1) {
                std.mem.sort(SortedDirty, sorted, {}, struct {
                    fn lt(_: void, a: SortedDirty, b: SortedDirty) bool {
                        return a.bytenr < b.bytenr;
                    }
                }.lt);
            }

            const blks = try self.allocator.alloc(?*btree.BlockNode, dirty_count);
            @memset(blks, null);
            errdefer {
                for (blks) |b_opt| {
                    if (b_opt) |b| b.release();
                }
            }

            if (dirty_count < 8) {
                for (sorted, 0..) |sd, i| {
                    blks[i] = try btree.marshalToBlockNode(self.fs.allocator, sd.node, node_size, csum_type);
                }
            } else {
                const MarshalCtx = struct {
                    alloc: std.mem.Allocator,
                    sorted: []const SortedDirty,
                    blks: []?*btree.BlockNode,
                    node_size: usize,
                    csum_type: u16,
                    err_flag: *std.atomic.Value(bool),

                    fn run(ctx: @This(), _: usize, start: usize, end: usize) void {
                        for (start..end) |i| {
                            ctx.blks[i] = btree.marshalToBlockNode(ctx.alloc, ctx.sorted[i].node, ctx.node_size, ctx.csum_type) catch {
                                ctx.err_flag.store(true, .release);
                                return;
                            };
                        }
                    }
                };
                var err_flag: std.atomic.Value(bool) = .init(false);
                worker_pool.parallelFor(dirty_count, 4, MarshalCtx{
                    .alloc = self.fs.allocator,
                    .sorted = sorted,
                    .blks = blks,
                    .node_size = node_size,
                    .csum_type = csum_type,
                    .err_flag = &err_flag,
                }, MarshalCtx.run);
                if (err_flag.load(.acquire)) return error.OutOfMemory;
            }

            try prep.staged.ensureTotalCapacity(self.allocator, dirty_count);
            for (sorted, 0..) |sd, i| {
                prep.staged.appendAssumeCapacity(.{ .bytenr = sd.bytenr, .blk = blks[i].? });
                blks[i] = null;
            }
        }

        // Pre-allocate ALL in-memory FS table capacity & subvol names before touching any SB or unlocking fs.lock.
        var sv_add_count: u32 = 0;
        for (self.subvol_ops.items, 0..) |op, idx| {
            if (op == .add) {
                const dup = try self.fs.allocator.dupe(u8, op.add.name);
                errdefer self.fs.allocator.free(dup);
                try prep.prepared_sv_adds.append(self.allocator, .{ .op_idx = idx, .name_dup = dup });
                sv_add_count += 1;
            }
        }
        if (sv_add_count > 0) {
            try self.fs.subvols.ensureUnusedCapacity(self.fs.allocator, sv_add_count);
            try self.fs.subvol_links.ensureUnusedCapacity(self.fs.allocator, sv_add_count);
        }
        const qinfo_need: u32 = @intCast(self.quota_info_updates.count() + prep.applied_quota_deltas.count());
        const qlimit_need: u32 = @intCast(self.quota_limit_updates.count() + prep.applied_quota_deltas.count());
        if (qinfo_need > 0) try self.fs.qgroup_infos.ensureUnusedCapacity(self.fs.allocator, qinfo_need);
        if (qlimit_need > 0) try self.fs.qgroup_limits.ensureUnusedCapacity(self.fs.allocator, qlimit_need);
        if (self.freed_dev_extents.items.len > 0) {
            try self.fs.pending_freed_dev_extents.ensureUnusedCapacity(self.fs.allocator, self.freed_dev_extents.items.len);
        }
        if (!effective_sync or defer_data_io) {
            try self.space.preparePendingSyncPins();
        }

        return prep;
    }

    fn logConvergenceFailure(self: *const Tx, max_iters: usize, trace: []const []const u8) void {
        if (self.fs.event_log) |log| {
            log.logConvergenceHighItersIfExceeded(
                max_iters,
                self.dirty_nodes.count(),
                self.delayed_refs.items.len,
                self.space.groups.items.len,
                trace,
            );
        }
    }

    fn rebuildSysChunkArray(self: *Tx, sb: *ondisk.Superblock) !void {
        @memset(&sb.sys_chunk_array, 0);
        var pos: usize = 0;
        for (self.fs.chunks.chunks.items) |ch| {
            if ((ch.chunk_type & c.block_group_system) == 0) continue;
            const raw = try extent_ondisk.marshalChunkItem(self.allocator, ch);
            const need = c.disk_key_size + raw.len;
            if (pos + need > sb.sys_chunk_array.len) return fs_mod.FsError.NoSpace;
            const k: ondisk.DiskKey = .{
                .objectid = c.first_chunk_tree_objectid,
                .key_type = c.chunk_item_key,
                .offset = ch.logical,
            };
            k.write(sb.sys_chunk_array[pos .. pos + c.disk_key_size]);
            pos += c.disk_key_size;
            @memcpy(sb.sys_chunk_array[pos .. pos + raw.len], raw);
            pos += raw.len;
        }
        sb.sys_chunk_array_size = @intCast(pos);
    }

    fn applyRootUpdate(ri: *ondisk.RootItem, ct: *const CowTree, gen: u64, is_subvol: bool) void {
        ri.generation = gen;
        if (ri.is_v2) {
            ri.generation_v2 = gen;
            if (is_subvol) ri.ctransid = gen;
        }
        ri.bytenr = ct.root;
        ri.level = ct.level;
        ri.bytes_used = ct.bytes_used;
    }

    fn updateSuperRoots(self: *Tx, sb: *ondisk.Superblock) void {
        var best_slot: usize = 0;
        for (1..4) |i| {
            if (sb.super_roots[i].tree_root_gen >= sb.super_roots[best_slot].tree_root_gen) {
                best_slot = i;
            }
        }
        const next_slot = (best_slot + 1) % 4;

        var ext_root = self.fs.extent_root.bytenr;
        var ext_gen = self.fs.extent_root.generation;
        var ext_lvl = self.fs.extent_root.level;
        if (self.trees.get(c.extent_tree_objectid)) |ct| {
            if (ct.dirty) {
                ext_root = ct.root;
                ext_gen = self.gen;
                ext_lvl = ct.level;
            }
        }

        const fs_ri = self.fs.subvols.get(c.fs_tree_objectid) orelse ondisk.RootItem{};
        var fs_root = fs_ri.bytenr;
        var fs_gen = fs_ri.generation;
        var fs_lvl = fs_ri.level;
        if (self.trees.get(c.fs_tree_objectid)) |ct| {
            if (ct.dirty) {
                fs_root = ct.root;
                fs_gen = self.gen;
                fs_lvl = ct.level;
            }
        }

        var dev_root = self.fs.dev_root.bytenr;
        var dev_gen = self.fs.dev_root.generation;
        var dev_lvl = self.fs.dev_root.level;
        if (self.trees.get(c.dev_tree_objectid)) |ct| {
            if (ct.dirty) {
                dev_root = ct.root;
                dev_gen = self.gen;
                dev_lvl = ct.level;
            }
        }

        var csum_root = self.fs.csum_root.bytenr;
        var csum_gen = self.fs.csum_root.generation;
        var csum_lvl = self.fs.csum_root.level;
        if (self.trees.get(c.csum_tree_objectid)) |ct| {
            if (ct.dirty) {
                csum_root = ct.root;
                csum_gen = self.gen;
                csum_lvl = ct.level;
            }
        }

        sb.super_roots[next_slot] = .{
            .tree_root = sb.root,
            .tree_root_gen = sb.generation,
            .chunk_root = sb.chunk_root,
            .chunk_root_gen = sb.chunk_root_generation,
            .extent_root = ext_root,
            .extent_root_gen = ext_gen,
            .fs_root = fs_root,
            .fs_root_gen = fs_gen,
            .dev_root = dev_root,
            .dev_root_gen = dev_gen,
            .csum_root = csum_root,
            .csum_root_gen = csum_gen,
            .total_bytes = sb.total_bytes,
            .bytes_used = sb.bytes_used,
            .num_devices = sb.num_devices,
            .tree_root_level = sb.root_level,
            .chunk_root_level = sb.chunk_root_level,
            .extent_root_level = ext_lvl,
            .fs_root_level = fs_lvl,
            .dev_root_level = dev_lvl,
            .csum_root_level = csum_lvl,
        };
    }

    fn updateRootItem(self: *Tx, owner: u64, ct: *CowTree) !void {
        const root_tree = try self.tree(c.root_tree_objectid);
        const ScanCtx = struct {
            alloc: std.mem.Allocator,
            target_key: ondisk.DiskKey = .{},
            raw_item: ?[]u8 = null,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                ctx.target_key = item.key;
                ctx.raw_item = try ctx.alloc.dupe(u8, item.data);
            }
        };
        var sctx: ScanCtx = .{ .alloc = self.allocator };

        try root_tree.scanRange(
            .{ .objectid = owner, .key_type = c.root_item_key, .offset = 0 },
            .{ .objectid = owner, .key_type = c.root_item_key, .offset = std.math.maxInt(u64) },
            &sctx,
            ScanCtx.onItem,
        );
        const raw_item = sctx.raw_item orelse return TxError.MissingRootItem;
        var ri = try ondisk.RootItem.parse(raw_item);
        ri.generation = self.gen;
        if (ri.is_v2) {
            ri.generation_v2 = self.gen;
            if (owner == c.fs_tree_objectid or owner >= c.first_free_objectid) {
                ri.ctransid = self.gen;
            }
        }
        ri.bytenr = ct.root;
        ri.level = ct.level;
        ri.bytes_used = ct.bytes_used;

        const marshaled = try ri.marshal(self.allocator);
        try root_tree.put(sctx.target_key, marshaled);
    }

    fn syncQuotaTreeTx(self: *Tx, applied_deltas: *std.AutoHashMapUnmanaged(u64, i64)) !bool {
        if (!self.fs.simple_quota_enabled or !self.fs.has_quota_tree) return false;
        var changed = false;
        const qt = try self.tree(c.quota_tree_objectid);

        if (self.quota_deltas.count() > 0) {
            var ids: std.ArrayList(u64) = .empty;
            var it = self.quota_deltas.keyIterator();
            while (it.next()) |k| try ids.append(self.allocator, k.*);
            std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));

            for (ids.items) |id| {
                const cur_delta = self.quota_deltas.get(id) orelse 0;
                if (applied_deltas.get(id)) |prev| {
                    if (prev == cur_delta) continue;
                }
                const base = self.fs.qgroup_infos.get(id) orelse quota.QgroupInfo{};
                var updated = base;
                updated.generation = self.gen;
                updated.referenced = quota.applySignedDelta(base.referenced, cur_delta);
                updated.exclusive = quota.applySignedDelta(base.exclusive, cur_delta);
                const info_b = updated.toBytes();
                try qt.put(.{ .objectid = 0, .key_type = c.qgroup_info_key, .offset = id }, &info_b);

                if (!self.fs.qgroup_limits.contains(id) and !self.quota_limit_updates.contains(id)) {
                    const lim_b = (quota.QgroupLimit{}).toBytes();
                    try qt.put(.{ .objectid = 0, .key_type = c.qgroup_limit_key, .offset = id }, &lim_b);
                }
                try applied_deltas.put(self.allocator, id, cur_delta);
                changed = true;
            }
        }

        if (!self.quota_status_synced and self.quota_status_override == null) {
            var st = self.fs.quota_status;
            st.version = 1;
            st.generation = self.gen;
            st.flags = c.qgroup_status_flag_on | c.qgroup_status_flag_simple_mode;
            const st_b = st.toBytes();
            try qt.put(.{ .objectid = 0, .key_type = c.qgroup_status_key, .offset = 0 }, &st_b);
            self.quota_status_synced = true;
            changed = true;
        }
        return changed;
    }

    fn resolveFreedTreeBlockOwner(self: *Tx, bytenr: u64, fallback_owner: u64, is_shared: bool) u64 {
        if (self.dirty_nodes.get(bytenr)) |dn| return dn.header.owner;
        if (self.fs.readNode(bytenr)) |blk| {
            defer blk.release();
            return blk.header.owner;
        } else |_| {}
        return if (!is_shared) fallback_owner else 0;
    }

    fn applyDelayedRefs(
        self: *Tx,
        refs: []const DelayedRef,
        is_skinny: bool,
        written_fk: *std.AutoHashMapUnmanaged(u64, ondisk.DiskKey),
    ) !void {
        const ext_tree = try self.tree(c.extent_tree_objectid);
        const node_size: u64 = self.fs.sb.nodesize;
        const max_inline_extent_item: usize = @min(@as(usize, 4096), ext_tree.maxLeafPayload() / 2 - c.item_size - 64);

        for (refs) |ref| {
            switch (ref.kind) {
                .tree_alloc => {
                    const fk = if (self.dirty_nodes.get(ref.bytenr)) |live| live.firstKey() else ref.first_key;
                    var ei: extent_ondisk.ExtentItem = .{
                        .bytenr = ref.bytenr,
                        .length = node_size,
                        .is_skinny = is_skinny,
                        .refs = 1,
                        .generation = self.gen,
                        .flags = c.extent_flag_tree_block,
                        .has_tree_block_info = !is_skinny,
                        .first_key = fk,
                        .tree_level = ref.level,
                    };
                    defer ei.deinit(self.allocator);
                    try ei.inline_refs.append(self.allocator, .{ .ref_type = c.tree_block_ref_key, .offset = ref.owner });
                    const m = try ei.marshal(self.allocator);
                    defer self.allocator.free(m.data);
                    try ext_tree.put(m.key, m.data);
                    if (!is_skinny) try written_fk.put(self.allocator, ref.bytenr, fk);
                    if (self.fs.simple_quota_enabled and quota.isSubvolOwner(ref.owner)) {
                        try self.addQuotaDelta(ref.owner, @intCast(node_size));
                    }
                },
                .tree_ref_add => {
                    var found = (try findExtentItem(self.allocator, ext_tree, ref.bytenr, node_size)) orelse return TxError.MissingExtentItem;
                    defer found.ei.deinit(self.allocator);
                    found.ei.refs += 1;
                    try found.ei.inline_refs.append(self.allocator, .{ .ref_type = c.tree_block_ref_key, .offset = ref.owner });
                    const m = try found.ei.marshal(self.allocator);
                    defer self.allocator.free(m.data);
                    if (m.data.len <= max_inline_extent_item) {
                        try ext_tree.put(m.key, m.data);
                    } else {
                        _ = found.ei.inline_refs.pop();
                        const m2 = try found.ei.marshal(self.allocator);
                        defer self.allocator.free(m2.data);
                        try ext_tree.put(m2.key, m2.data);
                        try ext_tree.put(.{ .objectid = ref.bytenr, .key_type = c.tree_block_ref_key, .offset = ref.owner }, &.{});
                    }
                },
                .tree_set_full_backref => {
                    var found = (try findExtentItem(self.allocator, ext_tree, ref.bytenr, node_size)) orelse return TxError.MissingExtentItem;
                    defer found.ei.deinit(self.allocator);
                    found.ei.flags |= c.block_flag_full_backref;
                    const m = try found.ei.marshal(self.allocator);
                    defer self.allocator.free(m.data);
                    try ext_tree.put(m.key, m.data);
                },
                .shared_block_ref_add => {
                    var found = (try findExtentItem(self.allocator, ext_tree, ref.bytenr, node_size)) orelse return TxError.MissingExtentItem;
                    defer found.ei.deinit(self.allocator);
                    found.ei.refs += 1;
                    try found.ei.inline_refs.append(self.allocator, .{ .ref_type = c.shared_block_ref_key, .offset = ref.owner });
                    const m = try found.ei.marshal(self.allocator);
                    defer self.allocator.free(m.data);
                    if (m.data.len <= max_inline_extent_item) {
                        try ext_tree.put(m.key, m.data);
                    } else {
                        _ = found.ei.inline_refs.pop();
                        const m2 = try found.ei.marshal(self.allocator);
                        defer self.allocator.free(m2.data);
                        try ext_tree.put(m2.key, m2.data);
                        try ext_tree.put(.{ .objectid = ref.bytenr, .key_type = c.shared_block_ref_key, .offset = ref.owner }, &.{});
                    }
                },
                .shared_block_ref_free => {
                    var found = (try findExtentItem(self.allocator, ext_tree, ref.bytenr, node_size)) orelse return TxError.MissingExtentItem;
                    defer found.ei.deinit(self.allocator);

                    var removed_ref = false;
                    for (found.ei.inline_refs.items, 0..) |r, i| {
                        if (r.ref_type == c.shared_block_ref_key and r.offset == ref.owner) {
                            _ = found.ei.inline_refs.orderedRemove(i);
                            removed_ref = true;
                            break;
                        }
                    }
                    if (!removed_ref) {
                        const k_ref: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.shared_block_ref_key, .offset = ref.owner };
                        if (try ext_tree.delete(k_ref)) removed_ref = true;
                    }
                    if (!removed_ref) return TxError.MissingExtentRef;

                    if (found.ei.refs > 1) {
                        found.ei.refs -= 1;
                        const m = try found.ei.marshal(self.allocator);
                        defer self.allocator.free(m.data);
                        try ext_tree.put(m.key, m.data);
                    } else {
                        if (self.fs.simple_quota_enabled and found.ei.generation >= self.fs.quota_status.enable_gen) {
                            const orig_owner = self.resolveFreedTreeBlockOwner(ref.bytenr, ref.owner, true);
                            if (quota.isSubvolOwner(orig_owner)) {
                                try self.addQuotaDelta(orig_owner, -@as(i64, @intCast(node_size)));
                            }
                        }
                        _ = try ext_tree.delete(found.key);
                        _ = written_fk.remove(ref.bytenr);
                        const pin = ref.orig_gen < self.gen;
                        try self.space.freeRange(ref.bytenr, node_size, pin);
                    }
                },
                .tree_free => {
                    var found = (try findExtentItem(self.allocator, ext_tree, ref.bytenr, node_size)) orelse return TxError.MissingExtentItem;
                    defer found.ei.deinit(self.allocator);

                    var removed_ref = false;
                    for (found.ei.inline_refs.items, 0..) |r, i| {
                        if (r.ref_type == c.tree_block_ref_key and r.offset == ref.owner) {
                            _ = found.ei.inline_refs.orderedRemove(i);
                            removed_ref = true;
                            break;
                        }
                    }
                    if (!removed_ref) {
                        const k_ref: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.tree_block_ref_key, .offset = ref.owner };
                        if (try ext_tree.delete(k_ref)) removed_ref = true;
                    }
                    if (!removed_ref) return TxError.MissingExtentRef;

                    if (found.ei.refs > 1) {
                        found.ei.refs -= 1;
                        const m = try found.ei.marshal(self.allocator);
                        defer self.allocator.free(m.data);
                        try ext_tree.put(m.key, m.data);
                    } else {
                        if (self.fs.simple_quota_enabled and found.ei.generation >= self.fs.quota_status.enable_gen) {
                            const orig_owner = self.resolveFreedTreeBlockOwner(ref.bytenr, ref.owner, false);
                            if (quota.isSubvolOwner(orig_owner)) {
                                try self.addQuotaDelta(orig_owner, -@as(i64, @intCast(node_size)));
                            }
                        }
                        _ = try ext_tree.delete(found.key);
                        _ = written_fk.remove(ref.bytenr);
                        const pin = ref.orig_gen < self.gen;
                        try self.space.freeRange(ref.bytenr, node_size, pin);
                    }
                },
                .data_alloc => {
                    const key: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.extent_item_key, .offset = ref.length };
                    if (try ext_tree.get(key)) |hit| {
                        var ei = blk: {
                            defer hit.deinit();
                            break :blk try extent_ondisk.ExtentItem.parse(self.allocator, key, hit.data, node_size);
                        };
                        ei.refs += 1;
                        var merged = false;
                        for (ei.inline_refs.items) |*r| {
                            if (r.ref_type == c.extent_data_ref_key and
                                r.data_root == ref.owner and
                                r.data_objectid == ref.data_objid and
                                r.data_offset == ref.data_offset)
                            {
                                r.data_count += 1;
                                merged = true;
                                break;
                            }
                        }
                        if (!merged) {
                            const h = csum.extentDataRefHash(ref.owner, ref.data_objid, ref.data_offset);
                            const k_ref: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.extent_data_ref_key, .offset = h };
                            if (try ext_tree.get(k_ref)) |kr_hit| {
                                var kr = blk: {
                                    defer kr_hit.deinit();
                                    break :blk try extent_ondisk.parseKeyedExtentDataRef(kr_hit.data);
                                };
                                kr.data_count += 1;
                                const kb = extent_ondisk.marshalKeyedExtentDataRef(kr);
                                try ext_tree.put(k_ref, &kb);
                                merged = true;
                            }
                        }
                        if (!merged) {
                            const new_ref: extent_ondisk.ExtentInlineRef = .{
                                .ref_type = c.extent_data_ref_key,
                                .data_root = ref.owner,
                                .data_objectid = ref.data_objid,
                                .data_offset = ref.data_offset,
                                .data_count = 1,
                            };
                            try ei.inline_refs.append(self.allocator, new_ref);
                            const m_try = try ei.marshal(self.allocator);
                            if (m_try.data.len <= max_inline_extent_item) {
                                try ext_tree.put(m_try.key, m_try.data);
                                continue;
                            }
                            _ = ei.inline_refs.pop();
                            const h = csum.extentDataRefHash(ref.owner, ref.data_objid, ref.data_offset);
                            const k_ref: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.extent_data_ref_key, .offset = h };
                            const kb = extent_ondisk.marshalKeyedExtentDataRef(new_ref);
                            try ext_tree.put(k_ref, &kb);
                        }
                        const m = try ei.marshal(self.allocator);
                        try ext_tree.put(m.key, m.data);
                    } else {
                        var ei: extent_ondisk.ExtentItem = .{
                            .bytenr = ref.bytenr,
                            .length = ref.length,
                            .is_skinny = false,
                            .refs = 1,
                            .generation = self.gen,
                            .flags = c.extent_flag_data,
                        };
                        if (self.fs.simple_quota_enabled and quota.isSubvolOwner(ref.owner)) {
                            try ei.inline_refs.append(self.allocator, .{
                                .ref_type = c.extent_owner_ref_key,
                                .offset = ref.owner,
                            });
                            try self.addQuotaDelta(ref.owner, @intCast(ref.length));
                        }
                        try ei.inline_refs.append(self.allocator, .{
                            .ref_type = c.extent_data_ref_key,
                            .data_root = ref.owner,
                            .data_objectid = ref.data_objid,
                            .data_offset = ref.data_offset,
                            .data_count = 1,
                        });
                        const m = try ei.marshal(self.allocator);
                        try ext_tree.put(m.key, m.data);
                    }
                },
                .data_free => {
                    const key: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.extent_item_key, .offset = ref.length };
                    const hit = (try ext_tree.get(key)) orelse return TxError.MissingExtentItem;
                    var ei = blk: {
                        defer hit.deinit();
                        break :blk try extent_ondisk.ExtentItem.parse(self.allocator, key, hit.data, node_size);
                    };

                    var removed_ref = false;
                    for (ei.inline_refs.items, 0..) |*r, i| {
                        if (r.ref_type == c.extent_data_ref_key and
                            r.data_root == ref.owner and
                            r.data_objectid == ref.data_objid and
                            r.data_offset == ref.data_offset)
                        {
                            if (r.data_count > 1) {
                                r.data_count -= 1;
                            } else {
                                _ = ei.inline_refs.orderedRemove(i);
                            }
                            removed_ref = true;
                            break;
                        }
                    }
                    if (!removed_ref) {
                        const h = csum.extentDataRefHash(ref.owner, ref.data_objid, ref.data_offset);
                        const k_ref: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.extent_data_ref_key, .offset = h };
                        if (try ext_tree.get(k_ref)) |kr_hit| {
                            var kr = blk: {
                                defer kr_hit.deinit();
                                break :blk try extent_ondisk.parseKeyedExtentDataRef(kr_hit.data);
                            };
                            if (kr.data_count > 1) {
                                kr.data_count -= 1;
                                const kb = extent_ondisk.marshalKeyedExtentDataRef(kr);
                                try ext_tree.put(k_ref, &kb);
                            } else {
                                _ = try ext_tree.delete(k_ref);
                            }
                            removed_ref = true;
                        }
                    }
                    if (!removed_ref) return TxError.MissingExtentRef;

                    if (ei.refs > 1) {
                        ei.refs -= 1;
                        const m = try ei.marshal(self.allocator);
                        try ext_tree.put(m.key, m.data);
                    } else {
                        if (self.fs.simple_quota_enabled and ei.generation >= self.fs.quota_status.enable_gen) {
                            for (ei.inline_refs.items) |r| {
                                if (r.ref_type == c.extent_owner_ref_key and quota.isSubvolOwner(r.offset)) {
                                    try self.addQuotaDelta(r.offset, -@as(i64, @intCast(ei.length)));
                                    break;
                                }
                            }
                        }
                        _ = try ext_tree.delete(key);
                        const pin = ei.generation < self.gen;
                        try self.space.freeRange(ref.bytenr, ref.length, pin);
                        try self.csum_removes.append(self.allocator, .{ .start = ref.bytenr, .end = ref.bytenr + ref.length });
                        if (self.fs.has_raid_stripe) {
                            try self.rst_removes.append(self.allocator, .{ .start = ref.bytenr, .end = ref.bytenr + ref.length });
                        }
                    }
                },
                .shared_data_ref_add => {
                    const key: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.extent_item_key, .offset = ref.length };
                    const hit = (try ext_tree.get(key)) orelse return TxError.MissingExtentItem;
                    var ei = blk: {
                        defer hit.deinit();
                        break :blk try extent_ondisk.ExtentItem.parse(self.allocator, key, hit.data, node_size);
                    };
                    ei.refs += 1;
                    var merged = false;
                    for (ei.inline_refs.items) |*r| {
                        if (r.ref_type == c.shared_data_ref_key and r.offset == ref.owner) {
                            r.shared_count += 1;
                            merged = true;
                            break;
                        }
                    }
                    if (!merged) {
                        const k_ref: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.shared_data_ref_key, .offset = ref.owner };
                        if (try ext_tree.get(k_ref)) |kr_hit| {
                            const cur_cnt = blk: {
                                defer kr_hit.deinit();
                                break :blk if (kr_hit.data.len >= 4) std.mem.readInt(u32, kr_hit.data[0..4], .little) else 0;
                            };
                            var cnt_buf: [4]u8 = undefined;
                            std.mem.writeInt(u32, &cnt_buf, cur_cnt + 1, .little);
                            try ext_tree.put(k_ref, &cnt_buf);
                            merged = true;
                        }
                    }
                    if (!merged) {
                        try ei.inline_refs.append(self.allocator, .{
                            .ref_type = c.shared_data_ref_key,
                            .offset = ref.owner,
                            .shared_count = 1,
                        });
                        const m_try = try ei.marshal(self.allocator);
                        if (m_try.data.len <= max_inline_extent_item) {
                            try ext_tree.put(m_try.key, m_try.data);
                            continue;
                        }
                        _ = ei.inline_refs.pop();
                        const k_ref: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.shared_data_ref_key, .offset = ref.owner };
                        var cnt_buf: [4]u8 = undefined;
                        std.mem.writeInt(u32, &cnt_buf, 1, .little);
                        try ext_tree.put(k_ref, &cnt_buf);
                    }
                    const m = try ei.marshal(self.allocator);
                    try ext_tree.put(m.key, m.data);
                },
                .shared_data_ref_free => {
                    const key: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.extent_item_key, .offset = ref.length };
                    const hit = (try ext_tree.get(key)) orelse return TxError.MissingExtentItem;
                    var ei = blk: {
                        defer hit.deinit();
                        break :blk try extent_ondisk.ExtentItem.parse(self.allocator, key, hit.data, node_size);
                    };

                    var removed_ref = false;
                    for (ei.inline_refs.items, 0..) |*r, i| {
                        if (r.ref_type == c.shared_data_ref_key and r.offset == ref.owner) {
                            if (r.shared_count > 1) {
                                r.shared_count -= 1;
                            } else {
                                _ = ei.inline_refs.orderedRemove(i);
                            }
                            removed_ref = true;
                            break;
                        }
                    }
                    if (!removed_ref) {
                        const k_ref: ondisk.DiskKey = .{ .objectid = ref.bytenr, .key_type = c.shared_data_ref_key, .offset = ref.owner };
                        if (try ext_tree.get(k_ref)) |kr_hit| {
                            const cur_cnt = blk: {
                                defer kr_hit.deinit();
                                break :blk if (kr_hit.data.len >= 4) std.mem.readInt(u32, kr_hit.data[0..4], .little) else 1;
                            };
                            if (cur_cnt > 1) {
                                var cnt_buf: [4]u8 = undefined;
                                std.mem.writeInt(u32, &cnt_buf, cur_cnt - 1, .little);
                                try ext_tree.put(k_ref, &cnt_buf);
                            } else {
                                _ = try ext_tree.delete(k_ref);
                            }
                            removed_ref = true;
                        }
                    }
                    if (!removed_ref) return TxError.MissingExtentRef;

                    if (ei.refs > 1) {
                        ei.refs -= 1;
                        const m = try ei.marshal(self.allocator);
                        try ext_tree.put(m.key, m.data);
                    } else {
                        if (self.fs.simple_quota_enabled and ei.generation >= self.fs.quota_status.enable_gen) {
                            for (ei.inline_refs.items) |r| {
                                if (r.ref_type == c.extent_owner_ref_key and quota.isSubvolOwner(r.offset)) {
                                    try self.addQuotaDelta(r.offset, -@as(i64, @intCast(ei.length)));
                                    break;
                                }
                            }
                        }
                        _ = try ext_tree.delete(key);
                        const pin = ei.generation < self.gen;
                        try self.space.freeRange(ref.bytenr, ref.length, pin);
                        try self.csum_removes.append(self.allocator, .{ .start = ref.bytenr, .end = ref.bytenr + ref.length });
                        if (self.fs.has_raid_stripe) {
                            try self.rst_removes.append(self.allocator, .{ .start = ref.bytenr, .end = ref.bytenr + ref.length });
                        }
                    }
                },
            }
        }
    }

    const FoundExtent = struct {
        ei: extent_ondisk.ExtentItem,
        key: ondisk.DiskKey,
    };

    fn findExtentItem(allocator: std.mem.Allocator, ext_tree: *CowTree, bytenr: u64, node_size: u64) !?FoundExtent {
        const Ctx = struct {
            alloc: std.mem.Allocator,
            node_size: u64,
            res: ?FoundExtent = null,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.extent_item_key and item.key.key_type != c.metadata_item_key) return;
                const ei = try extent_ondisk.ExtentItem.parse(ctx.alloc, item.key, item.data, ctx.node_size);
                ctx.res = .{ .ei = ei, .key = item.key };
                return fs_mod.ScanError.StopScan;
            }
        };
        var ctx: Ctx = .{ .alloc = allocator, .node_size = node_size };
        try ext_tree.scanRange(
            .{ .objectid = bytenr, .key_type = c.extent_item_key, .offset = 0 },
            .{ .objectid = bytenr, .key_type = c.metadata_item_key, .offset = std.math.maxInt(u64) },
            &ctx,
            Ctx.onItem,
        );
        return ctx.res;
    }

    fn flushCsumWrites(self: *Tx) !void {
        if (self.csum_writes.items.len == 0) return;
        const csum_tree = try self.tree(c.csum_tree_objectid);
        const sector_size: u64 = self.fs.sb.sectorsize;
        const csum_sz = try csum.csumSize(self.fs.sb.csum_type);
        // Clamp below nodeSize - header - item - margin (and <= 4 KiB) so 4 KiB mixed-bg nodes never overflow!
        const max_item_bytes = @min(
            @as(usize, 4096),
            @max(csum_sz, (@as(usize, self.fs.sb.nodesize) - c.header_size) / 2 - c.item_size - 64),
        );
        const max_sectors_per_item = @max(@as(usize, 1), max_item_bytes / csum_sz);
        const max_chunk_bytes = max_sectors_per_item * csum_sz;

        if (self.csum_writes.items.len > 1) {
            std.mem.sort(CsumWrite, self.csum_writes.items, {}, struct {
                fn lt(_: void, a: CsumWrite, b: CsumWrite) bool {
                    return a.logical < b.logical;
                }
            }.lt);
        }

        var items_written: u64 = 0;
        var idx: usize = 0;
        while (idx < self.csum_writes.items.len) {
            const run_start = self.csum_writes.items[idx].logical;
            var run_end = run_start + (self.csum_writes.items[idx].csums.len / csum_sz) * sector_size;
            var run_count: usize = 1;
            var run_bytes: usize = self.csum_writes.items[idx].csums.len;

            while (idx + run_count < self.csum_writes.items.len) {
                const next = self.csum_writes.items[idx + run_count];
                if (next.logical != run_end) break;
                run_end += (next.csums.len / csum_sz) * sector_size;
                run_bytes += next.csums.len;
                run_count += 1;
            }

            if (run_count == 1 and run_bytes <= max_chunk_bytes) {
                try csum_tree.put(.{
                    .objectid = c.extent_csum_objectid,
                    .key_type = c.extent_csum_key,
                    .offset = run_start,
                }, self.csum_writes.items[idx].csums);
                items_written += 1;
                idx += 1;
                continue;
            }

            var src_item = idx;
            var src_byte_off: usize = 0;
            var remaining = run_bytes;
            var cur_addr = run_start;
            while (remaining > 0) {
                const take = @min(max_chunk_bytes, remaining);
                const chunk_buf = try self.allocator.alloc(u8, take);
                var dst_off: usize = 0;
                while (dst_off < take) {
                    const src_arr = self.csum_writes.items[src_item].csums;
                    const avail = src_arr.len - src_byte_off;
                    const copy_n = @min(take - dst_off, avail);
                    @memcpy(chunk_buf[dst_off .. dst_off + copy_n], src_arr[src_byte_off .. src_byte_off + copy_n]);
                    dst_off += copy_n;
                    src_byte_off += copy_n;
                    if (src_byte_off == src_arr.len) {
                        src_item += 1;
                        src_byte_off = 0;
                    }
                }
                try csum_tree.put(.{
                    .objectid = c.extent_csum_objectid,
                    .key_type = c.extent_csum_key,
                    .offset = cur_addr,
                }, chunk_buf);
                items_written += 1;
                cur_addr += (take / csum_sz) * sector_size;
                remaining -= take;
            }

            idx += run_count;
        }
        _ = self.fs.metrics.btree_csum_items_total.fetchAdd(items_written, .monotonic);
        self.csum_writes.clearRetainingCapacity();
    }

    /// Writes Linux 6.18 UAPI headerless RAID_STRIPE_KEY (230) entries into RAID_STRIPE_TREE (12)
    /// for newly allocated non-mixed DATA extents (ZIG-RST-LAYOUT).
    fn flushRstWrites(self: *Tx) !void {
        if (self.rst_writes.items.len == 0 or !self.fs.has_raid_stripe) return;
        const rst_tree = try self.tree(c.raid_stripe_tree_objectid);

        for (self.rst_writes.items) |iv| {
            var pos = iv.start;
            while (pos < iv.end) {
                const ch = try self.fs.chunks.findChunk(pos, iv.end - pos);
                const seg = try self.fs.chunks.mapSegment(pos, iv.end - pos);
                if (seg.length == 0) break;
                // Exclude mixed-bg (DATA|METADATA) chunks from RAID_STRIPE_TREE per Linux 6.18 semantics.
                if ((ch.chunk_type & c.block_group_metadata) != 0) {
                    pos += seg.length;
                    continue;
                }

                var strides_buf: [4]ondisk.RaidStride = undefined;
                for (seg.slice(), 0..) |copy, i| {
                    strides_buf[i] = .{ .devid = copy.devid, .physical = copy.offset };
                }
                const se: ondisk.StripeExtent = .{
                    .encoding = ondisk.stripeEncodingFromChunkType(ch.chunk_type),
                    .strides = strides_buf[0..seg.count],
                };
                const bytes = try se.marshal(self.allocator);
                try rst_tree.put(.{
                    .objectid = pos,
                    .key_type = c.raid_stripe_key,
                    .offset = seg.length,
                }, bytes);
                pos += seg.length;
            }
        }
        self.rst_writes.clearRetainingCapacity();
    }

    /// Removes or trims RAID_STRIPE_KEY (230) items overlapping freed DATA extents.
    fn applyRstRemoves(self: *Tx, rems: []const Interval) !void {
        if (!self.fs.has_raid_stripe) return;
        const rst_tree = try self.tree(c.raid_stripe_tree_objectid);

        for (rems) |rem| {
            if (rem.end <= rem.start) continue;
            var overlapping: std.ArrayList(btree.LeafItem) = .empty;

            if (try rst_tree.searchLower(.{
                .objectid = rem.start,
                .key_type = c.raid_stripe_key,
                .offset = std.math.maxInt(u64),
            })) |prev| {
                defer prev.deinit();
                if (prev.key.key_type == c.raid_stripe_key and prev.key.objectid + prev.key.offset > rem.start) {
                    const dup: []u8 = if (prev.data.len > 0) try self.allocator.dupe(u8, prev.data) else &.{};
                    try overlapping.append(self.allocator, .{ .key = prev.key, .data = dup });
                }
            }

            const min_obj = if (overlapping.items.len == 0) rem.start else rem.start + 1;
            if (rem.end > min_obj) {
                const ScanCtx = struct {
                    alloc: std.mem.Allocator,
                    list: *std.ArrayList(btree.LeafItem),
                    fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                        if (item.key.key_type != c.raid_stripe_key) return;
                        const dup: []u8 = if (item.data.len > 0) try ctx.alloc.dupe(u8, item.data) else &.{};
                        try ctx.list.append(ctx.alloc, .{ .key = item.key, .data = dup });
                    }
                };
                var sctx: ScanCtx = .{ .alloc = self.allocator, .list = &overlapping };
                try rst_tree.scanRange(
                    .{ .objectid = min_obj, .key_type = c.raid_stripe_key, .offset = 0 },
                    .{ .objectid = rem.end - 1, .key_type = c.raid_stripe_key, .offset = std.math.maxInt(u64) },
                    &sctx,
                    ScanCtx.onItem,
                );
            }

            for (overlapping.items) |it| {
                const s_start = it.key.objectid;
                const s_len = it.key.offset;
                const s_end = s_start + s_len;
                if (s_end <= rem.start or s_start >= rem.end) continue;

                _ = try rst_tree.delete(it.key);
                const se = try ondisk.StripeExtent.parse(self.allocator, it.data);
                if (se.legacy_header) return fs_mod.FsError.Unsupported;

                if (s_start < rem.start) {
                    const left_len = rem.start - s_start;
                    const lb = try se.marshal(self.allocator);
                    try rst_tree.put(.{ .objectid = s_start, .key_type = c.raid_stripe_key, .offset = left_len }, lb);
                }
                if (s_end > rem.end) {
                    const skip = rem.end - s_start;
                    const right_len = s_end - rem.end;
                    const r_strides = try self.allocator.dupe(ondisk.RaidStride, se.strides);
                    for (r_strides) |*st| st.physical += skip;
                    const rse: ondisk.StripeExtent = .{ .encoding = se.encoding, .strides = r_strides };
                    const rb = try rse.marshal(self.allocator);
                    try rst_tree.put(.{ .objectid = rem.end, .key_type = c.raid_stripe_key, .offset = right_len }, rb);
                }
            }
        }
    }

    /// Relocates all tree blocks falling inside `[bg_start, bg_end)` across every active metadata & subvolume tree
    /// (plus DATA_RELOC_TREE or any other root items present in ROOT_TREE!).
    fn relocateAllMetadataInRange(self: *Tx, bg_start: u64, bg_end: u64) !usize {
        var total_moved: usize = 0;

        // 1. Relocate all subvolume trees first.
        var sv_ids: std.ArrayList(u64) = .empty;
        var sv_it = self.fs.subvols.keyIterator();
        while (sv_it.next()) |k| try sv_ids.append(self.allocator, k.*);
        std.mem.sort(u64, sv_ids.items, {}, std.sort.asc(u64));
        for (sv_ids.items) |sv_id| {
            const ct = try self.tree(sv_id);
            total_moved += try ct.relocateBlocksInRange(bg_start, bg_end);
        }

        // 2. Relocate all auxiliary trees (including DATA_RELOC_TREE if its root block sits inside the old BG!).
        const root_tree = try self.tree(c.root_tree_objectid);
        const ExtraRoot = struct { key: ondisk.DiskKey, ri: ondisk.RootItem };
        var extras: std.ArrayList(ExtraRoot) = .empty;
        const ScanExtra = struct {
            alloc: std.mem.Allocator,
            fs: *FS,
            list: *std.ArrayList(ExtraRoot),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.root_item_key) return;
                const oid = item.key.objectid;
                if (oid == c.extent_tree_objectid or oid == c.dev_tree_objectid or
                    oid == c.csum_tree_objectid or oid == c.quota_tree_objectid or
                    oid == c.free_space_tree_objectid or oid == c.block_group_tree_objectid or
                    oid == c.uuid_tree_objectid or oid == c.raid_stripe_tree_objectid or
                    ctx.fs.subvols.contains(oid)) return;
                const ri = try ondisk.RootItem.parse(item.data);
                if (ri.bytenr != 0) {
                    try ctx.list.append(ctx.alloc, .{ .key = item.key, .ri = ri });
                }
            }
        };
        var sctx: ScanExtra = .{ .alloc = self.allocator, .fs = self.fs, .list = &extras };
        try root_tree.scanRange(
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &sctx,
            ScanExtra.onItem,
        );
        for (extras.items) |ex| {
            var tmp_ct: CowTree = .{
                .tx = self,
                .owner = ex.key.objectid,
                .root = ex.ri.bytenr,
                .level = ex.ri.level,
                .bytes_used = ex.ri.bytes_used,
            };
            const m = try tmp_ct.relocateBlocksInRange(bg_start, bg_end);
            if (m > 0) {
                var new_ri = ex.ri;
                new_ri.bytenr = tmp_ct.root;
                new_ri.level = tmp_ct.level;
                new_ri.bytes_used = tmp_ct.bytes_used;
                new_ri.generation = self.gen;
                if (new_ri.is_v2) new_ri.generation_v2 = self.gen;
                const rb = try new_ri.marshal(self.allocator);
                try root_tree.put(ex.key, rb);
                total_moved += m;
            }
        }

        // 3. Relocate core metadata trees (UUID, RST, QUOTA, FST, BGT, CSUM, DEV, EXTENT, ROOT).
        if (self.fs.has_uuid_tree) {
            total_moved += try (try self.tree(c.uuid_tree_objectid)).relocateBlocksInRange(bg_start, bg_end);
        }
        if (self.fs.has_raid_stripe) {
            total_moved += try (try self.tree(c.raid_stripe_tree_objectid)).relocateBlocksInRange(bg_start, bg_end);
        }
        if (self.fs.has_quota_tree) {
            total_moved += try (try self.tree(c.quota_tree_objectid)).relocateBlocksInRange(bg_start, bg_end);
        }
        if (self.fs.has_free_space) {
            total_moved += try (try self.tree(c.free_space_tree_objectid)).relocateBlocksInRange(bg_start, bg_end);
        }
        if (self.fs.has_block_group) {
            total_moved += try (try self.tree(c.block_group_tree_objectid)).relocateBlocksInRange(bg_start, bg_end);
        }
        total_moved += try (try self.tree(c.csum_tree_objectid)).relocateBlocksInRange(bg_start, bg_end);
        total_moved += try (try self.tree(c.dev_tree_objectid)).relocateBlocksInRange(bg_start, bg_end);
        total_moved += try (try self.tree(c.extent_tree_objectid)).relocateBlocksInRange(bg_start, bg_end);
        total_moved += try root_tree.relocateBlocksInRange(bg_start, bg_end);
        return total_moved;
    }

    fn applyCsumRemoves(self: *Tx, rems: []const Interval) !void {
        const csum_tree = try self.tree(c.csum_tree_objectid);
        const sector_size: u64 = self.fs.sb.sectorsize;
        const csum_sz = try csum.csumSize(self.fs.sb.csum_type);

        for (rems) |rem| {
            var overlapping: std.ArrayList(btree.LeafItem) = .empty;

            if (try csum_tree.searchLower(.{
                .objectid = c.extent_csum_objectid,
                .key_type = c.extent_csum_key,
                .offset = rem.start,
            })) |prev| {
                defer prev.deinit();
                if (prev.key.objectid == c.extent_csum_objectid and prev.key.key_type == c.extent_csum_key) {
                    const item_end = prev.key.offset + (prev.data.len / csum_sz) * sector_size;
                    if (item_end > rem.start) {
                        const dup: []u8 = if (prev.data.len > 0) try self.allocator.dupe(u8, prev.data) else &.{};
                        try overlapping.append(self.allocator, .{ .key = prev.key, .data = dup });
                    }
                }
            }

            const min_off = if (overlapping.items.len == 0) rem.start else rem.start + 1;
            if (rem.end > min_off) {
                const ScanCtx = struct {
                    alloc: std.mem.Allocator,
                    list: *std.ArrayList(btree.LeafItem),
                    fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                        const dup: []u8 = if (item.data.len > 0) try ctx.alloc.dupe(u8, item.data) else &.{};
                        try ctx.list.append(ctx.alloc, .{ .key = item.key, .data = dup });
                    }
                };
                var sctx: ScanCtx = .{ .alloc = self.allocator, .list = &overlapping };
                try csum_tree.scanRange(
                    .{ .objectid = c.extent_csum_objectid, .key_type = c.extent_csum_key, .offset = min_off },
                    .{ .objectid = c.extent_csum_objectid, .key_type = c.extent_csum_key, .offset = rem.end - 1 },
                    &sctx,
                    ScanCtx.onItem,
                );
            }

            for (overlapping.items) |it| {
                const item_start = it.key.offset;
                const item_sectors: u64 = it.data.len / csum_sz;
                const item_end = item_start + item_sectors * sector_size;
                if (item_end <= rem.start or item_start >= rem.end) continue;

                _ = try csum_tree.delete(it.key);
                if (item_start < rem.start) {
                    const left_sectors: usize = @intCast((rem.start - item_start) / sector_size);
                    try csum_tree.put(.{
                        .objectid = c.extent_csum_objectid,
                        .key_type = c.extent_csum_key,
                        .offset = item_start,
                    }, it.data[0 .. left_sectors * csum_sz]);
                }
                if (item_end > rem.end) {
                    const skip_sectors: usize = @intCast((rem.end - item_start) / sector_size);
                    try csum_tree.put(.{
                        .objectid = c.extent_csum_objectid,
                        .key_type = c.extent_csum_key,
                        .offset = rem.end,
                    }, it.data[skip_sectors * csum_sz ..]);
                }
            }
        }
    }

    const FstSyncStats = struct { puts: usize = 0, deletes: usize = 0 };

    /// Incrementally synchronizes FREE_SPACE_TREE items for `bg`:
    /// computes exact diff against existing FREE_SPACE_INFO / FREE_SPACE_EXTENT / FREE_SPACE_BITMAP items,
    /// inserts/updates new entries BEFORE deleting obsolete ones to prevent leaf-merge <-> leaf-split oscillations.
    fn syncFreeSpaceTreeForBg(self: *Tx, bg: *const BgState, free_ivs: []const Interval) !FstSyncStats {
        const fst = try self.tree(c.free_space_tree_objectid);
        const bg_start = bg.item.start;
        const bg_end = bg.item.start + bg.item.length;
        const info_key: ondisk.DiskKey = .{
            .objectid = bg_start,
            .key_type = c.free_space_info_key,
            .offset = bg.item.length,
        };

        var existing_extents: std.AutoHashMapUnmanaged(ondisk.DiskKey, void) = .empty;
        var stale_non_extents: std.ArrayList(ondisk.DiskKey) = .empty;
        var has_matching_info = false;

        const ScanCtx = struct {
            alloc: std.mem.Allocator,
            info_key: ondisk.DiskKey,
            desired_cnt: u32,
            existing_extents: *std.AutoHashMapUnmanaged(ondisk.DiskKey, void),
            stale_non_extents: *std.ArrayList(ondisk.DiskKey),
            has_matching_info: *bool,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                switch (item.key.key_type) {
                    c.free_space_extent_key => {
                        try ctx.existing_extents.put(ctx.alloc, item.key, {});
                    },
                    c.free_space_info_key => {
                        if (item.key.eql(ctx.info_key) and item.data.len >= c.free_space_info_size) {
                            const cnt = std.mem.readInt(u32, item.data[0..4], .little);
                            const flags = std.mem.readInt(u32, item.data[4..8], .little);
                            if (cnt == ctx.desired_cnt and flags == 0) {
                                ctx.has_matching_info.* = true;
                                return;
                            }
                        } else if (!item.key.eql(ctx.info_key)) {
                            try ctx.stale_non_extents.append(ctx.alloc, item.key);
                        }
                    },
                    c.free_space_bitmap_key => {
                        try ctx.stale_non_extents.append(ctx.alloc, item.key);
                    },
                    else => {},
                }
            }
        };
        var sctx: ScanCtx = .{
            .alloc = self.allocator,
            .info_key = info_key,
            .desired_cnt = @intCast(free_ivs.len),
            .existing_extents = &existing_extents,
            .stale_non_extents = &stale_non_extents,
            .has_matching_info = &has_matching_info,
        };
        try fst.scanRange(
            .{ .objectid = bg_start, .key_type = 0, .offset = 0 },
            .{ .objectid = bg_end - 1, .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &sctx,
            ScanCtx.onItem,
        );

        var stats: FstSyncStats = .{};

        // 1. Update FREE_SPACE_INFO only if missing or count/flags changed.
        if (!has_matching_info) {
            const info: extent_ondisk.FreeSpaceInfo = .{
                .extent_count = @intCast(free_ivs.len),
                .flags = 0,
            };
            const info_bytes = info.toBytes();
            try fst.put(info_key, &info_bytes);
            stats.puts += 1;
        }

        // 2. Insert newly appearing FREE_SPACE_EXTENT keys BEFORE deleting removed ones.
        var desired_extents: std.AutoHashMapUnmanaged(ondisk.DiskKey, void) = .empty;
        try desired_extents.ensureTotalCapacity(self.allocator, @intCast(free_ivs.len));
        for (free_ivs) |iv| {
            const k: ondisk.DiskKey = .{
                .objectid = iv.start,
                .key_type = c.free_space_extent_key,
                .offset = iv.end - iv.start,
            };
            desired_extents.putAssumeCapacity(k, {});
            if (!existing_extents.contains(k)) {
                try fst.put(k, &.{});
                stats.puts += 1;
            }
        }

        // 3. Delete ONLY obsolete FREE_SPACE_EXTENT / FREE_SPACE_BITMAP / stale INFO keys.
        var ex_it = existing_extents.keyIterator();
        while (ex_it.next()) |k| {
            if (!desired_extents.contains(k.*)) {
                _ = try fst.delete(k.*);
                stats.deletes += 1;
            }
        }
        for (stale_non_extents.items) |k| {
            _ = try fst.delete(k);
            stats.deletes += 1;
        }
        return stats;
    }
};

fn intervalsHash(ivs: []const Interval) u64 {
    var h = std.hash.Wyhash.init(0x517cc1b727220a95);
    for (ivs) |iv| {
        h.update(std.mem.asBytes(&iv.start));
        h.update(std.mem.asBytes(&iv.end));
    }
    return h.final();
}
