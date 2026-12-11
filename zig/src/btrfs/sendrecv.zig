const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const compress = @import("compress.zig");
const simd_bytes = @import("simd_bytes.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const alloc_mod = @import("allocator.zig");
const cow_mod = @import("btree_cow.zig");
const CowTree = cow_mod.CowTree;
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const write = @import("write.zig");
const subvol = @import("subvol.zig");
const verity = @import("verity.zig");

pub const SendRecvError = error{
    InvalidStreamMagic,
    UnsupportedProtocolVersion,
    PayloadTooLarge,
    TruncatedStream,
    StreamCrcMismatch,
    UnexpectedCommand,
    InvalidSubvolName,
    UnsupportedSendCommand,
    UnsupportedEncoding,
};

// btrfs-stream protocol constants (Linux 6.x & btrfs-progs 6.x).
const send_stream_magic = "btrfs-stream\x00";
const send_header_size: usize = 17; // 13B magic + 4B version
const send_cmd_hdr_size: usize = 10; // 4B len + 2B cmd + 4B crc32c

// Command IDs (btrfs_send_cmd).
const cmd_unspec: u16 = 0;
const cmd_subvol: u16 = 1;
const cmd_snapshot: u16 = 2;
const cmd_mkfile: u16 = 3;
const cmd_mkdir: u16 = 4;
const cmd_mknod: u16 = 5;
const cmd_mkfifo: u16 = 6;
const cmd_mksock: u16 = 7;
const cmd_symlink: u16 = 8;
const cmd_rename: u16 = 9;
const cmd_link: u16 = 10;
const cmd_unlink: u16 = 11;
const cmd_rmdir: u16 = 12;
const cmd_set_xattr: u16 = 13;
const cmd_remove_xattr: u16 = 14;
const cmd_write: u16 = 15;
const cmd_clone: u16 = 16;
const cmd_truncate: u16 = 17;
const cmd_chmod: u16 = 18;
const cmd_chown: u16 = 19;
const cmd_utimes: u16 = 20;
const cmd_end: u16 = 21;
const cmd_update_extent: u16 = 22;
const cmd_fallocate: u16 = 23;
const cmd_fileattr: u16 = 24;
const cmd_encoded_write: u16 = 25;
const cmd_enable_verity: u16 = 26;

// TLV Attribute IDs (btrfs_send_attr).
const attr_uuid: u16 = 1;
const attr_ctransid: u16 = 2;
const attr_ino: u16 = 3;
const attr_rdev: u16 = 4;
const attr_mode: u16 = 5;
const attr_uid: u16 = 6;
const attr_gid: u16 = 7;
const attr_size: u16 = 8;
const attr_atime: u16 = 9;
const attr_mtime: u16 = 10;
const attr_ctime: u16 = 11;
const attr_otime: u16 = 12;
const attr_xattr_name: u16 = 13;
const attr_xattr_data: u16 = 14;
const attr_path: u16 = 15;
const attr_path_to: u16 = 16;
const attr_path_link: u16 = 17;
const attr_file_offset: u16 = 18;
const attr_data: u16 = 19;
const attr_clone_uuid: u16 = 20;
const attr_clone_ctransid: u16 = 21;
const attr_clone_path: u16 = 22;
const attr_clone_offset: u16 = 23;
const attr_clone_len: u16 = 24;
const attr_fallocate_mode: u16 = 25;
const attr_fileattr: u16 = 26;
const attr_unencoded_file_len: u16 = 27;
const attr_unencoded_len: u16 = 28;
const attr_unencoded_offset: u16 = 29;
const attr_compression: u16 = 30;
const attr_encryption: u16 = 31;

const falloc_fl_keep_size: u32 = 0x01;
const falloc_fl_punch_hole: u32 = 0x02;

// BTRFS_ENCODED_IO_COMPRESSION values in protocol v2 ENCODED_WRITE (note: ZSTD=2, LZO_4K=3!).
const encoded_comp_none: u32 = 0;
const encoded_comp_zlib: u32 = 1;
const encoded_comp_zstd: u32 = 2;
const encoded_comp_lzo_4k: u32 = 3;
const encoded_comp_lzo_8k: u32 = 4;
const encoded_comp_lzo_16k: u32 = 5;
const encoded_comp_lzo_32k: u32 = 6;
const encoded_comp_lzo_64k: u32 = 7;

fn diskCompToEncodedIO(disk_algo: u8, sector_size: u32) u32 {
    return switch (disk_algo) {
        c.compress_zlib => encoded_comp_zlib,
        c.compress_zstd => encoded_comp_zstd,
        c.compress_lzo => switch (sector_size) {
            8192 => encoded_comp_lzo_8k,
            16384 => encoded_comp_lzo_16k,
            32768 => encoded_comp_lzo_32k,
            65536 => encoded_comp_lzo_64k,
            else => encoded_comp_lzo_4k,
        },
        else => encoded_comp_none,
    };
}

const DecodedCompInfo = struct {
    disk_algo: u8,
    lzo_sector: u32,
};

fn encodedIOToDiskComp(enc: u32) SendRecvError!DecodedCompInfo {
    return switch (enc) {
        encoded_comp_none => .{ .disk_algo = c.compress_none, .lzo_sector = 4096 },
        encoded_comp_zlib => .{ .disk_algo = c.compress_zlib, .lzo_sector = 4096 },
        encoded_comp_zstd => .{ .disk_algo = c.compress_zstd, .lzo_sector = 4096 },
        encoded_comp_lzo_4k => .{ .disk_algo = c.compress_lzo, .lzo_sector = 4096 },
        encoded_comp_lzo_8k => .{ .disk_algo = c.compress_lzo, .lzo_sector = 8192 },
        encoded_comp_lzo_16k => .{ .disk_algo = c.compress_lzo, .lzo_sector = 16384 },
        encoded_comp_lzo_32k => .{ .disk_algo = c.compress_lzo, .lzo_sector = 32768 },
        encoded_comp_lzo_64k => .{ .disk_algo = c.compress_lzo, .lzo_sector = 65536 },
        else => SendRecvError.UnsupportedEncoding,
    };
}

/// Computes Linux btrfs-stream CRC32C: raw crc32c(seed=0, frame_with_zero_crc) with no final invert.
pub fn sendStreamCrc32c(frame_with_zero_crc: []const u8) u32 {
    return csum.crc32cRaw(0, frame_with_zero_crc);
}

pub const SendOptions = struct {
    parent_path: ?[]const u8 = null,
    proto: u32 = 0, // 0 => auto (2 if compressed else 1)
    compressed: bool = false,
};

pub const ReceiveReport = struct {
    subvol_id: u64 = 0,
    subvol_name: []u8 = &.{},
    subvol_path: []u8 = &.{},
    proto: u32 = 0,
    commands_count: usize = 0,

    pub fn deinit(self: *ReceiveReport, allocator: std.mem.Allocator) void {
        if (self.subvol_name.len > 0) allocator.free(self.subvol_name);
        if (self.subvol_path.len > 0) allocator.free(self.subvol_path);
        self.subvol_name = &.{};
        self.subvol_path = &.{};
    }
};

// --- Send Stream Writer ---

const SendWriter = struct {
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    proto: u32,
    buf: std.ArrayList(u8) = .empty,

    fn init(alloc: std.mem.Allocator, writer: *std.Io.Writer, proto: u32) !SendWriter {
        if (proto != 1 and proto != 2) return SendRecvError.UnsupportedProtocolVersion;
        var hdr: [send_header_size]u8 = undefined;
        @memcpy(hdr[0..13], send_stream_magic);
        std.mem.writeInt(u32, hdr[13..17], proto, .little);
        try writer.writeAll(&hdr);
        return .{ .alloc = alloc, .writer = writer, .proto = proto };
    }

    fn deinit(self: *SendWriter) void {
        self.buf.deinit(self.alloc);
    }

    fn beginCmd(self: *SendWriter) !void {
        self.buf.clearRetainingCapacity();
        const zeros: [send_cmd_hdr_size]u8 = @splat(0);
        try self.buf.appendSlice(self.alloc, &zeros);
    }

    fn putBytes(self: *SendWriter, attr: u16, val: []const u8) !void {
        var th: [4]u8 = undefined;
        std.mem.writeInt(u16, th[0..2], attr, .little);
        std.mem.writeInt(u16, th[2..4], @intCast(val.len), .little);
        try self.buf.appendSlice(self.alloc, &th);
        try self.buf.appendSlice(self.alloc, val);
    }

    fn putU64(self: *SendWriter, attr: u16, v: u64) !void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        try self.putBytes(attr, &b);
    }

    fn putU32(self: *SendWriter, attr: u16, v: u32) !void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try self.putBytes(attr, &b);
    }

    fn putTimespec(self: *SendWriter, attr: u16, ts: ondisk.Timespec) !void {
        var b: [12]u8 = undefined;
        ts.write(&b);
        try self.putBytes(attr, &b);
    }

    fn putData(self: *SendWriter, val: []const u8) !void {
        if (self.proto >= 2) {
            // Protocol v2 unbounded final DATA attribute: 2-byte type ONLY, no 2-byte length!
            var th: [2]u8 = undefined;
            std.mem.writeInt(u16, th[0..2], attr_data, .little);
            try self.buf.appendSlice(self.alloc, &th);
            try self.buf.appendSlice(self.alloc, val);
        } else {
            try self.putBytes(attr_data, val);
        }
    }

    fn finishCmd(self: *SendWriter, cmd: u16) !void {
        const raw = self.buf.items;
        const payload_len: u32 = @intCast(raw.len - send_cmd_hdr_size);
        std.mem.writeInt(u32, raw[0..4], payload_len, .little);
        std.mem.writeInt(u16, raw[4..6], cmd, .little);
        std.mem.writeInt(u32, raw[6..10], 0, .little);
        const crc = sendStreamCrc32c(raw);
        std.mem.writeInt(u32, raw[6..10], crc, .little);
        try self.writer.writeAll(raw);
    }
};

// --- Send Implementation ---

const SendNodeSnap = struct {
    rel_path: []u8,
    ino: u64,
    item: ondisk.InodeItem,
    target: []u8 = &.{},
    xattrs: std.StringHashMapUnmanaged([]u8) = .empty,
    extents: std.ArrayList(ondisk.FileExtent) = .empty,
};

const SubvolSnapshot = struct {
    nodes: std.StringHashMapUnmanaged(*SendNodeSnap) = .empty,
    order: std.ArrayList([]const u8) = .empty,
};

fn snapshotSubvolTreeLocked(fs: *FS, arena: std.mem.Allocator, subvol_id: u64) !SubvolSnapshot {
    const ri = fs.subvols.get(subvol_id) orelse return fs_mod.FsError.NotFound;
    const root_bytenr = ri.bytenr;
    var snap: SubvolSnapshot = .{};

    const Walker = struct {
        fs: *FS,
        arena: std.mem.Allocator,
        subvol_id: u64,
        root_bytenr: u64,
        snap: *SubvolSnapshot,

        fn readXattrs(self: *@This(), ino: u64) !std.StringHashMapUnmanaged([]u8) {
            var xm: std.StringHashMapUnmanaged([]u8) = .empty;
            const Ctx = struct {
                arena: std.mem.Allocator,
                xm: *std.StringHashMapUnmanaged([]u8),
                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    const dis = try ondisk.DirItem.parseAll(ctx.arena, item.data);
                    for (dis) |di| {
                        const k = try ctx.arena.dupe(u8, di.name);
                        const v = try ctx.arena.dupe(u8, di.data);
                        try ctx.xm.put(ctx.arena, k, v);
                    }
                }
            };
            var ctx: Ctx = .{ .arena = self.arena, .xm = &xm };
            try self.fs.scanRange(
                self.root_bytenr,
                .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = 0 },
                .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = std.math.maxInt(u64) },
                &ctx,
                Ctx.onItem,
            );
            return xm;
        }

        fn readExtents(self: *@This(), ino: u64) !std.ArrayList(ondisk.FileExtent) {
            var list: std.ArrayList(ondisk.FileExtent) = .empty;
            const Ctx = struct {
                arena: std.mem.Allocator,
                list: *std.ArrayList(ondisk.FileExtent),
                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    var fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                    if (fe.extent_type == c.file_extent_inline and fe.inline_data.len > 0) {
                        fe.inline_data = try ctx.arena.dupe(u8, fe.inline_data);
                    }
                    try ctx.list.append(ctx.arena, fe);
                }
            };
            var ctx: Ctx = .{ .arena = self.arena, .list = &list };
            try self.fs.scanRange(
                self.root_bytenr,
                .{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 },
                .{ .objectid = ino, .key_type = c.extent_data_key, .offset = std.math.maxInt(u64) },
                &ctx,
                Ctx.onItem,
            );
            return list;
        }

        fn walk(self: *@This(), rel_path: []const u8, ino: u64) anyerror!void {
            const in = try self.fs.getInodeLocked(self.subvol_id, ino);
            const xm = try self.readXattrs(ino);
            const rel_dup = try self.arena.dupe(u8, rel_path);

            const sn = try self.arena.create(SendNodeSnap);
            sn.* = .{
                .rel_path = rel_dup,
                .ino = ino,
                .item = in,
                .xattrs = xm,
            };

            if (in.isRegular()) {
                sn.extents = try self.readExtents(ino);
            } else if (in.isSymlink() and in.size > 0) {
                const buf = try self.arena.alloc(u8, @intCast(in.size));
                const res = try self.fs.readInodeDataLocked(self.subvol_id, ino, in, buf, 0);
                sn.target = buf[0..res.bytes_read];
            }

            try self.snap.nodes.put(self.arena, rel_dup, sn);
            try self.snap.order.append(self.arena, rel_dup);

            if (!in.isDir()) return;

            const entries = try self.fs.readDirByInoLocked(self.arena, self.subvol_id, ino);
            std.mem.sort(fs_mod.DirEntry, entries, {}, fs_mod.DirEntry.lessThan);
            for (entries) |e| {
                if (e.is_subvol or e.subvol_id != self.subvol_id or e.ino == c.empty_subvol_dir_objectid) continue;
                const child_rel = if (rel_path.len == 0)
                    try self.arena.dupe(u8, e.name)
                else
                    try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ rel_path, e.name });
                try self.walk(child_rel, e.ino);
            }
        }
    };

    var w: Walker = .{
        .fs = fs,
        .arena = arena,
        .subvol_id = subvol_id,
        .root_bytenr = root_bytenr,
        .snap = &snap,
    };
    try w.walk("", ri.root_dirid);
    return snap;
}

const ResolvedSubvolRoot = struct {
    id: u64,
    ri: ondisk.RootItem,
    name: []u8,
};

fn resolveSubvolRootPathLocked(fs: *FS, arena: std.mem.Allocator, p: []const u8) !ResolvedSubvolRoot {
    const r = fs.resolvePathLocked(arena, fs.default_subvol, p) catch |err| blk: {
        if (fs.default_subvol != c.fs_tree_objectid) {
            break :blk try fs.resolvePathLocked(arena, c.fs_tree_objectid, p);
        }
        return err;
    };
    if (r.is_empty_subvol_stub) return fs_mod.FsError.InvalidPath;
    const ri = fs.subvols.get(r.subvol_id) orelse return fs_mod.FsError.NotFound;
    if (r.ino != ri.root_dirid) return fs_mod.FsError.InvalidPath;
    const name: []u8 = if (r.name.len == 0 or std.mem.eql(u8, r.name, "/"))
        try std.fmt.allocPrint(arena, "subvol_{d}", .{r.subvol_id})
    else
        r.name;
    return .{ .id = r.subvol_id, .ri = ri, .name = name };
}

fn extentsIdentical(a: *const SendNodeSnap, b: *const SendNodeSnap) bool {
    if (a.item.size != b.item.size or a.extents.items.len != b.extents.items.len) return false;
    for (a.extents.items, b.extents.items) |ea, eb| {
        if (ea.file_offset != eb.file_offset or
            ea.extent_type != eb.extent_type or
            ea.compression != eb.compression or
            ea.ram_bytes != eb.ram_bytes or
            ea.disk_bytenr != eb.disk_bytenr or
            ea.disk_num_bytes != eb.disk_num_bytes or
            ea.offset != eb.offset or
            ea.num_bytes != eb.num_bytes or
            !std.mem.eql(u8, ea.inline_data, eb.inline_data))
        {
            return false;
        }
    }
    return true;
}

fn emitChown(sw: *SendWriter, rel: []const u8, in: ondisk.InodeItem) !void {
    try sw.beginCmd();
    try sw.putBytes(attr_path, rel);
    try sw.putU64(attr_uid, in.uid);
    try sw.putU64(attr_gid, in.gid);
    try sw.finishCmd(cmd_chown);
}

fn emitChmod(sw: *SendWriter, rel: []const u8, in: ondisk.InodeItem) !void {
    try sw.beginCmd();
    try sw.putBytes(attr_path, rel);
    try sw.putU64(attr_mode, in.mode & 0o7777);
    try sw.finishCmd(cmd_chmod);
}

fn emitUtimes(sw: *SendWriter, rel: []const u8, in: ondisk.InodeItem) !void {
    try sw.beginCmd();
    try sw.putBytes(attr_path, rel);
    try sw.putTimespec(attr_atime, in.atime);
    try sw.putTimespec(attr_mtime, in.mtime);
    try sw.putTimespec(attr_ctime, in.ctime);
    if (sw.proto >= 2) {
        try sw.putTimespec(attr_otime, in.otime);
    }
    try sw.finishCmd(cmd_utimes);
}

fn emitXattrDiff(
    arena: std.mem.Allocator,
    sw: *SendWriter,
    rel: []const u8,
    old_x: ?*const std.StringHashMapUnmanaged([]u8),
    new_x: *const std.StringHashMapUnmanaged([]u8),
) !void {
    if (old_x) |ox| {
        var rem_keys: std.ArrayList([]const u8) = .empty;
        var it = ox.keyIterator();
        while (it.next()) |k| {
            if (!new_x.contains(k.*)) try rem_keys.append(arena, k.*);
        }
        std.mem.sort([]const u8, rem_keys.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        for (rem_keys.items) |k| {
            try sw.beginCmd();
            try sw.putBytes(attr_path, rel);
            try sw.putBytes(attr_xattr_name, k);
            try sw.finishCmd(cmd_remove_xattr);
        }
    }

    var set_keys: std.ArrayList([]const u8) = .empty;
    var nit = new_x.iterator();
    while (nit.next()) |e| {
        const changed = if (old_x) |ox| blk: {
            if (ox.get(e.key_ptr.*)) |ov| break :blk !std.mem.eql(u8, ov, e.value_ptr.*);
            break :blk true;
        } else true;
        if (changed) try set_keys.append(arena, e.key_ptr.*);
    }
    std.mem.sort([]const u8, set_keys.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    for (set_keys.items) |k| {
        try sw.beginCmd();
        try sw.putBytes(attr_path, rel);
        try sw.putBytes(attr_xattr_name, k);
        try sw.putBytes(attr_xattr_data, new_x.get(k).?);
        try sw.finishCmd(cmd_set_xattr);
    }
}

/// Serializes `subvol_path` into a standard Linux `btrfs-stream` (v1 or v2, full or incremental `-p`).
pub fn send(fs: *FS, subvol_path: []const u8, writer: *std.Io.Writer, opts: SendOptions) !void {
    if (!fs.read_only) {
        try fs.flush(true);
    }
    fs.lock.lockShared();
    defer fs.lock.unlockShared();

    var arena_impl = std.heap.ArenaAllocator.init(fs.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    var proto = opts.proto;
    if (proto == 0) {
        proto = if (opts.compressed) 2 else 1;
    }
    if (opts.compressed and proto < 2) proto = 2;

    const sv = try resolveSubvolRootPathLocked(fs, arena, subvol_path);
    const zero_uuid: [16]u8 = @splat(0);
    const sv_uuid = if (std.mem.eql(u8, &sv.ri.uuid, &zero_uuid)) fs.sb.fsid else sv.ri.uuid;
    const sv_ctransid = if (sv.ri.ctransid != 0) sv.ri.ctransid else sv.ri.generation;

    var has_parent = false;
    var parent_snap: SubvolSnapshot = .{};
    var parent_uuid: [16]u8 = @splat(0);
    var parent_ctransid: u64 = 0;

    if (opts.parent_path) |pp| {
        if (pp.len > 0) {
            has_parent = true;
            const par = try resolveSubvolRootPathLocked(fs, arena, pp);
            parent_snap = try snapshotSubvolTreeLocked(fs, arena, par.id);
            if (!std.mem.eql(u8, &par.ri.received_uuid, &zero_uuid)) {
                parent_uuid = par.ri.received_uuid;
                parent_ctransid = par.ri.stransid;
            } else {
                parent_uuid = par.ri.uuid;
                parent_ctransid = if (par.ri.ctransid != 0) par.ri.ctransid else par.ri.generation;
            }
        }
    }

    const target_snap = try snapshotSubvolTreeLocked(fs, arena, sv.id);

    var sw = try SendWriter.init(arena, writer, proto);
    defer sw.deinit();

    // 1. Emit SUBVOL or SNAPSHOT header command.
    try sw.beginCmd();
    try sw.putBytes(attr_path, sv.name);
    try sw.putBytes(attr_uuid, &sv_uuid);
    try sw.putU64(attr_ctransid, sv_ctransid);
    if (has_parent) {
        try sw.putBytes(attr_clone_uuid, &parent_uuid);
        try sw.putU64(attr_clone_ctransid, parent_ctransid);
        try sw.finishCmd(cmd_snapshot);
    } else {
        try sw.finishCmd(cmd_subvol);
    }

    // Track emitted physical extents for intra-stream & parent CLONE optimization.
    const ExtentSrc = struct {
        clone_uuid: [16]u8,
        clone_ctransid: u64,
        rel_path: []const u8,
        file_offset: u64,
        num_bytes: u64,
        ext_offset: u64,
    };
    var known_extents: std.AutoHashMapUnmanaged(u64, ExtentSrc) = .empty;
    if (has_parent) {
        for (parent_snap.order.items) |rel| {
            if (rel.len == 0) continue;
            const pn = parent_snap.nodes.get(rel).?;
            if (!pn.item.isRegular()) continue;
            for (pn.extents.items) |fe| {
                if (fe.extent_type == c.file_extent_reg and fe.disk_bytenr != 0 and fe.offset == 0) {
                    if (!known_extents.contains(fe.disk_bytenr)) {
                        try known_extents.put(arena, fe.disk_bytenr, .{
                            .clone_uuid = parent_uuid,
                            .clone_ctransid = parent_ctransid,
                            .rel_path = rel,
                            .file_offset = fe.file_offset,
                            .num_bytes = fe.num_bytes,
                            .ext_offset = fe.offset,
                        });
                    }
                }
            }
        }
    }

    // 2. For incremental send, delete removed or type-changed entries (non-dirs first, dirs deepest-first).
    if (has_parent) {
        var del_files: std.ArrayList([]const u8) = .empty;
        var del_dirs: std.ArrayList([]const u8) = .empty;
        for (parent_snap.order.items) |rel| {
            if (rel.len == 0) continue;
            const pn = parent_snap.nodes.get(rel).?;
            const tn_opt = target_snap.nodes.get(rel);
            const removed_or_changed = if (tn_opt) |tn|
                (pn.item.mode & c.mode_type_mask) != (tn.item.mode & c.mode_type_mask)
            else
                true;
            if (removed_or_changed) {
                if (pn.item.isDir()) {
                    try del_dirs.append(arena, rel);
                } else {
                    try del_files.append(arena, rel);
                }
            }
        }
        for (del_files.items) |rel| {
            try sw.beginCmd();
            try sw.putBytes(attr_path, rel);
            try sw.finishCmd(cmd_unlink);
        }
        std.mem.sort([]const u8, del_dirs.items, {}, struct {
            fn countSlash(s: []const u8) usize {
                var n: usize = 0;
                for (s) |ch| if (ch == '/') {
                    n += 1;
                };
                return n;
            }
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                const da = countSlash(a);
                const db = countSlash(b);
                if (da != db) return da > db;
                return std.mem.order(u8, a, b) == .gt;
            }
        }.lt);
        for (del_dirs.items) |rel| {
            try sw.beginCmd();
            try sw.putBytes(attr_path, rel);
            try sw.finishCmd(cmd_rmdir);
        }
    }

    // 3. Emit created/updated directories, files, hard links, and symlinks in parent-before-child order.
    const sector_size: u64 = fs.sb.sectorsize;
    const max_write_chunk: u64 = 48 * 1024;
    var emitted_ino: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    var dirs_for_utimes: std.ArrayList(*SendNodeSnap) = .empty;

    for (target_snap.order.items) |rel| {
        const sn = target_snap.nodes.get(rel).?;
        if (rel.len == 0) {
            try dirs_for_utimes.append(arena, sn);
            continue;
        }

        const prev: ?*SendNodeSnap = if (has_parent) blk: {
            if (parent_snap.nodes.get(rel)) |pn| {
                if ((pn.item.mode & c.mode_type_mask) == (sn.item.mode & c.mode_type_mask)) break :blk pn;
            }
            break :blk null;
        } else null;

        if (sn.item.isDir()) {
            if (prev == null) {
                try sw.beginCmd();
                try sw.putBytes(attr_path, rel);
                try sw.putU64(attr_ino, sn.ino);
                try sw.finishCmd(cmd_mkdir);
            }
            try emitXattrDiff(arena, &sw, rel, if (prev) |p| &p.xattrs else null, &sn.xattrs);
            if (prev == null or prev.?.item.uid != sn.item.uid or prev.?.item.gid != sn.item.gid) {
                try emitChown(&sw, rel, sn.item);
            }
            if (prev == null or (prev.?.item.mode & 0o7777) != (sn.item.mode & 0o7777)) {
                try emitChmod(&sw, rel, sn.item);
            }
            try dirs_for_utimes.append(arena, sn);
            continue;
        }

        if (sn.item.isSymlink()) {
            if (prev) |p| {
                if (std.mem.eql(u8, p.target, sn.target)) continue;
                try sw.beginCmd();
                try sw.putBytes(attr_path, rel);
                try sw.finishCmd(cmd_unlink);
            }
            try sw.beginCmd();
            try sw.putBytes(attr_path, rel);
            try sw.putU64(attr_ino, sn.ino);
            try sw.putBytes(attr_path_link, sn.target);
            try sw.finishCmd(cmd_symlink);
            try emitChown(&sw, rel, sn.item);
            try emitUtimes(&sw, rel, sn.item);
            continue;
        }

        if (sn.item.isRegular()) {
            // Hard links to an already-emitted inode in this stream.
            if (emitted_ino.get(sn.ino)) |first_path| {
                if (prev == null or prev.?.ino != sn.ino) {
                    if (prev != null) {
                        try sw.beginCmd();
                        try sw.putBytes(attr_path, rel);
                        try sw.finishCmd(cmd_unlink);
                    }
                    try sw.beginCmd();
                    try sw.putBytes(attr_path, rel);
                    try sw.putBytes(attr_path_link, first_path);
                    try sw.finishCmd(cmd_link);
                }
                continue;
            }
            try emitted_ino.put(arena, sn.ino, rel);

            const need_content = prev == null or !extentsIdentical(prev.?, sn);
            if (prev == null) {
                try sw.beginCmd();
                try sw.putBytes(attr_path, rel);
                try sw.putU64(attr_ino, sn.ino);
                try sw.finishCmd(cmd_mkfile);
            } else if (need_content) {
                try sw.beginCmd();
                try sw.putBytes(attr_path, rel);
                try sw.putU64(attr_size, 0);
                try sw.finishCmd(cmd_truncate);
            }

            if (need_content) {
                var written_end: u64 = 0;
                const verify_csum = (sn.item.flags & c.inode_nodatasum) == 0;

                for (sn.extents.items) |fe| {
                    if (fe.file_offset >= sn.item.size) continue;
                    var valid_len = fe.num_bytes;
                    if (fe.file_offset + valid_len > sn.item.size) {
                        valid_len = sn.item.size - fe.file_offset;
                    }
                    if (valid_len == 0) continue;

                    switch (fe.extent_type) {
                        c.file_extent_prealloc => continue,
                        c.file_extent_inline => {
                            const plain: []const u8 = if (fe.compression != c.compress_none)
                                try compress.decompressExtent(arena, fe.compression, fe.inline_data, @intCast(fe.ram_bytes), @intCast(sector_size))
                            else
                                fe.inline_data;
                            const take: usize = @intCast(@min(@as(u64, plain.len), valid_len));
                            var off: usize = 0;
                            while (off < take) : (off += max_write_chunk) {
                                const end = @min(off + max_write_chunk, take);
                                const chunk = plain[off..end];
                                if (simd_bytes.allZero(chunk)) continue;
                                try sw.beginCmd();
                                try sw.putBytes(attr_path, rel);
                                try sw.putU64(attr_file_offset, fe.file_offset + off);
                                try sw.putData(chunk);
                                try sw.finishCmd(cmd_write);
                                if (fe.file_offset + end > written_end) written_end = fe.file_offset + end;
                            }
                        },
                        c.file_extent_reg => {
                            if (fe.disk_bytenr == 0) continue;

                            // Zero-copy CLONE if an identical physical extent is already available.
                            if (known_extents.get(fe.disk_bytenr)) |src| {
                                if (fe.offset == src.ext_offset and
                                    fe.num_bytes == src.num_bytes and
                                    fe.file_offset % sector_size == 0 and
                                    src.file_offset % sector_size == 0 and
                                    (valid_len % sector_size == 0 or fe.file_offset + valid_len == sn.item.size))
                                {
                                    const clone_len = if (valid_len % sector_size == 0) valid_len else alloc_mod.alignUp(valid_len, sector_size);
                                    if (clone_len <= src.num_bytes) {
                                        try sw.beginCmd();
                                        try sw.putU64(attr_file_offset, fe.file_offset);
                                        try sw.putU64(attr_clone_len, clone_len);
                                        try sw.putBytes(attr_path, rel);
                                        try sw.putBytes(attr_clone_uuid, &src.clone_uuid);
                                        try sw.putU64(attr_clone_ctransid, src.clone_ctransid);
                                        try sw.putBytes(attr_clone_path, src.rel_path);
                                        try sw.putU64(attr_clone_offset, src.file_offset);
                                        try sw.finishCmd(cmd_clone);
                                        if (fe.file_offset + valid_len > written_end) written_end = fe.file_offset + valid_len;
                                        continue;
                                    }
                                }
                            }

                            // Protocol v2 compressed direct pass-through via ENCODED_WRITE!
                            if (proto >= 2 and opts.compressed and fe.compression != c.compress_none and fe.file_offset % sector_size == 0) {
                                const comp_raw = try fs.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
                                defer fs.allocator.free(comp_raw);
                                try fs.readExtentVerifiedLocked(fe.disk_bytenr, comp_raw, verify_csum);

                                try sw.beginCmd();
                                try sw.putBytes(attr_path, rel);
                                try sw.putU64(attr_file_offset, fe.file_offset);
                                try sw.putU64(attr_unencoded_file_len, valid_len);
                                try sw.putU64(attr_unencoded_len, fe.ram_bytes);
                                try sw.putU64(attr_unencoded_offset, fe.offset);
                                try sw.putU32(attr_compression, diskCompToEncodedIO(fe.compression, fs.sb.sectorsize));
                                try sw.putU32(attr_encryption, 0);
                                try sw.putData(comp_raw);
                                try sw.finishCmd(cmd_encoded_write);
                                if (fe.file_offset + valid_len > written_end) written_end = fe.file_offset + valid_len;

                                if (fe.offset == 0 and !known_extents.contains(fe.disk_bytenr)) {
                                    try known_extents.put(arena, fe.disk_bytenr, .{
                                        .clone_uuid = sv_uuid,
                                        .clone_ctransid = sv_ctransid,
                                        .rel_path = rel,
                                        .file_offset = fe.file_offset,
                                        .num_bytes = fe.num_bytes,
                                        .ext_offset = 0,
                                    });
                                }
                                continue;
                            }

                            // Standard uncompressed WRITE in <= 48 KiB chunks (skipping all-zero holes).
                            const buf = try fs.allocator.alloc(u8, @intCast(valid_len));
                            defer fs.allocator.free(buf);
                            const rres = try fs.readInodeDataLocked(sv.id, sn.ino, sn.item, buf, fe.file_offset);
                            const slice = buf[0..rres.bytes_read];

                            var off: u64 = 0;
                            while (off < slice.len) : (off += max_write_chunk) {
                                const end = @min(off + max_write_chunk, @as(u64, slice.len));
                                const chunk = slice[@intCast(off)..@intCast(end)];
                                if (simd_bytes.allZero(chunk)) continue;
                                try sw.beginCmd();
                                try sw.putBytes(attr_path, rel);
                                try sw.putU64(attr_file_offset, fe.file_offset + off);
                                try sw.putData(chunk);
                                try sw.finishCmd(cmd_write);
                                if (fe.file_offset + end > written_end) written_end = fe.file_offset + end;
                            }

                            if (fe.offset == 0 and !known_extents.contains(fe.disk_bytenr)) {
                                try known_extents.put(arena, fe.disk_bytenr, .{
                                    .clone_uuid = sv_uuid,
                                    .clone_ctransid = sv_ctransid,
                                    .rel_path = rel,
                                    .file_offset = fe.file_offset,
                                    .num_bytes = fe.num_bytes,
                                    .ext_offset = 0,
                                });
                            }
                        },
                        else => {},
                    }
                }

                if (written_end != sn.item.size) {
                    try sw.beginCmd();
                    try sw.putBytes(attr_path, rel);
                    try sw.putU64(attr_size, sn.item.size);
                    try sw.finishCmd(cmd_truncate);
                }
            }

            try emitXattrDiff(arena, &sw, rel, if (prev) |p| &p.xattrs else null, &sn.xattrs);
            if (prev == null or prev.?.item.uid != sn.item.uid or prev.?.item.gid != sn.item.gid) {
                try emitChown(&sw, rel, sn.item);
            }
            if (prev == null or (prev.?.item.mode & 0o7777) != (sn.item.mode & 0o7777)) {
                try emitChmod(&sw, rel, sn.item);
            }
            if (need_content or prev == null or !prev.?.item.mtime.eql(sn.item.mtime)) {
                try emitUtimes(&sw, rel, sn.item);
            }
        }
    }

    // 4. Emit root metadata and directory UTIMES deepest-first, then END.
    if (target_snap.nodes.get("")) |root_node| {
        try emitChown(&sw, "", root_node.item);
        try emitChmod(&sw, "", root_node.item);
    }
    var di: usize = dirs_for_utimes.items.len;
    while (di > 0) {
        di -= 1;
        const d = dirs_for_utimes.items[di];
        try emitUtimes(&sw, d.rel_path, d.item);
    }

    try sw.beginCmd();
    try sw.finishCmd(cmd_end);
}

// --- Receive Implementation ---

const ParsedSendCmd = struct {
    cmd: u16,
    frame: []u8,
    attrs: std.AutoHashMapUnmanaged(u16, []const u8) = .empty,

    fn deinit(self: *ParsedSendCmd, allocator: std.mem.Allocator) void {
        self.attrs.deinit(allocator);
        allocator.free(self.frame);
    }

    fn bytes(self: *const ParsedSendCmd, attr: u16) []const u8 {
        return self.attrs.get(attr) orelse &.{};
    }

    fn u64Val(self: *const ParsedSendCmd, attr: u16) u64 {
        const b = self.attrs.get(attr) orelse return 0;
        if (b.len < 8) return 0;
        return std.mem.readInt(u64, b[0..8], .little);
    }

    fn u32Val(self: *const ParsedSendCmd, attr: u16) u32 {
        const b = self.attrs.get(attr) orelse return 0;
        if (b.len < 4) return 0;
        return std.mem.readInt(u32, b[0..4], .little);
    }
};

fn readSendCmd(allocator: std.mem.Allocator, reader: *std.Io.Reader, proto: u32) !ParsedSendCmd {
    var hdr: [send_cmd_hdr_size]u8 = undefined;
    reader.readSliceAll(&hdr) catch return SendRecvError.TruncatedStream;

    const payload_len = std.mem.readInt(u32, hdr[0..4], .little);
    const cmd_type = std.mem.readInt(u16, hdr[4..6], .little);
    const stored_crc = std.mem.readInt(u32, hdr[6..10], .little);
    if (payload_len > 64 * 1024 * 1024) return SendRecvError.PayloadTooLarge;

    const frame = try allocator.alloc(u8, send_cmd_hdr_size + payload_len);
    errdefer allocator.free(frame);
    @memcpy(frame[0..send_cmd_hdr_size], &hdr);
    if (payload_len > 0) {
        reader.readSliceAll(frame[send_cmd_hdr_size..]) catch return SendRecvError.TruncatedStream;
    }

    std.mem.writeInt(u32, frame[6..10], 0, .little);
    if (sendStreamCrc32c(frame) != stored_crc) return SendRecvError.StreamCrcMismatch;

    var parsed: ParsedSendCmd = .{ .cmd = cmd_type, .frame = frame };
    errdefer parsed.attrs.deinit(allocator);

    const payload = frame[send_cmd_hdr_size..];
    var pos: usize = 0;
    while (pos < payload.len) {
        if (pos + 2 > payload.len) return SendRecvError.TruncatedStream;
        const t = std.mem.readInt(u16, payload[pos..][0..2], .little);
        if (proto >= 2 and t == attr_data) {
            try parsed.attrs.put(allocator, t, payload[pos + 2 ..]);
            break;
        }
        if (pos + 4 > payload.len) return SendRecvError.TruncatedStream;
        const l: usize = std.mem.readInt(u16, payload[pos + 2 ..][0..2], .little);
        pos += 4;
        if (pos + l > payload.len) return SendRecvError.TruncatedStream;
        try parsed.attrs.put(allocator, t, payload[pos .. pos + l]);
        pos += l;
    }
    return parsed;
}

fn findSubvolIdByUuid(fs: *FS, uuid: [16]u8, ctransid: u64) ?u64 {
    fs.lock.lockShared();
    defer fs.lock.unlockShared();
    var fallback: ?u64 = null;
    var it = fs.subvols.iterator();
    while (it.next()) |e| {
        const id = e.key_ptr.*;
        const ri = e.value_ptr.*;
        if (std.mem.eql(u8, &ri.received_uuid, &uuid) and (ctransid == 0 or ri.stransid == ctransid)) {
            return id;
        }
        if (std.mem.eql(u8, &ri.uuid, &uuid) and (ctransid == 0 or ri.ctransid == ctransid or ri.generation == ctransid)) {
            return id;
        }
        if (std.mem.eql(u8, &ri.received_uuid, &uuid) or std.mem.eql(u8, &ri.uuid, &uuid)) {
            fallback = id;
        }
    }
    return fallback;
}

fn findSubvolPathByUuid(fs: *FS, allocator: std.mem.Allocator, uuid: [16]u8, ctransid: u64) ![]u8 {
    const id = findSubvolIdByUuid(fs, uuid, ctransid) orelse return fs_mod.FsError.NotFound;
    if (id == c.fs_tree_objectid) return try allocator.dupe(u8, "/");
    const svs = try fs.listSubvolumes(allocator);
    defer fs_mod.freeSubvolInfos(allocator, svs);
    for (svs) |sv| {
        if (sv.id == id) {
            const trimmed = std.mem.trimStart(u8, sv.path, "/");
            return try std.fmt.allocPrint(allocator, "/{s}", .{trimmed});
        }
    }
    return fs_mod.FsError.NotFound;
}

fn relToSubvolPath(allocator: std.mem.Allocator, rel: []const u8) ![]u8 {
    var trimmed = rel;
    while (trimmed.len > 0 and (trimmed[0] == '/' or trimmed[0] == '\\')) trimmed = trimmed[1..];
    if (trimmed.len == 0) return try allocator.dupe(u8, "/");
    const out = try allocator.alloc(u8, trimmed.len + 1);
    out[0] = '/';
    for (trimmed, 0..) |ch, i| out[i + 1] = if (ch == '\\') '/' else ch;
    return out;
}

/// Applies a Linux `btrfs-stream` (v1 or v2, full or incremental) into `target_dir_path`.
pub fn receive(fs: *FS, target_dir_path: []const u8, reader: *std.Io.Reader) !ReceiveReport {
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try fs.flush(false);

    var hdr: [send_header_size]u8 = undefined;
    reader.readSliceAll(&hdr) catch return SendRecvError.TruncatedStream;
    if (!std.mem.eql(u8, hdr[0..13], send_stream_magic)) return SendRecvError.InvalidStreamMagic;
    const proto = std.mem.readInt(u32, hdr[13..17], .little);
    if (proto != 1 and proto != 2) return SendRecvError.UnsupportedProtocolVersion;

    const alloc = fs.allocator;
    var first = try readSendCmd(alloc, reader, proto);
    defer first.deinit(alloc);
    if (first.cmd != cmd_subvol and first.cmd != cmd_snapshot) return SendRecvError.UnexpectedCommand;

    const subvol_name = first.bytes(attr_path);
    if (subvol_name.len == 0 or std.mem.indexOfAny(u8, subvol_name, "/\\") != null) {
        return SendRecvError.InvalidSubvolName;
    }

    var recv_uuid: [16]u8 = @splat(0);
    const uuid_bytes = first.bytes(attr_uuid);
    @memcpy(recv_uuid[0..@min(16, uuid_bytes.len)], uuid_bytes[0..@min(16, uuid_bytes.len)]);
    const sent_ctransid = first.u64Val(attr_ctransid);

    const clean_target = std.mem.trim(u8, target_dir_path, "/\\");
    const norm_target: ?[]u8 = if (clean_target.len == 0) null else blk: {
        const norm = try alloc.dupe(u8, clean_target);
        for (norm) |*ch| if (ch.* == '\\') {
            ch.* = '/';
        };
        break :blk norm;
    };
    defer if (norm_target) |nt| alloc.free(nt);

    const dst_subvol_path = if (norm_target) |nt|
        try std.fmt.allocPrint(alloc, "/{s}/{s}", .{ nt, subvol_name })
    else
        try std.fmt.allocPrint(alloc, "/{s}", .{subvol_name});
    errdefer alloc.free(dst_subvol_path);
    const subvol_name_owned = try alloc.dupe(u8, subvol_name);
    errdefer alloc.free(subvol_name_owned);

    // Reject immediately if final destination already exists (before creating any staging subvolume!).
    if (fs.stat(alloc, dst_subvol_path)) |fi_val| {
        var fi = fi_val;
        fi.deinit(alloc);
        return fs_mod.FsError.AlreadyExists;
    } else |err| {
        if (err != fs_mod.FsError.NotFound) return err;
    }

    // ZIG-RECEIVE-CLEANUP: Receive into a hidden staging subvolume and atomically rename + seal at END!
    // On ANY error (even after intermediate 16 MiB batch commits), errdefer deletes the staging subvolume
    // so no half-received writable subvolume is left behind and retries with the same name succeed cleanly.
    const staging_rand = ondisk.randomUuidV4("recv-stage");
    const staging_name = try std.fmt.allocPrint(alloc, ".btrfs-recv-tmp-{x}", .{std.mem.readInt(u64, staging_rand[0..8], .little)});
    defer alloc.free(staging_name);
    const staging_path = if (norm_target) |nt|
        try std.fmt.allocPrint(alloc, "/{s}/{s}", .{ nt, staging_name })
    else
        try std.fmt.allocPrint(alloc, "/{s}", .{staging_name});
    defer alloc.free(staging_path);

    var recv_subvol_id: u64 = 0;
    if (first.cmd == cmd_subvol) {
        recv_subvol_id = try subvol.createSubvolume(fs, staging_path);
    } else {
        var clone_uuid: [16]u8 = @splat(0);
        const cu_bytes = first.bytes(attr_clone_uuid);
        @memcpy(clone_uuid[0..@min(16, cu_bytes.len)], cu_bytes[0..@min(16, cu_bytes.len)]);
        const clone_ctransid = first.u64Val(attr_clone_ctransid);
        const parent_path = try findSubvolPathByUuid(fs, alloc, clone_uuid, clone_ctransid);
        defer alloc.free(parent_path);
        // Writable snapshot at staging path while receiving incremental stream; atomically publish + seal RO at END.
        recv_subvol_id = try subvol.createSnapshot(fs, parent_path, staging_path, false);
    }

    // Batch stream mutations inside a live Tx (flushing every ~16 MiB or before CLONE/ENABLE_VERITY)
    // for high throughput and clean atomic rollback on stream errors!
    var active_tx: ?*Tx = null;
    var active_tx_bytes: usize = 0;
    var published = false;
    errdefer if (!published) {
        if (active_tx) |t| {
            t.deinit();
            active_tx = null;
        }
        subvol.deleteSubvolume(fs, staging_path) catch {};
    };
    defer if (active_tx) |t| {
        t.deinit();
        active_tx = null;
    };

    const flushBatchTx = struct {
        fn call(fs_ptr: *FS, tx_opt: *?*Tx, bytes_acc: *usize, do_sync: bool) !void {
            if (tx_opt.*) |t| {
                fs_ptr.lock.lockExclusive();
                defer fs_ptr.lock.unlockExclusive();
                try t.commit(do_sync);
                t.deinit();
                tx_opt.* = null;
                bytes_acc.* = 0;
            }
        }
    }.call;

    const ensureBatchTx = struct {
        fn call(fs_ptr: *FS, tx_opt: *?*Tx) !*Tx {
            if (tx_opt.*) |t| return t;
            fs_ptr.lock.lockExclusive();
            defer fs_ptr.lock.unlockExclusive();
            const t = try Tx.begin(fs_ptr);
            tx_opt.* = t;
            return t;
        }
    }.call;

    var cmd_count: usize = 1;
    while (true) {
        var parsed = try readSendCmd(alloc, reader, proto);
        defer parsed.deinit(alloc);
        cmd_count += 1;

        if (parsed.cmd == cmd_end) break;

        if (parsed.cmd == cmd_clone) {
            // Commit pending writes before CLONE so intra-stream & cross-subvol source extents are live on disk.
            try flushBatchTx(fs, &active_tx, &active_tx_bytes, false);
            const p = try relToSubvolPath(alloc, parsed.bytes(attr_path));
            defer alloc.free(p);
            try applySendClone(fs, recv_subvol_id, recv_uuid, p, &parsed);
            continue;
        }

        if (parsed.cmd == cmd_enable_verity) {
            try flushBatchTx(fs, &active_tx, &active_tx_bytes, false);
            const rel = std.mem.trimStart(u8, parsed.bytes(attr_path), "/\\");
            const full_p = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ staging_path, rel });
            defer alloc.free(full_p);
            _ = try verity.enableVerity(fs, full_p);
            continue;
        }

        if (parsed.cmd == cmd_update_extent or parsed.cmd == cmd_fileattr) {
            continue;
        }

        const t = try ensureBatchTx(fs, &active_tx);
        const now = ondisk.Timespec.nowUtc();
        const p = try relToSubvolPath(t.allocator, parsed.bytes(attr_path));

        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        const fs_tree = try t.tree(recv_subvol_id);

        switch (parsed.cmd) {
            cmd_mkfile, cmd_mkfifo, cmd_mksock => {
                const parent = try write.resolveParent(t, recv_subvol_id, p);
                if (try write.lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) == null) {
                    _ = try write.createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, c.mode_reg | 0o644, c.ft_reg_file, now);
                }
            },
            cmd_mknod => {
                const mode_in: u32 = @truncate(parsed.u64Val(attr_mode));
                const mode: u32 = if (mode_in == 0) (c.mode_reg | 0o644) else (c.mode_reg | (mode_in & 0o7777));
                const parent = try write.resolveParent(t, recv_subvol_id, p);
                if (try write.lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) == null) {
                    _ = try write.createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, mode, c.ft_reg_file, now);
                }
            },
            cmd_mkdir => {
                const parent = try write.resolveParent(t, recv_subvol_id, p);
                if (try write.lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) == null) {
                    _ = try write.createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, c.mode_dir | 0o755, c.ft_dir, now);
                }
            },
            cmd_symlink => {
                const target = parsed.bytes(attr_path_link);
                const parent = try write.resolveParent(t, recv_subvol_id, p);
                const created = try write.createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, c.mode_symlink | 0o777, c.ft_symlink, now);
                const target_dup = try t.allocator.dupe(u8, target);
                const fe: ondisk.FileExtent = .{
                    .file_offset = 0,
                    .generation = t.gen,
                    .ram_bytes = target_dup.len,
                    .compression = c.compress_none,
                    .extent_type = c.file_extent_inline,
                    .inline_data = target_dup,
                };
                const feb = try fe.marshal(t.allocator);
                try fs_tree.put(.{ .objectid = created.ino, .key_type = c.extent_data_key, .offset = 0 }, feb);
                var in = try write.getInodeTx(fs_tree, created.ino);
                in.size = target_dup.len;
                in.nbytes = target_dup.len;
                const in_b = in.toBytes();
                try fs_tree.put(.{ .objectid = created.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
            },
            cmd_rename => {
                const dst = try relToSubvolPath(t.allocator, parsed.bytes(attr_path_to));
                try renameInTx(t, recv_subvol_id, fs_tree, p, dst, now);
            },
            cmd_link => {
                const existing = try relToSubvolPath(t.allocator, parsed.bytes(attr_path_link));
                const src = try write.resolvePathTx(t, recv_subvol_id, existing);
                const dst_parent = try write.resolveParent(t, recv_subvol_id, p);
                var in = try write.getInodeTx(fs_tree, src.ino);
                const ftype = fs_mod.modeToFileType(in.mode);
                try write.attachDirEntryTx(t, fs_tree, dst_parent.parent.ino, dst_parent.name, src.ino, ftype, now);
                in.nlink += 1;
                in.ctime = now;
                in.transid = t.gen;
                in.sequence += 1;
                const in_b = in.toBytes();
                try fs_tree.put(.{ .objectid = src.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
            },
            cmd_unlink, cmd_rmdir => {
                if (write.resolveParent(t, recv_subvol_id, p)) |parent| {
                    write.unlinkInDirTx(t, recv_subvol_id, fs_tree, parent.parent.ino, parent.name, now) catch |err| {
                        if (err != fs_mod.FsError.NotFound) return err;
                    };
                } else |err| {
                    if (err != fs_mod.FsError.NotFound) return err;
                }
            },
            cmd_set_xattr => {
                const xname = parsed.bytes(attr_xattr_name);
                const xval = parsed.bytes(attr_xattr_data);
                const target = try write.resolvePathTx(t, recv_subvol_id, p);
                try setXattrTx(t, fs_tree, target.ino, xname, xval, now);
            },
            cmd_remove_xattr => {
                const xname = parsed.bytes(attr_xattr_name);
                const target = try write.resolvePathTx(t, recv_subvol_id, p);
                removeXattrTx(t, fs_tree, target.ino, xname, now) catch |err| {
                    if (err != fs_mod.FsError.NotFound) return err;
                };
            },
            cmd_write => {
                const off = parsed.u64Val(attr_file_offset);
                const data = parsed.bytes(attr_data);
                if (data.len > 0) {
                    const target = try write.resolvePathTx(t, recv_subvol_id, p);
                    // Copy payload into Tx arena so pending_data_io slice stays valid until commit!
                    const owned = try t.allocator.dupe(u8, data);
                    try write.writeInodeDataTx(t, recv_subvol_id, fs_tree, target.ino, owned, off, now);
                    active_tx_bytes += owned.len;
                }
            },
            cmd_encoded_write => {
                if (parsed.u32Val(attr_encryption) != 0) return fs_mod.FsError.Unsupported;
                const comp_info = try encodedIOToDiskComp(parsed.u32Val(attr_compression));
                const file_off = parsed.u64Val(attr_file_offset);
                const unenc_file_len = parsed.u64Val(attr_unencoded_file_len);
                const unenc_len = parsed.u64Val(attr_unencoded_len);
                const unenc_off = parsed.u64Val(attr_unencoded_offset);
                const raw_data = parsed.bytes(attr_data);
                if (unenc_file_len > 0) {
                    const plain: []const u8 = if (comp_info.disk_algo == c.compress_none)
                        raw_data
                    else
                        try compress.decompressExtent(t.allocator, comp_info.disk_algo, raw_data, @intCast(unenc_len), comp_info.lzo_sector);
                    if (unenc_off > plain.len) return SendRecvError.TruncatedStream;
                    const end = @min(unenc_off + unenc_file_len, @as(u64, plain.len));
                    const slice = try t.allocator.dupe(u8, plain[@intCast(unenc_off)..@intCast(end)]);
                    const target = try write.resolvePathTx(t, recv_subvol_id, p);
                    try write.writeInodeDataTxWithOpts(t, recv_subvol_id, fs_tree, target.ino, slice, file_off, now, .{
                        .compress = comp_info.disk_algo,
                    });
                    active_tx_bytes += slice.len;
                }
            },
            cmd_truncate => {
                const sz = parsed.u64Val(attr_size);
                const target = try write.resolvePathTx(t, recv_subvol_id, p);
                try write.truncateInodeTx(t, recv_subvol_id, fs_tree, target.ino, sz, now);
            },
            cmd_chmod => {
                const mode_bits: u32 = @truncate(parsed.u64Val(attr_mode));
                const target = try write.resolvePathTx(t, recv_subvol_id, p);
                var in = try write.getInodeTx(fs_tree, target.ino);
                in.mode = (in.mode & c.mode_type_mask) | (mode_bits & 0o7777);
                in.transid = t.gen;
                in.sequence += 1;
                const in_b = in.toBytes();
                try fs_tree.put(.{ .objectid = target.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
            },
            cmd_chown => {
                const uid: u32 = @truncate(parsed.u64Val(attr_uid));
                const gid: u32 = @truncate(parsed.u64Val(attr_gid));
                const target = try write.resolvePathTx(t, recv_subvol_id, p);
                var in = try write.getInodeTx(fs_tree, target.ino);
                in.uid = uid;
                in.gid = gid;
                in.transid = t.gen;
                in.sequence += 1;
                const in_b = in.toBytes();
                try fs_tree.put(.{ .objectid = target.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
            },
            cmd_utimes => {
                const target = try write.resolvePathTx(t, recv_subvol_id, p);
                var in = try write.getInodeTx(fs_tree, target.ino);
                if (parsed.attrs.get(attr_atime)) |b| if (b.len >= 12) {
                    in.atime = ondisk.Timespec.parse(b);
                };
                if (parsed.attrs.get(attr_mtime)) |b| if (b.len >= 12) {
                    in.mtime = ondisk.Timespec.parse(b);
                };
                if (parsed.attrs.get(attr_ctime)) |b| if (b.len >= 12) {
                    in.ctime = ondisk.Timespec.parse(b);
                };
                if (parsed.attrs.get(attr_otime)) |b| if (b.len >= 12) {
                    in.otime = ondisk.Timespec.parse(b);
                };
                in.transid = t.gen;
                in.sequence += 1;
                const in_b = in.toBytes();
                try fs_tree.put(.{ .objectid = target.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
            },
            cmd_fallocate => {
                const off = parsed.u64Val(attr_file_offset);
                const sz = parsed.u64Val(attr_size);
                // Linux 6.18 sends BTRFS_SEND_A_FALLOCATE_MODE as a 4-byte u32 TLV!
                const mode: u32 = parsed.u32Val(attr_fallocate_mode);
                const end_off = std.math.add(u64, off, sz) catch return SendRecvError.PayloadTooLarge;
                const target = try write.resolvePathTx(t, recv_subvol_id, p);
                // ZIG-RECEIVE-HOLE: Honor Linux fallocate modes strictly (PUNCH_HOLE | KEEP_SIZE, KEEP_SIZE, 0);
                // reject unsupported modes instead of silently sealing a corrupt subvolume!
                if (mode == (falloc_fl_punch_hole | falloc_fl_keep_size)) {
                    try write.punchHoleInodeTx(t, recv_subvol_id, fs_tree, target.ino, off, sz, now);
                } else if (mode == falloc_fl_keep_size) {
                    // Preallocation with KEEP_SIZE preserves current inode.size (reads return zeros).
                } else if (mode == 0) {
                    if (end_off > target.item.size) {
                        try write.truncateInodeTx(t, recv_subvol_id, fs_tree, target.ino, end_off, now);
                    }
                } else {
                    return SendRecvError.UnsupportedSendCommand;
                }
            },
            else => return SendRecvError.UnsupportedSendCommand,
        }

        if (active_tx_bytes >= 16 * 1024 * 1024) {
            try t.commit(false);
            t.deinit();
            active_tx = null;
            active_tx_bytes = 0;
        }
    }

    // Flush any pending stream writes, then atomically rename staging -> final name and seal read-only!
    try flushBatchTx(fs, &active_tx, &active_tx_bytes, false);
    try finalizeReceivedSubvol(fs, recv_subvol_id, recv_uuid, sent_ctransid, staging_path, subvol_name_owned);
    published = true;

    return .{
        .subvol_id = recv_subvol_id,
        .subvol_name = subvol_name_owned,
        .subvol_path = dst_subvol_path,
        .proto = proto,
        .commands_count = cmd_count,
    };
}

fn renameInTx(t: *Tx, subvol_id: u64, fs_tree: *CowTree, old_path: []const u8, new_path: []const u8, now: ondisk.Timespec) !void {
    const old_parent = try write.resolveParent(t, subvol_id, old_path);
    const new_parent = try write.resolveParent(t, subvol_id, new_path);
    if (old_parent.parent.subvol_id != new_parent.parent.subvol_id) return fs_mod.FsError.Unsupported;
    if (old_parent.parent.ino == new_parent.parent.ino and std.mem.eql(u8, old_parent.name, new_parent.name)) return;

    const src_di = (try write.lookupInDirTx(t, fs_tree, old_parent.parent.ino, old_parent.name)) orelse return fs_mod.FsError.NotFound;
    if (src_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
    const src_ino = src_di.location.objectid;
    const src_ft = src_di.file_type;
    var src_inode = try write.getInodeTx(fs_tree, src_ino);

    // ZIG-RENAME-ANCESTRY: Share strict root-reaching directory ancestry validation with general rename!
    if (src_inode.isDir()) {
        try write.validateRenameDirAncestryTx(t, subvol_id, fs_tree, src_ino, new_parent.parent.ino);
    }

    if (try write.lookupInDirTx(t, fs_tree, new_parent.parent.ino, new_parent.name)) |dst_di| {
        if (dst_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
        const dst_ino = dst_di.location.objectid;
        if (dst_ino == src_ino) return;
        const dst_inode = try write.getInodeTx(fs_tree, dst_ino);
        if (src_inode.isDir() and !dst_inode.isDir()) return fs_mod.FsError.NotDir;
        if (!src_inode.isDir() and dst_inode.isDir()) return fs_mod.FsError.IsDir;
        try write.unlinkInDirTx(t, subvol_id, fs_tree, new_parent.parent.ino, new_parent.name, now);
    }

    _ = try write.detachDirEntryTx(t, fs_tree, old_parent.parent.ino, old_parent.name, now);
    try write.attachDirEntryTx(t, fs_tree, new_parent.parent.ino, new_parent.name, src_ino, src_ft, now);

    src_inode = try write.getInodeTx(fs_tree, src_ino);
    src_inode.ctime = now;
    src_inode.transid = t.gen;
    src_inode.sequence += 1;
    const in_b = src_inode.toBytes();
    try fs_tree.put(.{ .objectid = src_ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
}

fn setXattrTx(t: *Tx, fs_tree: *CowTree, ino: u64, name: []const u8, value: []const u8, now: ondisk.Timespec) !void {
    const xkey: ondisk.DiskKey = .{
        .objectid = ino,
        .key_type = c.xattr_item_key,
        .offset = csum.nameHash(name),
    };
    const name_dup = try t.allocator.dupe(u8, name);
    const val_dup = try t.allocator.dupe(u8, value);

    var list: std.ArrayList(ondisk.DirItem) = .empty;
    var replaced = false;
    if (try fs_tree.get(xkey)) |hit| {
        const raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const existing = try ondisk.DirItem.parseAll(t.allocator, raw);
        for (existing) |e| {
            if (std.mem.eql(u8, e.name, name_dup)) {
                try list.append(t.allocator, .{
                    .location = .{},
                    .transid = t.gen,
                    .data_len = @intCast(val_dup.len),
                    .name_len = @intCast(name_dup.len),
                    .file_type = c.ft_xattr,
                    .name = name_dup,
                    .data = val_dup,
                });
                replaced = true;
            } else {
                try list.append(t.allocator, e);
            }
        }
    }
    if (!replaced) {
        try list.append(t.allocator, .{
            .location = .{},
            .transid = t.gen,
            .data_len = @intCast(val_dup.len),
            .name_len = @intCast(name_dup.len),
            .file_type = c.ft_xattr,
            .name = name_dup,
            .data = val_dup,
        });
    }
    const marshaled = try ondisk.DirItem.marshalAll(t.allocator, list.items);
    try fs_tree.put(xkey, marshaled);

    var in = try write.getInodeTx(fs_tree, ino);
    in.ctime = now;
    in.transid = t.gen;
    in.sequence += 1;
    const in_b = in.toBytes();
    try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
}

fn removeXattrTx(t: *Tx, fs_tree: *CowTree, ino: u64, name: []const u8, now: ondisk.Timespec) !void {
    const xkey: ondisk.DiskKey = .{
        .objectid = ino,
        .key_type = c.xattr_item_key,
        .offset = csum.nameHash(name),
    };
    const hit = (try fs_tree.get(xkey)) orelse return fs_mod.FsError.NotFound;
    const raw = blk: {
        defer hit.deinit();
        break :blk try t.allocator.dupe(u8, hit.data);
    };
    const existing = try ondisk.DirItem.parseAll(t.allocator, raw);
    var remaining: std.ArrayList(ondisk.DirItem) = .empty;
    var found = false;
    for (existing) |e| {
        if (!found and std.mem.eql(u8, e.name, name)) {
            found = true;
        } else {
            try remaining.append(t.allocator, e);
        }
    }
    if (!found) return fs_mod.FsError.NotFound;
    if (remaining.items.len == 0) {
        _ = try fs_tree.delete(xkey);
    } else {
        const marshaled = try ondisk.DirItem.marshalAll(t.allocator, remaining.items);
        try fs_tree.put(xkey, marshaled);
    }

    var in = try write.getInodeTx(fs_tree, ino);
    in.ctime = now;
    in.transid = t.gen;
    in.sequence += 1;
    const in_b = in.toBytes();
    try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
}

fn applySendClone(fs: *FS, dst_subvol: u64, stream_uuid: [16]u8, dst_path: []const u8, parsed: *const ParsedSendCmd) !void {
    var clone_uuid: [16]u8 = @splat(0);
    const cu = parsed.bytes(attr_clone_uuid);
    @memcpy(clone_uuid[0..@min(16, cu.len)], cu[0..@min(16, cu.len)]);
    const clone_ctransid = parsed.u64Val(attr_clone_ctransid);
    const src_path = try relToSubvolPath(fs.allocator, parsed.bytes(attr_clone_path));
    defer fs.allocator.free(src_path);

    const src_off = parsed.u64Val(attr_clone_offset);
    const dst_off = parsed.u64Val(attr_file_offset);
    const length = parsed.u64Val(attr_clone_len);
    if (length == 0) return;

    const src_subvol: u64 = if (std.mem.eql(u8, &clone_uuid, &stream_uuid))
        dst_subvol
    else
        findSubvolIdByUuid(fs, clone_uuid, clone_ctransid) orelse return fs_mod.FsError.NotFound;

    var src_sv: u64 = 0;
    var src_ino: u64 = 0;
    var dst_sv: u64 = 0;
    var dst_ino: u64 = 0;
    var eff_len: u64 = length;
    {
        fs.lock.lockShared();
        defer fs.lock.unlockShared();
        var src_res = try fs.resolvePathLocked(fs.allocator, src_subvol, src_path);
        defer src_res.deinit(fs.allocator);
        var dst_res = try fs.resolvePathLocked(fs.allocator, dst_subvol, dst_path);
        defer dst_res.deinit(fs.allocator);
        src_sv = src_res.subvol_id;
        src_ino = src_res.ino;
        dst_sv = dst_res.subvol_id;
        dst_ino = dst_res.ino;
        if (src_off + eff_len > src_res.item.size and src_off < src_res.item.size) {
            eff_len = src_res.item.size - src_off;
        }
    }

    subvol.cloneRangeByIno(fs, src_sv, src_ino, dst_sv, dst_ino, src_off, dst_off, eff_len) catch {
        // Safe byte-copy fallback for unaligned or NODATASUM-mismatched clones.
        const buf = try fs.allocator.alloc(u8, @intCast(eff_len));
        defer fs.allocator.free(buf);
        const rres = try fs.readAtInSubvol(src_subvol, src_path, buf, src_off);
        if (rres.bytes_read > 0) {
            _ = try write.writeAtInSubvol(fs, dst_subvol, dst_path, buf[0..rres.bytes_read], dst_off);
        }
    };
}

fn finalizeReceivedSubvol(
    fs: *FS,
    subvol_id: u64,
    recv_uuid: [16]u8,
    sent_ctransid: u64,
    staging_path: []const u8,
    final_name: []const u8,
) !void {
    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    fs.wb_lock.lockExclusive();
    _ = fs.wb_ro_subvol_transition.fetchAdd(1, .acq_rel);
    fs.wb_lock.unlockExclusive();
    defer _ = fs.wb_ro_subvol_transition.fetchSub(1, .release);
    if (fs.dirty_count_atomic.load(.acquire) > 0) try write.flushLocked(fs, false);

    const Ctx = struct {
        subvol_id: u64,
        recv_uuid: [16]u8,
        sent_ctransid: u64,
        staging_path: []const u8,
        final_name: []const u8,
    };
    try write.runTxLocked(fs, true, Ctx{
        .subvol_id = subvol_id,
        .recv_uuid = recv_uuid,
        .sent_ctransid = sent_ctransid,
        .staging_path = staging_path,
        .final_name = final_name,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const root_tree = try t.tree(c.root_tree_objectid);
            const found = (try subvol.findRootItemTx(t, root_tree, ctx.subvol_id)) orelse return tx_mod.TxError.MissingRootItem;
            var ri = found.item;
            const now = ondisk.Timespec.nowUtc();
            ri.flags |= c.root_subvol_readonly;
            ri.is_v2 = true;
            ri.received_uuid = ctx.recv_uuid;
            ri.stransid = ctx.sent_ctransid;
            ri.rtransid = t.gen;
            ri.rtime = now;

            const ri_bytes = try ri.marshal(t.allocator);
            try root_tree.put(found.key, ri_bytes);

            // Record UUID_KEY_RECEIVED_SUBVOL (252) in UUID_TREE for Linux incremental receive lookup.
            try subvol.uuidTreeAddWithType(t, ctx.recv_uuid, c.uuid_key_received_subvol, ctx.subvol_id);

            // Atomically publish staging subvolume under its final name in the exact same COW transaction!
            try subvol.renameSubvolSameDirInTx(t, ctx.subvol_id, ri, ctx.staging_path, ctx.final_name, now);
        }
    }.exec);
}
