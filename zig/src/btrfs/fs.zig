const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const compress = @import("compress.zig");
const ondisk = @import("ondisk.zig");
const chunk = @import("chunk.zig");
const raid56 = @import("raid56.zig");
const btree = @import("btree.zig");
const cache = @import("cache.zig");
const alloc_mod = @import("allocator.zig");
const wb = @import("writeback.zig");
const staged_map_mod = @import("staged_map.zig");
const tx_mod = @import("tx.zig");
const metrics_mod = @import("metrics.zig");
const maint_mgr = @import("maintenance.zig");
const ads_mod = @import("ads.zig");

pub const FsError = error{
    NotFound,
    NotDir,
    IsDir,
    AlreadyExists,
    NotEmpty,
    ReadOnlyFs,
    InvalidPath,
    NoSpace,
    QuotaExceeded,
    Unsupported,
    NotSymlink,
    NoValidSuperblock,
    MissingCsum,
    CorruptFilesystem,
    EndOfFile,
    OutOfMemory,
    MismatchedFsid,
    DuplicateDeviceId,
    MissingDevice,
    MaintenanceBusy,
    MaintenanceCancelled,
    MaintenanceNotRunning,
    MaintenanceAccessDenied,
};

pub const DeviceSlot = struct {
    devid: u64,
    dev: blockdev.Device,
    dev_item: ondisk.DevItem,
    sb_gen: u64 = 0,
};

pub const PendingDevExtent = struct {
    devid: u64,
    start: u64,
    end: u64,
    gen: u64,
};

pub const OpenOptions = struct {
    read_only: bool = false,
    degraded: bool = false,
    degraded_rw: bool = false,
    disable_read_heal: bool = false,
    writeback: bool = false,
    async_writeback: bool = false,
    compress: u8 = c.compress_none,
    discard: bool = false,
    profile: metrics_mod.TuningProfile = .default,
    post_sb_sync: metrics_mod.PostSbSyncMode = .always,
    ads_layout: ads_mod.AdsLayout = .default,
    dirty_threshold_bytes: usize = 64 * 1024 * 1024, // 64 MiB batch commit threshold
    dirty_backpressure_bytes: usize = 192 * 1024 * 1024, // 192 MiB backpressure high-watermark
    flush_interval_ms: u64 = 5000,
    node_cache_entries: usize = cache.ShardedNodeCache.default_max_entries,
    comp_cache_bytes: usize = cache.CompressedExtentCache.default_max_bytes,
    staged_max_ops: usize = 4096,
    staged_max_dirty_nodes: usize = 512,
    staged_max_delayed_refs: usize = 2048,
    event_log: ?*metrics_mod.BtrfsEventLog = null,
    vhdx_open_ns: u64 = 0,
};

/// Lightweight directory mutation stamp for O(1) case-folding cache validation.
pub const DirStamp = struct {
    inode_gen: u64 = 0,
    sequence: u64 = 0,
    size: u64 = 0,
    mtime_sec: i64 = 0,
    mtime_nsec: u32 = 0,

    pub fn fromInode(in: ondisk.InodeItem) DirStamp {
        return .{
            .inode_gen = in.generation,
            .sequence = in.sequence,
            .size = in.size,
            .mtime_sec = in.mtime.sec,
            .mtime_nsec = in.mtime.nsec,
        };
    }

    pub fn eql(a: DirStamp, b: DirStamp) bool {
        return a.inode_gen == b.inode_gen and
            a.sequence == b.sequence and
            a.size == b.size and
            a.mtime_sec == b.mtime_sec and
            a.mtime_nsec == b.mtime_nsec;
    }
};

/// Stack-allocated inode metadata (zero heap allocation for hot WinFsp callbacks).
pub const StatInfo = struct {
    subvol_id: u64 = 0,
    ino: u64 = 0,
    size: u64 = 0,
    nbytes: u64 = 0,
    nlink: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u32 = 0,
    flags: u64 = 0,
    file_type: u8 = 0,
    atime: ondisk.Timespec = .{},
    mtime: ondisk.Timespec = .{},
    ctime: ondisk.Timespec = .{},
    otime: ondisk.Timespec = .{},

    pub fn isDir(self: StatInfo) bool {
        return (self.mode & c.mode_type_mask) == c.mode_dir;
    }

    pub fn isRegular(self: StatInfo) bool {
        return (self.mode & c.mode_type_mask) == c.mode_reg;
    }

    pub fn isSymlink(self: StatInfo) bool {
        return (self.mode & c.mode_type_mask) == c.mode_symlink;
    }
};

pub const FileInfo = struct {
    subvol_id: u64 = 0,
    ino: u64 = 0,
    name: []u8 = &.{},
    size: u64 = 0,
    nbytes: u64 = 0,
    nlink: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u32 = 0,
    flags: u64 = 0,
    file_type: u8 = 0,
    atime: ondisk.Timespec = .{},
    mtime: ondisk.Timespec = .{},
    ctime: ondisk.Timespec = .{},
    otime: ondisk.Timespec = .{},

    pub fn deinit(self: *FileInfo, allocator: std.mem.Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        self.name = &.{};
    }

    pub fn isDir(self: FileInfo) bool {
        return (self.mode & c.mode_type_mask) == c.mode_dir;
    }

    pub fn isRegular(self: FileInfo) bool {
        return (self.mode & c.mode_type_mask) == c.mode_reg;
    }

    pub fn isSymlink(self: FileInfo) bool {
        return (self.mode & c.mode_type_mask) == c.mode_symlink;
    }

    pub fn toStatInfo(self: FileInfo) StatInfo {
        return .{
            .subvol_id = self.subvol_id,
            .ino = self.ino,
            .size = self.size,
            .nbytes = self.nbytes,
            .nlink = self.nlink,
            .uid = self.uid,
            .gid = self.gid,
            .mode = self.mode,
            .flags = self.flags,
            .file_type = self.file_type,
            .atime = self.atime,
            .mtime = self.mtime,
            .ctime = self.ctime,
            .otime = self.otime,
        };
    }
};

pub const DirEntry = struct {
    name: []u8,
    ino: u64 = 0,
    subvol_id: u64 = 0,
    file_type: u8 = 0,
    is_subvol: bool = false,
    dir_index: u64 = 0,

    pub fn deinit(self: *DirEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }

    pub fn lessThan(_: void, a: DirEntry, b: DirEntry) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

pub const XattrMeta = struct {
    has_dos_attrib: bool = false,
    dos_attrib: u32 = 0,
    ea_size: u32 = 0,

    pub fn pack(self: XattrMeta) u64 {
        const flag_bit: u64 = if (self.has_dos_attrib) (@as(u64, 1) << 63) else 0;
        const dos_bits: u64 = (@as(u64, self.dos_attrib & 0x7FFFFFFF) << 32);
        return flag_bit | dos_bits | @as(u64, self.ea_size);
    }

    pub fn unpack(packed_val: u64) XattrMeta {
        return .{
            .has_dos_attrib = (packed_val & (@as(u64, 1) << 63)) != 0,
            .dos_attrib = @intCast((packed_val >> 32) & 0x7FFFFFFF),
            .ea_size = @truncate(packed_val),
        };
    }
};

pub const XattrEntry = struct {
    name: []u8,
    value: []u8,

    pub fn deinit(self: *XattrEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

pub fn freeXattrEntries(allocator: std.mem.Allocator, list: []XattrEntry) void {
    for (list) |*e| e.deinit(allocator);
    allocator.free(list);
}

/// Parses `user.DOSATTRIB` supporting both hexadecimal text (`"0x22"`, Samba/WinBtrfs)
/// and Samba NDR v1/v2/v3/v4 binary `xattr_DosAttrib` blobs.
pub fn parseDosAttrib(raw: []const u8) ?u32 {
    if (raw.len == 0) return null;

    // 1. Hex text format: "0x..." / "0X..." (allowing optional trailing NUL/whitespace).
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\x00");
    if (trimmed.len >= 3 and trimmed[0] == '0' and (trimmed[1] == 'x' or trimmed[1] == 'X')) {
        return std.fmt.parseInt(u32, trimmed[2..], 16) catch null;
    }

    // 2. Samba NDR binary xattr_DosAttrib: [0..2] version (u16 LE), [2..4] switch_val (u16 LE).
    if (raw.len >= 8) {
        const ver = std.mem.readInt(u16, raw[0..2], .little);
        const sw = std.mem.readInt(u16, raw[2..4], .little);
        if (ver == sw) {
            if ((ver == 3 or ver == 4) and raw.len >= 12) {
                const valid_flags = std.mem.readInt(u32, raw[4..8], .little);
                const attrib = std.mem.readInt(u32, raw[8..12], .little);
                // XATTR_DOSINFO_ATTRIB = 0x00000001
                return if ((valid_flags & 0x00000001) != 0) attrib else 0;
            }
            if (ver == 1 or ver == 2) {
                return std.mem.readInt(u32, raw[4..8], .little);
            }
        }
    }
    return null;
}

/// Formats DOS attribute flags as Samba/WinBtrfs compatible hexadecimal string `"0x..."`.
pub fn formatDosAttrib(attrs: u32, buf: *[16]u8) []const u8 {
    return std.fmt.bufPrint(buf, "0x{x}", .{attrs}) catch "0x0";
}

pub const DirEntryStat = struct {
    name: []u8,
    stat: StatInfo,
    xattr_meta: XattrMeta = .{},

    pub fn deinit(self: *DirEntryStat, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }

    pub fn lessThan(_: void, a: DirEntryStat, b: DirEntryStat) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

pub fn freeDirEntries(allocator: std.mem.Allocator, entries: []DirEntry) void {
    for (entries) |*e| e.deinit(allocator);
    allocator.free(entries);
}

pub fn freeDirEntryStats(allocator: std.mem.Allocator, entries: []DirEntryStat) void {
    for (entries) |*e| e.deinit(allocator);
    allocator.free(entries);
}

pub const SubvolInfo = struct {
    id: u64 = 0,
    parent_id: u64 = 0,
    dir_id: u64 = 0,
    name: []u8 = &.{},
    path: []u8 = &.{},
    generation: u64 = 0,
    read_only: bool = false,
    uuid: [16]u8 = @splat(0),
    parent_uuid: [16]u8 = @splat(0),
    root_bytenr: u64 = 0,
    root_level: u8 = 0,

    pub fn deinit(self: *SubvolInfo, allocator: std.mem.Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        if (self.path.len > 0) allocator.free(self.path);
    }
};

pub fn freeSubvolInfos(allocator: std.mem.Allocator, list: []SubvolInfo) void {
    for (list) |*s| s.deinit(allocator);
    allocator.free(list);
}

pub const StatFSInfo = struct {
    total_bytes: u64,
    used_bytes: u64,
    free_bytes: u64,
    sector_size: u32,
    node_size: u32,
    label: [256]u8,
    label_len: usize,
    fsid: [16]u8,
    csum_type: u16,
    generation: u64,

    pub fn labelSlice(self: *const StatFSInfo) []const u8 {
        return self.label[0..self.label_len];
    }
};

pub const VerifyReport = struct {
    tree_blocks_checked: usize = 0,
    roots_checked: usize = 0,
    files_checked: usize = 0,
    data_sectors_checked: usize = 0,
};

pub const SubvolLinkKey = struct {
    parent_subvol: u64,
    dir_id: u64,
    name: []const u8,
};

const SubvolLinkContext = struct {
    pub fn hash(_: @This(), k: SubvolLinkKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&k.parent_subvol));
        h.update(std.mem.asBytes(&k.dir_id));
        h.update(k.name);
        return h.final();
    }
    pub fn eql(_: @This(), a: SubvolLinkKey, b: SubvolLinkKey) bool {
        return a.parent_subvol == b.parent_subvol and a.dir_id == b.dir_id and std.mem.eql(u8, a.name, b.name);
    }
};

pub const ResolvedInode = struct {
    subvol_id: u64,
    ino: u64,
    name: []u8,
    item: ondisk.InodeItem,
    is_empty_subvol_stub: bool = false,

    pub fn deinit(self: *ResolvedInode, allocator: std.mem.Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        self.name = &.{};
    }
};

pub const ReadAtResult = struct {
    bytes_read: usize,
    eof: bool,
};

pub const WriteByInoResult = struct {
    written: usize,
    stat: StatInfo,
};

/// Zero-copy B-tree search hit holding a refcount on its owning BlockNode.
pub const SearchHit = struct {
    node: *btree.BlockNode,
    key: ondisk.DiskKey,
    data: []const u8,

    pub fn deinit(self: SearchHit) void {
        self.node.release();
    }
};

pub const DirCaseKey = struct {
    subvol_id: u64,
    dir_ino: u64,
};

pub const DirCaseTable = struct {
    map: std.StringHashMapUnmanaged([]u8) = .empty, // lowercase UTF-8 -> exact name

    fn deinit(self: *DirCaseTable, allocator: std.mem.Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.*);
        }
        self.map.deinit(allocator);
    }
};

pub const ResolvedCI = struct {
    path: []u8,
    stat: StatInfo,
    xattr_meta: XattrMeta = .{},
    is_empty_subvol_stub: bool = false,
    is_dir_symlink: bool = false,

    pub fn deinit(self: *ResolvedCI, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

pub const DirEntryLookup = struct {
    name: []u8,
    stat: StatInfo,
    xattr_meta: XattrMeta = .{},
    is_dir_symlink: bool = false,

    pub fn deinit(self: *DirEntryLookup, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

pub const ResolveCIError = error{ParentPathNotFound};

/// Sentinel used to stop ScanRange early without signalling an error.
pub const ScanError = error{StopScan};

/// High-performance Btrfs filesystem engine with zero-copy cached BlockNodes,
/// 16-shard Clock-LRU node cache, 8-shard compressed extent cache, resident SpaceAllocator,
/// and optional writeback coalesced batch COW commits.
pub const FS = struct {
    allocator: std.mem.Allocator,
    lock: blockdev.RwLock = .{},
    dev: blockdev.Device, // primary device (first/lowest-devid member)
    devices: std.ArrayList(DeviceSlot) = .empty,
    dev_by_id: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    all_dev_items: std.AutoHashMapUnmanaged(u64, ondisk.DevItem) = .empty,
    missing_dev_ids: std.ArrayList(u64) = .empty,
    degraded: bool = false,
    degraded_rw: bool = false,
    allow_degraded_write: bool = false,
    read_only: bool,
    read_only_atomic: std.atomic.Value(bool) = .init(false),
    disable_read_heal: bool = false,
    read_only_forced: bool = false,
    read_only_forced_atomic: std.atomic.Value(bool) = .init(false),
    /// Set ONLY when forced read-only is caused by a write/commit/rollback failure (NOT policy RO such as mounting a RO subvol).
    write_failure_forced_ro_atomic: std.atomic.Value(bool) = .init(false),
    read_only_reason_buf: [256]u8 = @splat(0),
    read_only_reason_len: usize = 0,
    sticky_write_err: ?anyerror = null,
    sticky_write_err_code: std.atomic.Value(u16) = .init(0),

    sb: ondisk.Superblock,
    chunks: chunk.ChunkMap,
    chunk_tree_uuid: [16]u8 = @splat(0),

    extent_root: ondisk.RootItem = .{},
    dev_root: ondisk.RootItem = .{},
    csum_root: ondisk.RootItem = .{},
    free_space_root: ondisk.RootItem = .{},
    has_free_space: bool = false,
    block_group_root: ondisk.RootItem = .{},
    has_block_group: bool = false,
    uuid_root: ondisk.RootItem = .{},
    has_uuid_tree: bool = false,
    raid_stripe_root: ondisk.RootItem = .{},
    has_raid_stripe: bool = false,
    quota_root: ondisk.RootItem = .{},
    has_quota_tree: bool = false,
    simple_quota_enabled: bool = false,
    quota_status: quota_ops.QgroupStatus = .{},
    qgroup_infos: std.AutoHashMapUnmanaged(u64, quota_ops.QgroupInfo) = .empty,
    qgroup_limits: std.AutoHashMapUnmanaged(u64, quota_ops.QgroupLimit) = .empty,
    default_compress: u8 = c.compress_none,
    discard_enabled: bool = false,
    is_zoned: bool = false,
    zone_size: u64 = 0,
    high_water_logical: u64 = 0,
    recovered_dirty_log: bool = false,
    healed_blocks: std.atomic.Value(u64) = .init(0),

    subvols: std.AutoHashMapUnmanaged(u64, ondisk.RootItem) = .empty,
    subvol_links: std.HashMapUnmanaged(SubvolLinkKey, u64, SubvolLinkContext, 80) = .empty,
    default_subvol: u64 = c.fs_tree_objectid,

    // Concurrent sharded Clock-LRU caches (refcounted for lock-free multi-core reads).
    node_cache: cache.ShardedNodeCache,
    comp_cache: cache.CompressedExtentCache,

    // Resident incremental SpaceAllocator (lazy-initialized on first write; zero per-tx EXTENT_TREE rescan).
    space: ?*alloc_mod.SpaceAllocator = null,
    // Preserved across pre-publish SpaceAllocator invalidation so extents still referenced by the last durable
    // superblock can NEVER be overwritten before a device sync barrier completes!
    retained_pinned_awaiting_sync: std.ArrayList(alloc_mod.PinnedSpan) = .empty,
    // Physical DEV_EXTENT stripes freed by Balance block-group removal; isolated from reallocation & TRIM
    // until a device barrier confirms the removal superblock generation is durable!
    pending_freed_dev_extents: std.ArrayList(PendingDevExtent) = .empty,

    // Superblock durability tracking (used by FS.close(), metrics.json, and generation-based pin retirement).
    last_written_sb_gen: std.atomic.Value(u64) = .init(0),
    last_synced_sb_gen: std.atomic.Value(u64) = .init(0),

    // Staged metadata COW transaction & 64-shard immutable node map (coalesces pure FS-tree metadata ops
    // in writeback mode so thousands of small-file creates/renames/xattrs share one atomic COW commit).
    staged_tx: ?*tx_mod.Tx = null,
    staged_nodes: staged_map_mod.StagedNodeMap = staged_map_mod.StagedNodeMap.empty(),
    staged_subvols: std.AutoHashMapUnmanaged(u64, ondisk.RootItem) = .empty,
    staged_ops: usize = 0,
    has_staged_tx_atomic: std.atomic.Value(bool) = .init(false),

    // Decoupled Phase-3 in-flight commit state (immutable BlockNodes visible to readers while disk barriers run outside `lock`).
    in_flight_nodes: staged_map_mod.StagedNodeMap = staged_map_mod.StagedNodeMap.empty(),
    has_in_flight_nodes_atomic: std.atomic.Value(bool) = .init(false),
    in_flight_commit_active: std.atomic.Value(bool) = .init(false),
    // True while `flushWithTrigger` owns `commit_lock` and has swapped `dirty_files -> flushing_files`
    // (including lock-free Phase-1 compression/csum precomputation before acquiring `fs.lock`).
    wb_flush_in_progress: std.atomic.Value(bool) = .init(false),

    // O(1) case-insensitive directory name cache (eliminates O(N^2) dir scans on create/lookup).
    dir_case_lock: blockdev.RwLock = .{},
    dir_case_cache: std.AutoHashMapUnmanaged(DirCaseKey, DirCaseTable) = .empty,

    // Writeback coalescing & double-buffered async pipeline layer.
    // Strict lock ordering: commit_lock -> lock -> wb_lock (never reverse!).
    commit_lock: blockdev.RwLock = .{},
    wb_lock: blockdev.RwLock = .{},
    wb_cond: blockdev.CondVar = .{},
    writeback_enabled: bool = false,
    async_writeback_enabled: bool = false,
    profile: metrics_mod.TuningProfile = .default,
    post_sb_sync: metrics_mod.PostSbSyncMode = .always,
    ads_layout: ads_mod.AdsLayout = .default,
    dirty_threshold_bytes: usize = 64 * 1024 * 1024,
    dirty_backpressure_bytes: usize = 192 * 1024 * 1024,
    flush_interval_ms: u64 = 5000,
    staged_max_ops: usize = 4096,
    staged_max_dirty_nodes: usize = 512,
    staged_max_delayed_refs: usize = 2048,
    dirty_files: std.AutoHashMapUnmanaged(wb.FileKey, wb.DirtyFile) = .empty,
    flushing_files: std.AutoHashMapUnmanaged(wb.FileKey, wb.DirtyFile) = .empty,
    wb_buf_pool: wb.WritebackBufPool = .{},
    dirty_bytes_total: usize = 0,
    flushing_bytes_total: usize = 0,
    flushing_active: bool = false,
    dirty_count_atomic: std.atomic.Value(usize) = .init(0),
    flushing_count_atomic: std.atomic.Value(usize) = .init(0),
    /// Non-zero while `setSubvolumeReadOnly(..., true)` is draining & latching a subvolume RO flag;
    /// forces `wb_lock`-only fast paths onto the `fs.lock` shared path so no write slips past the transition.
    wb_ro_subvol_transition: std.atomic.Value(u32) = .init(0),
    dirty_bytes_atomic: std.atomic.Value(u64) = .init(0),
    flushing_bytes_atomic: std.atomic.Value(u64) = .init(0),
    dirty_since_ms: std.atomic.Value(u64) = .init(0),
    bg_flusher_thread: ?std.Thread = null,
    bg_flusher_stop: std.atomic.Value(bool) = .init(false),
    bg_flusher_kick: bool = false,

    // Layer 3 zero-overhead observability
    metrics: metrics_mod.BtrfsMetrics = .{},
    event_log: ?*metrics_mod.BtrfsEventLog = null,
    maint_lock: blockdev.RwLock = .{},
    maint: ?*maint_mgr.OnlineMaintenanceManager = null,

    pub fn open(allocator: std.mem.Allocator, dev: blockdev.Device) !*FS {
        return openMulti(allocator, &.{dev}, .{});
    }

    pub fn openWithOptions(allocator: std.mem.Allocator, dev: blockdev.Device, opts: OpenOptions) !*FS {
        return openMulti(allocator, &.{dev}, opts);
    }

    /// Opens a single-device or multi-device Btrfs volume, assembling all members sharing the same FSID.
    pub fn openMulti(allocator: std.mem.Allocator, devs: []const blockdev.Device, opts: OpenOptions) !*FS {
        if (devs.len == 0) return FsError.MissingDevice;

        var slots: std.ArrayList(DeviceSlot) = .empty;
        var moved = false;
        errdefer if (!moved) slots.deinit(allocator);
        try slots.ensureTotalCapacity(allocator, devs.len);

        var best_sb: ?ondisk.Superblock = null;
        var any_ro = false;

        for (devs) |d| {
            if (d.readOnly()) any_ro = true;
            const d_sb = try readBestSuperblockWithAlloc(allocator, d);
            if (best_sb) |bsb| {
                if (!std.mem.eql(u8, &bsb.fsid, &d_sb.fsid)) return FsError.MismatchedFsid;
                for (slots.items) |existing| {
                    if (existing.devid == d_sb.dev_item.devid) return FsError.DuplicateDeviceId;
                }
                if (d_sb.generation > bsb.generation) {
                    best_sb = d_sb;
                }
            } else {
                best_sb = d_sb;
            }
            slots.appendAssumeCapacity(.{
                .devid = d_sb.dev_item.devid,
                .dev = d,
                .dev_item = d_sb.dev_item,
                .sb_gen = d_sb.generation,
            });
        }

        const sb = best_sb orelse return FsError.NoValidSuperblock;
        // Sort member devices stably by devid ascending.
        std.mem.sort(DeviceSlot, slots.items, {}, struct {
            fn lt(_: void, a: DeviceSlot, b: DeviceSlot) bool {
                return a.devid < b.devid;
            }
        }.lt);

        // Reject any unknown/unsupported IncompatFlags.
        if ((sb.incompat_flags & ~c.incompat_flags_supported) != 0) return FsError.Unsupported;
        // Fail closed: RAID5/6 cannot be combined with RAID_STRIPE_TREE (verified against Linux 6.18).
        if ((sb.incompat_flags & c.incompat_raid_stripe_tree) != 0 and (sb.incompat_flags & c.incompat_raid56) != 0) {
            return FsError.Unsupported;
        }
        if (sb.sectorsize != 4096 and sb.sectorsize != 16384 and sb.sectorsize != 65536) return FsError.Unsupported;
        if (sb.nodesize < sb.sectorsize or sb.nodesize > 65536 or (sb.nodesize & (sb.nodesize - 1)) != 0) {
            return FsError.CorruptFilesystem;
        }

        // Validate Linux 6.x Zoned Btrfs invariants.
        const zoned_ops = @import("zoned.zig");
        const incompat_zoned = (sb.incompat_flags & c.incompat_zoned) != 0;
        var zoned_devs: usize = 0;
        var detected_zone_size: u64 = 0;
        for (slots.items) |slot| {
            if (slot.dev.zonedInfo()) |zi| {
                if (zi.model == .host_managed and !incompat_zoned) return FsError.Unsupported;
                if (incompat_zoned) {
                    try zoned_ops.validateZoneSize(zi.zone_size);
                    if (detected_zone_size == 0) {
                        detected_zone_size = zi.zone_size;
                    } else if (zi.zone_size != detected_zone_size) {
                        return FsError.Unsupported;
                    }
                    zoned_devs += 1;
                }
            } else if (incompat_zoned) {
                return FsError.Unsupported;
            }
        }
        if (incompat_zoned) {
            if (zoned_devs != slots.items.len) return FsError.Unsupported;
            if ((sb.incompat_flags & c.incompat_mixed_groups) != 0) return FsError.Unsupported;
            if ((sb.incompat_flags & c.incompat_raid56) != 0) return FsError.Unsupported;
        }

        const unknown_compat_ro = sb.compat_ro_flags & ~c.compat_ro_flags_known;
        const forced_ro_compat = unknown_compat_ro != 0;
        const allow_degraded = opts.degraded or opts.degraded_rw;
        // Safety default: degraded open forces read-only unless degraded_rw is explicitly set.
        const degraded_default_ro = allow_degraded and !opts.degraded_rw;
        const effective_ro = any_ro or opts.read_only or forced_ro_compat or degraded_default_ro;
        const effective_degraded_rw = allow_degraded and opts.degraded_rw and !effective_ro;

        // Fail closed on missing member devices unless degraded mode was explicitly requested.
        if (!allow_degraded and sb.num_devices > 0 and slots.items.len < sb.num_devices) {
            return FsError.MissingDevice;
        }

        const self = try allocator.create(FS);
        errdefer allocator.destroy(self);

        var node_cache = try cache.ShardedNodeCache.init(allocator, opts.node_cache_entries);
        errdefer if (!moved) node_cache.deinit();

        var comp_cache = try cache.CompressedExtentCache.init(allocator, opts.comp_cache_bytes);
        errdefer if (!moved) comp_cache.deinit();

        const effective_bp = if (opts.dirty_backpressure_bytes > 0)
            @max(opts.dirty_backpressure_bytes, opts.dirty_threshold_bytes)
        else
            @max(opts.dirty_threshold_bytes * 3, @as(usize, 192 * 1024 * 1024));

        self.* = .{
            .allocator = allocator,
            .dev = slots.items[0].dev,
            .devices = slots,
            .degraded = allow_degraded,
            .degraded_rw = effective_degraded_rw,
            .allow_degraded_write = effective_degraded_rw,
            .read_only = effective_ro,
            .read_only_atomic = .init(effective_ro),
            // Suppress read-time mirror self-healing writes during startup tree loading BEFORE the initial SyncAll barrier!
            .disable_read_heal = true,
            .sb = sb,
            .chunks = chunk.ChunkMap.init(allocator),
            .node_cache = node_cache,
            .comp_cache = comp_cache,
            .default_compress = opts.compress,
            .discard_enabled = opts.discard and !effective_ro,
            .is_zoned = incompat_zoned,
            .zone_size = detected_zone_size,
            .writeback_enabled = opts.writeback and !effective_ro,
            .async_writeback_enabled = opts.writeback and opts.async_writeback and !effective_ro,
            .profile = opts.profile,
            .post_sb_sync = opts.post_sb_sync,
            .ads_layout = opts.ads_layout,
            .dirty_threshold_bytes = opts.dirty_threshold_bytes,
            .dirty_backpressure_bytes = effective_bp,
            .wb_buf_pool = wb.WritebackBufPool.initForBackpressure(effective_bp),
            .flush_interval_ms = opts.flush_interval_ms,
            .staged_max_ops = opts.staged_max_ops,
            .staged_max_dirty_nodes = opts.staged_max_dirty_nodes,
            .staged_max_delayed_refs = opts.staged_max_delayed_refs,
            .metrics = metrics_mod.BtrfsMetrics.init(),
            .event_log = opts.event_log,
        };
        if (opts.vhdx_open_ns > 0) {
            self.metrics.vhdx_open_ns.store(opts.vhdx_open_ns, .monotonic);
        }
        if (forced_ro_compat) {
            self.setPolicyReadOnlyFmt("unknown compat_ro_flags 0x{x}", .{unknown_compat_ro});
        }
        moved = true;
        errdefer self.deinitInner();

        for (self.devices.items, 0..) |slot, idx| {
            try self.dev_by_id.put(allocator, slot.devid, idx);
        }

        try self.chunks.loadSysChunkArray(sb.sys_chunk_array[0..sb.sys_chunk_array_size]);
        try self.validateAllChunksDegradedLocked(allow_degraded);
        const ct_t0 = metrics_mod.monotonicNs();
        try self.loadChunkTreeLocked();
        self.metrics.chunk_tree_load_ns.store(metrics_mod.elapsedNs(ct_t0), .monotonic);
        try self.validateAllChunksDegradedLocked(allow_degraded);
        if (self.missing_dev_ids.items.len > 0) {
            if (!allow_degraded) return FsError.MissingDevice;
            self.degraded = true;
        }
        if (self.degraded) {
            if (self.event_log) |log| {
                log.logDegradedMount(
                    self.read_only,
                    self.degraded_rw,
                    self.sb.num_devices,
                    self.devices.items.len,
                    self.missing_dev_ids.items,
                );
            }
        }

        const rt_t0 = metrics_mod.monotonicNs();
        try self.loadRootTreeLocked();
        self.metrics.root_tree_load_ns.store(metrics_mod.elapsedNs(rt_t0), .monotonic);

        if (self.is_zoned) {
            for (self.chunks.chunks.items) |ch| {
                if (!zoned_ops.profileSupported(ch.chunk_type, self.has_raid_stripe)) return FsError.Unsupported;
                if (ch.length % self.zone_size != 0) return FsError.CorruptFilesystem;
                for (ch.stripes) |st| {
                    if (st.offset % self.zone_size != 0) return FsError.CorruptFilesystem;
                }
                const end = ch.logical + ch.length;
                if (end > self.high_water_logical) self.high_water_logical = end;
            }
            zoned_ops.refreshActiveZones(self);
        }

        self.last_written_sb_gen.store(self.sb.generation, .release);
        self.last_synced_sb_gen.store(self.sb.generation, .release);

        // Startup crash barrier for writable mounts:
        // 1. Flush all member devices FIRST (establishing durable baseline before any write/repair/TRIM).
        // 2. Repair any lagging or corrupt superblock mirrors across all members and issue a SECOND barrier.
        // 3. Only THEN re-enable optional read-time mirror self-healing!
        if (!self.read_only) {
            try self.syncAllDevicesBarrier();
            if (try self.syncStartupSuperblockMirrorsLocked()) {
                try self.syncAllDevicesBarrier();
            }
        }
        self.disable_read_heal = opts.disable_read_heal;
        // Post-barrier startup mirror heal: if CHUNK_TREE or ROOT_TREE root had a corrupt mirror during
        // startup while disable_read_heal was held for the SyncAll barrier, evict and re-read once now.
        if (!self.read_only and !self.disable_read_heal and !self.isDegraded()) {
            self.node_cache.clear();
            if (self.readNodeExpected(self.sb.chunk_root, .{
                .level = self.sb.chunk_root_level,
                .gen = if (self.sb.chunk_root_generation != 0) self.sb.chunk_root_generation else null,
            })) |blk| blk.release() else |_| {}
            if (self.readNodeExpected(self.sb.root, .{
                .level = self.sb.root_level,
                .gen = if (self.sb.generation != 0) self.sb.generation else null,
            })) |blk| blk.release() else |_| {}
        }

        if (self.sb.log_root != 0) {
            if (!self.read_only) {
                if (subvol_ops.recoverLogTreeLocked(self)) {
                    self.recovered_dirty_log = true;
                } else |err| {
                    // Graceful read-only degradation when fsync log_root is corrupt or unreplayable.
                    self.setPolicyReadOnlyFmt("corrupt or unreplayable log_root 0x{x} ({s})", .{ self.sb.log_root, @errorName(err) });
                }
            } else if (!self.read_only_forced) {
                // Probe log_root readability even on RO opens (e.g. `inspect`) so forced-RO status is accurately surfaced.
                if (self.readNode(self.sb.log_root)) |blk| {
                    blk.release();
                } else |err| {
                    self.setPolicyReadOnlyFmt("corrupt or unreplayable log_root 0x{x} ({s})", .{ self.sb.log_root, @errorName(err) });
                }
            }
        }
        if (self.async_writeback_enabled) {
            self.startBackgroundFlusher();
        }
        return self;
    }

    pub fn startBackgroundFlusher(self: *FS) void {
        if (self.bg_flusher_thread != null or !self.writeback_enabled or self.read_only) return;
        self.bg_flusher_stop.store(false, .release);
        self.async_writeback_enabled = true;
        self.bg_flusher_thread = std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, write_ops.backgroundFlusherLoop, .{self}) catch null;
        if (self.bg_flusher_thread == null) {
            self.async_writeback_enabled = false;
        }
    }

    pub fn stopBackgroundFlusher(self: *FS) void {
        if (self.bg_flusher_thread) |th| {
            self.wb_lock.lockExclusive();
            self.bg_flusher_stop.store(true, .release);
            self.wb_cond.broadcast();
            self.wb_lock.unlockExclusive();
            th.join();
            self.bg_flusher_thread = null;
        }
    }

    pub fn setPolicyReadOnlyFmt(self: *FS, comptime fmt: []const u8, args: anytype) void {
        self.read_only = true;
        self.read_only_forced = true;
        self.read_only_atomic.store(true, .release);
        self.read_only_forced_atomic.store(true, .release);
        self.writeback_enabled = false;
        self.async_writeback_enabled = false;
        self.discard_enabled = false;
        const msg = std.fmt.bufPrint(&self.read_only_reason_buf, fmt, args) catch
            self.read_only_reason_buf[0..self.read_only_reason_buf.len];
        self.read_only_reason_len = msg.len;
        if (self.event_log) |log| {
            log.logForcedReadOnly(msg);
        }
    }

    pub fn setForcedReadOnlyFmt(self: *FS, comptime fmt: []const u8, args: anytype) void {
        self.write_failure_forced_ro_atomic.store(true, .release);
        self.setPolicyReadOnlyFmt(fmt, args);
    }

    pub inline fn isReadOnlyAtomic(self: *const FS) bool {
        return self.read_only_atomic.load(.acquire);
    }

    pub inline fn isReadOnlyForcedAtomic(self: *const FS) bool {
        return self.read_only_forced_atomic.load(.acquire);
    }

    pub inline fn hasStickyErrorAtomic(self: *const FS) ?anyerror {
        const code = self.sticky_write_err_code.load(.acquire);
        if (code == 0) return null;
        return @errorFromInt(code);
    }

    pub fn isReadOnly(self: *FS) bool {
        return self.read_only_atomic.load(.acquire);
    }

    pub fn isReadOnlyForced(self: *FS) bool {
        return self.read_only_forced_atomic.load(.acquire);
    }

    pub fn readOnlyReason(self: *const FS) []const u8 {
        return self.read_only_reason_buf[0..self.read_only_reason_len];
    }

    pub fn recordWriteErrorLocked(self: *FS, err: anyerror) void {
        const code: u16 = @intFromError(err);
        if (self.sticky_write_err_code.cmpxchgStrong(0, code, .acq_rel, .acquire) == null) {
            self.sticky_write_err = err;
            const err_name = @errorName(err);
            if (self.event_log) |log| {
                log.logStickyWriteError(err_name, err_name);
            }
            std.debug.print("btrfs: fatal writeback error recorded: {s}\n", .{err_name});
        }
    }

    pub fn checkStickyErrorLocked(self: *const FS) anyerror!void {
        if (self.hasStickyErrorAtomic()) |err| return err;
    }

    /// ZIG-WB-READONLY: Verifies sticky error state, volume writability, AND target subvolume's
    /// `root_subvol_readonly` flag BEFORE admitting any buffered writeback mutation!
    pub fn checkSubvolWritableLocked(self: *const FS, subvol_id: u64) anyerror!void {
        try self.checkStickyErrorLocked();
        if (self.isReadOnlyAtomic()) return FsError.ReadOnlyFs;
        const ri = self.getSubvolRootLocked(subvol_id) orelse return FsError.NotFound;
        if ((ri.flags & c.root_subvol_readonly) != 0) return FsError.ReadOnlyFs;
    }

    pub fn lastWriteError(self: *FS) ?anyerror {
        return self.hasStickyErrorAtomic();
    }

    pub fn getSubvolRootLocked(self: *const FS, subvol_id: u64) ?ondisk.RootItem {
        if (self.staged_subvols.get(subvol_id)) |ri| return ri;
        return self.subvols.get(subvol_id);
    }

    pub fn clearStagedStateLocked(self: *FS, destroy_tx: bool) void {
        if (destroy_tx) {
            if (self.staged_tx) |stx| {
                stx.deinit();
                self.staged_tx = null;
            }
        } else {
            self.staged_tx = null;
        }
        self.staged_nodes.deinit();
        self.staged_nodes = staged_map_mod.StagedNodeMap.empty();
        self.staged_subvols.clearRetainingCapacity();
        self.staged_ops = 0;
        self.has_staged_tx_atomic.store(false, .release);
    }

    pub fn devicePool(self: *FS) chunk.DevicePool {
        return .{
            .ctx = self,
            .getFn = lookupDeviceById,
            .read_only = self.read_only or self.disable_read_heal,
            .allow_degraded_write = self.allow_degraded_write,
            .healed_counter = &self.healed_blocks,
            .raid56_rebuilds_counter = &self.metrics.raid56_read_rebuilds,
        };
    }

    pub fn isDegraded(self: *const FS) bool {
        return self.degraded or self.missing_dev_ids.items.len > 0;
    }

    pub fn isDegradedRW(self: *const FS) bool {
        return self.degraded_rw and !self.read_only;
    }

    pub fn addDeviceSlotLocked(self: *FS, slot: DeviceSlot) !void {
        try self.devices.append(self.allocator, slot);
        std.mem.sort(DeviceSlot, self.devices.items, {}, struct {
            fn lt(_: void, a: DeviceSlot, b: DeviceSlot) bool {
                return a.devid < b.devid;
            }
        }.lt);
        self.dev_by_id.clearRetainingCapacity();
        for (self.devices.items, 0..) |s, idx| {
            try self.dev_by_id.put(self.allocator, s.devid, idx);
        }
        try self.all_dev_items.put(self.allocator, slot.devid, slot.dev_item);
        if (self.devices.items.len > 0) self.dev = self.devices.items[0].dev;
    }

    pub fn removeDeviceSlotLocked(self: *FS, devid: u64) ?DeviceSlot {
        const idx = self.dev_by_id.get(devid) orelse return null;
        const removed = self.devices.orderedRemove(idx);
        self.dev_by_id.clearRetainingCapacity();
        for (self.devices.items, 0..) |s, i| {
            self.dev_by_id.put(self.allocator, s.devid, i) catch {};
        }
        if (self.devices.items.len > 0) self.dev = self.devices.items[0].dev;
        return removed;
    }

    fn lookupDeviceById(ctx: *anyopaque, devid: u64) ?blockdev.Device {
        const self: *FS = @ptrCast(@alignCast(ctx));
        if (self.dev_by_id.get(devid)) |idx| {
            return self.devices.items[idx].dev;
        }
        return null;
    }

    pub fn getDeviceSlot(self: *FS, devid: u64) ?*DeviceSlot {
        if (self.dev_by_id.get(devid)) |idx| {
            return &self.devices.items[idx];
        }
        return null;
    }

    /// Unconditionally flushes every writable member block device (NEVER returns a no-op success
    /// when forced read-only!). Safe to invoke outside `fs.lock` because `devices` slice is immutable.
    pub fn syncAllDevicesBarrier(self: *const FS) !void {
        for (self.devices.items) |slot| {
            if (slot.dev.readOnly()) continue;
            try slot.dev.sync();
        }
    }

    pub inline fn needsDiskSync(self: *const FS) bool {
        return self.last_written_sb_gen.load(.acquire) > self.last_synced_sb_gen.load(.acquire);
    }

    pub fn retireDurablePinsLocked(self: *FS, synced_gen: u64) void {
        var prev = self.last_synced_sb_gen.load(.acquire);
        while (synced_gen > prev) {
            if (self.last_synced_sb_gen.cmpxchgWeak(prev, synced_gen, .acq_rel, .acquire)) |actual| {
                prev = actual;
            } else {
                break;
            }
        }
        if (self.space) |sp| sp.retirePinnedUpToGen(synced_gen);
        var w_ret: usize = 0;
        for (self.retained_pinned_awaiting_sync.items) |sp| {
            if (sp.gen > synced_gen) {
                self.retained_pinned_awaiting_sync.items[w_ret] = sp;
                w_ret += 1;
            }
        }
        self.retained_pinned_awaiting_sync.shrinkRetainingCapacity(w_ret);
        var w_de: usize = 0;
        var any_zoned_reset = false;
        for (self.pending_freed_dev_extents.items) |de| {
            if (de.gen > synced_gen) {
                self.pending_freed_dev_extents.items[w_de] = de;
                w_de += 1;
            } else if (self.is_zoned and !self.read_only) {
                if (self.getDeviceSlot(de.devid)) |slot| {
                    if (!slot.dev.readOnly() and slot.dev.isZoned()) {
                        var off = de.start;
                        while (off < de.end) : (off += self.zone_size) {
                            const zones = slot.dev.reportZones(self.allocator, off, 1) catch continue;
                            defer self.allocator.free(zones);
                            if (zones.len > 0 and zones[0].zone_type.isSequential()) {
                                if (zones[0].condition != .empty or zones[0].write_pointer != zones[0].start) {
                                    slot.dev.resetZone(off) catch {};
                                    _ = self.metrics.zoned_resets.fetchAdd(1, .monotonic);
                                    if (self.event_log) |ev| {
                                        ev.logZonedZoneReset(de.devid, off, off / self.zone_size, "bg_reclaim");
                                    }
                                    any_zoned_reset = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        self.pending_freed_dev_extents.shrinkRetainingCapacity(w_de);
        if (any_zoned_reset) {
            self.node_cache.clear();
            self.comp_cache.clear();
            @import("zoned.zig").refreshActiveZones(self);
        }
    }

    pub fn syncAllDevices(self: *FS) !void {
        if (self.isReadOnlyForcedAtomic()) {
            return self.hasStickyErrorAtomic() orelse FsError.ReadOnlyFs;
        }
        if (self.read_only) return;
        const written_before_sync = self.last_written_sb_gen.load(.acquire);
        try self.syncAllDevicesBarrier();
        self.retireDurablePinsLocked(written_before_sync);
    }

    pub fn healedBlocks(self: *const FS) u64 {
        return self.healed_blocks.load(.monotonic);
    }

    pub fn setWriteback(self: *FS, enabled: bool) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        self.writeback_enabled = enabled and !self.read_only;
    }

    pub fn setDefaultCompress(self: *FS, algo: u8) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        self.default_compress = algo;
    }

    pub fn hasDirtyLog(self: *FS) bool {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.sb.log_root != 0;
    }

    /// Stops background flusher, flushes all dirty writeback data & staged metadata with device sync,
    /// and propagates any flush/sync or sticky write error (MUST be checked before live-upgrade handoff!).
    /// Healthy policy read-only mounts (e.g. mounting a read-only subvolume with no write error) succeed cleanly!
    pub fn flushAndSyncForClose(self: *FS) anyerror!void {
        self.stopBackgroundFlusher();
        if (self.hasStickyErrorAtomic()) |err| return err;
        if (self.write_failure_forced_ro_atomic.load(.acquire)) {
            return FsError.ReadOnlyFs;
        }
        if (!self.isReadOnlyAtomic()) {
            try write_ops.flushWithTrigger(self, true, .unmount);
            if (self.needsDiskSync()) {
                self.commit_lock.lockExclusive();
                defer self.commit_lock.unlockExclusive();
                self.lock.lockExclusive();
                defer self.lock.unlockExclusive();
                try self.syncAllDevices();
            }
        }
        if (self.hasStickyErrorAtomic()) |err| return err;
    }

    pub fn maintenance(self: *FS) !*maint_mgr.OnlineMaintenanceManager {
        self.maint_lock.lockExclusive();
        defer self.maint_lock.unlockExclusive();
        if (self.maint) |m| return m;
        const m = try maint_mgr.OnlineMaintenanceManager.init(self.allocator, self);
        self.maint = m;
        return m;
    }

    pub fn hasActiveMaintenance(self: *FS) bool {
        self.maint_lock.lockShared();
        const m = self.maint;
        self.maint_lock.unlockShared();
        return if (m) |mgr| mgr.isRunning() else false;
    }

    pub fn close(self: *FS) void {
        // Stop and join any active online maintenance thread cleanly before stopping writeback/unmount flush.
        if (self.maint) |m| {
            m.shutdown();
        }
        self.stopBackgroundFlusher();
        if (!self.isReadOnlyAtomic() and
            (self.dirty_count_atomic.load(.acquire) > 0 or
                self.flushing_count_atomic.load(.acquire) > 0 or
                self.has_staged_tx_atomic.load(.acquire) or
                self.needsDiskSync()))
        {
            write_ops.flushWithTrigger(self, true, .unmount) catch {};
        }
        const alloc = self.allocator;
        self.deinitInner();
        alloc.destroy(self);
    }

    fn deinitInner(self: *FS) void {
        if (self.maint) |m| {
            m.deinit(self.allocator);
            self.maint = null;
        }
        self.clearStagedStateLocked(true);
        self.in_flight_nodes.deinit();
        self.in_flight_nodes = staged_map_mod.StagedNodeMap.empty();
        self.has_in_flight_nodes_atomic.store(false, .release);
        self.staged_subvols.deinit(self.allocator);
        self.clearDirtyFilesLocked();
        self.dirty_files.deinit(self.allocator);
        var fit = self.flushing_files.valueIterator();
        while (fit.next()) |df| df.deinit(self.allocator);
        self.flushing_files.deinit(self.allocator);
        self.wb_buf_pool.deinit(self.allocator);
        self.clearDirCaseCache();
        self.dir_case_cache.deinit(self.allocator);
        if (self.space) |sp| {
            sp.deinit();
            self.space = null;
        }
        self.retained_pinned_awaiting_sync.deinit(self.allocator);
        self.pending_freed_dev_extents.deinit(self.allocator);
        self.all_dev_items.deinit(self.allocator);
        self.missing_dev_ids.deinit(self.allocator);
        self.clearSubvolLinks();
        self.subvol_links.deinit(self.allocator);
        self.subvols.deinit(self.allocator);
        self.qgroup_infos.deinit(self.allocator);
        self.qgroup_limits.deinit(self.allocator);
        self.comp_cache.deinit();
        self.node_cache.deinit();
        self.chunks.deinit();
        self.dev_by_id.deinit(self.allocator);
        self.devices.deinit(self.allocator);
    }

    fn lowerAsciiBuf(src: []const u8, dst: []u8) []const u8 {
        const n = @min(src.len, dst.len);
        @import("simd_bytes.zig").lowerAscii(src[0..n], dst[0..n]);
        return dst[0..n];
    }

    fn lowerAsciiAlloc(allocator: std.mem.Allocator, src: []const u8) std.mem.Allocator.Error![]u8 {
        const out = try allocator.alloc(u8, src.len);
        @import("simd_bytes.zig").lowerAscii(src, out);
        return out;
    }

    pub fn clearDirCaseCache(self: *FS) void {
        self.dir_case_lock.lockExclusive();
        defer self.dir_case_lock.unlockExclusive();
        var it = self.dir_case_cache.valueIterator();
        while (it.next()) |tbl| tbl.deinit(self.allocator);
        self.dir_case_cache.clearRetainingCapacity();
    }

    /// Incrementally adds a newly created directory entry to DirCaseCache if that directory is cached.
    pub fn dirCaseCacheOnAddLocked(self: *FS, subvol_id: u64, dir_ino: u64, name: []const u8) void {
        self.dir_case_lock.lockExclusive();
        defer self.dir_case_lock.unlockExclusive();
        const tbl = self.dir_case_cache.getPtr(.{ .subvol_id = subvol_id, .dir_ino = dir_ino }) orelse return;
        const lower = lowerAsciiAlloc(self.allocator, name) catch return;
        const exact = self.allocator.dupe(u8, name) catch {
            self.allocator.free(lower);
            return;
        };
        const gop = tbl.map.getOrPut(self.allocator, lower) catch {
            self.allocator.free(lower);
            self.allocator.free(exact);
            return;
        };
        if (gop.found_existing) {
            self.allocator.free(lower);
            self.allocator.free(gop.value_ptr.*);
            gop.value_ptr.* = exact;
        } else {
            gop.key_ptr.* = lower;
            gop.value_ptr.* = exact;
        }
    }

    /// Incrementally removes a deleted directory entry from DirCaseCache if that directory is cached.
    pub fn dirCaseCacheOnRemoveLocked(self: *FS, subvol_id: u64, dir_ino: u64, name: []const u8) void {
        self.dir_case_lock.lockExclusive();
        defer self.dir_case_lock.unlockExclusive();
        const tbl = self.dir_case_cache.getPtr(.{ .subvol_id = subvol_id, .dir_ino = dir_ino }) orelse return;
        var stack_buf: [512]u8 = undefined;
        const lower_slice: []const u8 = if (name.len <= stack_buf.len)
            lowerAsciiBuf(name, &stack_buf)
        else
            lowerAsciiAlloc(self.allocator, name) catch return;
        defer if (name.len > stack_buf.len) self.allocator.free(lower_slice);

        if (tbl.map.get(lower_slice)) |cur| {
            if (!std.mem.eql(u8, cur, name)) return;
        } else return;
        if (tbl.map.fetchRemove(lower_slice)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
    }

    /// Looks up a case-insensitive match for `name` inside `(subvol_id, dir_ino)` using O(1) DirCaseCache.
    /// Caller holds `self.lock` (shared or exclusive).
    fn lookupCaseInsensitiveInDirLocked(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, dir_ino: u64, name: []const u8) !?[]u8 {
        var stack_buf: [512]u8 = undefined;
        const lower_slice: []const u8 = if (name.len <= stack_buf.len)
            lowerAsciiBuf(name, &stack_buf)
        else
            try lowerAsciiAlloc(allocator, name);
        defer if (name.len > stack_buf.len) allocator.free(lower_slice);

        const key: DirCaseKey = .{ .subvol_id = subvol_id, .dir_ino = dir_ino };

        // Fast path: shared cache lookup!
        {
            self.dir_case_lock.lockShared();
            defer self.dir_case_lock.unlockShared();
            if (self.dir_case_cache.getPtr(key)) |tbl| {
                if (tbl.map.get(lower_slice)) |exact| {
                    return try allocator.dupe(u8, exact);
                }
                return null;
            }
        }

        // Cache miss: build lowercase map for this directory once.
        const entries = try self.readDirByInoLocked(self.allocator, subvol_id, dir_ino);
        defer freeDirEntries(self.allocator, entries);

        var tbl: DirCaseTable = .{};
        errdefer tbl.deinit(self.allocator);
        try tbl.map.ensureTotalCapacity(self.allocator, @intCast(entries.len));
        for (entries) |e| {
            const k = try lowerAsciiAlloc(self.allocator, e.name);
            const v = self.allocator.dupe(u8, e.name) catch |err| {
                self.allocator.free(k);
                return err;
            };
            const gop = tbl.map.getOrPut(self.allocator, k) catch |err| {
                self.allocator.free(k);
                self.allocator.free(v);
                return err;
            };
            if (gop.found_existing) {
                self.allocator.free(k);
                self.allocator.free(gop.value_ptr.*);
                gop.value_ptr.* = v;
            } else {
                gop.key_ptr.* = k;
                gop.value_ptr.* = v;
            }
        }

        var matched: ?[]u8 = null;
        if (tbl.map.get(lower_slice)) |exact| {
            matched = try allocator.dupe(u8, exact);
        }
        errdefer if (matched) |m| allocator.free(m);

        self.dir_case_lock.lockExclusive();
        defer self.dir_case_lock.unlockExclusive();
        if (self.dir_case_cache.count() >= 64) {
            var it = self.dir_case_cache.valueIterator();
            while (it.next()) |old_tbl| old_tbl.deinit(self.allocator);
            self.dir_case_cache.clearRetainingCapacity();
        }
        if (try self.dir_case_cache.fetchPut(self.allocator, key, tbl)) |old| {
            var old_val = old.value;
            old_val.deinit(self.allocator);
        }
        return matched;
    }

    /// Single-lock O(1) case-insensitive path resolution for WinFsp GetSecurityByName / Open / Rename.
    /// Exact match is always tried first; falls back to cached lowercase lookup per component.
    /// Returns ResolveCIError.ParentPathNotFound if an intermediate directory is missing,
    /// or FsError.NotFound if only the final component is missing.
    pub fn resolveCaseInsensitive(self: *FS, allocator: std.mem.Allocator, p: []const u8) !ResolvedCI {
        return self.resolvePathWithCase(allocator, p, false);
    }

    /// Resolves `p` starting at `self.default_subvol`, using exact match only when `case_sensitive == true`,
    /// or exact-first + cached O(1) lowercase lookup when `case_sensitive == false`.
    pub fn resolvePathWithCase(self: *FS, allocator: std.mem.Allocator, p: []const u8, case_sensitive: bool) !ResolvedCI {
        const Dummy = struct {
            fn lookup(_: *const @This(), _: std.mem.Allocator, _: *FS, _: u64, _: u64, _: DirStamp, _: []const u8) anyerror!?[]u8 {
                return null;
            }
        };
        const d: Dummy = .{};
        return self.resolvePathWithCaseHook(allocator, p, case_sensitive, false, &d, Dummy.lookup);
    }

    /// Resolves `p` with an external bounded LRU case-folding cache hook (e.g. `WinFspDirCaseCache`).
    pub fn resolvePathWithCaseHook(
        self: *FS,
        allocator: std.mem.Allocator,
        p: []const u8,
        case_sensitive: bool,
        use_external_hook: bool,
        hook_ctx: anytype,
        comptime hook_fn: fn (@TypeOf(hook_ctx), std.mem.Allocator, *FS, u64, u64, DirStamp, []const u8) anyerror!?[]u8,
    ) !ResolvedCI {
        self.lock.lockShared();
        defer self.lock.unlockShared();

        var parts = try splitPath(allocator, p);
        defer freeSplitPath(allocator, &parts);

        var cur_subvol = self.default_subvol;
        const start_ri = self.getSubvolRootLocked(cur_subvol) orelse return FsError.NotFound;
        var cur_ino = start_ri.root_dirid;
        var cur_stub = false;

        var canonical: std.ArrayList(u8) = .empty;
        errdefer canonical.deinit(allocator);
        if (parts.items.len == 0) {
            try canonical.append(allocator, '/');
        }

        for (parts.items, 0..) |comp, i| {
            const is_last = (i + 1 == parts.items.len);
            if (cur_stub) return if (is_last) FsError.NotFound else ResolveCIError.ParentPathNotFound;

            const dir_in = try self.getInodeLocked(cur_subvol, cur_ino);
            if (!dir_in.isDir()) return FsError.NotDir;

            var exact_owned: ?[]u8 = null;
            defer if (exact_owned) |eo| allocator.free(eo);

            var di_opt = try self.lookupInDirLocked(cur_subvol, cur_ino, comp);
            var matched_comp: []const u8 = comp;
            if (di_opt == null and !case_sensitive) {
                const exact_opt = if (use_external_hook)
                    try hook_fn(hook_ctx, allocator, self, cur_subvol, cur_ino, DirStamp.fromInode(dir_in), comp)
                else blk: {
                    if (self.isDirCaseSensitiveByInoLocked(cur_subvol, cur_ino)) break :blk null;
                    break :blk try self.lookupCaseInsensitiveInDirLocked(allocator, cur_subvol, cur_ino, comp);
                };
                if (exact_opt) |exact| {
                    exact_owned = exact;
                    matched_comp = exact;
                    di_opt = try self.lookupInDirLocked(cur_subvol, cur_ino, exact);
                }
            }
            const di = di_opt orelse {
                return if (is_last) FsError.NotFound else ResolveCIError.ParentPathNotFound;
            };

            try canonical.append(allocator, '/');
            try canonical.appendSlice(allocator, matched_comp);

            if (di.location.key_type == c.root_item_key) {
                const lk: SubvolLinkKey = .{
                    .parent_subvol = cur_subvol,
                    .dir_id = cur_ino,
                    .name = matched_comp,
                };
                if (self.subvol_links.get(lk)) |link_id| {
                    if (link_id == di.location.objectid) {
                        const child_sv = self.getSubvolRootLocked(di.location.objectid) orelse return FsError.NotFound;
                        cur_subvol = di.location.objectid;
                        cur_ino = child_sv.root_dirid;
                        cur_stub = false;
                    } else {
                        cur_ino = c.empty_subvol_dir_objectid;
                        cur_stub = true;
                    }
                } else {
                    cur_ino = c.empty_subvol_dir_objectid;
                    cur_stub = true;
                }
            } else if (di.location.objectid == c.empty_subvol_dir_objectid) {
                cur_ino = c.empty_subvol_dir_objectid;
                cur_stub = true;
            } else {
                cur_ino = di.location.objectid;
                cur_stub = false;
            }
        }

        var in = try self.getInodeLocked(cur_subvol, cur_ino);
        if (!cur_stub) self.applyDirtyToInodeLocked(cur_subvol, cur_ino, &in);
        const xmeta = self.queryXattrMetaByInoLocked(cur_subvol, cur_ino, cur_stub);
        const canon_path = try canonical.toOwnedSlice(allocator);
        errdefer allocator.free(canon_path);
        const is_dir_sym = if (!cur_stub and in.isSymlink())
            self.isSymlinkDirLocked(cur_subvol, cur_ino, in, xmeta, canon_path, 0)
        else
            false;
        return .{
            .path = canon_path,
            .stat = statInfoFromInode(cur_subvol, cur_ino, in),
            .xattr_meta = xmeta,
            .is_empty_subvol_stub = cur_stub,
            .is_dir_symlink = is_dir_sym,
        };
    }

    /// Configures `self.default_subvol` for a `-subvol <id|path>` mount without modifying disk.
    /// Automatically inherits read-only protection when the target subvolume carries `root_subvol_readonly`.
    pub fn setMountSubvol(self: *FS, id_or_path: []const u8) !u64 {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();

        const trimmed = std.mem.trim(u8, id_or_path, " \t\r\n");
        if (trimmed.len == 0) return FsError.InvalidPath;

        var target_id: u64 = 0;
        if (std.fmt.parseInt(u64, trimmed, 10)) |id| {
            if (!self.subvols.contains(id)) return FsError.NotFound;
            target_id = id;
        } else |_| {
            var r = try self.resolvePathLocked(self.allocator, c.fs_tree_objectid, trimmed);
            defer r.deinit(self.allocator);
            if (r.is_empty_subvol_stub) return FsError.InvalidPath;
            const ri = self.getSubvolRootLocked(r.subvol_id) orelse return FsError.NotFound;
            if (r.ino != ri.root_dirid) return FsError.InvalidPath;
            target_id = r.subvol_id;
        }
        self.default_subvol = target_id;
        self.clearDirCaseCache();

        if (self.getSubvolRootLocked(target_id)) |ri| {
            if ((ri.flags & c.root_subvol_readonly) != 0 and !self.read_only) {
                self.setPolicyReadOnlyFmt("mounted subvolume {d} is read-only", .{target_id});
            }
        }
        return target_id;
    }

    /// O(1) single-entry directory lookup for WinFsp `GetDirInfoByName` (slot 24).
    pub fn lookupDirEntryByName(
        self: *FS,
        allocator: std.mem.Allocator,
        subvol_id: u64,
        dir_ino: u64,
        dir_path: []const u8,
        is_stub: bool,
        name: []const u8,
        case_sensitive: bool,
    ) !DirEntryLookup {
        const Dummy = struct {
            fn lookup(_: *const @This(), _: std.mem.Allocator, _: *FS, _: u64, _: u64, _: DirStamp, _: []const u8) anyerror!?[]u8 {
                return null;
            }
        };
        const d: Dummy = .{};
        return self.lookupDirEntryByNameWithHook(allocator, subvol_id, dir_ino, dir_path, is_stub, name, case_sensitive, false, &d, Dummy.lookup);
    }

    pub fn lookupDirEntryByNameWithHook(
        self: *FS,
        allocator: std.mem.Allocator,
        subvol_id: u64,
        dir_ino: u64,
        dir_path: []const u8,
        is_stub: bool,
        name: []const u8,
        case_sensitive: bool,
        use_external_hook: bool,
        hook_ctx: anytype,
        comptime hook_fn: fn (@TypeOf(hook_ctx), std.mem.Allocator, *FS, u64, u64, DirStamp, []const u8) anyerror!?[]u8,
    ) !DirEntryLookup {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        if (is_stub) return FsError.NotFound;

        var exact_owned: ?[]u8 = null;
        defer if (exact_owned) |eo| allocator.free(eo);

        var di_opt = try self.lookupInDirLocked(subvol_id, dir_ino, name);
        var matched: []const u8 = name;
        if (di_opt == null and !case_sensitive) {
            const exact_opt = if (use_external_hook) blk: {
                const dir_in = self.getInodeLocked(subvol_id, dir_ino) catch break :blk null;
                break :blk try hook_fn(hook_ctx, allocator, self, subvol_id, dir_ino, DirStamp.fromInode(dir_in), name);
            } else blk: {
                if (self.isDirCaseSensitiveByInoLocked(subvol_id, dir_ino)) break :blk null;
                break :blk try self.lookupCaseInsensitiveInDirLocked(allocator, subvol_id, dir_ino, name);
            };
            if (exact_opt) |exact| {
                exact_owned = exact;
                matched = exact;
                di_opt = try self.lookupInDirLocked(subvol_id, dir_ino, exact);
            }
        }
        const di = di_opt orelse return FsError.NotFound;

        var child_sv = subvol_id;
        var child_ino = di.location.objectid;
        var child_stub = false;
        if (di.location.key_type == c.root_item_key) {
            const lk: SubvolLinkKey = .{ .parent_subvol = subvol_id, .dir_id = dir_ino, .name = matched };
            if (self.subvol_links.get(lk)) |link_id| {
                if (link_id == di.location.objectid) {
                    const sv = self.getSubvolRootLocked(di.location.objectid) orelse return FsError.NotFound;
                    child_sv = di.location.objectid;
                    child_ino = sv.root_dirid;
                } else {
                    child_ino = c.empty_subvol_dir_objectid;
                    child_stub = true;
                }
            } else {
                child_ino = c.empty_subvol_dir_objectid;
                child_stub = true;
            }
        } else if (di.location.objectid == c.empty_subvol_dir_objectid) {
            child_stub = true;
        }

        var in = try self.getInodeLocked(child_sv, child_ino);
        if (!child_stub) self.applyDirtyToInodeLocked(child_sv, child_ino, &in);
        const xmeta = self.queryXattrMetaByInoLocked(child_sv, child_ino, child_stub);
        const is_dir_sym = if (!child_stub and in.isSymlink()) blk: {
            const full_p = if (std.mem.eql(u8, dir_path, "/"))
                std.fmt.allocPrint(allocator, "/{s}", .{matched}) catch break :blk false
            else
                std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, matched }) catch break :blk false;
            defer allocator.free(full_p);
            break :blk self.isSymlinkDirLocked(child_sv, child_ino, in, xmeta, full_p, 0);
        } else false;

        return .{
            .name = try allocator.dupe(u8, matched),
            .stat = statInfoFromInode(child_sv, child_ino, in),
            .xattr_meta = xmeta,
            .is_dir_symlink = is_dir_sym,
        };
    }

    pub fn readLinkByIno(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, ino: u64) ![]u8 {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var in = try self.getInodeLocked(subvol_id, ino);
        self.applyDirtyToInodeLocked(subvol_id, ino, &in);
        if (!in.isSymlink()) return FsError.NotSymlink;
        if (in.size == 0) return try allocator.alloc(u8, 0);
        const buf = try allocator.alloc(u8, @intCast(in.size));
        errdefer allocator.free(buf);
        const res = try self.readInodeDataLocked(subvol_id, ino, in, buf, 0);
        if (res.bytes_read < buf.len) {
            return allocator.realloc(buf, res.bytes_read) catch buf[0..res.bytes_read];
        }
        return buf;
    }

    /// Determines whether a symlink inode should expose `FILE_ATTRIBUTE_DIRECTORY` on Windows:
    /// checks `user.DOSATTRIB` DIRECTORY bit (0x10) first (set by Windows `mklink /D`), then falls back
    /// to safely resolving the symlink target up to 8 hops (covers Linux `ln -s dir link`).
    pub fn isSymlinkDirLocked(
        self: *FS,
        subvol_id: u64,
        ino: u64,
        inode: ondisk.InodeItem,
        xmeta: XattrMeta,
        link_path: []const u8,
        depth: usize,
    ) bool {
        if (xmeta.has_dos_attrib and (xmeta.dos_attrib & 0x10) != 0) return true;
        if (depth >= 8 or inode.size == 0 or inode.size > 4096) return false;

        const target = self.allocator.alloc(u8, @intCast(inode.size)) catch return false;
        defer self.allocator.free(target);
        const res = self.readInodeDataLocked(subvol_id, ino, inode, target, 0) catch return false;
        const t_slice = target[0..res.bytes_read];
        if (t_slice.len == 0) return false;

        const resolved_path = if (t_slice[0] == '/')
            self.allocator.dupe(u8, t_slice) catch return false
        else blk: {
            const parent = if (std.mem.lastIndexOfScalar(u8, link_path, '/')) |idx|
                (if (idx == 0) "/" else link_path[0..idx])
            else
                "/";
            break :blk (if (std.mem.eql(u8, parent, "/"))
                std.fmt.allocPrint(self.allocator, "/{s}", .{t_slice})
            else
                std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ parent, t_slice })) catch return false;
        };
        defer self.allocator.free(resolved_path);

        var r = self.resolvePathLocked(self.allocator, self.default_subvol, resolved_path) catch return false;
        defer r.deinit(self.allocator);
        if (r.item.isDir()) return true;
        if (r.item.isSymlink()) {
            const next_meta = self.queryXattrMetaByInoLocked(r.subvol_id, r.ino, r.is_empty_subvol_stub);
            return self.isSymlinkDirLocked(r.subvol_id, r.ino, r.item, next_meta, resolved_path, depth + 1);
        }
        return false;
    }

    pub fn isSymlinkDirByIno(self: *FS, subvol_id: u64, ino: u64, link_path: []const u8) bool {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        const in = self.getInodeLocked(subvol_id, ino) catch return false;
        if (!in.isSymlink()) return false;
        const xmeta = self.queryXattrMetaByInoLocked(subvol_id, ino, false);
        return self.isSymlinkDirLocked(subvol_id, ino, in, xmeta, link_path, 0);
    }

    pub fn ensureSpaceAllocatorLocked(self: *FS) !*alloc_mod.SpaceAllocator {
        if (self.space) |sp| return sp;
        const sp = try alloc_mod.SpaceAllocator.init(self.allocator, self);
        errdefer sp.deinit();
        if (self.retained_pinned_awaiting_sync.items.len > 0) {
            sp.importPinnedAwaitingSync(self.retained_pinned_awaiting_sync.items) catch |err| {
                // Fail-closed if an in-flight decoupled commit is active (provisional sb.generation is NOT durable!).
                if (self.in_flight_commit_active.load(.acquire)) {
                    self.setForcedReadOnlyFmt("unable to preserve pinned_awaiting_sync during in-flight commit ({s})", .{@errorName(err)});
                    self.recordWriteErrorLocked(err);
                    return err;
                }
                // Capture ONLY already-written superblock generation BEFORE syncing (NEVER use provisional sb.generation!).
                const written_before_sync = self.last_written_sb_gen.load(.acquire);
                self.syncAllDevicesBarrier() catch |sync_err| {
                    self.setForcedReadOnlyFmt("unable to preserve pinned_awaiting_sync ({s}/{s})", .{
                        @errorName(err), @errorName(sync_err),
                    });
                    self.recordWriteErrorLocked(sync_err);
                    return sync_err;
                };
                self.retireDurablePinsLocked(written_before_sync);
                sp.retirePinnedUpToGen(written_before_sync);
                if (self.retained_pinned_awaiting_sync.items.len > 0) {
                    // Any remaining pins belong to a generation > written_before_sync -> fail closed!
                    self.setForcedReadOnlyFmt("unretired pins remain after barrier at gen {d}", .{written_before_sync});
                    self.recordWriteErrorLocked(err);
                    return err;
                }
            };
        }
        self.space = sp;
        return sp;
    }

    pub fn invalidateSpaceAllocatorLocked(self: *FS) void {
        if (self.space) |sp| {
            if (sp.hasPinnedAwaitingSync()) {
                // CRITICAL (ZIG-TX-ORDER): NEVER drop `pinned_awaiting_sync` when rolling back a pre-publish
                // transaction! Export exact per-BG spans without cross-BG merging; if export OOMs while an
                // in-flight commit is active, fail-closed immediately (never retire pins for an unfinished publish!).
                sp.exportPinnedAwaitingSyncInto(self.allocator, &self.retained_pinned_awaiting_sync) catch |err| {
                    if (self.in_flight_commit_active.load(.acquire)) {
                        self.setForcedReadOnlyFmt("failed to export pinned_awaiting_sync during in-flight commit ({s})", .{@errorName(err)});
                        self.recordWriteErrorLocked(err);
                    } else {
                        const written_before_sync = self.last_written_sb_gen.load(.acquire);
                        self.syncAllDevicesBarrier() catch |sync_err| {
                            self.setForcedReadOnlyFmt("failed to preserve pinned_awaiting_sync on rollback ({s}/{s})", .{
                                @errorName(err), @errorName(sync_err),
                            });
                            self.recordWriteErrorLocked(sync_err);
                        };
                        if (!self.isReadOnlyForcedAtomic()) {
                            self.retireDurablePinsLocked(written_before_sync);
                            if (sp.hasPinnedAwaitingSync() or self.retained_pinned_awaiting_sync.items.len > 0) {
                                self.setForcedReadOnlyFmt("unretired pins remain after rollback barrier at gen {d}", .{written_before_sync});
                                self.recordWriteErrorLocked(err);
                            }
                        }
                    }
                };
            }
            sp.deinit();
            self.space = null;
        }
    }

    pub fn clearDirtyFilesLocked(self: *FS) void {
        self.wb_lock.lockExclusive();
        defer self.wb_lock.unlockExclusive();
        self.clearDirtyFilesWbLocked();
    }

    pub fn clearDirtyFilesWbLocked(self: *FS) void {
        var it = self.dirty_files.valueIterator();
        while (it.next()) |df| df.deinit(self.allocator);
        self.dirty_files.clearRetainingCapacity();
        self.dirty_bytes_total = 0;
        self.dirty_bytes_atomic.store(0, .release);
        self.dirty_count_atomic.store(0, .release);
        self.dirty_since_ms.store(0, .release);
    }

    pub fn dropDirtyFileLocked(self: *FS, subvol_id: u64, ino: u64) void {
        self.wb_lock.lockExclusive();
        defer self.wb_lock.unlockExclusive();
        if (self.dirty_files.fetchRemove(.{ .subvol_id = subvol_id, .ino = ino })) |kv| {
            var df = kv.value;
            self.dirty_bytes_total -|= df.buffered_bytes;
            df.deinit(self.allocator);
            const cnt = self.dirty_files.count();
            self.dirty_bytes_atomic.store(self.dirty_bytes_total, .release);
            self.dirty_count_atomic.store(cnt, .release);
            if (cnt == 0) self.dirty_since_ms.store(0, .release);
        }
    }

    pub fn applyDirtyDeltaWbLocked(self: *FS, delta: isize) void {
        if (delta > 0) {
            self.dirty_bytes_total += @intCast(delta);
        } else if (delta < 0) {
            self.dirty_bytes_total -|= @intCast(-delta);
        }
        const cnt = self.dirty_files.count();
        self.dirty_bytes_atomic.store(self.dirty_bytes_total, .release);
        self.dirty_count_atomic.store(cnt, .release);
        if (cnt > 0 and self.dirty_since_ms.load(.acquire) == 0) {
            self.dirty_since_ms.store(ondisk.monotonicMillis(), .release);
        }
    }

    pub fn applyDirtyDeltaLocked(self: *FS, delta: isize) void {
        self.applyDirtyDeltaWbLocked(delta);
    }

    /// Overlays `dirty > flushing > disk` metadata onto `inode` (acquires only `wb_lock` briefly).
    pub fn applyDirtyToInodeLocked(self: *FS, subvol_id: u64, ino: u64, inode: *ondisk.InodeItem) void {
        if (self.dirty_count_atomic.load(.acquire) == 0 and self.flushing_count_atomic.load(.acquire) == 0) {
            return;
        }
        self.wb_lock.lockShared();
        defer self.wb_lock.unlockShared();
        const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
        if (self.flushing_files.getPtr(key)) |fl| {
            inode.size = fl.virtual_size;
            if (fl.atime) |at| inode.atime = at;
            if (fl.mtime) |mt| inode.mtime = mt;
            if (fl.ctime) |ct| inode.ctime = ct;
            if (fl.perm) |p| inode.mode = (inode.mode & c.mode_type_mask) | (p & 0o7777);
        }
        if (self.dirty_files.getPtr(key)) |df| {
            inode.size = df.virtual_size;
            if (df.atime) |at| inode.atime = at;
            if (df.mtime) |mt| inode.mtime = mt;
            if (df.ctime) |ct| inode.ctime = ct;
            if (df.perm) |p| inode.mode = (inode.mode & c.mode_type_mask) | (p & 0o7777);
        }
    }

    pub fn currentDirtyBytes(self: *const FS) u64 {
        return self.dirty_bytes_atomic.load(.monotonic);
    }

    pub fn currentFlushingBytes(self: *const FS) u64 {
        return self.flushing_bytes_atomic.load(.monotonic);
    }

    /// Reads DirStamp for `(subvol_id, dir_ino)` under shared lock (used by WinFspDirCaseCache).
    pub fn getDirStampByIno(self: *FS, subvol_id: u64, dir_ino: u64) !DirStamp {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        const in = try self.getInodeLocked(subvol_id, dir_ino);
        return DirStamp.fromInode(in);
    }

    pub const DirStampIdentity = struct {
        subvol_id: u64,
        dir_ino: u64,
        stamp: DirStamp,
    };

    /// Resolves exact directory path and returns its `(subvol_id, dir_ino, DirStamp)` under one shared lock.
    pub fn getDirStampByPath(self: *FS, allocator: std.mem.Allocator, dir_path: []const u8) !DirStampIdentity {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var r = try self.resolvePathLocked(allocator, self.default_subvol, dir_path);
        defer r.deinit(allocator);
        return .{
            .subvol_id = r.subvol_id,
            .dir_ino = r.ino,
            .stamp = DirStamp.fromInode(r.item),
        };
    }

    /// Scans all entry names inside `(subvol_id, dir_ino)` under shared lock (used on DirCaseCache miss).
    pub fn readDirNamesByIno(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, dir_ino: u64) ![][]u8 {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        const entries = try self.readDirByInoLocked(allocator, subvol_id, dir_ino);
        defer freeDirEntries(allocator, entries);
        var names = try allocator.alloc([]u8, entries.len);
        var filled: usize = 0;
        errdefer {
            for (0..filled) |i| allocator.free(names[i]);
            allocator.free(names);
        }
        for (entries, 0..) |e, i| {
            names[i] = try allocator.dupe(u8, e.name);
            filled += 1;
        }
        return names;
    }

    pub fn buildMetricsSnapshotInput(
        self: *FS,
        vhdx_open_ns_override: u64,
        vhdx_agg: ?metrics_mod.VhdxAggregateMetrics,
        winfsp_metrics: ?*const metrics_mod.WinFspMetrics,
        file_info_timeout_ms: ?u32,
        dir_case_cache_max_dirs: usize,
        dir_case_cache_max_entries: usize,
        live_upgrade_active: bool,
        enable_streams: bool,
    ) metrics_mod.SnapshotInput {
        self.lock.lockShared();
        const gen = self.sb.generation;
        const csum_type = self.sb.csum_type;
        const comp_algo = self.default_compress;
        var pin_bytes: u64 = 0;
        if (self.space) |sp| {
            pin_bytes = sp.pendingPinBytes();
        } else {
            for (self.retained_pinned_awaiting_sync.items) |sp| pin_bytes += sp.end -| sp.start;
        }
        self.lock.unlockShared();

        return .{
            .generation = gen,
            .last_written_sb_gen = self.last_written_sb_gen.load(.acquire),
            .last_synced_sb_gen = self.last_synced_sb_gen.load(.acquire),
            .pending_pin_bytes = pin_bytes,
            .dirty_bytes_current = self.currentDirtyBytes(),
            .flushing_bytes_current = self.currentFlushingBytes(),
            .btrfs_metrics = &self.metrics,
            .node_cache = .{
                .hits = self.node_cache.hits(),
                .misses = self.node_cache.misses(),
                .evictions = self.node_cache.evictions(),
                .capacity = self.node_cache.capacity(),
            },
            .config = .{
                .profile = self.profile,
                .post_sb_sync = self.post_sb_sync,
                .effective_vhdx_log = if (vhdx_agg) |va| va.effective_vhdx_log else false,
                .compression = comp_algo,
                .csum_type = csum_type,
                .dirty_threshold_bytes = self.dirty_threshold_bytes,
                .backpressure_bytes = self.dirty_backpressure_bytes,
                .flush_interval_ms = if (self.writeback_enabled and self.flush_interval_ms > 0) @as(i64, @intCast(self.flush_interval_ms)) else -1,
                .node_cache_capacity = self.node_cache.capacity(),
                .comp_cache_bytes = self.comp_cache.shards[0].max_bytes * cache.CompressedExtentCache.num_shards,
                .staged_max_ops = self.staged_max_ops,
                .staged_max_dirty_nodes = self.staged_max_dirty_nodes,
                .staged_max_delayed_refs = self.staged_max_delayed_refs,
                .file_info_timeout_ms = file_info_timeout_ms,
                .dir_case_cache_max_dirs = dir_case_cache_max_dirs,
                .dir_case_cache_max_entries = dir_case_cache_max_entries,
                .live_upgrade_active = live_upgrade_active,
                .enable_streams = enable_streams,
            },
            .vhdx_open_ns_override = vhdx_open_ns_override,
            .vhdx = vhdx_agg,
            .winfsp = winfsp_metrics,
            .zoned_enabled = self.is_zoned,
            .zone_size = self.zone_size,
        };
    }

    /// Reclaims any completely empty, unpinned, already-written SWR Block Groups (removing their chunk
    /// and triggering crash-safe ResetZone in `retireDurablePinsLocked`). Caller must hold `commit_lock`
    /// and `lock` exclusively with no active `staged_tx`.
    pub fn reclaimEmptyZonedBgsLocked(self: *FS) !usize {
        if (!self.is_zoned or self.read_only or self.staged_tx != null) return 0;
        const sp = self.space orelse return 0;
        if (self.last_written_sb_gen.load(.acquire) > self.last_synced_sb_gen.load(.acquire)) return 0;

        var sys_cnt: usize = 0;
        var meta_cnt: usize = 0;
        for (sp.groups.items) |bg| {
            if ((bg.item.flags & c.block_group_system) != 0) sys_cnt += 1;
            if ((bg.item.flags & c.block_group_metadata) != 0) meta_cnt += 1;
        }

        const EmptyBg = struct { start: u64, len: u64 };
        var empties: std.ArrayList(EmptyBg) = .empty;
        defer empties.deinit(self.allocator);

        for (sp.groups.items) |bg| {
            if (!bg.is_sequential or bg.ro_relocating) continue;
            if (bg.item.used != 0 or bg.alloc_offset == 0) continue;
            if (bg.allocated.items.len != 0 or bg.hasAnyPins()) continue;
            if ((bg.item.flags & c.block_group_system) != 0) {
                if (sys_cnt <= 1) continue;
                sys_cnt -= 1;
            }
            if ((bg.item.flags & c.block_group_metadata) != 0) {
                if (meta_cnt <= 1) continue;
                meta_cnt -= 1;
            }
            try empties.append(self.allocator, .{ .start = bg.item.start, .len = bg.item.length });
        }
        if (empties.items.len == 0) return 0;

        var reclaimed: usize = 0;
        for (empties.items) |eb| {
            const cur_sp = self.space orelse break;
            const bg = cur_sp.findBg(eb.start) orelse continue;
            if (bg.item.used != 0 or bg.allocated.items.len != 0 or bg.hasAnyPins()) continue;

            const rtx = try tx_mod.Tx.begin(self);
            defer rtx.deinit();
            try rtx.removeEmptyBlockGroupTx(eb.start, eb.len);
            try rtx.commitLocked(.durable);
            reclaimed += 1;
        }
        return reclaimed;
    }

    fn clearSubvolLinks(self: *FS) void {
        var it = self.subvol_links.keyIterator();
        while (it.next()) |k| {
            self.allocator.free(k.name);
        }
        self.subvol_links.clearRetainingCapacity();
    }

    pub fn putSubvolLinkLocked(self: *FS, parent_subvol: u64, dir_id: u64, name: []const u8, child_subvol: u64) std.mem.Allocator.Error!void {
        const dup = try self.allocator.dupe(u8, name);
        const lk: SubvolLinkKey = .{ .parent_subvol = parent_subvol, .dir_id = dir_id, .name = dup };
        const gop = self.subvol_links.getOrPut(self.allocator, lk) catch |err| {
            self.allocator.free(dup);
            return err;
        };
        if (gop.found_existing) {
            self.allocator.free(dup);
        } else {
            gop.key_ptr.* = lk;
        }
        gop.value_ptr.* = child_subvol;
    }

    /// No-fail subvol link insertion using pre-reserved capacity and caller-owned `name_dup` (allocated on `self.allocator`).
    pub fn putSubvolLinkAssumeCapacityLocked(self: *FS, parent_subvol: u64, dir_id: u64, name_dup: []u8, child_subvol: u64) void {
        const lk: SubvolLinkKey = .{ .parent_subvol = parent_subvol, .dir_id = dir_id, .name = name_dup };
        const gop = self.subvol_links.getOrPutAssumeCapacity(lk);
        if (gop.found_existing) {
            self.allocator.free(name_dup);
        } else {
            gop.key_ptr.* = lk;
        }
        gop.value_ptr.* = child_subvol;
    }

    pub fn removeSubvolLinkLocked(self: *FS, parent_subvol: u64, dir_id: u64, name: []const u8) void {
        const lk: SubvolLinkKey = .{ .parent_subvol = parent_subvol, .dir_id = dir_id, .name = name };
        if (self.subvol_links.fetchRemove(lk)) |old| {
            self.allocator.free(old.key.name);
        }
    }

    pub fn superblock(self: *FS) ondisk.Superblock {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.sb;
    }

    pub fn defaultSubvolId(self: *FS) u64 {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.default_subvol;
    }

    pub fn chunksCopy(self: *FS, allocator: std.mem.Allocator) std.mem.Allocator.Error![]ondisk.ChunkItem {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        const out = try allocator.alloc(ondisk.ChunkItem, self.chunks.chunks.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |*ch| ch.deinit(allocator);
            allocator.free(out);
        }
        for (self.chunks.chunks.items, 0..) |ch, i| {
            out[i] = try ch.clone(allocator);
            built += 1;
        }
        return out;
    }

    /// Single-pass CHUNK_TREE loader: loads both DEV_ITEM and CHUNK_ITEM records in one traversal.
    pub fn loadChunkTreeLocked(self: *FS) !void {
        const chunk_exp: btree.NodeExpectation = .{
            .level = self.sb.chunk_root_level,
            .gen = if (self.sb.chunk_root_generation != 0) self.sb.chunk_root_generation else null,
        };
        const root_node = try self.readNodeExpected(self.sb.chunk_root, chunk_exp);
        defer root_node.release();
        self.chunk_tree_uuid = root_node.header.chunk_tree_uuid;

        const min_key: ondisk.DiskKey = .{ .objectid = c.dev_items_objectid, .key_type = 0, .offset = 0 };
        const max_key: ondisk.DiskKey = .{ .objectid = c.first_chunk_tree_objectid, .key_type = c.chunk_item_key, .offset = std.math.maxInt(u64) };

        self.all_dev_items.clearRetainingCapacity();
        self.missing_dev_ids.clearRetainingCapacity();

        const Ctx = struct {
            fs: *FS,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.objectid == c.dev_items_objectid and item.key.key_type == c.dev_item_key) {
                    const di = try ondisk.DevItem.parse(item.data);
                    try ctx.fs.all_dev_items.put(ctx.fs.allocator, di.devid, di);
                    if (ctx.fs.getDeviceSlot(di.devid)) |slot| {
                        slot.dev_item = di;
                    } else {
                        try ctx.fs.missing_dev_ids.append(ctx.fs.allocator, di.devid);
                    }
                } else if (item.key.objectid == c.first_chunk_tree_objectid and item.key.key_type == c.chunk_item_key) {
                    const parsed = try ondisk.ChunkItem.parse(ctx.fs.allocator, item.key.offset, item.data);
                    try ctx.fs.chunks.addOwned(parsed.item);
                }
            }
        };
        var ctx: Ctx = .{ .fs = self };
        try self.scanRange(self.sb.chunk_root, min_key, max_key, &ctx, Ctx.onItem);
        for (self.devices.items) |slot| {
            if (!self.all_dev_items.contains(slot.devid)) {
                try self.all_dev_items.put(self.allocator, slot.devid, slot.dev_item);
            }
        }
        std.mem.sort(u64, self.missing_dev_ids.items, {}, std.sort.asc(u64));
    }

    pub fn validateAllChunksDegradedLocked(self: *FS, allow_degraded: bool) !void {
        const pool = self.devicePool();
        for (self.chunks.chunks.items) |ch| {
            if (!chunk.ChunkMap.validateChunkDegraded(ch, pool)) {
                return FsError.MissingDevice;
            }
            if ((self.sb.incompat_flags & c.incompat_raid_stripe_tree) != 0 and raid56.isRaid56Profile(ch.chunk_type)) {
                return FsError.Unsupported;
            }
            for (ch.stripes) |s| {
                if (pool.get(s.devid) == null) {
                    if (!allow_degraded) return FsError.MissingDevice;
                    var exists = false;
                    for (self.missing_dev_ids.items) |m| {
                        if (m == s.devid) {
                            exists = true;
                            break;
                        }
                    }
                    if (!exists) try self.missing_dev_ids.append(self.allocator, s.devid);
                }
            }
        }
        std.mem.sort(u64, self.missing_dev_ids.items, {}, std.sort.asc(u64));
    }

    /// Detects existing Btrfs, common filesystem, or partition-table signatures on a candidate device.
    pub fn detectExistingFilesystemSignature(dev: blockdev.Device) ?[]const u8 {
        const dev_size = dev.size();
        var magic_buf: [8]u8 = undefined;
        for (c.superblock_offsets) |sb_off| {
            if (sb_off + 0x48 <= dev_size) {
                if (dev.readAt(&magic_buf, sb_off + 0x40)) |_| {
                    if (std.mem.eql(u8, &magic_buf, &c.superblock_magic)) {
                        return "Btrfs superblock";
                    }
                } else |_| {}
            }
        }
        if (dev_size >= 512) {
            var buf: [8192]u8 = undefined;
            const probe_len: usize = @intCast(@min(@as(u64, buf.len), dev_size));
            if (dev.readAt(buf[0..probe_len], 0)) |_| {
                if (std.mem.eql(u8, buf[0..4], "XFSB")) return "XFS filesystem";
                if (std.mem.eql(u8, buf[3..11], "NTFS    ")) return "NTFS filesystem";
                if (std.mem.eql(u8, buf[3..11], "EXFAT   ")) return "exFAT filesystem";
                if (probe_len >= 0x52 + 8 and std.mem.eql(u8, buf[0x52 .. 0x52 + 8], "FAT32   ")) return "FAT32 filesystem";
                if (probe_len >= 0x36 + 5 and (std.mem.eql(u8, buf[0x36 .. 0x36 + 5], "FAT16") or std.mem.eql(u8, buf[0x36 .. 0x36 + 5], "FAT12"))) return "FAT filesystem";
                if (probe_len >= 0x43a and std.mem.readInt(u16, buf[0x438..0x43a], .little) == 0xEF53) return "ext2/3/4 filesystem";
                if (probe_len >= 0x208 and std.mem.eql(u8, buf[0x200..0x208], "EFI PART")) return "GPT partition table";
                if (probe_len >= 0x1008 and std.mem.eql(u8, buf[0x1000..0x1008], "EFI PART")) return "GPT partition table (4K)";
                if (buf[510] == 0x55 and buf[511] == 0xAA) {
                    for (0..4) |p| {
                        if (buf[446 + p * 16 + 4] != 0) return "MBR partition table";
                    }
                }
            } else |_| {}
        }
        return null;
    }

    pub fn wipeSuperblocks(dev: blockdev.Device) !bool {
        if (dev.readOnly()) return false;
        const zeros: [c.superblock_size]u8 = @splat(0);
        const dev_size = dev.size();
        var wiped = false;
        for (c.superblock_offsets) |sb_off| {
            if (sb_off + c.superblock_size > dev_size) continue;
            _ = try dev.writeAt(&zeros, sb_off);
            wiped = true;
        }
        if (wiped) try dev.sync();
        return wiped;
    }

    pub fn wipeSuperblocksAbove(dev: blockdev.Device, limit_bytes: u64) !void {
        if (dev.readOnly()) return;
        const zeros: [c.superblock_size]u8 = @splat(0);
        const dev_size = dev.size();
        var wiped = false;
        for (c.superblock_offsets) |sb_off| {
            if (sb_off < limit_bytes or sb_off + c.superblock_size > dev_size) continue;
            _ = try dev.writeAt(&zeros, sb_off);
            wiped = true;
        }
        if (wiped) try dev.sync();
    }

    /// Detects and repairs any corrupt or lagging superblock mirrors across all member devices during
    /// writable startup (AFTER the first startup SyncAll barrier and BEFORE any allocations).
    /// Returns true if at least one mirror was repaired (caller must follow with a second SyncAll barrier).
    fn syncStartupSuperblockMirrorsLocked(self: *FS) !bool {
        if (self.is_zoned) return false;
        var repaired_any = false;
        var cur_buf: [c.superblock_size]u8 = undefined;
        var fix_buf: [c.superblock_size]u8 = undefined;

        for (self.devices.items) |*slot| {
            if (slot.dev.readOnly()) continue;
            var auth_sb = self.sb;
            auth_sb.dev_item = slot.dev_item;
            const dev_limit: u64 = if (slot.dev_item.total_bytes > 0) @min(slot.dev.size(), slot.dev_item.total_bytes) else slot.dev.size();

            for (c.superblock_offsets) |sb_off| {
                if (sb_off + c.superblock_size > dev_limit) continue;
                var needs_repair = false;
                if (slot.dev.readAt(&cur_buf, sb_off)) |_| {
                    if (ondisk.Superblock.parse(&cur_buf, sb_off)) |parsed| {
                        if (parsed.generation != auth_sb.generation or
                            parsed.root != auth_sb.root or
                            parsed.chunk_root != auth_sb.chunk_root or
                            parsed.log_root != auth_sb.log_root or
                            parsed.bytes_used != auth_sb.bytes_used or
                            parsed.dev_item.devid != auth_sb.dev_item.devid or
                            parsed.dev_item.bytes_used != auth_sb.dev_item.bytes_used or
                            !std.mem.eql(u8, &parsed.fsid, &auth_sb.fsid))
                        {
                            needs_repair = true;
                        }
                    } else |_| {
                        needs_repair = true;
                    }
                } else |_| {
                    needs_repair = true;
                }

                if (needs_repair) {
                    try auth_sb.marshal(sb_off, &fix_buf);
                    _ = try slot.dev.writeAt(&fix_buf, sb_off);
                    repaired_any = true;
                }
            }
            slot.sb_gen = self.sb.generation;
        }
        return repaired_any;
    }

    pub fn loadRootTreeLocked(self: *FS) !void {
        self.subvols.clearRetainingCapacity();
        self.clearSubvolLinks();
        self.has_free_space = false;
        self.has_block_group = false;
        self.has_uuid_tree = false;
        self.has_raid_stripe = false;
        self.has_quota_tree = false;

        const min_key: ondisk.DiskKey = .{ .objectid = 0, .key_type = 0, .offset = 0 };
        const max_key: ondisk.DiskKey = .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) };

        const Ctx = struct {
            fs: *FS,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type == c.root_backref_key) {
                    const rr = try ondisk.RootRef.parse(item.data);
                    const name_dup = try ctx.fs.allocator.dupe(u8, rr.name);
                    errdefer ctx.fs.allocator.free(name_dup);
                    const lk: SubvolLinkKey = .{
                        .parent_subvol = item.key.offset,
                        .dir_id = rr.dirid,
                        .name = name_dup,
                    };
                    const gop = ctx.fs.subvol_links.getOrPut(ctx.fs.allocator, lk) catch |err| {
                        ctx.fs.allocator.free(name_dup);
                        return err;
                    };
                    if (gop.found_existing) {
                        ctx.fs.allocator.free(name_dup);
                    } else {
                        gop.key_ptr.* = lk;
                    }
                    gop.value_ptr.* = item.key.objectid;
                    return;
                }
                if (item.key.key_type != c.root_item_key) return;
                const ri = try ondisk.RootItem.parse(item.data);
                switch (item.key.objectid) {
                    c.extent_tree_objectid => ctx.fs.extent_root = ri,
                    c.dev_tree_objectid => ctx.fs.dev_root = ri,
                    c.csum_tree_objectid => ctx.fs.csum_root = ri,
                    c.quota_tree_objectid => {
                        ctx.fs.quota_root = ri;
                        ctx.fs.has_quota_tree = true;
                    },
                    c.free_space_tree_objectid => {
                        ctx.fs.free_space_root = ri;
                        ctx.fs.has_free_space = true;
                    },
                    c.block_group_tree_objectid => {
                        ctx.fs.block_group_root = ri;
                        ctx.fs.has_block_group = true;
                    },
                    c.uuid_tree_objectid => {
                        ctx.fs.uuid_root = ri;
                        ctx.fs.has_uuid_tree = true;
                    },
                    c.raid_stripe_tree_objectid => {
                        ctx.fs.raid_stripe_root = ri;
                        ctx.fs.has_raid_stripe = true;
                    },
                    else => {
                        if (item.key.objectid == c.fs_tree_objectid or
                            (item.key.objectid >= c.first_free_objectid and item.key.objectid <= c.last_free_objectid))
                        {
                            try ctx.fs.subvols.put(ctx.fs.allocator, item.key.objectid, ri);
                        }
                    },
                }
            }
        };
        var ctx: Ctx = .{ .fs = self };
        try self.scanRange(self.sb.root, min_key, max_key, &ctx, Ctx.onItem);

        self.default_subvol = c.fs_tree_objectid;
        const def_key: ondisk.DiskKey = .{
            .objectid = self.sb.root_dir_objectid,
            .key_type = c.dir_item_key,
            .offset = csum.nameHash("default"),
        };
        if (try self.search(self.sb.root, def_key)) |hit| {
            defer hit.deinit();
            if (ondisk.DirItem.parseAll(self.allocator, hit.data)) |dis| {
                defer self.allocator.free(dis);
                for (dis) |di| {
                    if (std.mem.eql(u8, di.name, "default") and di.location.key_type == c.root_item_key) {
                        self.default_subvol = di.location.objectid;
                        break;
                    }
                }
            } else |_| {}
        }
        if (!self.subvols.contains(self.default_subvol)) return FsError.CorruptFilesystem;
        try quota_ops.loadQuotaTreeLocked(self);
    }

    /// Resolves authoritative `(level, gen)` expectations for a known root block address.
    pub fn rootExpectationForBytenr(self: *const FS, root_bytenr: u64) btree.NodeExpectation {
        if (root_bytenr == 0) return .{};
        if (root_bytenr == self.sb.root) {
            return .{
                .level = self.sb.root_level,
                .gen = if (self.sb.generation != 0) self.sb.generation else null,
            };
        }
        if (root_bytenr == self.sb.chunk_root) {
            return .{
                .level = self.sb.chunk_root_level,
                .gen = if (self.sb.chunk_root_generation != 0) self.sb.chunk_root_generation else null,
            };
        }
        if (self.sb.log_root != 0 and root_bytenr == self.sb.log_root) {
            return .{
                .level = self.sb.log_root_level,
                .gen = if (self.sb.log_root_transid != 0) self.sb.log_root_transid else null,
            };
        }
        const roots = [_]ondisk.RootItem{
            self.extent_root,
            self.dev_root,
            self.csum_root,
            self.quota_root,
            self.free_space_root,
            self.block_group_root,
            self.uuid_root,
            self.raid_stripe_root,
        };
        for (roots) |ri| {
            if (ri.bytenr == root_bytenr) {
                return .{
                    .level = ri.level,
                    .gen = if (ri.generation != 0) ri.generation else null,
                };
            }
        }
        var staged_it = self.staged_subvols.valueIterator();
        while (staged_it.next()) |ri| {
            if (ri.bytenr == root_bytenr) {
                return .{
                    .level = ri.level,
                    .gen = if (ri.generation != 0) ri.generation else null,
                };
            }
        }
        var sv_it = self.subvols.valueIterator();
        while (sv_it.next()) |ri| {
            if (ri.bytenr == root_bytenr) {
                return .{
                    .level = ri.level,
                    .gen = if (ri.generation != 0) ri.generation else null,
                };
            }
        }
        return .{};
    }

    /// Loads an immutable zero-copy BlockNode by logical address without authoritative generation constraint
    /// (caller MUST call `node.release()`). Does NOT perform mirror self-healing since no expected generation is bound.
    pub fn readNode(self: *FS, logical: u64) !*btree.BlockNode {
        return self.readNodeExpected(logical, .{});
    }

    /// Loads an immutable zero-copy BlockNode and enforces authoritative `(level, gen, first_key)` expectations
    /// on both cache hits and disk reads (ZIG-META-REPLICA). Only performs mirror self-healing when `exp.gen != null`.
    pub fn readNodeExpected(self: *FS, logical: u64, exp: btree.NodeExpectation) !*btree.BlockNode {
        if (self.has_staged_tx_atomic.load(.acquire)) {
            if (self.staged_nodes.get(logical)) |staged_blk| {
                if (staged_blk.validateExpectation(exp)) {
                    return staged_blk;
                } else |_| {
                    staged_blk.release();
                }
            }
        }
        if (self.has_in_flight_nodes_atomic.load(.acquire)) {
            if (self.in_flight_nodes.get(logical)) |flight_blk| {
                if (flight_blk.validateExpectation(exp)) {
                    return flight_blk;
                } else |_| {
                    flight_blk.release();
                }
            }
        }
        if (self.node_cache.get(logical)) |cached| {
            if (cached.validateExpectation(exp)) {
                return cached;
            } else |_| {
                cached.release();
            }
        }

        const blk = try btree.BlockNode.allocRaw(self.allocator, self.sb.nodesize);
        errdefer blk.release();

        const ValCtx = struct {
            blk: *btree.BlockNode,
            csum_type: u16,
            meta_uuid: [16]u8,
            logical: u64,
            exp: btree.NodeExpectation,

            fn validate(ctx: @This(), _: usize, _: []const u8) anyerror!void {
                try ctx.blk.validateInPlace(ctx.csum_type, ctx.meta_uuid, ctx.logical);
                try ctx.blk.validateExpectation(ctx.exp);
            }
        };
        try self.chunks.readLogicalOpt(self.devicePool(), logical, blk.rawBufMut(), ValCtx{
            .blk = blk,
            .csum_type = self.sb.csum_type,
            .meta_uuid = self.sb.effectiveMetadataUuid(),
            .logical = logical,
            .exp = exp,
        }, ValCtx.validate, exp.gen != null);

        self.node_cache.put(logical, blk) catch {};
        return blk;
    }

    pub fn search(self: *FS, root_bytenr: u64, target: ondisk.DiskKey) !?SearchHit {
        var cur = root_bytenr;
        var exp = self.rootExpectationForBytenr(root_bytenr);
        var depth: u8 = 0;
        while (depth < c.max_level) : (depth += 1) {
            const node = try self.readNodeExpected(cur, exp);
            if (node.header.level == 0) {
                const idx = node.lowerBoundItems(target);
                if (idx < node.header.nritems) {
                    const it = node.leafItem(idx);
                    if (it.key.eql(target)) {
                        return .{ .node = node, .key = it.key, .data = it.data };
                    }
                }
                node.release();
                return null;
            }
            defer node.release();
            if (node.header.nritems == 0) return null;
            const ub = node.upperBoundKeyPtrs(target);
            if (ub == 0) return null;
            const kp = node.keyPtr(ub - 1);
            cur = kp.blockptr;
            exp = .{
                .level = node.header.level - 1,
                .gen = kp.generation,
                .first_key = kp.key,
            };
        }
        return btree.TreeError.CorruptTreeBlock;
    }

    pub fn searchLower(self: *FS, root_bytenr: u64, target: ondisk.DiskKey) !?SearchHit {
        return self.searchLowerNode(root_bytenr, target, self.rootExpectationForBytenr(root_bytenr), 0);
    }

    fn searchLowerNode(self: *FS, bytenr: u64, target: ondisk.DiskKey, exp: btree.NodeExpectation, depth: u8) anyerror!?SearchHit {
        if (depth >= c.max_level) return btree.TreeError.CorruptTreeBlock;
        const node = try self.readNodeExpected(bytenr, exp);
        if (node.header.level == 0) {
            const ub = node.upperBoundItems(target);
            if (ub == 0) {
                node.release();
                return null;
            }
            const it = node.leafItem(ub - 1);
            return .{ .node = node, .key = it.key, .data = it.data };
        }
        defer node.release();
        if (node.header.nritems == 0) return null;
        const ub = node.upperBoundKeyPtrs(target);
        if (ub == 0) return null;
        var i: usize = ub;
        while (i > 0) {
            i -= 1;
            const kp = node.keyPtr(i);
            const child_exp: btree.NodeExpectation = .{
                .level = node.header.level - 1,
                .gen = kp.generation,
                .first_key = kp.key,
            };
            if (try self.searchLowerNode(kp.blockptr, target, child_exp, depth + 1)) |hit| return hit;
        }
        return null;
    }

    pub fn scanRange(
        self: *FS,
        root_bytenr: u64,
        min_key: ondisk.DiskKey,
        max_key: ondisk.DiskKey,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), btree.ConstLeafItem) anyerror!void,
    ) anyerror!void {
        var dummy: u64 = 0;
        return self.scanRangeCounted(root_bytenr, min_key, max_key, ctx, callback, &dummy);
    }

    pub fn scanRangeCounted(
        self: *FS,
        root_bytenr: u64,
        min_key: ondisk.DiskKey,
        max_key: ondisk.DiskKey,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), btree.ConstLeafItem) anyerror!void,
        out_nodes_read: *u64,
    ) anyerror!void {
        out_nodes_read.* = 0;
        self.scanRangeNode(root_bytenr, min_key, max_key, self.rootExpectationForBytenr(root_bytenr), 0, ctx, callback, out_nodes_read) catch |err| {
            if (err == ScanError.StopScan) return;
            return err;
        };
    }

    fn scanRangeNode(
        self: *FS,
        bytenr: u64,
        min_key: ondisk.DiskKey,
        max_key: ondisk.DiskKey,
        exp: btree.NodeExpectation,
        depth: u8,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), btree.ConstLeafItem) anyerror!void,
        out_nodes_read: *u64,
    ) anyerror!void {
        if (depth >= c.max_level) return btree.TreeError.CorruptTreeBlock;
        const node = try self.readNodeExpected(bytenr, exp);
        defer node.release();
        out_nodes_read.* += 1;
        if (node.header.level == 0) {
            const start = node.lowerBoundItems(min_key);
            for (start..node.header.nritems) |i| {
                const it = node.leafItem(i);
                if (it.key.order(max_key) == .gt) return ScanError.StopScan;
                try callback(ctx, it);
            }
            return;
        }
        if (node.header.nritems == 0) return;
        const ub = node.upperBoundKeyPtrs(min_key);
        const start: usize = if (ub > 0) ub - 1 else 0;
        for (start..node.header.nritems) |i| {
            const kp = node.keyPtr(i);
            if (kp.key.order(max_key) == .gt) return ScanError.StopScan;
            const child_exp: btree.NodeExpectation = .{
                .level = node.header.level - 1,
                .gen = kp.generation,
                .first_key = kp.key,
            };
            try self.scanRangeNode(kp.blockptr, min_key, max_key, child_exp, depth + 1, ctx, callback, out_nodes_read);
        }
    }

    fn walkTreeBlocks(
        self: *FS,
        bytenr: u64,
        visited: *std.AutoHashMapUnmanaged(u64, void),
        count: *usize,
    ) anyerror!void {
        return self.walkTreeBlocksRec(bytenr, self.rootExpectationForBytenr(bytenr), 0, visited, count);
    }

    fn walkTreeBlocksRec(
        self: *FS,
        bytenr: u64,
        exp: btree.NodeExpectation,
        depth: u8,
        visited: *std.AutoHashMapUnmanaged(u64, void),
        count: *usize,
    ) anyerror!void {
        if (depth >= c.max_level) return btree.TreeError.CorruptTreeBlock;
        if (visited.contains(bytenr)) return;
        const node = try self.readNodeExpected(bytenr, exp);
        defer node.release();
        try visited.put(self.allocator, bytenr, {});
        count.* += 1;
        if (node.header.level > 0) {
            for (0..node.header.nritems) |i| {
                const kp = node.keyPtr(i);
                const child_exp: btree.NodeExpectation = .{
                    .level = node.header.level - 1,
                    .gen = kp.generation,
                    .first_key = kp.key,
                };
                try self.walkTreeBlocksRec(kp.blockptr, child_exp, depth + 1, visited, count);
            }
        }
    }

    // --- High-Speed Inode-Bound Queries (Zero Path Resolution) ---

    pub fn statByIno(self: *FS, subvol_id: u64, ino: u64, is_stub: bool) !StatInfo {
        if (is_stub) {
            const stub_in: ondisk.InodeItem = .{ .mode = c.mode_dir | 0o555, .nlink = 2 };
            return statInfoFromInode(subvol_id, c.empty_subvol_dir_objectid, stub_in);
        }
        // Fast path: if the inode is buffered in dirty/flushing with cached base_inode, return without touching fs.lock!
        if (self.dirty_count_atomic.load(.acquire) > 0 or self.flushing_bytes_atomic.load(.acquire) > 0) {
            self.wb_lock.lockShared();
            defer self.wb_lock.unlockShared();
            const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
            const df_opt = self.dirty_files.getPtr(key);
            const fl_opt = self.flushing_files.getPtr(key);
            const base_opt: ?ondisk.InodeItem = if (df_opt) |df|
                (if (df.has_base_inode) df.base_inode else null)
            else if (fl_opt) |fl|
                (if (fl.has_base_inode) fl.base_inode else null)
            else
                null;
            if (base_opt) |base| {
                var in = base;
                if (fl_opt) |fl| {
                    in.size = fl.virtual_size;
                    if (fl.atime) |at| in.atime = at;
                    if (fl.mtime) |mt| in.mtime = mt;
                    if (fl.ctime) |ct| in.ctime = ct;
                    if (fl.perm) |p| in.mode = (in.mode & c.mode_type_mask) | (p & 0o7777);
                }
                if (df_opt) |df| {
                    in.size = df.virtual_size;
                    if (df.atime) |at| in.atime = at;
                    if (df.mtime) |mt| in.mtime = mt;
                    if (df.ctime) |ct| in.ctime = ct;
                    if (df.perm) |p| in.mode = (in.mode & c.mode_type_mask) | (p & 0o7777);
                }
                return statInfoFromInode(subvol_id, ino, in);
            }
        }
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var in = try self.getInodeLocked(subvol_id, ino);
        self.applyDirtyToInodeLocked(subvol_id, ino, &in);
        return statInfoFromInode(subvol_id, ino, in);
    }

    pub fn readAtByIno(self: *FS, subvol_id: u64, ino: u64, dst: []u8, off: u64) !ReadAtResult {
        if (dst.len == 0) return .{ .bytes_read = 0, .eof = false };
        // Zero-fs.lock fast path for reads completely covered by dirty/flushing writeback buffers!
        if (self.dirty_count_atomic.load(.acquire) > 0 or self.flushing_bytes_atomic.load(.acquire) > 0) {
            self.wb_lock.lockShared();
            defer self.wb_lock.unlockShared();
            const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
            const df_opt = self.dirty_files.getPtr(key);
            const fl_opt = self.flushing_files.getPtr(key);
            if (df_opt != null or fl_opt != null) {
                const eff_size = if (df_opt) |df| df.virtual_size else fl_opt.?.virtual_size;
                if (off >= eff_size) return .{ .bytes_read = 0, .eof = true };
                var to_read: u64 = dst.len;
                var eof = false;
                if (off + to_read > eff_size) {
                    to_read = eff_size - off;
                    eof = true;
                }
                const out = dst[0..@intCast(to_read)];
                if (df_opt) |df| {
                    if (df.findCoveringRun(off, out.len)) |run| {
                        const rel: usize = @intCast(off - run.offset);
                        @memcpy(out, run.data.items[rel .. rel + out.len]);
                        return .{ .bytes_read = out.len, .eof = eof };
                    }
                }
                if (fl_opt) |fl| {
                    const dirty_trunc = if (df_opt) |df| df.min_disk_size < off + to_read else false;
                    if (!dirty_trunc) {
                        if (fl.findCoveringRun(off, out.len)) |run| {
                            const rel: usize = @intCast(off - run.offset);
                            @memcpy(out, run.data.items[rel .. rel + out.len]);
                            if (df_opt) |df| df.overlayRead(off, out);
                            return .{ .bytes_read = out.len, .eof = eof };
                        }
                    }
                }
            }
        }
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var in = try self.getInodeLocked(subvol_id, ino);
        self.applyDirtyToInodeLocked(subvol_id, ino, &in);
        if (in.isDir()) return FsError.IsDir;
        return self.readInodeDataLocked(subvol_id, ino, in, dst, off);
    }

    /// Reads directory entries and their StatInfos in a single shared lock acquisition (zero per-entry path walk).
    pub fn readDirWithStatsByIno(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, dir_ino: u64, is_stub: bool) ![]DirEntryStat {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        if (is_stub) return try allocator.alloc(DirEntryStat, 0);

        const entries = try self.readDirByInoLocked(allocator, subvol_id, dir_ino);
        defer freeDirEntries(allocator, entries);

        var out: std.ArrayList(DirEntryStat) = .empty;
        errdefer {
            for (out.items) |*e| e.deinit(allocator);
            out.deinit(allocator);
        }
        try out.ensureTotalCapacity(allocator, entries.len);

        for (entries) |e| {
            var in = self.getInodeLocked(e.subvol_id, e.ino) catch continue;
            self.applyDirtyToInodeLocked(e.subvol_id, e.ino, &in);
            const name_dup = try allocator.dupe(u8, e.name);
            out.appendAssumeCapacity(.{
                .name = name_dup,
                .stat = statInfoFromInode(e.subvol_id, e.ino, in),
                .xattr_meta = self.queryXattrMetaByInoLocked(e.subvol_id, e.ino, e.ino == c.empty_subvol_dir_objectid),
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn isDirEmptyByIno(self: *FS, subvol_id: u64, dir_ino: u64, is_stub: bool) !bool {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        if (is_stub) return true;
        const ri = self.getSubvolRootLocked(subvol_id) orelse return FsError.NotFound;
        const Ctx = struct {
            has_child: bool = false,
            fn onItem(ctx: *@This(), _: btree.ConstLeafItem) anyerror!void {
                ctx.has_child = true;
                return ScanError.StopScan;
            }
        };
        var ctx: Ctx = .{};
        try self.scanRange(
            ri.bytenr,
            .{ .objectid = dir_ino, .key_type = c.dir_index_key, .offset = 0 },
            .{ .objectid = dir_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
            &ctx,
            Ctx.onItem,
        );
        return !ctx.has_child;
    }

    // --- Path & Metadata Queries ---

    pub fn stat(self: *FS, allocator: std.mem.Allocator, p: []const u8) !FileInfo {
        return self.statInSubvol(allocator, self.defaultSubvolId(), p);
    }

    pub fn statInSubvol(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, p: []const u8) !FileInfo {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var r = try self.resolvePathLocked(allocator, subvol_id, p);
        defer r.deinit(allocator);
        return fileInfoFromResolved(allocator, r);
    }

    pub fn readDir(self: *FS, allocator: std.mem.Allocator, p: []const u8) ![]DirEntry {
        return self.readDirInSubvol(allocator, self.defaultSubvolId(), p);
    }

    pub fn readDirInSubvol(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, p: []const u8) ![]DirEntry {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var r = try self.resolvePathLocked(allocator, subvol_id, p);
        defer r.deinit(allocator);
        if (!r.item.isDir()) return FsError.NotDir;
        if (r.is_empty_subvol_stub) return try allocator.alloc(DirEntry, 0);
        return self.readDirByInoLocked(allocator, r.subvol_id, r.ino);
    }

    pub fn readDirByInoLocked(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, dir_ino: u64) ![]DirEntry {
        const ri = self.getSubvolRootLocked(subvol_id) orelse return FsError.NotFound;
        const min_key: ondisk.DiskKey = .{ .objectid = dir_ino, .key_type = c.dir_index_key, .offset = 0 };
        const max_key: ondisk.DiskKey = .{ .objectid = dir_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) };

        const Ctx = struct {
            fs: *FS,
            alloc: std.mem.Allocator,
            subvol_id: u64,
            dir_ino: u64,
            entries: std.ArrayList(DirEntry) = .empty,

            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                const dis = try ondisk.DirItem.parseAll(ctx.alloc, item.data);
                defer ctx.alloc.free(dis);
                for (dis) |di| {
                    const name_dup = try ctx.alloc.dupe(u8, di.name);
                    errdefer ctx.alloc.free(name_dup);
                    var de: DirEntry = .{
                        .name = name_dup,
                        .file_type = di.file_type,
                        .dir_index = item.key.offset,
                    };
                    if (di.location.key_type == c.root_item_key) {
                        const lk: SubvolLinkKey = .{
                            .parent_subvol = ctx.subvol_id,
                            .dir_id = ctx.dir_ino,
                            .name = di.name,
                        };
                        if (ctx.fs.subvol_links.get(lk)) |link_id| {
                            if (link_id == di.location.objectid) {
                                de.is_subvol = true;
                                de.subvol_id = di.location.objectid;
                                if (ctx.fs.subvols.get(di.location.objectid)) |child| {
                                    de.ino = child.root_dirid;
                                }
                            } else {
                                de.subvol_id = ctx.subvol_id;
                                de.ino = c.empty_subvol_dir_objectid;
                            }
                        } else {
                            de.subvol_id = ctx.subvol_id;
                            de.ino = c.empty_subvol_dir_objectid;
                        }
                    } else {
                        de.subvol_id = ctx.subvol_id;
                        de.ino = di.location.objectid;
                    }
                    try ctx.entries.append(ctx.alloc, de);
                }
            }
        };
        var ctx: Ctx = .{ .fs = self, .alloc = allocator, .subvol_id = subvol_id, .dir_ino = dir_ino };
        errdefer {
            for (ctx.entries.items) |*e| e.deinit(allocator);
            ctx.entries.deinit(allocator);
        }
        try self.scanRange(ri.bytenr, min_key, max_key, &ctx, Ctx.onItem);
        return ctx.entries.toOwnedSlice(allocator);
    }

    pub fn readLink(self: *FS, allocator: std.mem.Allocator, p: []const u8) ![]u8 {
        return self.readLinkInSubvol(allocator, self.defaultSubvolId(), p);
    }

    pub fn readLinkInSubvol(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, p: []const u8) ![]u8 {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var r = try self.resolvePathLocked(allocator, subvol_id, p);
        defer r.deinit(allocator);
        if (!r.item.isSymlink()) return FsError.NotSymlink;
        if (r.item.size == 0) return try allocator.alloc(u8, 0);
        const buf = try allocator.alloc(u8, @intCast(r.item.size));
        errdefer allocator.free(buf);
        const res = try self.readInodeDataLocked(r.subvol_id, r.ino, r.item, buf, 0);
        if (res.bytes_read < buf.len) {
            return allocator.realloc(buf, res.bytes_read) catch buf[0..res.bytes_read];
        }
        return buf;
    }

    pub fn readFile(self: *FS, allocator: std.mem.Allocator, p: []const u8) ![]u8 {
        return self.readFileInSubvol(allocator, self.defaultSubvolId(), p);
    }

    pub fn readFileInSubvol(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, p: []const u8) ![]u8 {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var r = try self.resolvePathLocked(allocator, subvol_id, p);
        defer r.deinit(allocator);
        if (r.item.isDir()) return FsError.IsDir;
        if (r.item.size == 0) return try allocator.alloc(u8, 0);
        const buf = try allocator.alloc(u8, @intCast(r.item.size));
        errdefer allocator.free(buf);
        const res = try self.readInodeDataLocked(r.subvol_id, r.ino, r.item, buf, 0);
        if (res.bytes_read < buf.len) {
            return allocator.realloc(buf, res.bytes_read) catch buf[0..res.bytes_read];
        }
        return buf;
    }

    pub fn readAt(self: *FS, p: []const u8, dst: []u8, off: u64) !ReadAtResult {
        return self.readAtInSubvol(self.defaultSubvolId(), p, dst, off);
    }

    pub fn readAtInSubvol(self: *FS, subvol_id: u64, p: []const u8, dst: []u8, off: u64) !ReadAtResult {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var r = try self.resolvePathLocked(self.allocator, subvol_id, p);
        defer r.deinit(self.allocator);
        if (r.item.isDir()) return FsError.IsDir;
        return self.readInodeDataLocked(r.subvol_id, r.ino, r.item, dst, off);
    }

    pub fn readInodeDataLocked(
        self: *FS,
        subvol_id: u64,
        ino: u64,
        inode: ondisk.InodeItem,
        dst: []u8,
        off: u64,
    ) !ReadAtResult {
        if (dst.len == 0) return .{ .bytes_read = 0, .eof = false };

        const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
        var eff_size: u64 = inode.size;
        var disk_limit: u64 = inode.size;
        var has_wb_layer = false;

        // Inspect dirty > flushing state under wb_lock; satisfy single-run hits immediately with zero disk I/O!
        if (self.dirty_count_atomic.load(.acquire) > 0 or self.flushing_count_atomic.load(.acquire) > 0) {
            self.wb_lock.lockShared();
            defer self.wb_lock.unlockShared();

            const fl_opt = self.flushing_files.getPtr(key);
            const df_opt = self.dirty_files.getPtr(key);
            if (fl_opt != null or df_opt != null) {
                has_wb_layer = true;
                if (df_opt) |df| {
                    eff_size = df.virtual_size;
                } else if (fl_opt) |fl| {
                    eff_size = fl.virtual_size;
                }
                if (off >= eff_size) return .{ .bytes_read = 0, .eof = true };

                var to_read_fast: u64 = dst.len;
                var eof_fast = false;
                if (off + to_read_fast > eff_size) {
                    to_read_fast = eff_size - off;
                    eof_fast = true;
                }
                const out_fast = dst[0..@intCast(to_read_fast)];

                // Fast path 1: dirty run completely covers [off, off + out_fast.len).
                if (df_opt) |df| {
                    if (df.findCoveringRun(off, out_fast.len)) |run| {
                        const rel: usize = @intCast(off - run.offset);
                        @memcpy(out_fast, run.data.items[rel .. rel + out_fast.len]);
                        return .{ .bytes_read = out_fast.len, .eof = eof_fast };
                    }
                }
                // Fast path 2: no dirty layer (or dirty didn't truncate below read end) and flushing run covers it.
                if (fl_opt) |fl| {
                    const dirty_truncated = if (df_opt) |df| df.min_disk_size < off + to_read_fast else false;
                    if (!dirty_truncated) {
                        if (fl.findCoveringRun(off, out_fast.len)) |run| {
                            const rel: usize = @intCast(off - run.offset);
                            @memcpy(out_fast, run.data.items[rel .. rel + out_fast.len]);
                            if (df_opt) |df| df.overlayRead(off, out_fast);
                            return .{ .bytes_read = out_fast.len, .eof = eof_fast };
                        }
                    }
                }

                // Compute effective disk limit across flushing and dirty layers.
                if (fl_opt) |fl| disk_limit = @min(disk_limit, fl.min_disk_size);
                if (df_opt) |df| disk_limit = @min(disk_limit, df.min_disk_size);
            }
        }

        if (off >= eff_size) return .{ .bytes_read = 0, .eof = true };

        var to_read: u64 = dst.len;
        var eof = false;
        if (off + to_read > eff_size) {
            to_read = eff_size - off;
            eof = true;
        }
        const out = dst[0..@intCast(to_read)];

        // fs-verity protected read path: verify every touched 4 KiB page against the SHA-256 Merkle tree.
        // Zero overhead / zero allocations for non-verity files!
        if ((inode.flags & c.inode_ro_verity) != 0) {
            const bs: u64 = verity_ops.fs_verity_block_size;
            const start_block = off / bs;
            const end_block = (off + to_read + bs - 1) / bs;
            const num_blocks: usize = @intCast(end_block - start_block);
            const aligned_start = start_block * bs;
            const aligned_len = @as(u64, num_blocks) * bs;

            const pages = try self.allocator.alloc([verity_ops.fs_verity_block_size]u8, num_blocks);
            defer self.allocator.free(pages);
            @memset(std.mem.sliceAsBytes(pages), 0);

            const read_len: usize = @intCast(@min(aligned_len, inode.size - aligned_start));
            if (read_len > 0) {
                try self.readDiskExtentsLocked(subvol_id, ino, inode, std.mem.sliceAsBytes(pages)[0..read_len], aligned_start);
            }
            try verity_ops.verifyVerityBlocksLocked(self, subvol_id, ino, inode, start_block, pages);

            const lead: usize = @intCast(off - aligned_start);
            @memcpy(out, std.mem.sliceAsBytes(pages)[lead .. lead + out.len]);
            return .{ .bytes_read = out.len, .eof = eof };
        }

        const disk_end_off = @min(off + to_read, disk_limit);
        const disk_len: usize = if (off < disk_end_off) @intCast(disk_end_off - off) else 0;
        if (disk_len < out.len) {
            @memset(out[disk_len..], 0);
        }
        if (disk_len > 0) {
            try self.readDiskExtentsIntoLocked(subvol_id, ino, inode, out[0..disk_len], off, true);
        }

        if (has_wb_layer) {
            self.wb_lock.lockShared();
            defer self.wb_lock.unlockShared();
            const fl_opt = self.flushing_files.getPtr(key);
            const df_opt = self.dirty_files.getPtr(key);
            if (fl_opt) |fl| {
                // Only overlay flushing bytes below any subsequent dirty shrink truncate!
                if (df_opt) |df| {
                    if (df.min_disk_size < off + to_read) {
                        if (df.min_disk_size > off) {
                            const fl_len: usize = @intCast(df.min_disk_size - off);
                            fl.overlayRead(off, out[0..fl_len]);
                        }
                    } else {
                        fl.overlayRead(off, out);
                    }
                } else {
                    fl.overlayRead(off, out);
                }
            }
            if (df_opt) |df| {
                df.overlayRead(off, out);
            }
        }

        return .{ .bytes_read = out.len, .eof = eof };
    }

    pub fn readDiskExtentsLocked(
        self: *FS,
        subvol_id: u64,
        ino: u64,
        inode: ondisk.InodeItem,
        out: []u8,
        off: u64,
    ) !void {
        return self.readDiskExtentsIntoLocked(subvol_id, ino, inode, out, off, false);
    }

    fn readDiskExtentsIntoLocked(
        self: *FS,
        subvol_id: u64,
        ino: u64,
        inode: ondisk.InodeItem,
        out: []u8,
        off: u64,
        needs_zero_holes: bool,
    ) !void {
        const ri = self.getSubvolRootLocked(subvol_id) orelse return FsError.NotFound;
        const end_off = off + out.len;
        const verify_data_csum = (inode.flags & c.inode_nodatasum) == 0;
        const sector_size: u64 = self.sb.sectorsize;

        // Zero-allocation single-extent fast path (covers ~99.9% of 4K/64K/256K/4M reads without scanRange or ArrayList!).
        if (try self.searchLower(ri.bytenr, .{ .objectid = ino, .key_type = c.extent_data_key, .offset = off })) |prev| {
            defer prev.deinit();
            if (prev.key.objectid == ino and prev.key.key_type == c.extent_data_key) {
                const fe = try ondisk.FileExtent.parse(prev.key.offset, prev.data);
                if (fe.file_offset <= off and fe.file_offset + fe.num_bytes >= end_off) {
                    const in_ext_off = off - fe.file_offset;
                    switch (fe.extent_type) {
                        c.file_extent_prealloc => {
                            if (needs_zero_holes) @memset(out, 0);
                            return;
                        },
                        c.file_extent_inline => {
                            if (fe.compression != c.compress_none) {
                                const plain = try compress.decompressExtent(self.allocator, fe.compression, fe.inline_data, @intCast(fe.ram_bytes), @intCast(sector_size));
                                defer self.allocator.free(plain);
                                if (plain.len != fe.ram_bytes or in_ext_off + out.len > plain.len) return FsError.CorruptFilesystem;
                                @memcpy(out, plain[@intCast(in_ext_off) .. @intCast(in_ext_off + out.len)]);
                            } else if (in_ext_off < fe.inline_data.len) {
                                const take = @min(out.len, fe.inline_data.len - @as(usize, @intCast(in_ext_off)));
                                @memcpy(out[0..take], fe.inline_data[@intCast(in_ext_off) .. @intCast(in_ext_off + take)]);
                                if (needs_zero_holes and take < out.len) @memset(out[take..], 0);
                            } else if (needs_zero_holes) {
                                @memset(out, 0);
                            }
                            return;
                        },
                        c.file_extent_reg => {
                            if (fe.disk_bytenr == 0) {
                                if (needs_zero_holes) @memset(out, 0);
                                return;
                            }
                            if (fe.compression != c.compress_none) {
                                const comp_blk = try self.readCompressedExtentCachedLocked(fe, verify_data_csum);
                                defer comp_blk.release();
                                const plain = comp_blk.data();
                                const s_start = fe.offset + in_ext_off;
                                if (plain.len != fe.ram_bytes or s_start + out.len > plain.len) return FsError.CorruptFilesystem;
                                @memcpy(out, plain[@intCast(s_start) .. @intCast(s_start + out.len)]);
                                return;
                            }
                            const logical_start = fe.disk_bytenr + fe.offset + in_ext_off;
                            const logical_end = logical_start + out.len;
                            const aligned_start = (logical_start / sector_size) * sector_size;
                            const aligned_end = ((logical_end + sector_size - 1) / sector_size) * sector_size;
                            if (aligned_start == logical_start and aligned_end == logical_end) {
                                try self.readExtentVerifiedLocked(aligned_start, out, verify_data_csum);
                            } else {
                                const buf = try self.allocator.alloc(u8, @intCast(aligned_end - aligned_start));
                                defer self.allocator.free(buf);
                                try self.readExtentVerifiedLocked(aligned_start, buf, verify_data_csum);
                                const lead: usize = @intCast(logical_start - aligned_start);
                                @memcpy(out, buf[lead .. lead + out.len]);
                            }
                            return;
                        },
                        else => return FsError.CorruptFilesystem,
                    }
                }
            }
        }

        // General multi-extent / sparse-hole path.
        const ExtRec = struct {
            fe: ondisk.FileExtent,
            inline_buf: []u8 = &.{},
        };
        var extents: std.ArrayList(ExtRec) = .empty;
        defer {
            for (extents.items) |er| {
                if (er.inline_buf.len > 0) self.allocator.free(er.inline_buf);
            }
            extents.deinit(self.allocator);
        }

        if (try self.searchLower(ri.bytenr, .{ .objectid = ino, .key_type = c.extent_data_key, .offset = off })) |prev| {
            defer prev.deinit();
            if (prev.key.objectid == ino and prev.key.key_type == c.extent_data_key) {
                var fe = try ondisk.FileExtent.parse(prev.key.offset, prev.data);
                if (fe.file_offset + fe.num_bytes > off) {
                    var ibuf: []u8 = &.{};
                    if (fe.extent_type == c.file_extent_inline and fe.inline_data.len > 0) {
                        ibuf = try self.allocator.dupe(u8, fe.inline_data);
                        fe.inline_data = ibuf;
                    }
                    try extents.append(self.allocator, .{ .fe = fe, .inline_buf = ibuf });
                }
            }
        }

        const scan_start = if (extents.items.len == 0) off else off + 1;
        if (end_off > scan_start) {
            const Ctx = struct {
                alloc: std.mem.Allocator,
                list: *std.ArrayList(ExtRec),
                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    var fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                    var ibuf: []u8 = &.{};
                    if (fe.extent_type == c.file_extent_inline and fe.inline_data.len > 0) {
                        ibuf = try ctx.alloc.dupe(u8, fe.inline_data);
                        fe.inline_data = ibuf;
                    }
                    try ctx.list.append(ctx.alloc, .{ .fe = fe, .inline_buf = ibuf });
                }
            };
            var ctx: Ctx = .{ .alloc = self.allocator, .list = &extents };
            try self.scanRange(
                ri.bytenr,
                .{ .objectid = ino, .key_type = c.extent_data_key, .offset = scan_start },
                .{ .objectid = ino, .key_type = c.extent_data_key, .offset = end_off - 1 },
                &ctx,
                Ctx.onItem,
            );
        }

        // Skip redundant `@memset(out, 0)` when [off, end_off) is completely covered by contiguous
        // real uncompressed `file_extent_reg` extents (`disk_bytenr != 0 && compression == compress_none`).
        if (needs_zero_holes) {
            var covered: u64 = off;
            var fully_covered = true;
            for (extents.items) |er| {
                const fe = er.fe;
                const ext_start = fe.file_offset;
                const ext_end = fe.file_offset + fe.num_bytes;
                if (ext_end <= covered) continue;
                if (ext_start > covered) {
                    fully_covered = false;
                    break;
                }
                if (fe.extent_type != c.file_extent_reg or fe.disk_bytenr == 0 or fe.compression != c.compress_none) {
                    fully_covered = false;
                    break;
                }
                covered = @min(ext_end, end_off);
                if (covered >= end_off) break;
            }
            if (!fully_covered or covered < end_off) {
                @memset(out, 0);
            }
        }

        for (extents.items) |er| {
            const fe = er.fe;
            const ext_start = fe.file_offset;
            const ext_end = fe.file_offset + fe.num_bytes;
            if (ext_end <= off or ext_start >= end_off) continue;

            const ov_start = @max(ext_start, off);
            const ov_end = @min(ext_end, end_off);
            const dst_slice = out[@intCast(ov_start - off) .. @intCast(ov_end - off)];
            const in_ext_off = ov_start - ext_start;
            const in_ext_len = ov_end - ov_start;

            switch (fe.extent_type) {
                c.file_extent_prealloc => {},
                c.file_extent_inline => {
                    if (fe.compression != c.compress_none) {
                        const plain = try compress.decompressExtent(self.allocator, fe.compression, fe.inline_data, @intCast(fe.ram_bytes), @intCast(sector_size));
                        defer self.allocator.free(plain);
                        if (plain.len != fe.ram_bytes or in_ext_off + dst_slice.len > plain.len) return FsError.CorruptFilesystem;
                        @memcpy(dst_slice, plain[@intCast(in_ext_off) .. @intCast(in_ext_off + dst_slice.len)]);
                    } else if (in_ext_off < fe.inline_data.len) {
                        const take = @min(dst_slice.len, fe.inline_data.len - @as(usize, @intCast(in_ext_off)));
                        @memcpy(dst_slice[0..take], fe.inline_data[@intCast(in_ext_off) .. @intCast(in_ext_off + take)]);
                    }
                },
                c.file_extent_reg => {
                    if (fe.disk_bytenr == 0) continue;
                    if (fe.compression != c.compress_none) {
                        const comp_blk = try self.readCompressedExtentCachedLocked(fe, verify_data_csum);
                        defer comp_blk.release();
                        const plain = comp_blk.data();
                        const s_start = fe.offset + in_ext_off;
                        if (plain.len != fe.ram_bytes or s_start + in_ext_len > plain.len) return FsError.CorruptFilesystem;
                        @memcpy(dst_slice, plain[@intCast(s_start) .. @intCast(s_start + in_ext_len)]);
                    } else {
                        const logical_start = fe.disk_bytenr + fe.offset + in_ext_off;
                        const logical_end = logical_start + in_ext_len;
                        const aligned_start = (logical_start / sector_size) * sector_size;
                        const aligned_end = ((logical_end + sector_size - 1) / sector_size) * sector_size;
                        // Zero-copy direct read into caller buffer when sector-aligned!
                        if (aligned_start == logical_start and aligned_end == logical_end) {
                            try self.readExtentVerifiedLocked(aligned_start, dst_slice, verify_data_csum);
                        } else {
                            const buf = try self.allocator.alloc(u8, @intCast(aligned_end - aligned_start));
                            defer self.allocator.free(buf);
                            try self.readExtentVerifiedLocked(aligned_start, buf, verify_data_csum);
                            const lead: usize = @intCast(logical_start - aligned_start);
                            @memcpy(dst_slice, buf[lead .. lead + @as(usize, @intCast(in_ext_len))]);
                        }
                    }
                },
                else => return FsError.CorruptFilesystem,
            }
        }
    }

    fn readCompressedExtentCachedLocked(self: *FS, fe: ondisk.FileExtent, verify_csum: bool) !*cache.CompBlock {
        const key: cache.CompKey = .{ .disk_bytenr = fe.disk_bytenr, .generation = fe.generation };
        if (self.comp_cache.get(key)) |hit| return hit;

        const comp_buf = try self.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
        defer self.allocator.free(comp_buf);
        try self.readExtentVerifiedLocked(fe.disk_bytenr, comp_buf, verify_csum);

        const plain = try compress.decompressExtent(
            self.allocator,
            fe.compression,
            comp_buf,
            @intCast(fe.ram_bytes),
            self.sb.sectorsize,
        );
        defer self.allocator.free(plain);
        if (plain.len != fe.ram_bytes) return FsError.CorruptFilesystem;

        const blk = try cache.CompBlock.createFromSlice(self.allocator, plain);
        self.comp_cache.put(key, blk) catch {};
        return blk;
    }

    /// Looks up a physical stripe segment in RAID_STRIPE_TREE (tree 12, key 230) covering `logical` (up to `rem_len`),
    /// returning null if no RST entry exists for `logical` (caller then falls back to ChunkMap formula).
    pub fn lookupRaidStripeSegmentLocked(self: *FS, logical: u64, rem_len: u64) !?chunk.SegmentMapping {
        if (!self.has_raid_stripe or self.raid_stripe_root.bytenr == 0 or rem_len == 0) return null;
        const hit = (try self.searchLower(self.raid_stripe_root.bytenr, .{
            .objectid = logical,
            .key_type = c.raid_stripe_key,
            .offset = std.math.maxInt(u64),
        })) orelse return null;
        defer hit.deinit();

        if (hit.key.key_type != c.raid_stripe_key) return null;
        const item_start = hit.key.objectid;
        const item_len = hit.key.offset;
        if (logical < item_start or logical >= item_start + item_len) return null;

        var se = try ondisk.StripeExtent.parse(self.allocator, hit.data);
        defer se.deinit(self.allocator);
        if (se.strides.len == 0 or se.strides.len > chunk.max_copies) return null;

        const delta = logical - item_start;
        const avail = (item_start + item_len) - logical;
        const take_len = @min(rem_len, avail);
        // For legacy header entries, validate every stride resolves to an existing member device within bounds.
        if (se.legacy_header) {
            for (se.strides) |st| {
                const slot = self.getDeviceSlot(st.devid) orelse return FsError.Unsupported;
                const end_phys = std.math.add(u64, st.physical, delta + take_len) catch return FsError.Unsupported;
                if (end_phys > slot.dev.size()) return FsError.Unsupported;
            }
        }
        var seg: chunk.SegmentMapping = .{
            .count = se.strides.len,
            .length = @min(rem_len, avail),
        };
        for (se.strides, 0..) |st, i| {
            seg.copies[i] = .{ .devid = st.devid, .offset = st.physical + delta };
        }
        return seg;
    }

    /// Reads data range `[logical, logical + buf.len)` preferring RAID_STRIPE_TREE mappings when active,
    /// falling back to ChunkMap formula, with per-segment validation & RW mirror self-healing.
    pub fn readDataRangeLocked(
        self: *FS,
        logical: u64,
        buf: []u8,
        ctx: anytype,
        comptime validateFn: ?fn (@TypeOf(ctx), usize, []const u8) anyerror!void,
    ) anyerror!void {
        var pool = self.devicePool();
        pool.read_dev_io_ns = &self.metrics.read_dev_io_ns;
        if (!self.has_raid_stripe) {
            try self.chunks.readLogical(pool, logical, buf, ctx, validateFn);
            return;
        }
        var pos: usize = 0;
        while (pos < buf.len) {
            const cur_logical = logical + pos;
            const rem: u64 = buf.len - pos;
            const seg = (try self.lookupRaidStripeSegmentLocked(cur_logical, rem)) orelse
                try self.chunks.mapSegment(cur_logical, rem);
            const seg_len: usize = @intCast(seg.length);
            try chunk.ChunkMap.readSegmentWithHeal(pool, seg, pos, buf[pos .. pos + seg_len], ctx, validateFn);
            pos += seg_len;
        }
    }

    pub fn readExtentVerifiedLocked(self: *FS, logical: u64, buf: []u8, verify_csum: bool) !void {
        const sector_size: u64 = self.sb.sectorsize;
        const r56_chunk: ?ondisk.ChunkItem = blk: {
            self.chunks.lock.lockShared();
            defer self.chunks.lock.unlockShared();
            const ch = self.chunks.findChunk(logical, buf.len) catch break :blk null;
            if (raid56.isRaid56Profile(ch.chunk_type)) break :blk try ch.clone(self.allocator);
            break :blk null;
        };
        if (r56_chunk) |ch_val| {
            var ch_mut = ch_val;
            defer ch_mut.deinit(self.allocator);
            var pool = self.devicePool();
            pool.read_dev_io_ns = &self.metrics.read_dev_io_ns;
            if (!verify_csum or self.csum_root.bytenr == 0) {
                const io_t0 = metrics_mod.monotonicNs();
                defer _ = self.metrics.read_dev_io_ns.fetchAdd(metrics_mod.elapsedNs(io_t0), .monotonic);
                return raid56.readBlock(self.allocator, pool, &ch_mut, logical, buf, {}, null, false);
            }
            const csum_sz = try csum.csumSize(self.sb.csum_type);
            const num_sectors: usize = @intCast((buf.len + sector_size - 1) / sector_size);
            var stack_csums: [16 * 32]u8 = undefined;
            const need_bytes = num_sectors * csum_sz;
            const heap_csums: ?[]u8 = if (need_bytes > stack_csums.len) try self.allocator.alloc(u8, need_bytes) else null;
            defer if (heap_csums) |hc| self.allocator.free(hc);
            const expected_csums = if (heap_csums) |hc| hc else stack_csums[0..need_bytes];
            {
                const lk_t0 = metrics_mod.monotonicNs();
                defer _ = self.metrics.read_csum_lookup_ns.fetchAdd(metrics_mod.elapsedNs(lk_t0), .monotonic);
                try self.lookupDataCsumsIntoLocked(logical, num_sectors, csum_sz, expected_csums);
            }
            const ExtraCtx = struct {
                fs: *FS,
                csum_sz: usize,
                fn verify(ectx: @This(), other_logical: u64, cand: []const u8) ?bool {
                    var exp_other: [32]u8 = undefined;
                    ectx.fs.lookupDataCsumsIntoLocked(other_logical, 1, ectx.csum_sz, exp_other[0..ectx.csum_sz]) catch return null;
                    csum.verifyCsum(ectx.fs.sb.csum_type, cand, exp_other[0..ectx.csum_sz]) catch return false;
                    return true;
                }
            };
            const io_t0 = metrics_mod.monotonicNs();
            defer _ = self.metrics.read_dev_io_ns.fetchAdd(metrics_mod.elapsedNs(io_t0), .monotonic);
            return raid56.readDataVerified(
                self.allocator,
                pool,
                &ch_mut,
                logical,
                buf,
                self.sb.csum_type,
                expected_csums,
                csum_sz,
                @intCast(sector_size),
                !self.read_only and !self.disable_read_heal,
                ExtraCtx{ .fs = self, .csum_sz = csum_sz },
                ExtraCtx.verify,
            );
        }

        if (!verify_csum or self.csum_root.bytenr == 0) {
            try self.readDataRangeLocked(logical, buf, {}, null);
            return;
        }
        const csum_sz = try csum.csumSize(self.sb.csum_type);
        const num_sectors: usize = @intCast((buf.len + sector_size - 1) / sector_size);

        var stack_csums: [16 * 32]u8 = undefined;
        const need_bytes = num_sectors * csum_sz;
        const heap_csums: ?[]u8 = if (need_bytes > stack_csums.len) try self.allocator.alloc(u8, need_bytes) else null;
        defer if (heap_csums) |hc| self.allocator.free(hc);
        const expected_csums = if (heap_csums) |hc| hc else stack_csums[0..need_bytes];

        {
            const lk_t0 = metrics_mod.monotonicNs();
            defer _ = self.metrics.read_csum_lookup_ns.fetchAdd(metrics_mod.elapsedNs(lk_t0), .monotonic);
            try self.lookupDataCsumsIntoLocked(logical, num_sectors, csum_sz, expected_csums);
        }

        const ValCtx = struct {
            csum_type: u16,
            sector_size: usize,
            csum_sz: usize,
            expected: []const u8,
            read_verify_ns: *std.atomic.Value(u64),

            fn validate(ctx: @This(), rel_off: usize, candidate: []const u8) anyerror!void {
                const vt0 = metrics_mod.monotonicNs();
                defer _ = ctx.read_verify_ns.fetchAdd(metrics_mod.elapsedNs(vt0), .monotonic);
                if (rel_off % ctx.sector_size == 0 and candidate.len % ctx.sector_size == 0) {
                    const start_sec = rel_off / ctx.sector_size;
                    return csum.verifySectorCsumsParallel(
                        ctx.csum_type,
                        candidate,
                        ctx.sector_size,
                        ctx.expected[start_sec * ctx.csum_sz ..],
                    );
                }
                var off: usize = 0;
                while (off < candidate.len) : (off += ctx.sector_size) {
                    const sec_idx = (rel_off + off) / ctx.sector_size;
                    const exp = ctx.expected[sec_idx * ctx.csum_sz .. (sec_idx + 1) * ctx.csum_sz];
                    const end = @min(off + ctx.sector_size, candidate.len);
                    try csum.verifyCsum(ctx.csum_type, candidate[off..end], exp);
                }
            }
        };
        try self.readDataRangeLocked(logical, buf, ValCtx{
            .csum_type = self.sb.csum_type,
            .sector_size = @intCast(sector_size),
            .csum_sz = csum_sz,
            .expected = expected_csums,
            .read_verify_ns = &self.metrics.read_verify_ns,
        }, ValCtx.validate);
    }

    pub fn lookupDataCsumsIntoLocked(self: *FS, logical: u64, num_sectors: usize, csum_sz: usize, out: []u8) !void {
        const sector_size: u64 = self.sb.sectorsize;
        @memset(out, 0);

        var stack_bits: [4]u64 = @splat(0);
        const heap_filled: ?[]bool = if (num_sectors > 256) try self.allocator.alloc(bool, num_sectors) else null;
        defer if (heap_filled) |hf| self.allocator.free(hf);
        if (heap_filled) |hf| @memset(hf, false);

        const end_addr = logical + @as(u64, num_sectors) * sector_size;

        const Ctx = struct {
            logical: u64,
            end_addr: u64,
            sector_size: u64,
            csum_sz: usize,
            out: []u8,
            stack_bits: *[4]u64,
            heap_filled: ?[]bool,
            filled_count: usize = 0,

            fn fillFromItem(ctx: *@This(), key: ondisk.DiskKey, data: []const u8) void {
                if (key.objectid != c.extent_csum_objectid or key.key_type != c.extent_csum_key) return;
                const item_start = key.offset;
                const item_sectors: u64 = data.len / ctx.csum_sz;
                const item_end = item_start + item_sectors * ctx.sector_size;
                if (item_end <= ctx.logical or item_start >= ctx.end_addr) return;

                const ov_start = @max(item_start, ctx.logical);
                const ov_end = @min(item_end, ctx.end_addr);
                const src_base: usize = @intCast((ov_start - item_start) / ctx.sector_size);
                const dst_base: usize = @intCast((ov_start - ctx.logical) / ctx.sector_size);
                const count: usize = @intCast((ov_end - ov_start) / ctx.sector_size);

                @memcpy(
                    ctx.out[dst_base * ctx.csum_sz .. (dst_base + count) * ctx.csum_sz],
                    data[src_base * ctx.csum_sz .. (src_base + count) * ctx.csum_sz],
                );
                if (ctx.heap_filled) |hf| {
                    for (dst_base .. dst_base + count) |i| {
                        if (!hf[i]) {
                            hf[i] = true;
                            ctx.filled_count += 1;
                        }
                    }
                } else {
                    for (dst_base .. dst_base + count) |i| {
                        const word = i >> 6;
                        const bit: u64 = @as(u64, 1) << @intCast(i & 63);
                        if ((ctx.stack_bits[word] & bit) == 0) {
                            ctx.stack_bits[word] |= bit;
                            ctx.filled_count += 1;
                        }
                    }
                }
            }

            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                ctx.fillFromItem(item.key, item.data);
            }
        };

        var ctx: Ctx = .{
            .logical = logical,
            .end_addr = end_addr,
            .sector_size = sector_size,
            .csum_sz = csum_sz,
            .out = out,
            .stack_bits = &stack_bits,
            .heap_filled = heap_filled,
        };

        if (try self.searchLower(self.csum_root.bytenr, .{
            .objectid = c.extent_csum_objectid,
            .key_type = c.extent_csum_key,
            .offset = logical,
        })) |prev| {
            defer prev.deinit();
            ctx.fillFromItem(prev.key, prev.data);
        }

        if (ctx.filled_count == num_sectors) return;

        if (end_addr > logical + 1) {
            try self.scanRange(
                self.csum_root.bytenr,
                .{ .objectid = c.extent_csum_objectid, .key_type = c.extent_csum_key, .offset = logical + 1 },
                .{ .objectid = c.extent_csum_objectid, .key_type = c.extent_csum_key, .offset = end_addr - 1 },
                &ctx,
                Ctx.onItem,
            );
        }

        if (ctx.filled_count != num_sectors) return FsError.MissingCsum;
    }

    pub fn blockGroups(self: *FS, allocator: std.mem.Allocator) ![]ondisk.BlockGroupItem {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.loadBlockGroupsLocked(allocator);
    }

    pub fn loadBlockGroupsLocked(self: *FS, allocator: std.mem.Allocator) ![]ondisk.BlockGroupItem {
        const tree_root = if ((self.sb.compat_ro_flags & c.compat_ro_block_group_tree) != 0 and self.has_block_group)
            self.block_group_root.bytenr
        else
            self.extent_root.bytenr;

        const min_key: ondisk.DiskKey = .{ .objectid = 0, .key_type = 0, .offset = 0 };
        const max_key: ondisk.DiskKey = .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) };

        const Ctx = struct {
            alloc: std.mem.Allocator,
            bgs: std.ArrayList(ondisk.BlockGroupItem) = .empty,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.block_group_item_key) return;
                const bg = try ondisk.BlockGroupItem.parse(item.key, item.data);
                try ctx.bgs.append(ctx.alloc, bg);
            }
        };
        var ctx: Ctx = .{ .alloc = allocator };
        errdefer ctx.bgs.deinit(allocator);
        try self.scanRange(tree_root, min_key, max_key, &ctx, Ctx.onItem);
        return ctx.bgs.toOwnedSlice(allocator);
    }

    pub fn statFS(self: *FS) StatFSInfo {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        const total = self.sb.total_bytes;
        const used = @min(total, self.sb.bytes_used + self.dirty_bytes_total);
        const free = if (total > used) total - used else 0;
        const lbl = self.sb.labelSlice();
        var info: StatFSInfo = .{
            .total_bytes = total,
            .used_bytes = used,
            .free_bytes = free,
            .sector_size = self.sb.sectorsize,
            .node_size = self.sb.nodesize,
            .label = @splat(0),
            .label_len = lbl.len,
            .fsid = self.sb.fsid,
            .csum_type = self.sb.csum_type,
            .generation = self.sb.generation,
        };
        @memcpy(info.label[0..lbl.len], lbl);
        return info;
    }

    pub fn listSubvolumes(self: *FS, allocator: std.mem.Allocator) ![]SubvolInfo {
        self.lock.lockShared();
        defer self.lock.unlockShared();

        const Backref = struct {
            parent_id: u64,
            dir_id: u64,
            name: []u8,
        };
        var backrefs: std.AutoHashMapUnmanaged(u64, Backref) = .empty;
        defer {
            var it = backrefs.valueIterator();
            while (it.next()) |v| allocator.free(v.name);
            backrefs.deinit(allocator);
        }

        const min_key: ondisk.DiskKey = .{ .objectid = c.first_free_objectid, .key_type = 0, .offset = 0 };
        const max_key: ondisk.DiskKey = .{ .objectid = c.last_free_objectid, .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) };

        const Ctx = struct {
            alloc: std.mem.Allocator,
            map: *std.AutoHashMapUnmanaged(u64, Backref),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.root_backref_key) return;
                const rr = try ondisk.RootRef.parse(item.data);
                const dup = try ctx.alloc.dupe(u8, rr.name);
                errdefer ctx.alloc.free(dup);
                if (try ctx.map.fetchPut(ctx.alloc, item.key.objectid, .{
                    .parent_id = item.key.offset,
                    .dir_id = rr.dirid,
                    .name = dup,
                })) |old| {
                    ctx.alloc.free(old.value.name);
                }
            }
        };
        var ctx: Ctx = .{ .alloc = allocator, .map = &backrefs };
        try self.scanRange(self.sb.root, min_key, max_key, &ctx, Ctx.onItem);

        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(allocator);
        var sv_it = self.subvols.keyIterator();
        while (sv_it.next()) |id_ptr| {
            if (id_ptr.* == c.fs_tree_objectid) continue;
            try ids.append(allocator, id_ptr.*);
        }
        std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));

        var res: std.ArrayList(SubvolInfo) = .empty;
        errdefer {
            for (res.items) |*s| s.deinit(allocator);
            res.deinit(allocator);
        }

        for (ids.items) |id| {
            const ri = self.getSubvolRootLocked(id).?;
            const br = backrefs.get(id);
            const name_dup = if (br) |b| try allocator.dupe(u8, b.name) else try allocator.alloc(u8, 0);
            errdefer allocator.free(name_dup);
            const path_str = try self.resolveSubvolPathLocked(allocator, &backrefs, id, 0);
            errdefer allocator.free(path_str);
            try res.append(allocator, .{
                .id = id,
                .parent_id = if (br) |b| b.parent_id else 0,
                .dir_id = if (br) |b| b.dir_id else 0,
                .name = name_dup,
                .path = path_str,
                .generation = ri.generation,
                .read_only = (ri.flags & c.root_subvol_readonly) != 0,
                .uuid = ri.uuid,
                .parent_uuid = ri.parent_uuid,
                .root_bytenr = ri.bytenr,
                .root_level = ri.level,
            });
        }
        return res.toOwnedSlice(allocator);
    }

    fn resolveSubvolPathLocked(
        self: *FS,
        allocator: std.mem.Allocator,
        backrefs: anytype,
        id: u64,
        depth: usize,
    ) anyerror![]u8 {
        if (id == c.fs_tree_objectid or depth > 64) return try allocator.alloc(u8, 0);
        const br = backrefs.get(id) orelse return try allocator.alloc(u8, 0);
        const parent_sv_path = try self.resolveSubvolPathLocked(allocator, backrefs, br.parent_id, depth + 1);
        defer allocator.free(parent_sv_path);
        const dir_path = try self.resolveDirPathInSubvolLocked(allocator, br.parent_id, br.dir_id);
        defer allocator.free(dir_path);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (parent_sv_path.len > 0) try out.appendSlice(allocator, parent_sv_path);
        if (dir_path.len > 0) {
            if (out.items.len > 0) try out.append(allocator, '/');
            try out.appendSlice(allocator, dir_path);
        }
        if (br.name.len > 0) {
            if (out.items.len > 0) try out.append(allocator, '/');
            try out.appendSlice(allocator, br.name);
        }
        return out.toOwnedSlice(allocator);
    }

    fn resolveDirPathInSubvolLocked(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, dir_ino: u64) ![]u8 {
        const ri = self.getSubvolRootLocked(subvol_id) orelse return try allocator.alloc(u8, 0);
        if (dir_ino == ri.root_dirid) return try allocator.alloc(u8, 0);

        var segs: std.ArrayList([]u8) = .empty;
        defer {
            for (segs.items) |s| allocator.free(s);
            segs.deinit(allocator);
        }

        var cur = dir_ino;
        var depth: usize = 0;
        while (depth < 64 and cur != ri.root_dirid) : (depth += 1) {
            const Ctx = struct {
                alloc: std.mem.Allocator,
                parent: u64 = 0,
                name: ?[]u8 = null,
                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    const refs = ondisk.InodeRef.parseAll(ctx.alloc, item.data) catch return;
                    defer ctx.alloc.free(refs);
                    if (refs.len > 0) {
                        ctx.parent = item.key.offset;
                        ctx.name = try ctx.alloc.dupe(u8, refs[0].name);
                        return ScanError.StopScan;
                    }
                }
            };
            var ctx: Ctx = .{ .alloc = allocator };
            try self.scanRange(
                ri.bytenr,
                .{ .objectid = cur, .key_type = c.inode_ref_key, .offset = 0 },
                .{ .objectid = cur, .key_type = c.inode_ref_key, .offset = std.math.maxInt(u64) },
                &ctx,
                Ctx.onItem,
            );
            const seg = ctx.name orelse break;
            if (seg.len == 0 or ctx.parent == cur) {
                allocator.free(seg);
                break;
            }
            try segs.append(allocator, seg);
            cur = ctx.parent;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var i = segs.items.len;
        while (i > 0) {
            i -= 1;
            if (out.items.len > 0) try out.append(allocator, '/');
            try out.appendSlice(allocator, segs.items[i]);
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn verify(self: *FS) !VerifyReport {
        if (!self.read_only and self.dirty_count_atomic.load(.acquire) > 0) {
            try self.flush(false);
        }
        self.lock.lockShared();
        defer self.lock.unlockShared();

        var report: VerifyReport = .{};
        var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer visited.deinit(self.allocator);

        const checkRoot = struct {
            fn call(fs: *FS, vis: *std.AutoHashMapUnmanaged(u64, void), rep: *VerifyReport, bytenr: u64) !void {
                if (bytenr == 0) return;
                rep.roots_checked += 1;
                try fs.walkTreeBlocks(bytenr, vis, &rep.tree_blocks_checked);
            }
        }.call;

        try checkRoot(self, &visited, &report, self.sb.root);
        try checkRoot(self, &visited, &report, self.sb.chunk_root);
        try checkRoot(self, &visited, &report, self.extent_root.bytenr);
        try checkRoot(self, &visited, &report, self.dev_root.bytenr);
        try checkRoot(self, &visited, &report, self.csum_root.bytenr);
        if (self.has_quota_tree) try checkRoot(self, &visited, &report, self.quota_root.bytenr);
        if (self.has_free_space) try checkRoot(self, &visited, &report, self.free_space_root.bytenr);
        if (self.has_block_group) try checkRoot(self, &visited, &report, self.block_group_root.bytenr);
        if (self.has_uuid_tree) try checkRoot(self, &visited, &report, self.uuid_root.bytenr);
        if (self.has_raid_stripe) try checkRoot(self, &visited, &report, self.raid_stripe_root.bytenr);

        const sector_size: u64 = self.sb.sectorsize;
        var sv_it = self.subvols.iterator();
        while (sv_it.next()) |entry| {
            const ri = entry.value_ptr.*;
            try checkRoot(self, &visited, &report, ri.bytenr);

            var inode_flags: std.AutoHashMapUnmanaged(u64, u64) = .empty;
            defer inode_flags.deinit(self.allocator);

            const Ctx = struct {
                fs: *FS,
                flags: *std.AutoHashMapUnmanaged(u64, u64),
                rep: *VerifyReport,
                sector_size: u64,

                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    switch (item.key.key_type) {
                        c.inode_item_key => {
                            const in = try ondisk.InodeItem.parse(item.data);
                            try ctx.flags.put(ctx.fs.allocator, item.key.objectid, in.flags);
                            if (in.isRegular()) ctx.rep.files_checked += 1;
                        },
                        c.extent_data_key => {
                            const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                            if (fe.extent_type == c.file_extent_inline) {
                                if (fe.file_offset != 0 or fe.ram_bytes == 0 or fe.ram_bytes > ctx.sector_size) {
                                    return FsError.CorruptFilesystem;
                                }
                                if (fe.compression != c.compress_none) {
                                    const plain = try compress.decompressExtent(
                                        ctx.fs.allocator,
                                        fe.compression,
                                        fe.inline_data,
                                        @intCast(fe.ram_bytes),
                                        @intCast(ctx.sector_size),
                                    );
                                    defer ctx.fs.allocator.free(plain);
                                    if (plain.len != fe.ram_bytes) return FsError.CorruptFilesystem;
                                } else if (fe.inline_data.len != fe.ram_bytes) {
                                    return FsError.CorruptFilesystem;
                                }
                                return;
                            }
                            if (fe.extent_type != c.file_extent_reg or fe.disk_bytenr == 0) return;
                            const fl = ctx.flags.get(item.key.objectid) orelse 0;
                            const verify_csum = (fl & c.inode_nodatasum) == 0;
                            if (fe.compression != c.compress_none) {
                                const buf = try ctx.fs.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
                                defer ctx.fs.allocator.free(buf);
                                try ctx.fs.readExtentVerifiedLocked(fe.disk_bytenr, buf, verify_csum);
                                const plain = try compress.decompressExtent(
                                    ctx.fs.allocator,
                                    fe.compression,
                                    buf,
                                    @intCast(fe.ram_bytes),
                                    @intCast(ctx.sector_size),
                                );
                                ctx.fs.allocator.free(plain);
                                ctx.rep.data_sectors_checked += @intCast((fe.disk_num_bytes + ctx.sector_size - 1) / ctx.sector_size);
                            } else {
                                const logical = fe.disk_bytenr + fe.offset;
                                const buf = try ctx.fs.allocator.alloc(u8, @intCast(fe.num_bytes));
                                defer ctx.fs.allocator.free(buf);
                                try ctx.fs.readExtentVerifiedLocked(logical, buf, verify_csum);
                                ctx.rep.data_sectors_checked += @intCast((fe.num_bytes + ctx.sector_size - 1) / ctx.sector_size);
                            }
                        },
                        else => {},
                    }
                }
            };
            var ctx: Ctx = .{
                .fs = self,
                .flags = &inode_flags,
                .rep = &report,
                .sector_size = sector_size,
            };
            try self.scanRange(
                ri.bytenr,
                .{ .objectid = 0, .key_type = 0, .offset = 0 },
                .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
                &ctx,
                Ctx.onItem,
            );
        }

        return report;
    }

    // --- Internal Lookup Helpers ---

    fn lookupInDirLocked(self: *FS, subvol_id: u64, dir_ino: u64, name: []const u8) !?ondisk.DirItem {
        const ri = self.getSubvolRootLocked(subvol_id) orelse return FsError.NotFound;
        const key: ondisk.DiskKey = .{
            .objectid = dir_ino,
            .key_type = c.dir_item_key,
            .offset = csum.nameHash(name),
        };
        const hit = (try self.search(ri.bytenr, key)) orelse return null;
        defer hit.deinit();
        const dis = try ondisk.DirItem.parseAll(self.allocator, hit.data);
        defer self.allocator.free(dis);
        for (dis) |di| {
            if (std.mem.eql(u8, di.name, name)) {
                return .{
                    .location = di.location,
                    .transid = di.transid,
                    .data_len = di.data_len,
                    .name_len = di.name_len,
                    .file_type = di.file_type,
                };
            }
        }
        return null;
    }

    pub fn getInodeLocked(self: *FS, subvol_id: u64, ino: u64) !ondisk.InodeItem {
        if (ino == c.empty_subvol_dir_objectid) {
            return .{ .mode = c.mode_dir | 0o555, .nlink = 2 };
        }
        const ri = self.getSubvolRootLocked(subvol_id) orelse return FsError.NotFound;
        const key: ondisk.DiskKey = .{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 };
        const hit = (try self.search(ri.bytenr, key)) orelse return FsError.NotFound;
        defer hit.deinit();
        return ondisk.InodeItem.parse(hit.data);
    }

    pub fn resolvePathLocked(self: *FS, allocator: std.mem.Allocator, start_subvol: u64, p: []const u8) !ResolvedInode {
        var parts = try splitPath(allocator, p);
        defer freeSplitPath(allocator, &parts);

        var cur_subvol = start_subvol;
        const start_ri = self.getSubvolRootLocked(cur_subvol) orelse return FsError.NotFound;
        var cur_ino = start_ri.root_dirid;
        var cur_name: []const u8 = "/";
        var cur_stub = false;

        for (parts.items) |comp| {
            if (cur_stub) return FsError.NotFound;
            const in = try self.getInodeLocked(cur_subvol, cur_ino);
            if (!in.isDir()) return FsError.NotDir;
            const di = (try self.lookupInDirLocked(cur_subvol, cur_ino, comp)) orelse return FsError.NotFound;
            if (di.location.key_type == c.root_item_key) {
                const lk: SubvolLinkKey = .{
                    .parent_subvol = cur_subvol,
                    .dir_id = cur_ino,
                    .name = comp,
                };
                if (self.subvol_links.get(lk)) |link_id| {
                    if (link_id == di.location.objectid) {
                        const child_sv = self.getSubvolRootLocked(di.location.objectid) orelse return FsError.NotFound;
                        cur_subvol = di.location.objectid;
                        cur_ino = child_sv.root_dirid;
                        cur_stub = false;
                    } else {
                        cur_ino = c.empty_subvol_dir_objectid;
                        cur_stub = true;
                    }
                } else {
                    cur_ino = c.empty_subvol_dir_objectid;
                    cur_stub = true;
                }
            } else if (di.location.objectid == c.empty_subvol_dir_objectid) {
                cur_ino = c.empty_subvol_dir_objectid;
                cur_stub = true;
            } else {
                cur_ino = di.location.objectid;
                cur_stub = false;
            }
            cur_name = comp;
        }

        var in = try self.getInodeLocked(cur_subvol, cur_ino);
        if (!cur_stub) self.applyDirtyToInodeLocked(cur_subvol, cur_ino, &in);
        return .{
            .subvol_id = cur_subvol,
            .ino = cur_ino,
            .name = try allocator.dupe(u8, cur_name),
            .item = in,
            .is_empty_subvol_stub = cur_stub,
        };
    }

    pub fn maxInlineSize(self: *const FS) u64 {
        const m = @as(u64, self.sb.sectorsize) - 1;
        const half_leaf: u64 = (@as(u64, self.sb.nodesize) - c.header_size) / 2 - c.file_extent_inline_offset - c.item_size - 64;
        return @min(@min(m, 2048), half_leaf);
    }

    /// Zero-allocation summary of `user.DOSATTRIB` and NT EA total size (`sum(5 + EaNameLen + EaValLen)`)
    /// for `(subvol_id, ino)`. Caller holds `self.lock`.
    pub fn queryXattrMetaByInoLocked(self: *FS, subvol_id: u64, ino: u64, is_stub: bool) XattrMeta {
        if (is_stub) return .{};
        const ri = self.getSubvolRootLocked(subvol_id) orelse return .{};
        const Ctx = struct {
            meta: XattrMeta = .{},
            ads_layout: ads_mod.AdsLayout,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                var pos: usize = 0;
                while (pos + c.dir_item_hdr_size <= item.data.len) {
                    const data_len = std.mem.readInt(u16, item.data[pos + 25 ..][0..2], .little);
                    const name_len = std.mem.readInt(u16, item.data[pos + 27 ..][0..2], .little);
                    const end = pos + c.dir_item_hdr_size + @as(usize, name_len) + @as(usize, data_len);
                    if (end > item.data.len) break;
                    const name = item.data[pos + c.dir_item_hdr_size .. pos + c.dir_item_hdr_size + name_len];
                    const val = item.data[pos + c.dir_item_hdr_size + name_len .. end];
                    pos = end;
                    if (std.ascii.eqlIgnoreCase(name, "user.DOSATTRIB")) {
                        if (parseDosAttrib(val)) |dos| {
                            ctx.meta.has_dos_attrib = true;
                            ctx.meta.dos_attrib = dos;
                        }
                    } else if (ctx.ads_layout == .winbtrfs) {
                        if (std.ascii.eqlIgnoreCase(name, "user.EA")) {
                            if (ads_mod.computePackedEaSizeFromBlob(val)) |packed_sz| {
                                ctx.meta.ea_size = packed_sz;
                            }
                        }
                    } else if (std.ascii.eqlIgnoreCase(name, ads_mod.xattr_winbtrfs_case_sensitive)) {
                        // Hide user.casesensitive (per-dir case sensitivity marker) from NT EA size.
                    } else if (name.len > 9 and std.ascii.eqlIgnoreCase(name[0..9], "user.ads.")) {
                        // Named streams (`user.ads.*`) are internal ADS backing store; never count in NT EA size.
                    } else if (std.mem.startsWith(u8, name, "user.") and name.len > 5) {
                        const ea_name_len = name.len - 5;
                        if (ea_name_len <= 255 and val.len <= 65535) {
                            ctx.meta.ea_size +|= @intCast(5 + ea_name_len + val.len);
                        }
                    }
                }
            }
        };
        var ctx: Ctx = .{ .ads_layout = self.ads_layout };
        self.scanRange(
            ri.bytenr,
            .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = 0 },
            .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = std.math.maxInt(u64) },
            &ctx,
            Ctx.onItem,
        ) catch return .{};
        return ctx.meta;
    }

    pub fn queryXattrMetaByIno(self: *FS, subvol_id: u64, ino: u64, is_stub: bool) XattrMeta {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.queryXattrMetaByInoLocked(subvol_id, ino, is_stub);
    }

    /// Lists all extended attributes `(name, value)` on `(subvol_id, ino)` sorted by name.
    pub fn listXattrsWithValuesByIno(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, ino: u64, is_stub: bool) ![]XattrEntry {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        if (is_stub) return try allocator.alloc(XattrEntry, 0);

        const ri = self.getSubvolRootLocked(subvol_id) orelse return FsError.NotFound;
        var out: std.ArrayList(XattrEntry) = .empty;
        errdefer {
            for (out.items) |*e| e.deinit(allocator);
            out.deinit(allocator);
        }

        const Ctx = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(XattrEntry),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                const dis = try ondisk.DirItem.parseAll(ctx.alloc, item.data);
                defer ctx.alloc.free(dis);
                for (dis) |di| {
                    const n_dup = try ctx.alloc.dupe(u8, di.name);
                    errdefer ctx.alloc.free(n_dup);
                    const v_dup = try ctx.alloc.dupe(u8, di.data);
                    try ctx.list.append(ctx.alloc, .{ .name = n_dup, .value = v_dup });
                }
            }
        };
        var ctx: Ctx = .{ .alloc = allocator, .list = &out };
        try self.scanRange(
            ri.bytenr,
            .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = 0 },
            .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = std.math.maxInt(u64) },
            &ctx,
            Ctx.onItem,
        );
        std.mem.sort(XattrEntry, out.items, {}, struct {
            fn lt(_: void, a: XattrEntry, b: XattrEntry) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lt);
        return out.toOwnedSlice(allocator);
    }

    pub fn getXattrByIno(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, ino: u64, is_stub: bool, name: []const u8) ![]u8 {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        if (is_stub) return FsError.NotFound;

        const ri = self.getSubvolRootLocked(subvol_id) orelse return FsError.NotFound;
        const xkey: ondisk.DiskKey = .{
            .objectid = ino,
            .key_type = c.xattr_item_key,
            .offset = csum.nameHash(name),
        };
        const hit = (try self.search(ri.bytenr, xkey)) orelse return FsError.NotFound;
        defer hit.deinit();
        const dis = try ondisk.DirItem.parseAll(allocator, hit.data);
        defer allocator.free(dis);
        for (dis) |di| {
            if (std.mem.eql(u8, di.name, name)) {
                return try allocator.dupe(u8, di.data);
            }
        }
        return FsError.NotFound;
    }

    pub fn setVolumeLabel(self: *FS, new_label: []const u8) !void {
        return subvol_ops.setVolumeLabel(self, new_label);
    }

    pub fn setXattrByIno(self: *FS, subvol_id: u64, ino: u64, name: []const u8, value: []const u8) !void {
        return write_ops.setXattrByIno(self, subvol_id, ino, name, value);
    }

    pub fn removeXattrByIno(self: *FS, subvol_id: u64, ino: u64, name: []const u8) !bool {
        return write_ops.removeXattrByIno(self, subvol_id, ino, name);
    }

    pub fn createInodeFull(
        self: *FS,
        target_path: []const u8,
        mode: u32,
        is_dir: bool,
        dos_attrib: ?u32,
        ea_ops: []const write_ops.EaOp,
        acl_bytes: ?[]const u8,
    ) !write_ops.CreateFullResult {
        return write_ops.createInodeFull(self, target_path, mode, is_dir, dos_attrib, ea_ops, acl_bytes);
    }

    pub fn createSymlinkFull(
        self: *FS,
        target_path: []const u8,
        symlink_target: []const u8,
        is_dir_symlink: bool,
        dos_attrib: ?u32,
        acl_bytes: ?[]const u8,
    ) !write_ops.CreateFullResult {
        return write_ops.createSymlinkFull(self, target_path, symlink_target, is_dir_symlink, dos_attrib, acl_bytes);
    }

    pub fn overwriteInodeFull(
        self: *FS,
        subvol_id: u64,
        ino: u64,
        new_perm: ?u32,
        dos_attrib: ?u32,
        ea_ops: ?[]const write_ops.EaOp,
    ) !write_ops.SetBasicWithDosResult {
        return write_ops.overwriteInodeFull(self, subvol_id, ino, new_perm, dos_attrib, ea_ops);
    }

    pub fn convertInodeToSymlink(
        self: *FS,
        subvol_id: u64,
        ino: u64,
        link_path: []const u8,
        target: []const u8,
        mark_dir_symlink: bool,
    ) !XattrMeta {
        return write_ops.convertInodeToSymlink(self, subvol_id, ino, link_path, target, mark_dir_symlink);
    }

    pub fn clearSymlinkReparse(
        self: *FS,
        subvol_id: u64,
        ino: u64,
        link_path: []const u8,
        restore_as_dir: bool,
    ) !XattrMeta {
        return write_ops.clearSymlinkReparse(self, subvol_id, ino, link_path, restore_as_dir);
    }

    pub fn unlinkPathKeepOrphan(self: *FS, p: []const u8, keep_orphan_if_last_link: bool) !write_ops.UnlinkResult {
        return write_ops.unlinkPathKeepOrphan(self, p, keep_orphan_if_last_link);
    }

    pub fn unlinkPathKeepOrphanExpected(
        self: *FS,
        p: []const u8,
        expected_subvol: ?u64,
        expected_ino: ?u64,
        keep_orphan_if_last_link: bool,
    ) !write_ops.UnlinkResult {
        return write_ops.unlinkPathKeepOrphanExpected(self, p, expected_subvol, expected_ino, keep_orphan_if_last_link);
    }

    pub fn purgeOrphanInode(self: *FS, subvol_id: u64, ino: u64) !void {
        return write_ops.purgeOrphanInode(self, subvol_id, ino);
    }

    pub fn renameKeepOrphan(self: *FS, old_path: []const u8, new_path: []const u8, keep_victim_orphan: bool) !write_ops.RenameOrphanResult {
        return write_ops.renameKeepOrphan(self, old_path, new_path, keep_victim_orphan);
    }

    pub fn renameKeepOrphanExpected(
        self: *FS,
        old_path: []const u8,
        new_path: []const u8,
        expected_src_sv: ?u64,
        expected_src_ino: ?u64,
        keep_victim_orphan: bool,
    ) !write_ops.RenameOrphanResult {
        return write_ops.renameKeepOrphanExpected(self, old_path, new_path, expected_src_sv, expected_src_ino, keep_victim_orphan);
    }

    pub fn applyEaBatchByIno(self: *FS, subvol_id: u64, ino: u64, ops: []const write_ops.EaOp) !XattrMeta {
        return write_ops.applyEaBatchByIno(self, subvol_id, ino, ops);
    }

    pub fn createFileReturningStatWithOwner(self: *FS, p: []const u8, mode: u32, uid: u32, gid: u32) !StatInfo {
        return write_ops.createFileReturningStatWithOwner(self, p, mode, uid, gid);
    }

    pub fn mkdirReturningStatWithOwner(self: *FS, p: []const u8, mode: u32, uid: u32, gid: u32) !StatInfo {
        return write_ops.mkdirReturningStatWithOwner(self, p, mode, uid, gid);
    }

    pub fn createSymlinkFullWithOwner(
        self: *FS,
        target_path: []const u8,
        symlink_target: []const u8,
        is_dir_symlink: bool,
        dos_attrib: ?u32,
        acl_bytes: ?[]const u8,
        uid: u32,
        gid: u32,
    ) !write_ops.CreateFullResult {
        return write_ops.createSymlinkFullWithOwner(self, target_path, symlink_target, is_dir_symlink, dos_attrib, acl_bytes, uid, gid);
    }

    pub fn createInodeFullWithOwner(
        self: *FS,
        target_path: []const u8,
        mode: u32,
        is_dir: bool,
        dos_attrib: ?u32,
        ea_ops: []const write_ops.EaOp,
        acl_bytes: ?[]const u8,
        uid: u32,
        gid: u32,
    ) !write_ops.CreateFullResult {
        return write_ops.createInodeFullWithOwner(self, target_path, mode, is_dir, dos_attrib, ea_ops, acl_bytes, uid, gid);
    }

    pub fn chownByIno(self: *FS, subvol_id: u64, ino: u64, new_uid: ?u32, new_gid: ?u32) !void {
        return write_ops.chownByIno(self, subvol_id, ino, new_uid, new_gid);
    }

    pub fn isDirCaseSensitiveByInoLocked(self: *FS, subvol_id: u64, ino: u64) bool {
        if (ino == c.empty_subvol_dir_objectid) return false;
        const ri = self.getSubvolRootLocked(subvol_id) orelse return false;
        const key: ondisk.DiskKey = .{
            .objectid = ino,
            .key_type = c.xattr_item_key,
            .offset = csum.nameHash(ads_mod.xattr_winbtrfs_case_sensitive),
        };
        const hit = (self.search(ri.bytenr, key) catch return false) orelse return false;
        defer hit.deinit();
        var pos: usize = 0;
        while (pos + c.dir_item_hdr_size <= hit.data.len) {
            const data_len = std.mem.readInt(u16, hit.data[pos + 25 ..][0..2], .little);
            const name_len = std.mem.readInt(u16, hit.data[pos + 27 ..][0..2], .little);
            const end = pos + c.dir_item_hdr_size + @as(usize, name_len) + @as(usize, data_len);
            if (end > hit.data.len) break;
            const name = hit.data[pos + c.dir_item_hdr_size .. pos + c.dir_item_hdr_size + name_len];
            const val = hit.data[pos + c.dir_item_hdr_size + name_len .. end];
            pos = end;
            if (std.mem.eql(u8, name, ads_mod.xattr_winbtrfs_case_sensitive)) {
                return val.len == 1 and val[0] == '1';
            }
        }
        return false;
    }

    pub fn getDirCaseSensitiveByIno(self: *FS, subvol_id: u64, ino: u64, is_stub: bool) !bool {
        if (is_stub or ino == c.empty_subvol_dir_objectid) return false;
        self.lock.lockShared();
        defer self.lock.unlockShared();
        const in = try self.getInodeLocked(subvol_id, ino);
        if (!in.isDir()) return FsError.NotDir;
        return self.isDirCaseSensitiveByInoLocked(subvol_id, ino);
    }

    pub fn getDirCaseSensitiveInSubvol(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, p: []const u8) !bool {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var r = try self.resolvePathLocked(allocator, subvol_id, p);
        defer r.deinit(allocator);
        if (!r.item.isDir()) return FsError.NotDir;
        if (r.is_empty_subvol_stub or r.ino == c.empty_subvol_dir_objectid) return false;
        return self.isDirCaseSensitiveByInoLocked(r.subvol_id, r.ino);
    }

    pub fn getDirCaseSensitive(self: *FS, allocator: std.mem.Allocator, p: []const u8) !bool {
        return self.getDirCaseSensitiveInSubvol(allocator, self.defaultSubvolId(), p);
    }

    pub fn setDirCaseSensitiveByIno(self: *FS, subvol_id: u64, ino: u64, enable: bool) !void {
        return write_ops.setDirCaseSensitiveByIno(self, subvol_id, ino, enable);
    }

    pub fn setDirCaseSensitiveInSubvol(self: *FS, subvol_id: u64, p: []const u8, enable: bool) !void {
        return write_ops.setDirCaseSensitiveInSubvol(self, subvol_id, p, enable);
    }

    pub fn setDirCaseSensitive(self: *FS, p: []const u8, enable: bool) !void {
        return write_ops.setDirCaseSensitive(self, p, enable);
    }

    pub fn setBasicWithDosAttribByIno(
        self: *FS,
        subvol_id: u64,
        ino: u64,
        atime: ?ondisk.Timespec,
        mtime: ?ondisk.Timespec,
        ctime: ?ondisk.Timespec,
        new_perm: ?u32,
        dos_attrib_update: ?u32,
    ) !write_ops.SetBasicWithDosResult {
        return write_ops.setBasicWithDosAttribByIno(self, subvol_id, ino, atime, mtime, ctime, new_perm, dos_attrib_update);
    }

    // --- Extended Attribute Read Operations ---

    pub fn listXattrs(self: *FS, allocator: std.mem.Allocator, p: []const u8) ![][]u8 {
        self.lock.lockShared();
        defer self.lock.unlockShared();

        var r = try self.resolvePathLocked(allocator, self.default_subvol, p);
        defer r.deinit(allocator);
        if (r.is_empty_subvol_stub) return try allocator.alloc([]u8, 0);

        const ri = self.getSubvolRootLocked(r.subvol_id) orelse return FsError.NotFound;
        var names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (names.items) |n| allocator.free(n);
            names.deinit(allocator);
        }

        const Ctx = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList([]u8),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                const dis = try ondisk.DirItem.parseAll(ctx.alloc, item.data);
                defer ctx.alloc.free(dis);
                for (dis) |di| {
                    try ctx.list.append(ctx.alloc, try ctx.alloc.dupe(u8, di.name));
                }
            }
        };
        var ctx: Ctx = .{ .alloc = allocator, .list = &names };
        try self.scanRange(
            ri.bytenr,
            .{ .objectid = r.ino, .key_type = c.xattr_item_key, .offset = 0 },
            .{ .objectid = r.ino, .key_type = c.xattr_item_key, .offset = std.math.maxInt(u64) },
            &ctx,
            Ctx.onItem,
        );
        std.mem.sort([]u8, names.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        return names.toOwnedSlice(allocator);
    }

    pub fn getXattr(self: *FS, allocator: std.mem.Allocator, p: []const u8, name: []const u8) ![]u8 {
        self.lock.lockShared();
        defer self.lock.unlockShared();

        var r = try self.resolvePathLocked(allocator, self.default_subvol, p);
        defer r.deinit(allocator);
        if (r.is_empty_subvol_stub) return FsError.NotFound;

        const ri = self.getSubvolRootLocked(r.subvol_id) orelse return FsError.NotFound;
        const xkey: ondisk.DiskKey = .{
            .objectid = r.ino,
            .key_type = c.xattr_item_key,
            .offset = csum.nameHash(name),
        };
        const hit = (try self.search(ri.bytenr, xkey)) orelse return FsError.NotFound;
        defer hit.deinit();
        const dis = try ondisk.DirItem.parseAll(allocator, hit.data);
        defer allocator.free(dis);
        for (dis) |di| {
            if (std.mem.eql(u8, di.name, name)) {
                return try allocator.dupe(u8, di.data);
            }
        }
        return FsError.NotFound;
    }

    // --- Single-Device COW Write, Subvolume, Reflink & Writeback Operations ---

    const write_ops = @import("write.zig");
    const subvol_ops = @import("subvol.zig");
    const maint_ops = @import("ops.zig");
    const quota_ops = @import("quota.zig");
    const verity_ops = @import("verity.zig");
    const sendrecv_ops = @import("sendrecv.zig");

    pub fn setDefaultSubvol(self: *FS, id_or_path: []const u8) !u64 {
        return subvol_ops.setDefaultSubvol(self, id_or_path);
    }
    pub fn quotaShow(self: *FS, allocator: std.mem.Allocator) !quota_ops.QuotaReport {
        return quota_ops.quotaShow(self, allocator);
    }
    pub fn quotaEnable(self: *FS, simple: bool) !void {
        return quota_ops.quotaEnable(self, simple);
    }
    pub fn quotaSetLimit(self: *FS, subvol_path_or_id: []const u8, max_ref: u64, max_excl: ?u64) !u64 {
        return quota_ops.quotaSetLimit(self, subvol_path_or_id, max_ref, max_excl);
    }
    pub fn enableVerity(self: *FS, p: []const u8) !verity_ops.DigestString {
        return verity_ops.enableVerity(self, p);
    }
    pub fn measureVerity(self: *FS, p: []const u8) !verity_ops.DigestString {
        return verity_ops.measureVerity(self, p);
    }
    pub fn send(self: *FS, subvol_path: []const u8, writer: anytype, opts: sendrecv_ops.SendOptions) !void {
        return sendrecv_ops.send(self, subvol_path, writer, opts);
    }
    pub fn receive(self: *FS, target_dir_path: []const u8, reader: anytype) !sendrecv_ops.ReceiveReport {
        return sendrecv_ops.receive(self, target_dir_path, reader);
    }

    pub fn scrub(self: *FS, repair: bool) !maint_ops.ScrubReport {
        return maint_ops.scrub(self, repair);
    }
    pub fn balance(self: *FS, opts: maint_ops.BalanceOptions) !maint_ops.BalanceReport {
        return maint_ops.balance(self, opts);
    }
    pub fn discard(self: *FS) !maint_ops.DiscardReport {
        return maint_ops.discard(self);
    }

    pub fn createFile(self: *FS, p: []const u8, mode: u32) !void {
        return write_ops.createFile(self, p, mode);
    }
    pub fn createFileReturningStat(self: *FS, p: []const u8, mode: u32) !StatInfo {
        return write_ops.createFileReturningStat(self, p, mode);
    }
    pub fn writeFile(self: *FS, p: []const u8, data: []const u8, mode: u32) !void {
        return write_ops.writeFile(self, p, data, mode);
    }
    pub fn writeFileWithOptions(self: *FS, p: []const u8, data: []const u8, mode: u32, opts: write_ops.WriteOpts) !void {
        return write_ops.writeFileWithOptions(self, p, data, mode, opts);
    }
    pub fn link(self: *FS, existing_path: []const u8, new_link_path: []const u8) !void {
        return write_ops.link(self, existing_path, new_link_path);
    }
    pub fn setXattr(self: *FS, p: []const u8, name: []const u8, value: []const u8) !void {
        return write_ops.setXattr(self, p, name, value);
    }
    pub fn removeXattr(self: *FS, p: []const u8, name: []const u8) !void {
        return write_ops.removeXattr(self, p, name);
    }
    pub fn chattr(self: *FS, p: []const u8, spec: []const u8) !void {
        return write_ops.chattr(self, p, spec);
    }
    pub fn createSubvolume(self: *FS, p: []const u8) !u64 {
        return subvol_ops.createSubvolume(self, p);
    }
    pub fn createSnapshot(self: *FS, src_path: []const u8, dst_path: []const u8, read_only: bool) !u64 {
        return subvol_ops.createSnapshot(self, src_path, dst_path, read_only);
    }
    pub fn deleteSubvolume(self: *FS, p: []const u8) !void {
        return subvol_ops.deleteSubvolume(self, p);
    }
    pub fn setSubvolumeReadOnly(self: *FS, p: []const u8, read_only: bool) !void {
        return subvol_ops.setSubvolumeReadOnly(self, p, read_only);
    }
    pub fn cloneFile(self: *FS, src_path: []const u8, dst_path: []const u8) !void {
        return subvol_ops.cloneFile(self, src_path, dst_path);
    }
    pub fn cloneRange(self: *FS, src_path: []const u8, dst_path: []const u8, src_off: u64, dst_off: u64, length: u64) !void {
        return subvol_ops.cloneRange(self, src_path, dst_path, src_off, dst_off, length);
    }
    pub fn cloneRangeByIno(self: *FS, src_subvol: u64, src_ino: u64, dst_subvol: u64, dst_ino: u64, src_off: u64, dst_off: u64, length: u64) !void {
        return subvol_ops.cloneRangeByIno(self, src_subvol, src_ino, dst_subvol, dst_ino, src_off, dst_off, length);
    }
    pub fn writeAt(self: *FS, p: []const u8, data: []const u8, off: u64) !usize {
        return write_ops.writeAt(self, p, data, off);
    }
    pub fn writeAtByInoExt(self: *FS, subvol_id: u64, ino: u64, data: []const u8, off: u64, write_to_eof: bool, constrained_io: bool) !WriteByInoResult {
        return write_ops.writeAtByInoExt(self, subvol_id, ino, data, off, write_to_eof, constrained_io);
    }
    pub fn truncate(self: *FS, p: []const u8, size: u64) !void {
        return write_ops.truncate(self, p, size);
    }
    pub fn truncateByIno(self: *FS, subvol_id: u64, ino: u64, new_size: u64, set_alloc_only: bool) !StatInfo {
        return write_ops.truncateByIno(self, subvol_id, ino, new_size, set_alloc_only);
    }
    pub fn mkdir(self: *FS, p: []const u8, mode: u32) !void {
        return write_ops.mkdir(self, p, mode);
    }
    pub fn mkdirReturningStat(self: *FS, p: []const u8, mode: u32) !StatInfo {
        return write_ops.mkdirReturningStat(self, p, mode);
    }
    pub fn symlink(self: *FS, target: []const u8, link_path: []const u8) !void {
        return write_ops.symlink(self, target, link_path);
    }
    pub fn remove(self: *FS, p: []const u8) !void {
        return write_ops.remove(self, p);
    }
    pub fn rename(self: *FS, old_path: []const u8, new_path: []const u8) !void {
        return write_ops.rename(self, old_path, new_path);
    }
    pub fn setTimes(self: *FS, p: []const u8, atime: ?ondisk.Timespec, mtime: ?ondisk.Timespec, ctime: ?ondisk.Timespec) !void {
        return write_ops.setTimes(self, p, atime, mtime, ctime);
    }
    pub fn chmod(self: *FS, p: []const u8, perm: u32) !void {
        return write_ops.chmod(self, p, perm);
    }
    pub fn setBasicByIno(self: *FS, subvol_id: u64, ino: u64, atime: ?ondisk.Timespec, mtime: ?ondisk.Timespec, ctime: ?ondisk.Timespec, new_perm: ?u32) !StatInfo {
        return write_ops.setBasicByIno(self, subvol_id, ino, atime, mtime, ctime, new_perm);
    }
    pub fn flush(self: *FS, do_sync: bool) !void {
        return write_ops.flush(self, do_sync);
    }
    pub fn flushIfOlderThan(self: *FS, max_age_ms: u64, do_sync: bool) !void {
        if (self.dirty_count_atomic.load(.acquire) == 0) return;
        const since = self.dirty_since_ms.load(.acquire);
        if (since == 0) return;
        const now = ondisk.monotonicMillis();
        if (now >= since and now - since >= max_age_ms) {
            try write_ops.flush(self, do_sync);
        }
    }
};

pub fn readBestSuperblock(dev: blockdev.Device) !ondisk.Superblock {
    return readBestSuperblockWithAlloc(std.heap.page_allocator, dev);
}

pub fn readBestSuperblockWithAlloc(allocator: std.mem.Allocator, dev: blockdev.Device) !ondisk.Superblock {
    if (dev.zonedInfo()) |zi| {
        if (@import("zoned.zig").readBestSuperblock(allocator, dev)) |sb| {
            return sb;
        } else |err| {
            if (zi.model == .host_managed) return err;
        }
    }
    var best: ?ondisk.Superblock = null;
    var buf: [c.superblock_size]u8 = undefined;
    for (c.superblock_offsets) |off| {
        if (off + c.superblock_size > dev.size()) continue;
        _ = dev.readAt(&buf, off) catch continue;
        const sb = ondisk.Superblock.parse(&buf, off) catch continue;
        if (best == null or sb.generation > best.?.generation) {
            best = sb;
        }
    }
    return best orelse FsError.NoValidSuperblock;
}

pub fn splitPath(allocator: std.mem.Allocator, p: []const u8) !std.ArrayList([]u8) {
    var parts: std.ArrayList([]u8) = .empty;
    errdefer freeSplitPath(allocator, &parts);

    var i: usize = 0;
    while (i < p.len) {
        while (i < p.len and (p[i] == '/' or p[i] == '\\')) : (i += 1) {}
        if (i >= p.len) break;
        const start = i;
        while (i < p.len and p[i] != '/' and p[i] != '\\') : (i += 1) {}
        const seg = p[start..i];
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len > 0) {
                allocator.free(parts.pop().?);
            }
            continue;
        }
        try parts.append(allocator, try allocator.dupe(u8, seg));
    }
    return parts;
}

pub fn freeSplitPath(allocator: std.mem.Allocator, parts: *std.ArrayList([]u8)) void {
    for (parts.items) |seg| allocator.free(seg);
    parts.deinit(allocator);
}

pub fn modeToFileType(mode: u32) u8 {
    return switch (mode & c.mode_type_mask) {
        c.mode_reg => c.ft_reg_file,
        c.mode_dir => c.ft_dir,
        c.mode_symlink => c.ft_symlink,
        c.mode_fifo => c.ft_fifo,
        c.mode_chrdev => c.ft_chrdev,
        c.mode_blkdev => c.ft_blkdev,
        c.mode_sock => c.ft_sock,
        else => c.ft_unknown,
    };
}

pub fn statInfoFromInode(subvol_id: u64, ino: u64, item: ondisk.InodeItem) StatInfo {
    return .{
        .subvol_id = subvol_id,
        .ino = ino,
        .size = item.size,
        .nbytes = item.nbytes,
        .nlink = item.nlink,
        .uid = item.uid,
        .gid = item.gid,
        .mode = item.mode,
        .flags = item.flags,
        .file_type = modeToFileType(item.mode),
        .atime = item.atime,
        .mtime = item.mtime,
        .ctime = item.ctime,
        .otime = item.otime,
    };
}

fn fileInfoFromResolved(allocator: std.mem.Allocator, r: ResolvedInode) std.mem.Allocator.Error!FileInfo {
    return .{
        .subvol_id = r.subvol_id,
        .ino = r.ino,
        .name = try allocator.dupe(u8, r.name),
        .size = r.item.size,
        .nbytes = r.item.nbytes,
        .nlink = r.item.nlink,
        .uid = r.item.uid,
        .gid = r.item.gid,
        .mode = r.item.mode,
        .flags = r.item.flags,
        .file_type = modeToFileType(r.item.mode),
        .atime = r.item.atime,
        .mtime = r.item.mtime,
        .ctime = r.item.ctime,
        .otime = r.item.otime,
    };
}
