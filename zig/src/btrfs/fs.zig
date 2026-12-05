const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const compress = @import("compress.zig");
const ondisk = @import("ondisk.zig");
const chunk = @import("chunk.zig");
const btree = @import("btree.zig");

pub const FsError = error{
    NotFound,
    NotDir,
    IsDir,
    AlreadyExists,
    NotEmpty,
    ReadOnlyFs,
    InvalidPath,
    NoSpace,
    Unsupported,
    NotSymlink,
    NoValidSuperblock,
    MissingCsum,
    CorruptFilesystem,
    EndOfFile,
    OutOfMemory,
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

pub fn freeDirEntries(allocator: std.mem.Allocator, entries: []DirEntry) void {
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

/// Sentinel used to stop ScanRange early without signalling an error.
pub const ScanError = error{StopScan};

/// Opened Btrfs filesystem instance.
pub const FS = struct {
    allocator: std.mem.Allocator,
    lock: blockdev.RwLock = .{},
    cache_lock: blockdev.RwLock = .{},
    dev: blockdev.Device,
    read_only: bool,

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

    subvols: std.AutoHashMapUnmanaged(u64, ondisk.RootItem) = .empty,
    subvol_links: std.HashMapUnmanaged(SubvolLinkKey, u64, SubvolLinkContext, 80) = .empty,
    default_subvol: u64 = c.fs_tree_objectid,

    node_cache: std.AutoHashMapUnmanaged(u64, *btree.TreeNode) = .empty,

    pub fn open(allocator: std.mem.Allocator, dev: blockdev.Device) !*FS {
        const sb = try readBestSuperblock(dev);
        if (sb.num_devices != 1) return FsError.Unsupported;

        const unsupported_incompat =
            c.incompat_raid56 | c.incompat_raid1c34 | c.incompat_zoned |
            c.incompat_extent_tree_v2 | c.incompat_raid_stripe_tree;
        if ((sb.incompat_flags & unsupported_incompat) != 0) return FsError.Unsupported;

        const self = try allocator.create(FS);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .dev = dev,
            .read_only = dev.readOnly(),
            .sb = sb,
            .chunks = chunk.ChunkMap.init(allocator, sb.dev_item.devid),
        };
        errdefer self.deinitInner();

        try self.chunks.loadSysChunkArray(sb.sys_chunk_array[0..sb.sys_chunk_array_size]);
        try self.loadChunkTreeLocked();
        try self.loadRootTreeLocked();
        return self;
    }

    pub fn close(self: *FS) void {
        const alloc = self.allocator;
        self.deinitInner();
        alloc.destroy(self);
    }

    fn deinitInner(self: *FS) void {
        self.clearSubvolLinks();
        self.subvol_links.deinit(self.allocator);
        self.subvols.deinit(self.allocator);
        self.clearNodeCache();
        self.node_cache.deinit(self.allocator);
        self.chunks.deinit();
    }

    fn clearSubvolLinks(self: *FS) void {
        var it = self.subvol_links.keyIterator();
        while (it.next()) |k| {
            self.allocator.free(k.name);
        }
        self.subvol_links.clearRetainingCapacity();
    }

    fn clearNodeCache(self: *FS) void {
        var it = self.node_cache.valueIterator();
        while (it.next()) |node_ptr| {
            node_ptr.*.deinit(self.allocator);
            self.allocator.destroy(node_ptr.*);
        }
        self.node_cache.clearRetainingCapacity();
    }

    pub fn cachePutNode(self: *FS, bytenr: u64, node: *btree.TreeNode) std.mem.Allocator.Error!void {
        self.cache_lock.lockExclusive();
        defer self.cache_lock.unlockExclusive();
        if (self.node_cache.fetchPut(self.allocator, bytenr, node) catch |err| return err) |old| {
            if (old.value != node) {
                old.value.deinit(self.allocator);
                self.allocator.destroy(old.value);
            }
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

    pub fn loadChunkTreeLocked(self: *FS) !void {
        const root_node = try self.readNode(self.sb.chunk_root);
        self.chunk_tree_uuid = root_node.header.chunk_tree_uuid;

        const min_key: ondisk.DiskKey = .{ .objectid = c.first_chunk_tree_objectid, .key_type = c.chunk_item_key, .offset = 0 };
        const max_key: ondisk.DiskKey = .{ .objectid = c.first_chunk_tree_objectid, .key_type = c.chunk_item_key, .offset = std.math.maxInt(u64) };

        const Ctx = struct {
            fs: *FS,
            fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
                const parsed = try ondisk.ChunkItem.parse(ctx.fs.allocator, item.key.offset, item.data);
                try ctx.fs.chunks.addOwned(parsed.item);
            }
        };
        var ctx: Ctx = .{ .fs = self };
        try self.scanRange(self.sb.chunk_root, min_key, max_key, &ctx, Ctx.onItem);
    }

    pub fn loadRootTreeLocked(self: *FS) !void {
        self.subvols.clearRetainingCapacity();
        self.clearSubvolLinks();
        self.has_free_space = false;
        self.has_block_group = false;

        const min_key: ondisk.DiskKey = .{ .objectid = 0, .key_type = 0, .offset = 0 };
        const max_key: ondisk.DiskKey = .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) };

        const Ctx = struct {
            fs: *FS,
            fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
                if (item.key.key_type == c.root_backref_key) {
                    const rr = try ondisk.RootRef.parse(item.data);
                    const name_dup = try ctx.fs.allocator.dupe(u8, rr.name);
                    errdefer ctx.fs.allocator.free(name_dup);
                    const lk: SubvolLinkKey = .{
                        .parent_subvol = item.key.offset,
                        .dir_id = rr.dirid,
                        .name = name_dup,
                    };
                    if (try ctx.fs.subvol_links.fetchPut(ctx.fs.allocator, lk, item.key.objectid)) |old| {
                        ctx.fs.allocator.free(old.key.name);
                    }
                    return;
                }
                if (item.key.key_type != c.root_item_key) return;
                const ri = try ondisk.RootItem.parse(item.data);
                switch (item.key.objectid) {
                    c.extent_tree_objectid => ctx.fs.extent_root = ri,
                    c.dev_tree_objectid => ctx.fs.dev_root = ri,
                    c.csum_tree_objectid => ctx.fs.csum_root = ri,
                    c.free_space_tree_objectid => {
                        ctx.fs.free_space_root = ri;
                        ctx.fs.has_free_space = true;
                    },
                    c.block_group_tree_objectid => {
                        ctx.fs.block_group_root = ri;
                        ctx.fs.has_block_group = true;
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
        if (try self.search(self.sb.root, def_key)) |item| {
            if (ondisk.DirItem.parseAll(self.allocator, item.data)) |dis| {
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
    }

    pub fn readNode(self: *FS, logical: u64) !*btree.TreeNode {
        {
            self.cache_lock.lockShared();
            defer self.cache_lock.unlockShared();
            if (self.node_cache.get(logical)) |cached| return cached;
        }

        const buf = try self.allocator.alloc(u8, self.sb.nodesize);
        defer self.allocator.free(buf);

        const ParseCtx = struct {
            allocator: std.mem.Allocator,
            csum_type: u16,
            meta_uuid: [16]u8,
            logical: u64,
            parsed: ?*btree.TreeNode = null,

            fn validate(ctx: *@This(), raw: []const u8) anyerror!void {
                const n = try btree.parseTreeNode(ctx.allocator, raw, ctx.csum_type, ctx.meta_uuid, ctx.logical);
                ctx.parsed = n;
            }
        };
        var pctx: ParseCtx = .{
            .allocator = self.allocator,
            .csum_type = self.sb.csum_type,
            .meta_uuid = self.sb.effectiveMetadataUuid(),
            .logical = logical,
        };
        try self.chunks.readLogical(self.dev, logical, buf, &pctx, ParseCtx.validate);
        const node = pctx.parsed orelse return FsError.CorruptFilesystem;

        self.cache_lock.lockExclusive();
        defer self.cache_lock.unlockExclusive();
        if (self.node_cache.get(logical)) |existing| {
            node.deinit(self.allocator);
            self.allocator.destroy(node);
            return existing;
        }
        try self.node_cache.put(self.allocator, logical, node);
        return node;
    }

    pub fn search(self: *FS, root_bytenr: u64, target: ondisk.DiskKey) !?btree.LeafItem {
        var cur = root_bytenr;
        while (true) {
            const node = try self.readNode(cur);
            if (node.header.level == 0) {
                const idx = btree.lowerBoundItems(node.items.items, target);
                if (idx < node.items.items.len and node.items.items[idx].key.eql(target)) {
                    return node.items.items[idx];
                }
                return null;
            }
            if (node.key_ptrs.items.len == 0) return null;
            const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, target);
            if (ub == 0) return null;
            cur = node.key_ptrs.items[ub - 1].blockptr;
        }
    }

    pub fn searchLower(self: *FS, root_bytenr: u64, target: ondisk.DiskKey) !?btree.LeafItem {
        return self.searchLowerNode(root_bytenr, target);
    }

    fn searchLowerNode(self: *FS, bytenr: u64, target: ondisk.DiskKey) anyerror!?btree.LeafItem {
        const node = try self.readNode(bytenr);
        if (node.header.level == 0) {
            const ub = btree.upperBoundItems(node.items.items, target);
            if (ub == 0) return null;
            return node.items.items[ub - 1];
        }
        if (node.key_ptrs.items.len == 0) return null;
        const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, target);
        if (ub == 0) return null;
        var i: usize = ub;
        while (i > 0) {
            i -= 1;
            if (try self.searchLowerNode(node.key_ptrs.items[i].blockptr, target)) |found| {
                return found;
            }
        }
        return null;
    }

    pub fn scanRange(
        self: *FS,
        root_bytenr: u64,
        min_key: ondisk.DiskKey,
        max_key: ondisk.DiskKey,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), btree.LeafItem) anyerror!void,
    ) anyerror!void {
        self.scanRangeNode(root_bytenr, min_key, max_key, ctx, callback) catch |err| {
            if (err == ScanError.StopScan) return;
            return err;
        };
    }

    fn scanRangeNode(
        self: *FS,
        bytenr: u64,
        min_key: ondisk.DiskKey,
        max_key: ondisk.DiskKey,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), btree.LeafItem) anyerror!void,
    ) anyerror!void {
        const node = try self.readNode(bytenr);
        if (node.header.level == 0) {
            const start = btree.lowerBoundItems(node.items.items, min_key);
            for (node.items.items[start..]) |item| {
                if (item.key.order(max_key) == .gt) return ScanError.StopScan;
                try callback(ctx, item);
            }
            return;
        }
        if (node.key_ptrs.items.len == 0) return;
        const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, min_key);
        const start: usize = if (ub > 0) ub - 1 else 0;
        for (node.key_ptrs.items[start..]) |kp| {
            if (kp.key.order(max_key) == .gt) return ScanError.StopScan;
            try self.scanRangeNode(kp.blockptr, min_key, max_key, ctx, callback);
        }
    }

    fn walkTreeBlocks(
        self: *FS,
        bytenr: u64,
        visited: *std.AutoHashMapUnmanaged(u64, void),
        count: *usize,
    ) anyerror!void {
        if (visited.contains(bytenr)) return;
        const node = try self.readNode(bytenr);
        try visited.put(self.allocator, bytenr, {});
        count.* += 1;
        if (node.header.level > 0) {
            for (node.key_ptrs.items) |kp| {
                try self.walkTreeBlocks(kp.blockptr, visited, count);
            }
        }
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

    fn readDirByInoLocked(self: *FS, allocator: std.mem.Allocator, subvol_id: u64, dir_ino: u64) ![]DirEntry {
        const ri = self.subvols.get(subvol_id) orelse return FsError.NotFound;
        const min_key: ondisk.DiskKey = .{ .objectid = dir_ino, .key_type = c.dir_index_key, .offset = 0 };
        const max_key: ondisk.DiskKey = .{ .objectid = dir_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) };

        const Ctx = struct {
            fs: *FS,
            alloc: std.mem.Allocator,
            subvol_id: u64,
            dir_ino: u64,
            entries: std.ArrayList(DirEntry) = .empty,

            fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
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

    fn readInodeDataLocked(
        self: *FS,
        subvol_id: u64,
        ino: u64,
        inode: ondisk.InodeItem,
        dst: []u8,
        off: u64,
    ) !ReadAtResult {
        if (dst.len == 0) return .{ .bytes_read = 0, .eof = false };
        if (off >= inode.size) return .{ .bytes_read = 0, .eof = true };

        var to_read: u64 = dst.len;
        var eof = false;
        if (off + to_read > inode.size) {
            to_read = inode.size - off;
            eof = true;
        }
        const out = dst[0..@intCast(to_read)];
        @memset(out, 0);

        const ri = self.subvols.get(subvol_id) orelse return FsError.NotFound;
        const end_off = off + to_read;
        const verify_data_csum = (inode.flags & c.inode_nodatasum) == 0;

        var extents: std.ArrayList(ondisk.FileExtent) = .empty;
        defer extents.deinit(self.allocator);

        if (try self.searchLower(ri.bytenr, .{ .objectid = ino, .key_type = c.extent_data_key, .offset = off })) |prev| {
            if (prev.key.objectid == ino and prev.key.key_type == c.extent_data_key) {
                const fe = try ondisk.FileExtent.parse(prev.key.offset, prev.data);
                if (fe.file_offset + fe.num_bytes > off) {
                    try extents.append(self.allocator, fe);
                }
            }
        }

        const scan_start = if (extents.items.len == 0) off else off + 1;
        if (end_off > scan_start) {
            const Ctx = struct {
                alloc: std.mem.Allocator,
                list: *std.ArrayList(ondisk.FileExtent),
                fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
                    const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                    try ctx.list.append(ctx.alloc, fe);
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

        const sector_size: u64 = self.sb.sectorsize;
        for (extents.items) |fe| {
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
                        if (in_ext_off < plain.len) {
                            const take = @min(dst_slice.len, plain.len - @as(usize, @intCast(in_ext_off)));
                            @memcpy(dst_slice[0..take], plain[@intCast(in_ext_off) .. @intCast(in_ext_off + take)]);
                        }
                    } else if (in_ext_off < fe.inline_data.len) {
                        const take = @min(dst_slice.len, fe.inline_data.len - @as(usize, @intCast(in_ext_off)));
                        @memcpy(dst_slice[0..take], fe.inline_data[@intCast(in_ext_off) .. @intCast(in_ext_off + take)]);
                    }
                },
                c.file_extent_reg => {
                    if (fe.disk_bytenr == 0) continue;
                    if (fe.compression != c.compress_none) {
                        const comp_buf = try self.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
                        defer self.allocator.free(comp_buf);
                        try self.readExtentVerifiedLocked(fe.disk_bytenr, comp_buf, verify_data_csum);
                        const plain = try compress.decompressExtent(self.allocator, fe.compression, comp_buf, @intCast(fe.ram_bytes), @intCast(sector_size));
                        defer self.allocator.free(plain);
                        const s_start = fe.offset + in_ext_off;
                        if (s_start < plain.len) {
                            const s_end = @min(s_start + in_ext_len, plain.len);
                            const take: usize = @intCast(s_end - s_start);
                            @memcpy(dst_slice[0..take], plain[@intCast(s_start)..@intCast(s_end)]);
                        }
                    } else {
                        const logical_start = fe.disk_bytenr + fe.offset + in_ext_off;
                        const logical_end = logical_start + in_ext_len;
                        const aligned_start = (logical_start / sector_size) * sector_size;
                        const aligned_end = ((logical_end + sector_size - 1) / sector_size) * sector_size;
                        const buf = try self.allocator.alloc(u8, @intCast(aligned_end - aligned_start));
                        defer self.allocator.free(buf);
                        try self.readExtentVerifiedLocked(aligned_start, buf, verify_data_csum);
                        const lead: usize = @intCast(logical_start - aligned_start);
                        @memcpy(dst_slice, buf[lead .. lead + @as(usize, @intCast(in_ext_len))]);
                    }
                },
                else => return FsError.CorruptFilesystem,
            }
        }

        return .{ .bytes_read = @intCast(to_read), .eof = eof };
    }

    pub fn readExtentVerifiedLocked(self: *FS, logical: u64, buf: []u8, verify_csum: bool) !void {
        const sector_size: u64 = self.sb.sectorsize;
        if (!verify_csum or self.csum_root.bytenr == 0) {
            try self.chunks.readLogical(self.dev, logical, buf, {}, null);
            return;
        }
        const expected_csums = try self.lookupDataCsumsLocked(logical, buf.len);
        defer self.allocator.free(expected_csums);
        const csum_sz = try csum.csumSize(self.sb.csum_type);

        const ValCtx = struct {
            csum_type: u16,
            sector_size: usize,
            csum_sz: usize,
            expected: []const u8,

            fn validate(ctx: @This(), candidate: []const u8) anyerror!void {
                var off: usize = 0;
                while (off < candidate.len) : (off += ctx.sector_size) {
                    const sec_idx = off / ctx.sector_size;
                    const exp = ctx.expected[sec_idx * ctx.csum_sz .. (sec_idx + 1) * ctx.csum_sz];
                    const end = @min(off + ctx.sector_size, candidate.len);
                    try csum.verifyCsum(ctx.csum_type, candidate[off..end], exp);
                }
            }
        };
        try self.chunks.readLogical(self.dev, logical, buf, ValCtx{
            .csum_type = self.sb.csum_type,
            .sector_size = @intCast(sector_size),
            .csum_sz = csum_sz,
            .expected = expected_csums,
        }, ValCtx.validate);
    }

    fn lookupDataCsumsLocked(self: *FS, logical: u64, length: u64) ![]u8 {
        const sector_size: u64 = self.sb.sectorsize;
        const csum_sz = try csum.csumSize(self.sb.csum_type);
        const num_sectors: usize = @intCast((length + sector_size - 1) / sector_size);
        const out = try self.allocator.alloc(u8, num_sectors * csum_sz);
        errdefer self.allocator.free(out);
        @memset(out, 0);

        const filled = try self.allocator.alloc(bool, num_sectors);
        defer self.allocator.free(filled);
        @memset(filled, false);

        const end_addr = logical + @as(u64, num_sectors) * sector_size;

        const Ctx = struct {
            logical: u64,
            end_addr: u64,
            sector_size: u64,
            csum_sz: usize,
            out: []u8,
            filled: []bool,

            fn fillFromItem(ctx: *@This(), item: btree.LeafItem) void {
                if (item.key.objectid != c.extent_csum_objectid or item.key.key_type != c.extent_csum_key) return;
                const item_start = item.key.offset;
                const item_sectors: u64 = item.data.len / ctx.csum_sz;
                const item_end = item_start + item_sectors * ctx.sector_size;
                if (item_end <= ctx.logical or item_start >= ctx.end_addr) return;

                const ov_start = @max(item_start, ctx.logical);
                const ov_end = @min(item_end, ctx.end_addr);
                var addr = ov_start;
                while (addr < ov_end) : (addr += ctx.sector_size) {
                    const src_idx: usize = @intCast((addr - item_start) / ctx.sector_size);
                    const dst_idx: usize = @intCast((addr - ctx.logical) / ctx.sector_size);
                    @memcpy(
                        ctx.out[dst_idx * ctx.csum_sz .. (dst_idx + 1) * ctx.csum_sz],
                        item.data[src_idx * ctx.csum_sz .. (src_idx + 1) * ctx.csum_sz],
                    );
                    ctx.filled[dst_idx] = true;
                }
            }

            fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
                ctx.fillFromItem(item);
            }
        };

        var ctx: Ctx = .{
            .logical = logical,
            .end_addr = end_addr,
            .sector_size = sector_size,
            .csum_sz = csum_sz,
            .out = out,
            .filled = filled,
        };

        if (try self.searchLower(self.csum_root.bytenr, .{
            .objectid = c.extent_csum_objectid,
            .key_type = c.extent_csum_key,
            .offset = logical,
        })) |prev| {
            ctx.fillFromItem(prev);
        }

        if (end_addr > logical + 1) {
            try self.scanRange(
                self.csum_root.bytenr,
                .{ .objectid = c.extent_csum_objectid, .key_type = c.extent_csum_key, .offset = logical + 1 },
                .{ .objectid = c.extent_csum_objectid, .key_type = c.extent_csum_key, .offset = end_addr - 1 },
                &ctx,
                Ctx.onItem,
            );
        }

        for (filled) |ok| {
            if (!ok) return FsError.MissingCsum;
        }
        return out;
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
            fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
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
        const used = self.sb.bytes_used;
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
            fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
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
            const ri = self.subvols.get(id).?;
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
        const ri = self.subvols.get(subvol_id) orelse return try allocator.alloc(u8, 0);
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
                fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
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
        if (self.has_free_space) try checkRoot(self, &visited, &report, self.free_space_root.bytenr);
        if (self.has_block_group) try checkRoot(self, &visited, &report, self.block_group_root.bytenr);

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

                fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
                    switch (item.key.key_type) {
                        c.inode_item_key => {
                            const in = try ondisk.InodeItem.parse(item.data);
                            try ctx.flags.put(ctx.fs.allocator, item.key.objectid, in.flags);
                            if (in.isRegular()) ctx.rep.files_checked += 1;
                        },
                        c.extent_data_key => {
                            const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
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
        const ri = self.subvols.get(subvol_id) orelse return FsError.NotFound;
        const key: ondisk.DiskKey = .{
            .objectid = dir_ino,
            .key_type = c.dir_item_key,
            .offset = csum.nameHash(name),
        };
        const item = (try self.search(ri.bytenr, key)) orelse return null;
        const dis = try ondisk.DirItem.parseAll(self.allocator, item.data);
        defer self.allocator.free(dis);
        for (dis) |di| {
            if (std.mem.eql(u8, di.name, name)) return di;
        }
        return null;
    }

    fn getInodeLocked(self: *FS, subvol_id: u64, ino: u64) !ondisk.InodeItem {
        if (ino == c.empty_subvol_dir_objectid) {
            return .{ .mode = c.mode_dir | 0o555, .nlink = 2 };
        }
        const ri = self.subvols.get(subvol_id) orelse return FsError.NotFound;
        const key: ondisk.DiskKey = .{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 };
        const item = (try self.search(ri.bytenr, key)) orelse return FsError.NotFound;
        return ondisk.InodeItem.parse(item.data);
    }

    fn resolvePathLocked(self: *FS, allocator: std.mem.Allocator, start_subvol: u64, p: []const u8) !ResolvedInode {
        var parts = try splitPath(allocator, p);
        defer freeSplitPath(allocator, &parts);

        var cur_subvol = start_subvol;
        const start_ri = self.subvols.get(cur_subvol) orelse return FsError.NotFound;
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
                        const child_sv = self.subvols.get(di.location.objectid) orelse return FsError.NotFound;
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

        const in = try self.getInodeLocked(cur_subvol, cur_ino);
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
        return @min(m, 2048);
    }

    // --- Single-device COW Write Operations ---

    const write_ops = @import("write.zig");

    pub fn createFile(self: *FS, p: []const u8, mode: u32) !void {
        return write_ops.createFile(self, p, mode);
    }
    pub fn writeFile(self: *FS, p: []const u8, data: []const u8, mode: u32) !void {
        return write_ops.writeFile(self, p, data, mode);
    }
    pub fn writeAt(self: *FS, p: []const u8, data: []const u8, off: u64) !usize {
        return write_ops.writeAt(self, p, data, off);
    }
    pub fn truncate(self: *FS, p: []const u8, size: u64) !void {
        return write_ops.truncate(self, p, size);
    }
    pub fn mkdir(self: *FS, p: []const u8, mode: u32) !void {
        return write_ops.mkdir(self, p, mode);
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
};

fn readBestSuperblock(dev: blockdev.Device) !ondisk.Superblock {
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
