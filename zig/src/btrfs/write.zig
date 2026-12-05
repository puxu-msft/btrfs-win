const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const compress = @import("compress.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const alloc_mod = @import("allocator.zig");
const cow_mod = @import("btree_cow.zig");
const CowTree = cow_mod.CowTree;
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const wb = @import("writeback.zig");

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

const default_file_mode: u32 = c.mode_reg | 0o644;
const default_dir_mode: u32 = c.mode_dir | 0o755;
const max_data_extent: u64 = 8 * 1024 * 1024; // 8 MiB per allocated data extent (16x fewer extent items!)
const max_dirty_files: usize = 64;

fn runTxLocked(fs: *FS, do_sync: bool, ctx: anytype, comptime fn_body: fn (*Tx, @TypeOf(ctx)) anyerror!void) !void {
    const t = try Tx.begin(fs);
    defer t.deinit();

    try fn_body(t, ctx);
    try t.commit(do_sync);
}

fn runTx(fs: *FS, ctx: anytype, comptime fn_body: fn (*Tx, @TypeOf(ctx)) anyerror!void) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    const do_sync = !fs.writeback_enabled;
    try runTxLocked(fs, do_sync, ctx, fn_body);
}

fn getOrCreateDirtyFileLocked(fs: *FS, subvol_id: u64, ino: u64, disk_inode: ondisk.InodeItem) !*wb.DirtyFile {
    const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
    const gop = try fs.dirty_files.getOrPut(fs.allocator, key);
    if (!gop.found_existing) {
        gop.value_ptr.* = wb.DirtyFile.init(subvol_id, ino, disk_inode.size, GetTickCount64());
    }
    return gop.value_ptr;
}

fn maybeAutoFlushLocked(fs: *FS) !void {
    if (fs.dirty_bytes_total >= fs.dirty_threshold_bytes or fs.dirty_files.count() >= max_dirty_files) {
        try flushLocked(fs, false);
    }
}

/// Commits all buffered writeback DirtyFiles in a single atomic COW transaction.
pub fn flush(fs: *FS, do_sync: bool) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try flushLocked(fs, do_sync);
}

pub fn flushLocked(fs: *FS, do_sync: bool) !void {
    if (fs.read_only) return;
    if (fs.dirty_files.count() == 0) {
        if (do_sync) try fs.dev.sync();
        return;
    }

    var keys: std.ArrayList(wb.FileKey) = .empty;
    defer keys.deinit(fs.allocator);
    try keys.ensureTotalCapacity(fs.allocator, fs.dirty_files.count());
    var kit = fs.dirty_files.keyIterator();
    while (kit.next()) |k| keys.appendAssumeCapacity(k.*);
    std.mem.sort(wb.FileKey, keys.items, {}, struct {
        fn lt(_: void, a: wb.FileKey, b: wb.FileKey) bool {
            if (a.subvol_id != b.subvol_id) return a.subvol_id < b.subvol_id;
            return a.ino < b.ino;
        }
    }.lt);

    const t = try Tx.begin(fs);
    defer t.deinit();

    const now = ondisk.Timespec.nowUtc();
    for (keys.items) |fk| {
        const df = fs.dirty_files.getPtr(fk) orelse continue;
        const fs_tree = try t.tree(df.subvol_id);

        if (df.min_disk_size < df.committed_size) {
            try truncateInodeTx(t, df.subvol_id, fs_tree, df.ino, df.min_disk_size, now);
        }

        for (df.runs.items) |run| {
            if (run.data.items.len == 0) continue;
            try writeInodeDataTx(t, df.subvol_id, fs_tree, df.ino, run.data.items, run.offset, now);
        }

        var cur_inode = try getInodeTx(fs_tree, df.ino);
        if (df.size_dirty and cur_inode.size != df.virtual_size) {
            try truncateInodeTx(t, df.subvol_id, fs_tree, df.ino, df.virtual_size, now);
            cur_inode = try getInodeTx(fs_tree, df.ino);
        }

        if (df.atime != null or df.mtime != null or df.ctime != null or df.perm != null) {
            if (df.atime) |at| cur_inode.atime = at;
            if (df.mtime) |mt| cur_inode.mtime = mt;
            if (df.ctime) |ct_val| cur_inode.ctime = ct_val;
            if (df.perm) |perm| cur_inode.mode = (cur_inode.mode & c.mode_type_mask) | (perm & 0o7777);
            cur_inode.transid = t.gen;
            cur_inode.sequence += 1;
            const in_bytes = cur_inode.toBytes();
            try fs_tree.put(.{ .objectid = df.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }

    try t.commit(do_sync);
    fs.clearDirtyFilesLocked();
}

// --- Public Write Operations ---

pub fn createFile(fs: *FS, p: []const u8, mode: u32) !void {
    _ = try createFileReturningStat(fs, p, mode);
}

pub fn createFileReturningStat(fs: *FS, p: []const u8, mode_in: u32) !fs_mod.StatInfo {
    const mode = if (mode_in == 0) default_file_mode else (c.mode_reg | (mode_in & 0o7777));
    var out_stat: fs_mod.StatInfo = .{};
    const Ctx = struct { subvol_id: u64, p: []const u8, mode: u32, out: *fs_mod.StatInfo };
    try runTx(fs, Ctx{ .subvol_id = fs.defaultSubvolId(), .p = p, .mode = mode, .out = &out_stat }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const now = ondisk.Timespec.nowUtc();
            const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_reg_file, now);
            ctx.out.* = fs_mod.statInfoFromInode(parent.parent.subvol_id, created.ino, created.inode);
        }
    }.exec);
    return out_stat;
}

pub fn writeFile(fs: *FS, p: []const u8, data: []const u8, mode: u32) !void {
    return writeFileInSubvol(fs, fs.defaultSubvolId(), p, data, mode);
}

pub fn writeFileInSubvol(fs: *FS, subvol_id: u64, p: []const u8, data: []const u8, mode_in: u32) !void {
    const mode = if (mode_in == 0) default_file_mode else (c.mode_reg | (mode_in & 0o7777));

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    if (fs.writeback_enabled) {
        var target_subvol: u64 = subvol_id;
        var target_ino: u64 = 0;
        var disk_inode: ondisk.InodeItem = .{};

        if (fs.resolvePathLocked(fs.allocator, subvol_id, p)) |res_val| {
            var res = res_val;
            defer res.deinit(fs.allocator);
            if (res.item.isDir()) return fs_mod.FsError.IsDir;
            target_subvol = res.subvol_id;
            target_ino = res.ino;
            disk_inode = try fs.getInodeLocked(target_subvol, target_ino);
        } else |err| {
            if (err != fs_mod.FsError.NotFound) return err;
            var created_subvol: u64 = 0;
            var created_ino: u64 = 0;
            var created_inode: ondisk.InodeItem = .{};
            const Ctx = struct {
                subvol_id: u64,
                p: []const u8,
                mode: u32,
                out_sv: *u64,
                out_ino: *u64,
                out_in: *ondisk.InodeItem,
            };
            try runTxLocked(fs, false, Ctx{
                .subvol_id = subvol_id,
                .p = p,
                .mode = mode,
                .out_sv = &created_subvol,
                .out_ino = &created_ino,
                .out_in = &created_inode,
            }, struct {
                fn exec(t: *Tx, ctx: Ctx) anyerror!void {
                    const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
                    const fs_tree = try t.tree(parent.parent.subvol_id);
                    const now = ondisk.Timespec.nowUtc();
                    const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_reg_file, now);
                    ctx.out_sv.* = parent.parent.subvol_id;
                    ctx.out_ino.* = created.ino;
                    ctx.out_in.* = created.inode;
                }
            }.exec);
            target_subvol = created_subvol;
            target_ino = created_ino;
            disk_inode = created_inode;
        }

        const now = ondisk.Timespec.nowUtc();
        const df = try getOrCreateDirtyFileLocked(fs, target_subvol, target_ino, disk_inode);
        const d1 = df.truncate(fs.allocator, 0, now);
        fs.applyDirtyDeltaLocked(d1);
        if (data.len > 0) {
            const d2 = try df.write(fs.allocator, 0, data, now);
            fs.applyDirtyDeltaLocked(d2);
        }
        try maybeAutoFlushLocked(fs);
        return;
    }

    const Ctx = struct { subvol_id: u64, p: []const u8, data: []const u8, mode: u32 };
    try runTxLocked(fs, true, Ctx{ .subvol_id = subvol_id, .p = p, .data = data, .mode = mode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            var ino: u64 = 0;
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name)) |di| {
                if (di.location.key_type == c.root_item_key or di.file_type == c.ft_dir) {
                    return fs_mod.FsError.IsDir;
                }
                ino = di.location.objectid;
                try truncateInodeTx(t, parent.parent.subvol_id, fs_tree, ino, 0, now);
            } else {
                const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_reg_file, now);
                ino = created.ino;
            }
            if (ctx.data.len > 0) {
                try writeInodeDataTx(t, parent.parent.subvol_id, fs_tree, ino, ctx.data, 0, now);
            }
        }
    }.exec);
}

pub fn writeAt(fs: *FS, p: []const u8, data: []const u8, off: u64) !usize {
    return writeAtInSubvol(fs, fs.defaultSubvolId(), p, data, off);
}

pub fn writeAtInSubvol(fs: *FS, subvol_id: u64, p: []const u8, data: []const u8, off: u64) !usize {
    if (data.len == 0) return 0;

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    var r = try fs.resolvePathLocked(fs.allocator, subvol_id, p);
    defer r.deinit(fs.allocator);
    if (r.item.isDir()) return fs_mod.FsError.IsDir;

    if (fs.writeback_enabled) {
        const disk_inode = try fs.getInodeLocked(r.subvol_id, r.ino);
        const now = ondisk.Timespec.nowUtc();
        const df = try getOrCreateDirtyFileLocked(fs, r.subvol_id, r.ino, disk_inode);
        const delta = try df.write(fs.allocator, off, data, now);
        fs.applyDirtyDeltaLocked(delta);
        try maybeAutoFlushLocked(fs);
        return data.len;
    }

    const Ctx = struct { subvol_id: u64, ino: u64, data: []const u8, off: u64 };
    try runTxLocked(fs, true, Ctx{ .subvol_id = r.subvol_id, .ino = r.ino, .data = data, .off = off }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try writeInodeDataTx(t, ctx.subvol_id, fs_tree, ctx.ino, ctx.data, ctx.off, now);
        }
    }.exec);
    return data.len;
}

/// High-speed inode-bound write used directly by WinFsp cbWrite (1 lock, 0 path lookups, returns updated StatInfo).
pub fn writeAtByInoExt(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    data: []const u8,
    off: u64,
    write_to_eof: bool,
    constrained_io: bool,
) !fs_mod.WriteByInoResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    const disk_inode = try fs.getInodeLocked(subvol_id, ino);
    if (disk_inode.isDir()) return fs_mod.FsError.IsDir;

    var eff_inode = disk_inode;
    fs.applyDirtyToInodeLocked(subvol_id, ino, &eff_inode);

    var write_off = off;
    if (write_to_eof) write_off = eff_inode.size;
    var req_len: usize = data.len;
    if (constrained_io) {
        if (write_off >= eff_inode.size) {
            return .{ .written = 0, .stat = fs_mod.statInfoFromInode(subvol_id, ino, eff_inode) };
        }
        if (write_off + req_len > eff_inode.size) {
            req_len = @intCast(eff_inode.size - write_off);
        }
    }
    if (req_len == 0) {
        return .{ .written = 0, .stat = fs_mod.statInfoFromInode(subvol_id, ino, eff_inode) };
    }

    const slice = data[0..req_len];
    if (fs.writeback_enabled) {
        const now = ondisk.Timespec.nowUtc();
        const df = try getOrCreateDirtyFileLocked(fs, subvol_id, ino, disk_inode);
        const delta = try df.write(fs.allocator, write_off, slice, now);
        fs.applyDirtyDeltaLocked(delta);

        var updated = disk_inode;
        fs.applyDirtyToInodeLocked(subvol_id, ino, &updated);
        const res_stat = fs_mod.statInfoFromInode(subvol_id, ino, updated);

        try maybeAutoFlushLocked(fs);
        return .{ .written = req_len, .stat = res_stat };
    }

    var out_inode: ondisk.InodeItem = .{};
    const Ctx = struct { subvol_id: u64, ino: u64, data: []const u8, off: u64, out: *ondisk.InodeItem };
    try runTxLocked(fs, true, Ctx{ .subvol_id = subvol_id, .ino = ino, .data = slice, .off = write_off, .out = &out_inode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try writeInodeDataTx(t, ctx.subvol_id, fs_tree, ctx.ino, ctx.data, ctx.off, now);
            ctx.out.* = try getInodeTx(fs_tree, ctx.ino);
        }
    }.exec);
    return .{ .written = req_len, .stat = fs_mod.statInfoFromInode(subvol_id, ino, out_inode) };
}

pub fn truncate(fs: *FS, p: []const u8, size: u64) !void {
    return truncateInSubvol(fs, fs.defaultSubvolId(), p, size);
}

pub fn truncateInSubvol(fs: *FS, subvol_id: u64, p: []const u8, size: u64) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    var r = try fs.resolvePathLocked(fs.allocator, subvol_id, p);
    defer r.deinit(fs.allocator);
    if (r.item.isDir()) return fs_mod.FsError.IsDir;

    _ = try truncateByInoLocked(fs, r.subvol_id, r.ino, size, false);
}

pub fn truncateByIno(fs: *FS, subvol_id: u64, ino: u64, new_size: u64, set_alloc_only: bool) !fs_mod.StatInfo {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    return truncateByInoLocked(fs, subvol_id, ino, new_size, set_alloc_only);
}

fn truncateByInoLocked(fs: *FS, subvol_id: u64, ino: u64, new_size: u64, set_alloc_only: bool) !fs_mod.StatInfo {
    const disk_inode = try fs.getInodeLocked(subvol_id, ino);
    if (disk_inode.isDir()) return fs_mod.FsError.IsDir;

    var eff_inode = disk_inode;
    fs.applyDirtyToInodeLocked(subvol_id, ino, &eff_inode);

    if (set_alloc_only and new_size >= eff_inode.size) {
        return fs_mod.statInfoFromInode(subvol_id, ino, eff_inode);
    }

    if (fs.writeback_enabled) {
        const now = ondisk.Timespec.nowUtc();
        const df = try getOrCreateDirtyFileLocked(fs, subvol_id, ino, disk_inode);
        const delta = df.truncate(fs.allocator, new_size, now);
        fs.applyDirtyDeltaLocked(delta);
        var updated = disk_inode;
        fs.applyDirtyToInodeLocked(subvol_id, ino, &updated);
        return fs_mod.statInfoFromInode(subvol_id, ino, updated);
    }

    var out_inode: ondisk.InodeItem = .{};
    const Ctx = struct { subvol_id: u64, ino: u64, size: u64, out: *ondisk.InodeItem };
    try runTxLocked(fs, true, Ctx{ .subvol_id = subvol_id, .ino = ino, .size = new_size, .out = &out_inode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try truncateInodeTx(t, ctx.subvol_id, fs_tree, ctx.ino, ctx.size, now);
            ctx.out.* = try getInodeTx(fs_tree, ctx.ino);
        }
    }.exec);
    return fs_mod.statInfoFromInode(subvol_id, ino, out_inode);
}

pub fn mkdir(fs: *FS, p: []const u8, mode: u32) !void {
    _ = try mkdirReturningStat(fs, p, mode);
}

pub fn mkdirReturningStat(fs: *FS, p: []const u8, mode_in: u32) !fs_mod.StatInfo {
    const mode = if (mode_in == 0) default_dir_mode else (c.mode_dir | (mode_in & 0o7777));
    var out_stat: fs_mod.StatInfo = .{};
    const Ctx = struct { subvol_id: u64, p: []const u8, mode: u32, out: *fs_mod.StatInfo };
    try runTx(fs, Ctx{ .subvol_id = fs.defaultSubvolId(), .p = p, .mode = mode, .out = &out_stat }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const now = ondisk.Timespec.nowUtc();
            const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_dir, now);
            ctx.out.* = fs_mod.statInfoFromInode(parent.parent.subvol_id, created.ino, created.inode);
        }
    }.exec);
    return out_stat;
}

pub fn symlink(fs: *FS, target: []const u8, link_path: []const u8) !void {
    return symlinkInSubvol(fs, fs.defaultSubvolId(), target, link_path);
}

pub fn symlinkInSubvol(fs: *FS, subvol_id: u64, target: []const u8, link_path: []const u8) !void {
    if (target.len >= fs.superblock().sectorsize) return fs_mod.FsError.InvalidPath;
    const Ctx = struct { subvol_id: u64, target: []const u8, link_path: []const u8 };
    try runTx(fs, Ctx{ .subvol_id = subvol_id, .target = target, .link_path = link_path }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.link_path);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const now = ondisk.Timespec.nowUtc();
            const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, c.mode_symlink | 0o777, c.ft_symlink, now);
            const ino = created.ino;
            const fe: ondisk.FileExtent = .{
                .file_offset = 0,
                .generation = t.gen,
                .ram_bytes = ctx.target.len,
                .compression = c.compress_none,
                .extent_type = c.file_extent_inline,
                .inline_data = ctx.target,
            };
            const fe_bytes = try fe.marshal(t.allocator);
            try fs_tree.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, fe_bytes);

            var in = try getInodeTx(fs_tree, ino);
            in.size = ctx.target.len;
            in.nbytes = ctx.target.len;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }.exec);
}

pub fn remove(fs: *FS, p: []const u8) !void {
    return removeInSubvol(fs, fs.defaultSubvolId(), p);
}

pub fn removeInSubvol(fs: *FS, subvol_id: u64, p: []const u8) !void {
    const Ctx = struct { subvol_id: u64, p: []const u8 };
    try runTx(fs, Ctx{ .subvol_id = subvol_id, .p = p }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try unlinkInDirTx(t, parent.parent.subvol_id, fs_tree, parent.parent.ino, parent.name, now);
        }
    }.exec);
}

pub fn rename(fs: *FS, old_path: []const u8, new_path: []const u8) !void {
    return renameInSubvol(fs, fs.defaultSubvolId(), old_path, new_path);
}

pub fn renameInSubvol(fs: *FS, subvol_id: u64, old_path: []const u8, new_path: []const u8) !void {
    const Ctx = struct { subvol_id: u64, old_path: []const u8, new_path: []const u8 };
    try runTx(fs, Ctx{ .subvol_id = subvol_id, .old_path = old_path, .new_path = new_path }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const old_parent = try resolveParent(t, ctx.subvol_id, ctx.old_path);
            const new_parent = try resolveParent(t, ctx.subvol_id, ctx.new_path);

            if (old_parent.parent.subvol_id != new_parent.parent.subvol_id) {
                return fs_mod.FsError.Unsupported;
            }
            if (old_parent.parent.ino == new_parent.parent.ino and std.mem.eql(u8, old_parent.name, new_parent.name)) {
                return;
            }

            const subvol = old_parent.parent.subvol_id;
            const fs_tree = try t.tree(subvol);

            const src_di = (try lookupInDirTx(t, fs_tree, old_parent.parent.ino, old_parent.name)) orelse return fs_mod.FsError.NotFound;
            if (src_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
            const src_ino = src_di.location.objectid;
            const src_ft = src_di.file_type;
            var src_inode = try getInodeTx(fs_tree, src_ino);

            if (src_inode.isDir()) {
                var cur = new_parent.parent.ino;
                const root_dirid = t.fs.subvols.get(subvol).?.root_dirid;
                var depth: usize = 0;
                while (depth < 256) : (depth += 1) {
                    if (cur == src_ino) return fs_mod.FsError.InvalidPath;
                    if (cur == root_dirid) break;
                    const p_ino = parentOfDirTx(fs_tree, cur) orelse break;
                    if (p_ino == cur) break;
                    cur = p_ino;
                }
            }

            const now = ondisk.Timespec.nowUtc();

            if (try lookupInDirTx(t, fs_tree, new_parent.parent.ino, new_parent.name)) |dst_di| {
                if (dst_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
                const dst_ino = dst_di.location.objectid;
                if (dst_ino == src_ino) return;
                const dst_inode = try getInodeTx(fs_tree, dst_ino);
                if (src_inode.isDir() and !dst_inode.isDir()) return fs_mod.FsError.NotDir;
                if (!src_inode.isDir() and dst_inode.isDir()) return fs_mod.FsError.IsDir;
                try unlinkInDirTx(t, subvol, fs_tree, new_parent.parent.ino, new_parent.name, now);
            }

            _ = try detachDirEntryTx(t, fs_tree, old_parent.parent.ino, old_parent.name, now);
            try attachDirEntryTx(t, fs_tree, new_parent.parent.ino, new_parent.name, src_ino, src_ft, now);

            src_inode = try getInodeTx(fs_tree, src_ino);
            src_inode.ctime = now;
            src_inode.transid = t.gen;
            src_inode.sequence += 1;
            const in_bytes = src_inode.toBytes();
            try fs_tree.put(.{ .objectid = src_ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }.exec);
}

pub fn setTimes(fs: *FS, p: []const u8, atime: ?ondisk.Timespec, mtime: ?ondisk.Timespec, ctime: ?ondisk.Timespec) !void {
    return setTimesInSubvol(fs, fs.defaultSubvolId(), p, atime, mtime, ctime);
}

pub fn setTimesInSubvol(
    fs: *FS,
    subvol_id: u64,
    p: []const u8,
    atime: ?ondisk.Timespec,
    mtime: ?ondisk.Timespec,
    ctime: ?ondisk.Timespec,
) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    var r = try fs.resolvePathLocked(fs.allocator, subvol_id, p);
    defer r.deinit(fs.allocator);
    if (r.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
    _ = try setBasicByInoLocked(fs, r.subvol_id, r.ino, atime, mtime, ctime, null);
}

pub fn chmod(fs: *FS, p: []const u8, perm: u32) !void {
    return chmodInSubvol(fs, fs.defaultSubvolId(), p, perm);
}

pub fn chmodInSubvol(fs: *FS, subvol_id: u64, p: []const u8, perm: u32) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    var r = try fs.resolvePathLocked(fs.allocator, subvol_id, p);
    defer r.deinit(fs.allocator);
    if (r.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
    _ = try setBasicByInoLocked(fs, r.subvol_id, r.ino, null, null, null, perm);
}

pub fn setBasicByIno(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    atime: ?ondisk.Timespec,
    mtime: ?ondisk.Timespec,
    ctime: ?ondisk.Timespec,
    new_perm: ?u32,
) !fs_mod.StatInfo {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    return setBasicByInoLocked(fs, subvol_id, ino, atime, mtime, ctime, new_perm);
}

fn setBasicByInoLocked(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    atime: ?ondisk.Timespec,
    mtime: ?ondisk.Timespec,
    ctime: ?ondisk.Timespec,
    new_perm: ?u32,
) !fs_mod.StatInfo {
    const disk_inode = try fs.getInodeLocked(subvol_id, ino);

    if (fs.writeback_enabled) {
        const df = try getOrCreateDirtyFileLocked(fs, subvol_id, ino, disk_inode);
        if (atime) |at| df.atime = at;
        if (mtime) |mt| df.mtime = mt;
        if (ctime) |ct_val| {
            df.ctime = ct_val;
        } else if (atime != null or mtime != null or new_perm != null) {
            df.ctime = ondisk.Timespec.nowUtc();
        }
        if (new_perm) |p| df.perm = p & 0o7777;
        fs.applyDirtyDeltaLocked(0);

        var updated = disk_inode;
        fs.applyDirtyToInodeLocked(subvol_id, ino, &updated);
        return fs_mod.statInfoFromInode(subvol_id, ino, updated);
    }

    var out_inode: ondisk.InodeItem = .{};
    const Ctx = struct {
        subvol_id: u64,
        ino: u64,
        atime: ?ondisk.Timespec,
        mtime: ?ondisk.Timespec,
        ctime: ?ondisk.Timespec,
        new_perm: ?u32,
        out: *ondisk.InodeItem,
    };
    try runTxLocked(fs, true, Ctx{
        .subvol_id = subvol_id,
        .ino = ino,
        .atime = atime,
        .mtime = mtime,
        .ctime = ctime,
        .new_perm = new_perm,
        .out = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            var in = try getInodeTx(fs_tree, ctx.ino);
            if (ctx.atime) |at| in.atime = at;
            if (ctx.mtime) |mt| in.mtime = mt;
            if (ctx.ctime) |ct_val| {
                in.ctime = ct_val;
            } else {
                in.ctime = ondisk.Timespec.nowUtc();
            }
            if (ctx.new_perm) |p| {
                in.mode = (in.mode & c.mode_type_mask) | (p & 0o7777);
            }
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.out.* = in;
        }
    }.exec);
    return fs_mod.statInfoFromInode(subvol_id, ino, out_inode);
}

// --- Internal Tx Helpers (all temporary allocations live inside Tx Arena) ---

const ParentLookup = struct {
    parent: fs_mod.ResolvedInode,
    name: []u8,
};

fn resolveParent(t: *Tx, start_subvol: u64, p: []const u8) !ParentLookup {
    const parts = try fs_mod.splitPath(t.allocator, p);
    if (parts.items.len == 0) return fs_mod.FsError.InvalidPath;

    const name = try t.allocator.dupe(u8, parts.items[parts.items.len - 1]);

    var parent_path: std.ArrayList(u8) = .empty;
    if (parts.items.len == 1) {
        try parent_path.append(t.allocator, '/');
    } else {
        for (parts.items[0 .. parts.items.len - 1]) |seg| {
            try parent_path.append(t.allocator, '/');
            try parent_path.appendSlice(t.allocator, seg);
        }
    }

    const parent = try resolvePathTx(t, start_subvol, parent_path.items);
    if (!parent.item.isDir()) return fs_mod.FsError.NotDir;
    if (parent.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
    return .{ .parent = parent, .name = name };
}

fn readOnlyOrActiveTree(t: *Tx, subvol_id: u64) !CowTree {
    if (t.trees.get(subvol_id)) |ct| return ct.*;
    const ri = t.fs.subvols.get(subvol_id) orelse return fs_mod.FsError.NotFound;
    return .{
        .tx = t,
        .owner = subvol_id,
        .root = ri.bytenr,
        .level = ri.level,
        .bytes_used = ri.bytes_used,
    };
}

fn resolvePathTx(t: *Tx, start_subvol: u64, p: []const u8) !fs_mod.ResolvedInode {
    const parts = try fs_mod.splitPath(t.allocator, p);

    var cur_subvol = start_subvol;
    const start_ri = t.fs.subvols.get(cur_subvol) orelse return fs_mod.FsError.NotFound;
    var cur_ino = start_ri.root_dirid;
    var cur_name: []const u8 = "/";
    var cur_stub = false;

    for (parts.items) |comp| {
        if (cur_stub) return fs_mod.FsError.NotFound;
        var ct = try readOnlyOrActiveTree(t, cur_subvol);
        const in = try getInodeTx(&ct, cur_ino);
        if (!in.isDir()) return fs_mod.FsError.NotDir;
        const di = (try lookupInDirTx(t, &ct, cur_ino, comp)) orelse return fs_mod.FsError.NotFound;
        if (di.location.key_type == c.root_item_key) {
            const lk: fs_mod.SubvolLinkKey = .{
                .parent_subvol = cur_subvol,
                .dir_id = cur_ino,
                .name = comp,
            };
            if (t.fs.subvol_links.get(lk)) |link_id| {
                if (link_id == di.location.objectid) {
                    const child_sv = t.fs.subvols.get(di.location.objectid) orelse return fs_mod.FsError.NotFound;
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

    if (cur_stub) {
        return .{
            .subvol_id = cur_subvol,
            .ino = c.empty_subvol_dir_objectid,
            .name = try t.allocator.dupe(u8, cur_name),
            .item = .{ .mode = c.mode_dir | 0o555, .nlink = 2 },
            .is_empty_subvol_stub = true,
        };
    }

    var ct = try readOnlyOrActiveTree(t, cur_subvol);
    const in = try getInodeTx(&ct, cur_ino);
    return .{
        .subvol_id = cur_subvol,
        .ino = cur_ino,
        .name = try t.allocator.dupe(u8, cur_name),
        .item = in,
    };
}

fn getInodeTx(ct: *CowTree, ino: u64) !ondisk.InodeItem {
    const hit = (try ct.get(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 })) orelse return fs_mod.FsError.NotFound;
    defer hit.deinit();
    return ondisk.InodeItem.parse(hit.data);
}

fn lookupInDirTx(t: *Tx, ct: *CowTree, dir_ino: u64, name: []const u8) !?ondisk.DirItem {
    const hit = (try ct.get(.{
        .objectid = dir_ino,
        .key_type = c.dir_item_key,
        .offset = csum.nameHash(name),
    })) orelse return null;
    defer hit.deinit();
    const dis = try ondisk.DirItem.parseAll(t.allocator, hit.data);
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

fn parentOfDirTx(ct: *CowTree, dir_ino: u64) ?u64 {
    const Ctx = struct {
        parent: ?u64 = null,
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            ctx.parent = item.key.offset;
            return fs_mod.ScanError.StopScan;
        }
    };
    var ctx: Ctx = .{};
    ct.scanRange(
        .{ .objectid = dir_ino, .key_type = c.inode_ref_key, .offset = 0 },
        .{ .objectid = dir_ino, .key_type = c.inode_ref_key, .offset = std.math.maxInt(u64) },
        &ctx,
        Ctx.onItem,
    ) catch {};
    return ctx.parent;
}

fn allocInodeNumberTx(ct: *CowTree) !u64 {
    const prev = try ct.searchLower(.{
        .objectid = c.last_free_objectid,
        .key_type = std.math.maxInt(u8),
        .offset = std.math.maxInt(u64),
    });
    if (prev) |p| {
        defer p.deinit();
        if (p.key.objectid < c.first_free_objectid) return c.first_free_objectid;
        const next = p.key.objectid + 1;
        if (next > c.last_free_objectid) return fs_mod.FsError.NoSpace;
        return next;
    }
    return c.first_free_objectid;
}

fn nextDirIndexTx(ct: *CowTree, dir_ino: u64) !u64 {
    const prev = try ct.searchLower(.{
        .objectid = dir_ino,
        .key_type = c.dir_index_key,
        .offset = std.math.maxInt(u64),
    });
    if (prev) |p| {
        defer p.deinit();
        if (p.key.objectid == dir_ino and p.key.key_type == c.dir_index_key and p.key.offset >= 2) {
            return p.key.offset + 1;
        }
    }
    return 2;
}

const CreatedInode = struct {
    ino: u64,
    inode: ondisk.InodeItem,
};

fn createInodeInDir(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, mode: u32, ftype: u8, now: ondisk.Timespec) !CreatedInode {
    const ino = try allocInodeNumberTx(ct);
    const new_inode: ondisk.InodeItem = .{
        .generation = t.gen,
        .transid = t.gen,
        .size = 0,
        .nbytes = 0,
        .nlink = 1,
        .mode = mode,
        .sequence = 1,
        .atime = now,
        .ctime = now,
        .mtime = now,
        .otime = now,
    };
    const in_bytes = new_inode.toBytes();
    try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
    try attachDirEntryTx(t, ct, parent_ino, name, ino, ftype, now);
    return .{ .ino = ino, .inode = new_inode };
}

fn attachDirEntryTx(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, child_ino: u64, ftype: u8, now: ondisk.Timespec) !void {
    const dir_idx = try nextDirIndexTx(ct, parent_ino);
    const di: ondisk.DirItem = .{
        .location = .{ .objectid = child_ino, .key_type = c.inode_item_key, .offset = 0 },
        .transid = t.gen,
        .file_type = ftype,
        .name = name,
    };

    // 1. DIR_ITEM (handling potential CRC32C hash collisions)
    const di_key: ondisk.DiskKey = .{ .objectid = parent_ino, .key_type = c.dir_item_key, .offset = csum.nameHash(name) };
    var existing_list: std.ArrayList(ondisk.DirItem) = .empty;
    if (try ct.get(di_key)) |hit| {
        const saved_raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const existing = try ondisk.DirItem.parseAll(t.allocator, saved_raw);
        for (existing) |e| {
            if (std.mem.eql(u8, e.name, name)) return fs_mod.FsError.AlreadyExists;
        }
        try existing_list.appendSlice(t.allocator, existing);
    }
    try existing_list.append(t.allocator, di);
    const di_bytes = try ondisk.DirItem.marshalAll(t.allocator, existing_list.items);
    try ct.put(di_key, di_bytes);

    // 2. DIR_INDEX
    const idx_bytes = try ondisk.DirItem.marshalAll(t.allocator, &.{di});
    try ct.put(.{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = dir_idx }, idx_bytes);

    // 3. INODE_REF
    const ref_key: ondisk.DiskKey = .{ .objectid = child_ino, .key_type = c.inode_ref_key, .offset = parent_ino };
    var refs_list: std.ArrayList(ondisk.InodeRef) = .empty;
    if (try ct.get(ref_key)) |hit| {
        const saved_ref_raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const existing_refs = try ondisk.InodeRef.parseAll(t.allocator, saved_ref_raw);
        try refs_list.appendSlice(t.allocator, existing_refs);
    }
    try refs_list.append(t.allocator, .{ .index = dir_idx, .name = name });
    const ref_bytes = try ondisk.InodeRef.marshalAll(t.allocator, refs_list.items);
    try ct.put(ref_key, ref_bytes);

    // 4. Update parent directory inode size += 2*name.len
    var parent_inode = try getInodeTx(ct, parent_ino);
    parent_inode.size += 2 * @as(u64, name.len);
    parent_inode.transid = t.gen;
    parent_inode.sequence += 1;
    parent_inode.mtime = now;
    parent_inode.ctime = now;
    const p_bytes = parent_inode.toBytes();
    try ct.put(.{ .objectid = parent_ino, .key_type = c.inode_item_key, .offset = 0 }, &p_bytes);
    try t.recordDirCacheOp(ct.owner, parent_ino, name, true);
}

const DetachedEntry = struct {
    child_ino: u64,
    file_type: u8,
};

fn detachDirEntryTx(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, now: ondisk.Timespec) !DetachedEntry {
    const di_key: ondisk.DiskKey = .{ .objectid = parent_ino, .key_type = c.dir_item_key, .offset = csum.nameHash(name) };
    const hit = (try ct.get(di_key)) orelse return fs_mod.FsError.NotFound;
    const raw_copy = blk: {
        defer hit.deinit();
        break :blk try t.allocator.dupe(u8, hit.data);
    };

    const dis = try ondisk.DirItem.parseAll(t.allocator, raw_copy);

    var target: ?ondisk.DirItem = null;
    var remaining: std.ArrayList(ondisk.DirItem) = .empty;
    for (dis) |di| {
        if (target == null and std.mem.eql(u8, di.name, name)) {
            target = di;
        } else {
            try remaining.append(t.allocator, di);
        }
    }
    const tgt = target orelse return fs_mod.FsError.NotFound;
    if (tgt.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
    const child_ino = tgt.location.objectid;

    // 1. Update or delete DIR_ITEM
    if (remaining.items.len == 0) {
        _ = try ct.delete(di_key);
    } else {
        const rem_bytes = try ondisk.DirItem.marshalAll(t.allocator, remaining.items);
        try ct.put(di_key, rem_bytes);
    }

    // 2. Remove from INODE_REF and capture dir_index
    var dir_idx: u64 = 0;
    var found_idx = false;
    const ref_key: ondisk.DiskKey = .{ .objectid = child_ino, .key_type = c.inode_ref_key, .offset = parent_ino };
    if (try ct.get(ref_key)) |ref_hit| {
        const ref_raw = blk: {
            defer ref_hit.deinit();
            break :blk try t.allocator.dupe(u8, ref_hit.data);
        };
        const refs = try ondisk.InodeRef.parseAll(t.allocator, ref_raw);

        var rem_refs: std.ArrayList(ondisk.InodeRef) = .empty;
        for (refs) |r| {
            if (!found_idx and std.mem.eql(u8, r.name, name)) {
                dir_idx = r.index;
                found_idx = true;
            } else {
                try rem_refs.append(t.allocator, r);
            }
        }
        if (found_idx) {
            if (rem_refs.items.len == 0) {
                _ = try ct.delete(ref_key);
            } else {
                const rr_bytes = try ondisk.InodeRef.marshalAll(t.allocator, rem_refs.items);
                try ct.put(ref_key, rr_bytes);
            }
        }
    }

    if (!found_idx) {
        const ScanCtx = struct {
            alloc: std.mem.Allocator,
            target_name: []const u8,
            found: bool = false,
            idx: u64 = 0,
            fn onItem(ctx: *@This(), it: btree.ConstLeafItem) anyerror!void {
                const list = try ondisk.DirItem.parseAll(ctx.alloc, it.data);
                for (list) |d| {
                    if (std.mem.eql(u8, d.name, ctx.target_name)) {
                        ctx.idx = it.key.offset;
                        ctx.found = true;
                        return fs_mod.ScanError.StopScan;
                    }
                }
            }
        };
        var sctx: ScanCtx = .{ .alloc = t.allocator, .target_name = name };
        try ct.scanRange(
            .{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = 0 },
            .{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
            &sctx,
            ScanCtx.onItem,
        );
        if (sctx.found) {
            dir_idx = sctx.idx;
            found_idx = true;
        }
    }

    // 3. Delete DIR_INDEX
    if (found_idx) {
        _ = try ct.delete(.{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = dir_idx });
    }

    // 4. Update parent directory inode size -= 2*name.len
    var parent_inode = try getInodeTx(ct, parent_ino);
    const delta: u64 = 2 * @as(u64, name.len);
    parent_inode.size = if (parent_inode.size >= delta) parent_inode.size - delta else 0;
    parent_inode.transid = t.gen;
    parent_inode.sequence += 1;
    parent_inode.mtime = now;
    parent_inode.ctime = now;
    const p_bytes = parent_inode.toBytes();
    try ct.put(.{ .objectid = parent_ino, .key_type = c.inode_item_key, .offset = 0 }, &p_bytes);
    try t.recordDirCacheOp(ct.owner, parent_ino, name, false);

    return .{ .child_ino = child_ino, .file_type = tgt.file_type };
}

fn unlinkInDirTx(t: *Tx, subvol_id: u64, ct: *CowTree, parent_ino: u64, name: []const u8, now: ondisk.Timespec) !void {
    const di = (try lookupInDirTx(t, ct, parent_ino, name)) orelse return fs_mod.FsError.NotFound;
    if (di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
    const child_ino = di.location.objectid;
    var child_inode = try getInodeTx(ct, child_ino);

    if (child_inode.isDir()) {
        const EmptyCtx = struct {
            has_child: bool = false,
            fn onItem(ctx: *@This(), _: btree.ConstLeafItem) anyerror!void {
                ctx.has_child = true;
                return fs_mod.ScanError.StopScan;
            }
        };
        var ectx: EmptyCtx = .{};
        try ct.scanRange(
            .{ .objectid = child_ino, .key_type = c.dir_index_key, .offset = 0 },
            .{ .objectid = child_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
            &ectx,
            EmptyCtx.onItem,
        );
        if (ectx.has_child) return fs_mod.FsError.NotEmpty;
    }

    _ = try detachDirEntryTx(t, ct, parent_ino, name, now);

    if (child_inode.nlink > 1) {
        child_inode.nlink -= 1;
        child_inode.ctime = now;
        child_inode.transid = t.gen;
        child_inode.sequence += 1;
        const c_bytes = child_inode.toBytes();
        try ct.put(.{ .objectid = child_ino, .key_type = c.inode_item_key, .offset = 0 }, &c_bytes);
        return;
    }

    // Drop any buffered writeback data for this deleted inode (avoids useless disk writes for ephemeral files!).
    t.fs.dropDirtyFileLocked(subvol_id, child_ino);

    var to_delete: std.ArrayList(ondisk.DiskKey) = .empty;
    const ScanCtx = struct {
        tx: *Tx,
        subvol_id: u64,
        child_ino: u64,
        keys: *std.ArrayList(ondisk.DiskKey),
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            try ctx.keys.append(ctx.tx.allocator, item.key);
            if (item.key.key_type == c.extent_data_key) {
                const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                    try ctx.tx.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, ctx.subvol_id, ctx.child_ino, fe.file_offset - fe.offset);
                }
            }
        }
    };
    var sctx: ScanCtx = .{ .tx = t, .subvol_id = subvol_id, .child_ino = child_ino, .keys = &to_delete };
    try ct.scanRange(
        .{ .objectid = child_ino, .key_type = 0, .offset = 0 },
        .{ .objectid = child_ino, .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
        &sctx,
        ScanCtx.onItem,
    );
    for (to_delete.items) |k| {
        _ = try ct.delete(k);
    }
}

fn listInodeExtentsTx(t: *Tx, ct: *CowTree, ino: u64) !std.ArrayList(ondisk.FileExtent) {
    var list: std.ArrayList(ondisk.FileExtent) = .empty;
    const ScanCtx = struct {
        alloc: std.mem.Allocator,
        list: *std.ArrayList(ondisk.FileExtent),
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            var fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
            if (fe.extent_type == c.file_extent_inline and fe.inline_data.len > 0) {
                fe.inline_data = try ctx.alloc.dupe(u8, fe.inline_data);
            }
            try ctx.list.append(ctx.alloc, fe);
        }
    };
    var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &list };
    try ct.scanRange(
        .{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 },
        .{ .objectid = ino, .key_type = c.extent_data_key, .offset = std.math.maxInt(u64) },
        &sctx,
        ScanCtx.onItem,
    );
    return list;
}

fn readInodeRangeTx(t: *Tx, ct: *CowTree, ino: u64, inode: ondisk.InodeItem, off: u64, length: u64) ![]u8 {
    const out = try t.allocator.alloc(u8, @intCast(length));
    @memset(out, 0);
    if (length == 0 or off >= inode.size) return out;

    const end_off = @min(off + length, inode.size);
    const sector_size: u64 = t.fs.sb.sectorsize;
    const verify_csum = (inode.flags & c.inode_nodatasum) == 0;

    var extents: std.ArrayList(ondisk.FileExtent) = .empty;

    if (try ct.searchLower(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = off })) |prev| {
        defer prev.deinit();
        if (prev.key.objectid == ino and prev.key.key_type == c.extent_data_key) {
            var fe = try ondisk.FileExtent.parse(prev.key.offset, prev.data);
            if (fe.file_offset + fe.num_bytes > off) {
                if (fe.extent_type == c.file_extent_inline and fe.inline_data.len > 0) {
                    fe.inline_data = try t.allocator.dupe(u8, fe.inline_data);
                }
                try extents.append(t.allocator, fe);
            }
        }
    }

    const scan_start = if (extents.items.len == 0) off else off + 1;
    if (end_off > scan_start) {
        const ScanCtx = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(ondisk.FileExtent),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                var fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                if (fe.extent_type == c.file_extent_inline and fe.inline_data.len > 0) {
                    fe.inline_data = try ctx.alloc.dupe(u8, fe.inline_data);
                }
                try ctx.list.append(ctx.alloc, fe);
            }
        };
        var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &extents };
        try ct.scanRange(
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = scan_start },
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = end_off - 1 },
            &sctx,
            ScanCtx.onItem,
        );
    }

    const readExtentBuf = struct {
        fn call(tx: *Tx, verify: bool, logical: u64, buf: []u8) !void {
            for (tx.pending_data_io.items) |dw| {
                if (logical >= dw.logical and logical + buf.len <= dw.logical + dw.data.len) {
                    const rel: usize = @intCast(logical - dw.logical);
                    @memcpy(buf, dw.data[rel .. rel + buf.len]);
                    return;
                }
            }
            try tx.fs.readExtentVerifiedLocked(logical, buf, verify);
        }
    }.call;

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
                    const plain = try compress.decompressExtent(t.allocator, fe.compression, fe.inline_data, @intCast(fe.ram_bytes), @intCast(sector_size));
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
                    const comp_buf = try t.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
                    try readExtentBuf(t, verify_csum, fe.disk_bytenr, comp_buf);
                    const plain = try compress.decompressExtent(t.allocator, fe.compression, comp_buf, @intCast(fe.ram_bytes), @intCast(sector_size));
                    const s_start = fe.offset + in_ext_off;
                    if (s_start < plain.len) {
                        const s_end = @min(s_start + in_ext_len, plain.len);
                        const take: usize = @intCast(s_end - s_start);
                        @memcpy(dst_slice[0..take], plain[@intCast(s_start)..@intCast(s_end)]);
                    }
                } else {
                    const logical_start = fe.disk_bytenr + fe.offset + in_ext_off;
                    const logical_end = logical_start + in_ext_len;
                    const a_start = (logical_start / sector_size) * sector_size;
                    const a_end = alloc_mod.alignUp(logical_end, sector_size);
                    const buf = try t.allocator.alloc(u8, @intCast(a_end - a_start));
                    try readExtentBuf(t, verify_csum, a_start, buf);
                    const lead: usize = @intCast(logical_start - a_start);
                    @memcpy(dst_slice, buf[lead .. lead + @as(usize, @intCast(in_ext_len))]);
                }
            },
            else => return fs_mod.FsError.CorruptFilesystem,
        }
    }
    return out;
}

fn promoteInlineToRegularTx(t: *Tx, subvol_id: u64, ct: *CowTree, ino: u64, inode: ondisk.InodeItem) !void {
    const hit = (try ct.get(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 })) orelse return;
    defer hit.deinit();
    const fe = try ondisk.FileExtent.parse(0, hit.data);
    if (fe.extent_type != c.file_extent_inline) return;

    const sector_size: u64 = t.fs.sb.sectorsize;
    const block = try t.allocator.alloc(u8, @intCast(sector_size));
    @memset(block, 0);

    if (fe.compression != c.compress_none) {
        const plain = try compress.decompressExtent(t.allocator, fe.compression, fe.inline_data, @intCast(fe.ram_bytes), @intCast(sector_size));
        const take = @min(block.len, plain.len);
        @memcpy(block[0..take], plain[0..take]);
    } else {
        const take = @min(block.len, fe.inline_data.len);
        @memcpy(block[0..take], fe.inline_data[0..take]);
    }

    const with_csum = (inode.flags & c.inode_nodatasum) == 0;
    const addr = try t.allocDataExtent(block, subvol_id, ino, 0, with_csum);
    const reg_fe: ondisk.FileExtent = .{
        .file_offset = 0,
        .generation = t.gen,
        .ram_bytes = sector_size,
        .compression = c.compress_none,
        .extent_type = c.file_extent_reg,
        .disk_bytenr = addr,
        .disk_num_bytes = sector_size,
        .offset = 0,
        .num_bytes = sector_size,
    };
    const reg_bytes = try reg_fe.marshal(t.allocator);
    try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, reg_bytes);
}

pub fn writeInodeDataTx(t: *Tx, subvol_id: u64, ct: *CowTree, ino: u64, data: []const u8, off: u64, now: ondisk.Timespec) !void {
    var inode = try getInodeTx(ct, ino);
    const new_size = @max(inode.size, off + data.len);
    const max_inline = t.fs.maxInlineSize();
    const sector_size: u64 = t.fs.sb.sectorsize;

    var exts = try listInodeExtentsTx(t, ct, ino);

    const can_inline = new_size <= max_inline and
        (exts.items.len == 0 or (exts.items.len == 1 and exts.items[0].extent_type == c.file_extent_inline and exts.items[0].file_offset == 0));
    if (can_inline) {
        const buf = try t.allocator.alloc(u8, @intCast(new_size));
        @memset(buf, 0);
        if (exts.items.len == 1) {
            const ex = exts.items[0];
            if (ex.compression != c.compress_none) {
                const plain = try compress.decompressExtent(t.allocator, ex.compression, ex.inline_data, @intCast(ex.ram_bytes), @intCast(sector_size));
                const take = @min(buf.len, plain.len);
                @memcpy(buf[0..take], plain[0..take]);
            } else {
                const take = @min(buf.len, ex.inline_data.len);
                @memcpy(buf[0..take], ex.inline_data[0..take]);
            }
        }
        @memcpy(buf[@intCast(off) .. @intCast(off + data.len)], data);

        const inline_fe: ondisk.FileExtent = .{
            .file_offset = 0,
            .generation = t.gen,
            .ram_bytes = new_size,
            .compression = c.compress_none,
            .extent_type = c.file_extent_inline,
            .inline_data = buf,
        };
        const fe_bytes = try inline_fe.marshal(t.allocator);
        try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, fe_bytes);

        inode.size = new_size;
        inode.nbytes = new_size;
        inode.transid = t.gen;
        inode.sequence += 1;
        inode.mtime = now;
        inode.ctime = now;
        const in_bytes = inode.toBytes();
        try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        return;
    }

    if (exts.items.len == 1 and exts.items[0].extent_type == c.file_extent_inline) {
        try promoteInlineToRegularTx(t, subvol_id, ct, ino, inode);
        exts = try listInodeExtentsTx(t, ct, ino);
    }

    const win_start = (off / sector_size) * sector_size;
    const win_end = alloc_mod.alignUp(off + data.len, sector_size);
    const win_len = win_end - win_start;

    // Zero-copy fast path when write is already sector-aligned!
    const aligned_write = (win_start == off and win_end == off + data.len);
    const win_slice: []const u8 = if (aligned_write) data else blk: {
        const win_buf = try t.allocator.alloc(u8, @intCast(win_len));
        @memset(win_buf, 0);
        if (win_start < off) {
            const head = try readInodeRangeTx(t, ct, ino, inode, win_start, sector_size);
            @memcpy(win_buf[0..@intCast(sector_size)], head);
        }
        if (off + data.len < win_end) {
            const tail_start = win_end - sector_size;
            const tail = try readInodeRangeTx(t, ct, ino, inode, tail_start, sector_size);
            @memcpy(win_buf[@intCast(tail_start - win_start)..], tail);
        }
        @memcpy(win_buf[@intCast(off - win_start) .. @intCast(off - win_start + data.len)], data);
        break :blk win_buf;
    };

    // Split / trim / drop existing extents overlapping [win_start, win_end).
    for (exts.items) |fe| {
        const ext_start = fe.file_offset;
        const ext_end = fe.file_offset + fe.num_bytes;
        if (ext_end <= win_start or ext_start >= win_end) continue;

        const is_real = (fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0;

        if (ext_start >= win_start and ext_end <= win_end) {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
            if (is_real) {
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start - fe.offset);
            }
        } else if (ext_start < win_start and ext_end <= win_end) {
            var trimmed = fe;
            trimmed.generation = t.gen;
            trimmed.num_bytes = win_start - ext_start;
            if (!is_real) trimmed.ram_bytes = trimmed.num_bytes;
            const tb = try trimmed.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, tb);
        } else if (ext_start >= win_start and ext_end > win_end) {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
            const delta = win_end - ext_start;
            var trimmed = fe;
            trimmed.file_offset = win_end;
            trimmed.generation = t.gen;
            trimmed.num_bytes = ext_end - win_end;
            if (is_real) {
                trimmed.offset += delta;
            } else {
                trimmed.ram_bytes = trimmed.num_bytes;
            }
            const tb = try trimmed.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = win_end }, tb);
        } else {
            var left_fe = fe;
            left_fe.generation = t.gen;
            left_fe.num_bytes = win_start - ext_start;
            if (!is_real) left_fe.ram_bytes = left_fe.num_bytes;
            const lb = try left_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, lb);

            var right_fe = fe;
            right_fe.file_offset = win_end;
            right_fe.generation = t.gen;
            right_fe.num_bytes = ext_end - win_end;
            if (is_real) {
                right_fe.offset += win_end - ext_start;
                try t.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start - fe.offset);
            } else {
                right_fe.ram_bytes = right_fe.num_bytes;
            }
            const rb = try right_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = win_end }, rb);
        }
    }

    // Allocate new large data extents (up to 8 MiB each, gracefully subdividing on fragmented free space).
    const with_csum = (inode.flags & c.inode_nodatasum) == 0;
    var pos: u64 = 0;
    while (pos < win_len) {
        var chunk_len: u64 = @min(max_data_extent, win_len - pos);
        const file_off = win_start + pos;
        var addr: u64 = 0;
        while (true) {
            addr = t.allocDataExtent(win_slice[@intCast(pos) .. @intCast(pos + chunk_len)], subvol_id, ino, file_off, with_csum) catch |err| {
                if (err == fs_mod.FsError.NoSpace and chunk_len > sector_size) {
                    chunk_len = alloc_mod.alignUp(chunk_len / 2, sector_size);
                    continue;
                }
                return err;
            };
            break;
        }
        const fe: ondisk.FileExtent = .{
            .file_offset = file_off,
            .generation = t.gen,
            .ram_bytes = chunk_len,
            .compression = c.compress_none,
            .extent_type = c.file_extent_reg,
            .disk_bytenr = addr,
            .disk_num_bytes = chunk_len,
            .offset = 0,
            .num_bytes = chunk_len,
        };
        const feb = try fe.marshal(t.allocator);
        try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = file_off }, feb);
        pos += chunk_len;
    }

    inode.size = new_size;
    try ensureExplicitHolesIfNeededTx(t, ct, ino, inode.size);
    inode.nbytes = try computeInodeNBytesTx(t, ct, ino);
    inode.transid = t.gen;
    inode.sequence += 1;
    inode.mtime = now;
    inode.ctime = now;
    const in_bytes = inode.toBytes();
    try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
}

pub fn truncateInodeTx(t: *Tx, subvol_id: u64, ct: *CowTree, ino: u64, new_size: u64, now: ondisk.Timespec) !void {
    var inode = try getInodeTx(ct, ino);
    const old_size = inode.size;
    if (new_size == old_size) return;

    const sector_size: u64 = t.fs.sb.sectorsize;
    var exts = try listInodeExtentsTx(t, ct, ino);

    if (new_size == 0) {
        for (exts.items) |fe| {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = fe.file_offset });
            if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, fe.file_offset - fe.offset);
            }
        }
        inode.size = 0;
        inode.nbytes = 0;
        inode.transid = t.gen;
        inode.sequence += 1;
        inode.mtime = now;
        inode.ctime = now;
        const in_bytes = inode.toBytes();
        try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        return;
    }

    if (exts.items.len == 1 and exts.items[0].extent_type == c.file_extent_inline) {
        if (new_size <= t.fs.maxInlineSize()) {
            const ex = exts.items[0];
            const buf = try t.allocator.alloc(u8, @intCast(new_size));
            @memset(buf, 0);
            if (ex.compression != c.compress_none) {
                const plain = try compress.decompressExtent(t.allocator, ex.compression, ex.inline_data, @intCast(ex.ram_bytes), @intCast(sector_size));
                const take = @min(buf.len, plain.len);
                @memcpy(buf[0..take], plain[0..take]);
            } else {
                const take = @min(buf.len, ex.inline_data.len);
                @memcpy(buf[0..take], ex.inline_data[0..take]);
            }
            const fe: ondisk.FileExtent = .{
                .file_offset = 0,
                .generation = t.gen,
                .ram_bytes = new_size,
                .compression = c.compress_none,
                .extent_type = c.file_extent_inline,
                .inline_data = buf,
            };
            const feb = try fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, feb);

            inode.size = new_size;
            inode.nbytes = new_size;
            inode.transid = t.gen;
            inode.sequence += 1;
            inode.mtime = now;
            inode.ctime = now;
            const in_bytes = inode.toBytes();
            try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            return;
        }
        try promoteInlineToRegularTx(t, subvol_id, ct, ino, inode);
        exts = try listInodeExtentsTx(t, ct, ino);
    }

    if (new_size < old_size) {
        const keep_end = alloc_mod.alignUp(new_size, sector_size);
        if (new_size % sector_size != 0) {
            const zeros = try t.allocator.alloc(u8, @intCast(keep_end - new_size));
            @memset(zeros, 0);
            try writeInodeDataTx(t, subvol_id, ct, ino, zeros, new_size, now);
            exts = try listInodeExtentsTx(t, ct, ino);
            inode = try getInodeTx(ct, ino);
        }

        for (exts.items) |fe| {
            const ext_start = fe.file_offset;
            const ext_end = fe.file_offset + fe.num_bytes;
            const is_real = (fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0;
            if (ext_start >= keep_end) {
                _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
                if (is_real) {
                    try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start - fe.offset);
                }
            } else if (ext_end > keep_end) {
                var trimmed = fe;
                trimmed.generation = t.gen;
                trimmed.num_bytes = keep_end - ext_start;
                if (!is_real) trimmed.ram_bytes = trimmed.num_bytes;
                const tb = try trimmed.marshal(t.allocator);
                try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, tb);
            }
        }
    }

    inode.size = new_size;
    try ensureExplicitHolesIfNeededTx(t, ct, ino, inode.size);
    inode.nbytes = try computeInodeNBytesTx(t, ct, ino);
    inode.transid = t.gen;
    inode.sequence += 1;
    inode.mtime = now;
    inode.ctime = now;
    const in_bytes = inode.toBytes();
    try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
}

fn ensureExplicitHolesIfNeededTx(t: *Tx, ct: *CowTree, ino: u64, file_size: u64) !void {
    if ((t.fs.sb.incompat_flags & c.incompat_no_holes) != 0 or file_size == 0) return;
    const sector_size: u64 = t.fs.sb.sectorsize;
    const target_end = alloc_mod.alignUp(file_size, sector_size);
    const exts = try listInodeExtentsTx(t, ct, ino);
    if (exts.items.len == 1 and exts.items[0].extent_type == c.file_extent_inline) return;

    var cur: u64 = 0;
    for (exts.items) |fe| {
        if (fe.file_offset > cur) {
            const gap = fe.file_offset - cur;
            const hole: ondisk.FileExtent = .{
                .file_offset = cur,
                .generation = t.gen,
                .ram_bytes = gap,
                .compression = c.compress_none,
                .extent_type = c.file_extent_reg,
                .disk_bytenr = 0,
                .num_bytes = gap,
            };
            const hb = try hole.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = cur }, hb);
        }
        const end = fe.file_offset + fe.num_bytes;
        if (end > cur) cur = end;
    }
    if (cur < target_end) {
        const gap = target_end - cur;
        const hole: ondisk.FileExtent = .{
            .file_offset = cur,
            .generation = t.gen,
            .ram_bytes = gap,
            .compression = c.compress_none,
            .extent_type = c.file_extent_reg,
            .disk_bytenr = 0,
            .num_bytes = gap,
        };
        const hb = try hole.marshal(t.allocator);
        try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = cur }, hb);
    }
}

fn computeInodeNBytesTx(t: *Tx, ct: *CowTree, ino: u64) !u64 {
    const exts = try listInodeExtentsTx(t, ct, ino);
    var total: u64 = 0;
    for (exts.items) |fe| {
        switch (fe.extent_type) {
            c.file_extent_inline => total += fe.ram_bytes,
            c.file_extent_reg => {
                if (fe.disk_bytenr != 0) total += fe.num_bytes;
            },
            c.file_extent_prealloc => total += fe.num_bytes,
            else => {},
        }
    }
    return total;
}
