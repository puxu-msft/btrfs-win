const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const extent_ondisk = @import("extent_ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const alloc_mod = @import("allocator.zig");
const SpaceAllocator = alloc_mod.SpaceAllocator;
const Interval = alloc_mod.Interval;
const BgState = alloc_mod.BgState;
const cow_mod = @import("btree_cow.zig");
const CowTree = cow_mod.CowTree;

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
    orig_dev_bytes_used: u64,

    dirty_nodes: std.AutoHashMapUnmanaged(u64, *btree.TreeNode) = .empty,
    trees: std.AutoHashMapUnmanaged(u64, *CowTree) = .empty,

    delayed_refs: std.ArrayList(DelayedRef) = .empty,
    csum_writes: std.ArrayList(CsumWrite) = .empty,
    csum_removes: std.ArrayList(Interval) = .empty,
    pending_data_io: std.ArrayList(DataWrite) = .empty,
    dir_cache_ops: std.ArrayList(DirCacheOp) = .empty,
    subvol_ops: std.ArrayList(SubvolCommitOp) = .empty,

    incompat_flags_or: u64 = 0,
    clear_log_root: bool = false,
    chunk_tree_dirty: bool = false,
    committed: bool = false,

    pub fn begin(fs: *FS) !*Tx {
        return beginWithGen(fs, null);
    }

    pub fn beginWithGen(fs: *FS, gen_override: ?u64) !*Tx {
        if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
        const space = try fs.ensureSpaceAllocatorLocked();

        const gen = if (gen_override) |g| @max(fs.sb.generation + 1, g) else fs.sb.generation + 1;
        const self = try fs.allocator.create(Tx);
        self.* = .{
            .arena = std.heap.ArenaAllocator.init(fs.allocator),
            .fs = fs,
            .gen = gen,
            .space = space,
            .orig_dev_bytes_used = fs.sb.dev_item.bytes_used,
        };
        self.allocator = self.arena.allocator();
        return self;
    }

    pub fn deinit(self: *Tx) void {
        const backing = self.fs.allocator;
        if (!self.committed) {
            // Invalidate resident SpaceAllocator on aborted tx so next tx rebuilds cleanly from disk.
            self.fs.invalidateSpaceAllocatorLocked();
            if (self.chunk_tree_dirty) {
                self.fs.sb.dev_item.bytes_used = self.orig_dev_bytes_used;
                self.fs.chunks.clear();
                self.fs.chunks.loadSysChunkArray(self.fs.sb.sys_chunk_array[0..self.fs.sb.sys_chunk_array_size]) catch {};
                self.fs.loadChunkTreeLocked() catch {};
            }
        }
        self.arena.deinit();
        backing.destroy(self);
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
            else => {
                const ri = self.fs.subvols.get(owner) orelse return fs_mod.FsError.NotFound;
                if ((ri.flags & c.root_subvol_readonly) != 0) return fs_mod.FsError.ReadOnlyFs;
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
        return self.space.allocRange(req_type, node_size, node_size) catch |err| {
            if (err == fs_mod.FsError.NoSpace and req_type == c.block_group_metadata) {
                try self.allocateNewChunk(c.block_group_metadata);
                return self.space.allocRange(req_type, node_size, node_size);
            }
            return err;
        };
    }

    pub fn allocDataExtent(self: *Tx, data: []const u8, owner: u64, ino: u64, orig_offset: u64, with_csum: bool) !u64 {
        const sector_size: u64 = self.fs.sb.sectorsize;
        const length = alloc_mod.alignUp(data.len, sector_size);
        const addr = self.space.allocRange(c.block_group_data, length, sector_size) catch |err| blk: {
            if (err == fs_mod.FsError.NoSpace) {
                try self.allocateNewChunk(c.block_group_data);
                break :blk try self.space.allocRange(c.block_group_data, length, sector_size);
            }
            return err;
        };

        // Zero-copy fast path when data is already sector-aligned (lifetime covers Tx.commit).
        const write_slice: []const u8 = if (data.len == length) data else blk: {
            const padded = try self.allocator.alloc(u8, @intCast(length));
            @memcpy(padded[0..data.len], data);
            @memset(padded[data.len..], 0);
            break :blk padded;
        };
        try self.pending_data_io.append(self.allocator, .{ .logical = addr, .data = write_slice });

        try self.delayed_refs.append(self.allocator, .{
            .kind = .data_alloc,
            .bytenr = addr,
            .length = length,
            .owner = owner,
            .data_objid = ino,
            .data_offset = orig_offset,
        });

        if (with_csum) {
            const csum_sz = try csum.csumSize(self.fs.sb.csum_type);
            const num_sectors: usize = @intCast(length / sector_size);
            const csums = try self.allocator.alloc(u8, num_sectors * csum_sz);
            const ss_usize: usize = @intCast(sector_size);
            if (self.fs.sb.csum_type == c.csum_type_crc32c) {
                for (0..num_sectors) |i| {
                    const sum = csum.crc32c(write_slice[i * ss_usize .. (i + 1) * ss_usize]);
                    std.mem.writeInt(u32, csums[i * 4 ..][0..4], sum, .little);
                }
            } else {
                for (0..num_sectors) |i| {
                    const sum = try csum.computeCsum(self.fs.sb.csum_type, write_slice[i * ss_usize .. (i + 1) * ss_usize]);
                    @memcpy(csums[i * csum_sz .. (i + 1) * csum_sz], sum.slice());
                }
            }
            try self.csum_writes.append(self.allocator, .{ .logical = addr, .csums = csums });
        }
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

    pub fn queueRawDataWrite(self: *Tx, logical: u64, data: []const u8) !void {
        const dup = try self.allocator.dupe(u8, data);
        try self.pending_data_io.append(self.allocator, .{ .logical = logical, .data = dup });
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

    /// Dynamically allocates a fresh DATA (SINGLE) or METADATA (DUP or SINGLE) chunk on the single device.
    fn allocateNewChunk(self: *Tx, kind: u64) anyerror!void {
        const dev_tree = try self.tree(c.dev_tree_objectid);
        const chunk_tree = try self.tree(c.chunk_tree_objectid);
        const devid = self.fs.sb.dev_item.devid;

        var used_phys: std.ArrayList(Interval) = .empty;
        defer used_phys.deinit(self.allocator);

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
        var sctx: ScanCtx = .{ .alloc = self.allocator, .list = &used_phys };
        try dev_tree.scanRange(
            .{ .objectid = devid, .key_type = c.dev_extent_key, .offset = 0 },
            .{ .objectid = devid, .key_type = c.dev_extent_key, .offset = std.math.maxInt(u64) },
            &sctx,
            ScanCtx.onItem,
        );

        var num_stripes: usize = 1;
        var chunk_type: u64 = kind;
        if (kind == c.block_group_metadata) {
            for (self.fs.chunks.chunks.items) |ch| {
                if ((ch.chunk_type & c.block_group_metadata) != 0 and (ch.chunk_type & c.block_group_dup) != 0) {
                    num_stripes = 2;
                    chunk_type = c.block_group_metadata | c.block_group_dup;
                    break;
                }
            }
        }

        const one_mib: u64 = 1024 * 1024;
        const desired_len: u64 = 32 * one_mib;
        const min_len: u64 = 4 * one_mib;
        const dev_total = self.fs.sb.dev_item.total_bytes;

        try alloc_mod.insertInterval(self.allocator, &used_phys, .{ .start = 0, .end = one_mib });

        const findPhysStripe = struct {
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
                if (best_len >= min_len) return .{ .off = best_off, .len = best_len };
                return null;
            }
        }.call;

        var stripes_arr: [2]ondisk.Stripe = undefined;
        var chunk_len: u64 = 0;
        if (num_stripes == 1) {
            const found = findPhysStripe(used_phys.items, dev_total, desired_len) orelse return fs_mod.FsError.NoSpace;
            chunk_len = found.len;
            stripes_arr[0] = .{ .devid = devid, .offset = found.off, .dev_uuid = self.fs.sb.dev_item.uuid };
        } else {
            const f1 = findPhysStripe(used_phys.items, dev_total, desired_len) orelse return fs_mod.FsError.NoSpace;
            try alloc_mod.insertInterval(self.allocator, &used_phys, .{ .start = f1.off, .end = f1.off + f1.len });
            const f2 = findPhysStripe(used_phys.items, dev_total, f1.len) orelse return fs_mod.FsError.NoSpace;
            chunk_len = @min(f1.len, f2.len);
            stripes_arr[0] = .{ .devid = devid, .offset = f1.off, .dev_uuid = self.fs.sb.dev_item.uuid };
            stripes_arr[1] = .{ .devid = devid, .offset = f2.off, .dev_uuid = self.fs.sb.dev_item.uuid };
        }

        var new_logical: u64 = one_mib;
        for (self.fs.chunks.chunks.items) |ch| {
            const end = ch.logical + ch.length;
            if (end > new_logical) new_logical = alloc_mod.alignUp(end, one_mib);
        }

        // owned_stripes transfers to fs.chunks (outlives Tx arena), so allocate with fs.allocator!
        const owned_stripes = try self.fs.allocator.dupe(ondisk.Stripe, stripes_arr[0..num_stripes]);
        errdefer self.fs.allocator.free(owned_stripes);

        const new_chunk: ondisk.ChunkItem = .{
            .logical = new_logical,
            .length = chunk_len,
            .owner = c.extent_tree_objectid,
            .stripe_len = 65536,
            .chunk_type = chunk_type,
            .io_align = 65536,
            .io_width = 65536,
            .sector_size = self.fs.sb.sectorsize,
            .num_stripes = @intCast(num_stripes),
            .sub_stripes = 1,
            .stripes = owned_stripes,
        };

        const chunk_bytes = try extent_ondisk.marshalChunkItem(self.allocator, new_chunk);
        defer self.allocator.free(chunk_bytes);
        try chunk_tree.put(.{
            .objectid = c.first_chunk_tree_objectid,
            .key_type = c.chunk_item_key,
            .offset = new_logical,
        }, chunk_bytes);

        var dev_item = self.fs.sb.dev_item;
        dev_item.bytes_used += chunk_len * num_stripes;
        var dev_buf: [c.dev_item_size]u8 = undefined;
        dev_item.write(&dev_buf);
        try chunk_tree.put(.{
            .objectid = c.dev_items_objectid,
            .key_type = c.dev_item_key,
            .offset = devid,
        }, &dev_buf);
        self.fs.sb.dev_item.bytes_used = dev_item.bytes_used;

        for (owned_stripes) |s| {
            const de: extent_ondisk.DevExtent = .{
                .chunk_tree = c.chunk_tree_objectid,
                .chunk_objectid = c.first_chunk_tree_objectid,
                .chunk_offset = new_logical,
                .length = chunk_len,
                .chunk_tree_uuid = self.fs.chunk_tree_uuid,
            };
            const de_bytes = de.toBytes();
            try dev_tree.put(.{
                .objectid = devid,
                .key_type = c.dev_extent_key,
                .offset = s.offset,
            }, &de_bytes);
        }

        try self.fs.chunks.addOwned(new_chunk);
        self.chunk_tree_dirty = true;
        _ = try self.space.addBg(.{
            .start = new_logical,
            .length = chunk_len,
            .used = 0,
            .chunk_objectid = c.first_chunk_tree_objectid,
            .flags = chunk_type,
        });
    }

    /// Executes the full COW commit pipeline:
    ///   1. Write new data extents to disk (into newly allocated, uncommitted blocks).
    ///   2. Flush CSUM_TREE additions.
    ///   3. Convergence loop: EXTENT_TREE -> CSUM_TREE removals -> BLOCK_GROUP_TREE -> FREE_SPACE_TREE -> ROOT_TREE.
    ///   4. Serialize dirty tree blocks directly into zero-copy BlockNodes & write to disk (all DUP mirrors).
    ///   5. Optional barrier sync (`do_sync`).
    ///   6. Update & write Superblock (with rotated backup roots) to all valid superblock offsets.
    ///   7. Optional final barrier sync (`do_sync`).
    ///   8. Incrementally update FS roots/subvols/SpaceAllocator and insert new BlockNodes into ShardedNodeCache.
    pub fn commit(self: *Tx, do_sync: bool) !void {
        for (self.pending_data_io.items) |dw| {
            try self.fs.chunks.writeLogical(self.fs.dev, dw.logical, dw.data);
        }

        try self.flushCsumWrites();

        const max_iters: usize = 16;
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

        for (0..max_iters) |iter| {
            var changed = false;

            if (self.delayed_refs.items.len > 0) {
                const refs = try self.delayed_refs.toOwnedSlice(self.allocator);
                try self.applyDelayedRefs(refs, is_skinny, &written_non_skinny_fk);
                changed = true;
            }

            if (self.csum_removes.items.len > 0) {
                const rems = try self.csum_removes.toOwnedSlice(self.allocator);
                try self.applyCsumRemoves(rems);
                changed = true;
            }

            if (!is_skinny) {
                const ext_tree = try self.tree(c.extent_tree_objectid);
                const node_size: u64 = self.fs.sb.nodesize;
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
                    const key: ondisk.DiskKey = .{ .objectid = fix.bytenr, .key_type = c.extent_item_key, .offset = node_size };
                    if (try ext_tree.get(key)) |hit| {
                        defer hit.deinit();
                        var ei = try extent_ondisk.ExtentItem.parse(self.allocator, key, hit.data, node_size);
                        ei.first_key = fix.fk;
                        const m = try ei.marshal(self.allocator);
                        try ext_tree.put(m.key, m.data);
                        try written_non_skinny_fk.put(self.allocator, fix.bytenr, fix.fk);
                        changed = true;
                    }
                }
            }

            const bg_tree_id: u64 = if (has_bgt) c.block_group_tree_objectid else c.extent_tree_objectid;
            for (self.space.groups.items) |bg| {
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
                changed = true;
            }

            if (has_fst) {
                for (self.space.groups.items) |bg| {
                    if (!bg.dirty) continue;
                    const free_ivs = try alloc_mod.freeSpaceIntervals(self.allocator, bg);
                    const fp = intervalsHash(free_ivs);
                    if (written_fst.get(bg.item.start)) |prev_fp| {
                        if (prev_fp == fp) continue;
                    }
                    try self.syncFreeSpaceTreeForBg(bg, free_ivs);
                    try written_fst.put(self.allocator, bg.item.start, fp);
                    changed = true;
                }
            }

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
                changed = true;
            }

            if (!changed and self.delayed_refs.items.len == 0 and self.csum_removes.items.len == 0) break;
            if (iter == max_iters - 1) return TxError.CommitConvergenceFailed;
        }

        // 4. Serialize dirty tree blocks into refcounted BlockNodes (allocated on fs.allocator) and write to disk.
        const node_size: usize = self.fs.sb.nodesize;
        const csum_type = self.fs.sb.csum_type;
        const StagedBlock = struct { bytenr: u64, blk: *btree.BlockNode };
        var staged: std.ArrayList(StagedBlock) = .empty;
        errdefer {
            for (staged.items) |sb| sb.blk.release();
        }
        try staged.ensureTotalCapacity(self.allocator, self.dirty_nodes.count());

        var nit = self.dirty_nodes.iterator();
        while (nit.next()) |e| {
            const blk = try btree.marshalToBlockNode(self.fs.allocator, e.value_ptr.*, node_size, csum_type);
            errdefer blk.release();
            try self.fs.chunks.writeLogical(self.fs.dev, e.key_ptr.*, blk.rawBuf());
            staged.appendAssumeCapacity(.{ .bytenr = e.key_ptr.*, .blk = blk });
        }

        // 5. Barrier sync before superblock writes (when durable sync requested).
        if (do_sync) try self.fs.dev.sync();

        // 6. Prepare updated superblock and write to all mirrors.
        var new_sb = self.fs.sb;
        new_sb.generation = self.gen;
        new_sb.bytes_used = self.space.totalUsedBytes();
        new_sb.incompat_flags |= self.incompat_flags_or;
        if (self.clear_log_root) {
            new_sb.log_root = 0;
            new_sb.log_root_transid = 0;
            new_sb.log_root_level = 0;
        }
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
            if (ut.dirty) {
                new_sb.uuid_tree_generation = self.gen;
            }
        }
        if (!has_fst) {
            new_sb.cache_generation = 0;
        }
        self.updateSuperRoots(&new_sb);

        var raw_sb: [c.superblock_size]u8 = undefined;
        for (c.superblock_offsets) |sb_off| {
            if (sb_off + c.superblock_size > self.fs.dev.size()) continue;
            try new_sb.marshal(sb_off, &raw_sb);
            _ = try self.fs.dev.writeAt(&raw_sb, sb_off);
        }

        // 7. Final barrier sync.
        if (do_sync) try self.fs.dev.sync();

        // 8. Incrementally update in-memory FS roots & cache (zero ROOT_TREE rescan!).
        new_sb.bytenr = c.superblock_offset_0;
        self.fs.sb = new_sb;
        for (staged.items) |sb_item| {
            self.fs.node_cache.put(sb_item.bytenr, sb_item.blk) catch {};
            sb_item.blk.release();
        }
        staged.clearRetainingCapacity();

        // Replay subvolume additions/deletions/flags before applying root updates
        for (self.subvol_ops.items) |op| {
            switch (op) {
                .add => |a| {
                    try self.fs.subvols.put(self.fs.allocator, a.subvol_id, a.root_item);
                    try self.fs.putSubvolLinkLocked(a.parent_subvol, a.parent_dir_ino, a.name, a.subvol_id);
                },
                .delete => |d| {
                    _ = self.fs.subvols.remove(d.subvol_id);
                    self.fs.removeSubvolLinkLocked(d.parent_subvol, d.parent_dir_ino, d.name);
                },
                .set_flags => |sf| {
                    if (self.fs.subvols.getPtr(sf.subvol_id)) |sv| {
                        sv.flags = sf.flags;
                        if (sv.is_v2) {
                            sv.ctransid = self.gen;
                        }
                    }
                },
                .set_last_snapshot => |ls| {
                    if (self.fs.subvols.getPtr(ls.subvol_id)) |sv| {
                        sv.last_snapshot = ls.last_snapshot;
                    }
                },
            }
        }

        var root_it = self.trees.iterator();
        while (root_it.next()) |e| {
            const owner = e.key_ptr.*;
            const ct = e.value_ptr.*;
            if (!ct.dirty) continue;
            switch (owner) {
                c.root_tree_objectid, c.chunk_tree_objectid => {},
                c.extent_tree_objectid => applyRootUpdate(&self.fs.extent_root, ct, self.gen, false),
                c.dev_tree_objectid => applyRootUpdate(&self.fs.dev_root, ct, self.gen, false),
                c.csum_tree_objectid => applyRootUpdate(&self.fs.csum_root, ct, self.gen, false),
                c.free_space_tree_objectid => applyRootUpdate(&self.fs.free_space_root, ct, self.gen, false),
                c.block_group_tree_objectid => applyRootUpdate(&self.fs.block_group_root, ct, self.gen, false),
                c.uuid_tree_objectid => applyRootUpdate(&self.fs.uuid_root, ct, self.gen, false),
                else => {
                    if (self.fs.subvols.getPtr(owner)) |sv| {
                        applyRootUpdate(sv, ct, self.gen, true);
                    }
                },
            }
        }

        for (self.dir_cache_ops.items) |op| {
            if (op.is_add) {
                self.fs.dirCaseCacheOnAddLocked(op.subvol_id, op.dir_ino, op.name);
            } else {
                self.fs.dirCaseCacheOnRemoveLocked(op.subvol_id, op.dir_ino, op.name);
            }
        }

        self.space.onTxCommitted();
        self.committed = true;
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

    fn applyDelayedRefs(
        self: *Tx,
        refs: []const DelayedRef,
        is_skinny: bool,
        written_fk: *std.AutoHashMapUnmanaged(u64, ondisk.DiskKey),
    ) !void {
        const ext_tree = try self.tree(c.extent_tree_objectid);
        const node_size: u64 = self.fs.sb.nodesize;
        const max_inline_extent_item: usize = @min(@as(usize, 4096), ext_tree.maxLeafPayload() - 64);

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
                        _ = try ext_tree.delete(key);
                        const pin = ei.generation < self.gen;
                        try self.space.freeRange(ref.bytenr, ref.length, pin);
                        try self.csum_removes.append(self.allocator, .{ .start = ref.bytenr, .end = ref.bytenr + ref.length });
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
                        _ = try ext_tree.delete(key);
                        const pin = ei.generation < self.gen;
                        try self.space.freeRange(ref.bytenr, ref.length, pin);
                        try self.csum_removes.append(self.allocator, .{ .start = ref.bytenr, .end = ref.bytenr + ref.length });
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
        const max_sectors_per_item = @max(@as(usize, 1), 4096 / csum_sz);

        for (self.csum_writes.items) |cw| {
            const total_sectors = cw.csums.len / csum_sz;
            var sec: usize = 0;
            while (sec < total_sectors) : (sec += max_sectors_per_item) {
                const n = @min(max_sectors_per_item, total_sectors - sec);
                const addr = cw.logical + @as(u64, sec) * sector_size;
                const slice = cw.csums[sec * csum_sz .. (sec + n) * csum_sz];
                try csum_tree.put(.{
                    .objectid = c.extent_csum_objectid,
                    .key_type = c.extent_csum_key,
                    .offset = addr,
                }, slice);
            }
        }
        self.csum_writes.clearRetainingCapacity();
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

    fn syncFreeSpaceTreeForBg(self: *Tx, bg: *const BgState, free_ivs: []const Interval) !void {
        const fst = try self.tree(c.free_space_tree_objectid);
        const bg_start = bg.item.start;
        const bg_end = bg.item.start + bg.item.length;

        var to_delete: std.ArrayList(ondisk.DiskKey) = .empty;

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
        var sctx: ScanCtx = .{ .alloc = self.allocator, .list = &to_delete };
        try fst.scanRange(
            .{ .objectid = bg_start, .key_type = 0, .offset = 0 },
            .{ .objectid = bg_end - 1, .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &sctx,
            ScanCtx.onItem,
        );
        for (to_delete.items) |k| {
            _ = try fst.delete(k);
        }

        const info: extent_ondisk.FreeSpaceInfo = .{
            .extent_count = @intCast(free_ivs.len),
            .flags = 0,
        };
        const info_bytes = info.toBytes();
        try fst.put(.{
            .objectid = bg_start,
            .key_type = c.free_space_info_key,
            .offset = bg.item.length,
        }, &info_bytes);

        for (free_ivs) |iv| {
            try fst.put(.{
                .objectid = iv.start,
                .key_type = c.free_space_extent_key,
                .offset = iv.end - iv.start,
            }, &.{});
        }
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
