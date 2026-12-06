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
const quota = @import("quota.zig");

const default_file_mode: u32 = c.mode_reg | 0o644;
const default_dir_mode: u32 = c.mode_dir | 0o755;
const max_data_extent: u64 = 8 * 1024 * 1024; // 8 MiB per allocated data extent (16x fewer extent items!)
const max_dirty_files: usize = 64;

pub const WriteOpts = struct {
    compress: ?u8 = null, // null => use fs.default_compress
    nocow: bool = false,
};

pub fn runTxLocked(fs: *FS, do_sync: bool, ctx: anytype, comptime fn_body: fn (*Tx, @TypeOf(ctx)) anyerror!void) !void {
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    const t = try Tx.begin(fs);
    defer t.deinit();

    try fn_body(t, ctx);
    try t.commit(do_sync);
}

pub fn runTx(fs: *FS, ctx: anytype, comptime fn_body: fn (*Tx, @TypeOf(ctx)) anyerror!void) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    const do_sync = !fs.writeback_enabled;
    try runTxLocked(fs, do_sync, ctx, fn_body);
}

fn getOrCreateDirtyFileLocked(fs: *FS, subvol_id: u64, ino: u64, disk_inode: ondisk.InodeItem) !*wb.DirtyFile {
    try fs.checkSubvolWritableLocked(subvol_id);
    const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
    const gop = try fs.dirty_files.getOrPut(fs.allocator, key);
    if (!gop.found_existing) {
        gop.value_ptr.* = wb.DirtyFile.init(subvol_id, ino, disk_inode.size, ondisk.monotonicMillis());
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
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return;
    if (fs.dirty_files.count() == 0) {
        if (do_sync) {
            fs.syncAllDevices() catch |err| {
                fs.recordWriteErrorLocked(err);
                return err;
            };
        }
        return;
    }

    flushDirtyFilesInnerLocked(fs, do_sync) catch |err| {
        // Latch sticky write error so background flusher failures are never silently dropped on subsequent flush/write/close!
        fs.recordWriteErrorLocked(err);
        return err;
    };
}

fn flushDirtyFilesInnerLocked(fs: *FS, do_sync: bool) !void {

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
    t.is_dirty_flush = true;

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

/// Writes `data` to `p` with explicit per-write compression algorithm and/or NOCOW flags.
pub fn writeFileWithOptions(fs: *FS, p: []const u8, data: []const u8, mode_in: u32, opts: WriteOpts) !void {
    const mode = if (mode_in == 0) default_file_mode else (c.mode_reg | (mode_in & 0o7777));
    const subvol_id = fs.defaultSubvolId();

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    // Flush any pending writeback state first so explicit CLI/API writes are immediately durable and consistent.
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);

    const Ctx = struct { subvol_id: u64, p: []const u8, data: []const u8, mode: u32, opts: WriteOpts };
    try runTxLocked(fs, true, Ctx{ .subvol_id = subvol_id, .p = p, .data = data, .mode = mode, .opts = opts }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            var ino: u64 = 0;
            var existed = false;
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name)) |di| {
                if (di.location.key_type == c.root_item_key or di.file_type == c.ft_dir) {
                    return fs_mod.FsError.IsDir;
                }
                ino = di.location.objectid;
                const cur_in = try getInodeTx(fs_tree, ino);
                if ((cur_in.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
                existed = true;
            } else {
                const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_reg_file, now);
                ino = created.ino;
            }

            if (ctx.opts.nocow) {
                var in = try getInodeTx(fs_tree, ino);
                if (!existed or in.size == 0) {
                    in.flags |= c.inode_nodatacow | c.inode_nodatasum;
                    in.transid = t.gen;
                    in.sequence += 1;
                    const in_b = in.toBytes();
                    try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
                } else if ((in.flags & c.inode_nodatacow) == 0) {
                    // Existing file was not NOCOW: truncate to 0 first so new extents are NOCOW/NODATASUM cleanly.
                    try truncateInodeTx(t, parent.parent.subvol_id, fs_tree, ino, 0, now);
                    in = try getInodeTx(fs_tree, ino);
                    in.flags |= c.inode_nodatacow | c.inode_nodatasum;
                    in.transid = t.gen;
                    in.sequence += 1;
                    const in_b = in.toBytes();
                    try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
                }
                // Existing NOCOW file: write over [0..data.len) in-place (falling back to COW if shared) then trim tail!
                if (ctx.data.len > 0) {
                    try writeInodeDataTxWithOpts(t, parent.parent.subvol_id, fs_tree, ino, ctx.data, 0, now, .{ .compress = c.compress_none, .nocow = true });
                }
                const after_in = try getInodeTx(fs_tree, ino);
                if (after_in.size != ctx.data.len) {
                    try truncateInodeTx(t, parent.parent.subvol_id, fs_tree, ino, ctx.data.len, now);
                }
                return;
            }

            if (existed) {
                try truncateInodeTx(t, parent.parent.subvol_id, fs_tree, ino, 0, now);
            }
            if (ctx.data.len > 0) {
                try writeInodeDataTxWithOpts(t, parent.parent.subvol_id, fs_tree, ino, ctx.data, 0, now, ctx.opts);
            }
        }
    }.exec);
}

pub fn writeFileInSubvol(fs: *FS, subvol_id: u64, p: []const u8, data: []const u8, mode_in: u32) !void {
    const mode = if (mode_in == 0) default_file_mode else (c.mode_reg | (mode_in & 0o7777));

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    if (fs.writeback_enabled) {
        var target_subvol: u64 = subvol_id;
        var target_ino: u64 = 0;
        var disk_inode: ondisk.InodeItem = .{};

        if (fs.resolvePathLocked(fs.allocator, subvol_id, p)) |res_val| {
            var res = res_val;
            defer res.deinit(fs.allocator);
            if (res.item.isDir()) return fs_mod.FsError.IsDir;
            if ((res.item.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
            target_subvol = res.subvol_id;
            target_ino = res.ino;
            try fs.checkSubvolWritableLocked(target_subvol);
            disk_inode = try fs.getInodeLocked(target_subvol, target_ino);
            const q_delta = quota.estimateWriteQuotaDeltaLocked(fs, target_subvol, target_ino, 0, data.len);
            try quota.checkQuotaLimitLocked(fs, null, target_subvol, q_delta);
        } else |err| {
            if (err != fs_mod.FsError.NotFound) return err;
            var created_subvol: u64 = 0;
            var created_ino: u64 = 0;
            var created_inode: ondisk.InodeItem = .{};
            const Ctx = struct {
                subvol_id: u64,
                p: []const u8,
                mode: u32,
                data_len: usize,
                out_sv: *u64,
                out_ino: *u64,
                out_in: *ondisk.InodeItem,
            };
            try runTxLocked(fs, false, Ctx{
                .subvol_id = subvol_id,
                .p = p,
                .mode = mode,
                .data_len = data.len,
                .out_sv = &created_subvol,
                .out_ino = &created_ino,
                .out_in = &created_inode,
            }, struct {
                fn exec(t: *Tx, ctx: Ctx) anyerror!void {
                    const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
                    try t.fs.checkSubvolWritableLocked(parent.parent.subvol_id);
                    try quota.checkQuotaLimitLocked(t.fs, t, parent.parent.subvol_id, alloc_mod.alignUp(ctx.data_len, t.fs.sb.sectorsize));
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
                const cur_in = try getInodeTx(fs_tree, ino);
                if ((cur_in.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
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
    if ((r.item.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

    if (fs.writeback_enabled) {
        try fs.checkSubvolWritableLocked(r.subvol_id);
        const q_delta = quota.estimateWriteQuotaDeltaLocked(fs, r.subvol_id, r.ino, off, data.len);
        try quota.checkQuotaLimitLocked(fs, null, r.subvol_id, q_delta);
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
    if ((disk_inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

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
        try fs.checkSubvolWritableLocked(subvol_id);
        const q_delta = quota.estimateWriteQuotaDeltaLocked(fs, subvol_id, ino, write_off, slice.len);
        try quota.checkQuotaLimitLocked(fs, null, subvol_id, q_delta);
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
    try fs.checkSubvolWritableLocked(subvol_id);
    const disk_inode = try fs.getInodeLocked(subvol_id, ino);
    if (disk_inode.isDir()) return fs_mod.FsError.IsDir;
    if ((disk_inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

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
    if (target.len >= @min(fs.superblock().sectorsize, @as(u32, 4096))) return fs_mod.FsError.InvalidPath;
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
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;
    const Ctx = struct { subvol_id: u64, p: []const u8 };
    try runTxLocked(fs, do_sync, Ctx{ .subvol_id = subvol_id, .p = p }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try unlinkInDirTx(t, parent.parent.subvol_id, fs_tree, parent.parent.ino, parent.name, now);
        }
    }.exec);
}

/// Creates a hard link `new_link_path` pointing to existing non-directory `existing_path` within the same subvolume.
pub fn link(fs: *FS, existing_path: []const u8, new_link_path: []const u8) !void {
    return linkInSubvol(fs, fs.defaultSubvolId(), existing_path, new_link_path);
}

pub fn linkInSubvol(fs: *FS, subvol_id: u64, existing_path: []const u8, new_link_path: []const u8) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;
    const Ctx = struct { subvol_id: u64, existing_path: []const u8, new_link_path: []const u8 };
    try runTxLocked(fs, do_sync, Ctx{ .subvol_id = subvol_id, .existing_path = existing_path, .new_link_path = new_link_path }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const src = try resolvePathTx(t, ctx.subvol_id, ctx.existing_path);
            if (src.is_empty_subvol_stub) return fs_mod.FsError.Unsupported;
            if (src.item.isDir()) return fs_mod.FsError.IsDir;

            const dst_parent = try resolveParent(t, ctx.subvol_id, ctx.new_link_path);
            if (dst_parent.parent.subvol_id != src.subvol_id) return fs_mod.FsError.Unsupported;

            const fs_tree = try t.tree(src.subvol_id);
            if (try lookupInDirTx(t, fs_tree, dst_parent.parent.ino, dst_parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }

            const now = ondisk.Timespec.nowUtc();
            var inode = try getInodeTx(fs_tree, src.ino);
            const ftype: u8 = if (inode.isSymlink()) c.ft_symlink else c.ft_reg_file;

            try attachDirEntryTx(t, fs_tree, dst_parent.parent.ino, dst_parent.name, src.ino, ftype, now);

            inode.nlink += 1;
            inode.ctime = now;
            inode.transid = t.gen;
            inode.sequence += 1;
            const in_bytes = inode.toBytes();
            try fs_tree.put(.{ .objectid = src.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }.exec);
}

pub const EaOp = struct {
    name: []const u8, // NT EA name without "user." prefix
    value: []const u8, // empty => delete EA
};

pub const SetBasicWithDosResult = struct {
    stat: fs_mod.StatInfo,
    xattr_meta: fs_mod.XattrMeta,
};

fn setXattrTx(t: *Tx, fs_tree: *CowTree, ino: u64, name: []const u8, value: []const u8) !void {
    const xkey: ondisk.DiskKey = .{
        .objectid = ino,
        .key_type = c.xattr_item_key,
        .offset = csum.nameHash(name),
    };
    var list: std.ArrayList(ondisk.DirItem) = .empty;
    var replaced = false;
    if (try fs_tree.get(xkey)) |hit| {
        const raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const existing = try ondisk.DirItem.parseAll(t.allocator, raw);
        for (existing) |e| {
            if (std.mem.eql(u8, e.name, name)) {
                try list.append(t.allocator, .{
                    .location = .{},
                    .transid = t.gen,
                    .data_len = @intCast(value.len),
                    .name_len = @intCast(name.len),
                    .file_type = c.ft_xattr,
                    .name = name,
                    .data = value,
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
            .data_len = @intCast(value.len),
            .name_len = @intCast(name.len),
            .file_type = c.ft_xattr,
            .name = name,
            .data = value,
        });
    }

    const marshaled = try ondisk.DirItem.marshalAll(t.allocator, list.items);
    if (c.item_size + marshaled.len > fs_tree.maxLeafPayload()) return fs_mod.FsError.NoSpace;
    try fs_tree.put(xkey, marshaled);
}

fn removeXattrTx(t: *Tx, fs_tree: *CowTree, ino: u64, name: []const u8) !bool {
    const xkey: ondisk.DiskKey = .{
        .objectid = ino,
        .key_type = c.xattr_item_key,
        .offset = csum.nameHash(name),
    };
    const hit = (try fs_tree.get(xkey)) orelse return false;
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
    if (!found) return false;

    if (remaining.items.len == 0) {
        _ = try fs_tree.delete(xkey);
    } else {
        const marshaled = try ondisk.DirItem.marshalAll(t.allocator, remaining.items);
        try fs_tree.put(xkey, marshaled);
    }
    return true;
}

pub const CreateFullResult = struct {
    stat: fs_mod.StatInfo,
    xattr_meta: fs_mod.XattrMeta,
};

pub const UnlinkResult = struct {
    subvol_id: u64 = 0,
    ino: u64 = 0,
    became_orphan: bool = false,
};

pub const RenameOrphanResult = struct {
    replaced: bool = false,
    replaced_subvol: u64 = 0,
    replaced_ino: u64 = 0,
    became_orphan: bool = false,
};

pub fn isInternalEaName(ea_name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(ea_name, "DOSATTRIB")) return true;
    if (ea_name.len >= 4 and std.ascii.eqlIgnoreCase(ea_name[0..4], "ads.")) return true;
    return false;
}

fn applyEaOpsTx(t: *Tx, fs_tree: *CowTree, ino: u64, ops: []const EaOp) !bool {
    if (ops.len == 0) return false;
    var existing_names: std.ArrayList([]u8) = .empty;
    const ScanCtx = struct {
        alloc: std.mem.Allocator,
        list: *std.ArrayList([]u8),
        fn onItem(sctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            const dis = try ondisk.DirItem.parseAll(sctx.alloc, item.data);
            for (dis) |di| {
                try sctx.list.append(sctx.alloc, try sctx.alloc.dupe(u8, di.name));
            }
        }
    };
    var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &existing_names };
    try fs_tree.scanRange(
        .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = 0 },
        .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = std.math.maxInt(u64) },
        &sctx,
        ScanCtx.onItem,
    );

    var modified = false;
    for (ops) |op| {
        if (op.name.len == 0 or isInternalEaName(op.name)) continue;

        var matches: std.ArrayList(usize) = .empty;
        for (existing_names.items, 0..) |en, idx| {
            if (en.len > 5 and std.mem.startsWith(u8, en, "user.") and
                std.ascii.eqlIgnoreCase(en[5..], op.name))
            {
                try matches.append(t.allocator, idx);
            }
        }

        if (op.value.len == 0) {
            var mi = matches.items.len;
            while (mi > 0) {
                mi -= 1;
                const idx = matches.items[mi];
                _ = try removeXattrTx(t, fs_tree, ino, existing_names.items[idx]);
                _ = existing_names.orderedRemove(idx);
                modified = true;
            }
        } else if (matches.items.len > 0) {
            const keep_idx = matches.items[0];
            const keep_name = existing_names.items[keep_idx];
            try setXattrTx(t, fs_tree, ino, keep_name, op.value);
            var mi = matches.items.len;
            while (mi > 1) {
                mi -= 1;
                const idx = matches.items[mi];
                _ = try removeXattrTx(t, fs_tree, ino, existing_names.items[idx]);
                _ = existing_names.orderedRemove(idx);
            }
            modified = true;
        } else {
            const full_name = try t.allocator.alloc(u8, 5 + op.name.len);
            @memcpy(full_name[0..5], "user.");
            for (op.name, 0..) |ch, ci| {
                full_name[5 + ci] = std.ascii.toUpper(ch);
            }
            try setXattrTx(t, fs_tree, ino, full_name, op.value);
            try existing_names.append(t.allocator, full_name);
            modified = true;
        }
    }
    return modified;
}

/// Applies a batch of NT Extended Attribute mutations (`SetEa` / `CreateEx`) on `(subvol_id, ino)` in one atomic COW tx.
/// Rules:
/// - Maps NT EA `FOO` <-> Btrfs `user.FOO`.
/// - ASCII case-insensitive match against existing `user.*` xattrs; newly created keys are stored upper-cased (`user.UPPER`).
/// - Hides/protects `user.DOSATTRIB` and `user.ads.*` (silently skipped).
/// - `value.len == 0` removes any case-insensitive matching `user.*` xattr.
pub fn applyEaBatchByIno(fs: *FS, subvol_id: u64, ino: u64, ops: []const EaOp) !fs_mod.XattrMeta {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (ops.len == 0) return fs.queryXattrMetaByInoLocked(subvol_id, ino, false);
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct {
        subvol_id: u64,
        ino: u64,
        ops: []const EaOp,
    };
    try runTxLocked(fs, do_sync, Ctx{ .subvol_id = subvol_id, .ino = ino, .ops = ops }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            if (try applyEaOpsTx(t, fs_tree, ctx.ino, ctx.ops)) {
                var in = try getInodeTx(fs_tree, ctx.ino);
                in.ctime = now;
                in.transid = t.gen;
                in.sequence += 1;
                const in_bytes = in.toBytes();
                try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            }
        }
    }.exec);

    return fs.queryXattrMetaByInoLocked(subvol_id, ino, false);
}

pub fn setXattrByIno(fs: *FS, subvol_id: u64, ino: u64, name: []const u8, value: []const u8) !void {
    if (name.len == 0) return fs_mod.FsError.InvalidPath;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct { subvol_id: u64, ino: u64, name: []const u8, value: []const u8 };
    try runTxLocked(fs, do_sync, Ctx{ .subvol_id = subvol_id, .ino = ino, .name = name, .value = value }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try setXattrTx(t, fs_tree, ctx.ino, ctx.name, ctx.value);
            var in = try getInodeTx(fs_tree, ctx.ino);
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }.exec);
}

pub fn removeXattrByIno(fs: *FS, subvol_id: u64, ino: u64, name: []const u8) !bool {
    if (name.len == 0) return fs_mod.FsError.InvalidPath;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    var removed = false;
    const Ctx = struct { subvol_id: u64, ino: u64, name: []const u8, removed: *bool };
    try runTxLocked(fs, do_sync, Ctx{ .subvol_id = subvol_id, .ino = ino, .name = name, .removed = &removed }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            ctx.removed.* = try removeXattrTx(t, fs_tree, ctx.ino, ctx.name);
            if (ctx.removed.*) {
                var in = try getInodeTx(fs_tree, ctx.ino);
                in.ctime = now;
                in.transid = t.gen;
                in.sequence += 1;
                const in_bytes = in.toBytes();
                try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            }
        }
    }.exec);
    return removed;
}

/// Atomically creates a Btrfs symlink inode together with its inline target and optional
/// `user.btrfs_win.dir_symlink`, `user.DOSATTRIB`, and `security.NTACL` in ONE COW transaction
/// (used by WinFsp `cbCreateEx` when `ExtraBufferIsReparsePoint != 0`, ZIG-WIN-REPARSE-CREATE).
pub fn createSymlinkFull(
    fs: *FS,
    target_path: []const u8,
    symlink_target: []const u8,
    is_dir_symlink: bool,
    dos_attrib: ?u32,
    acl_bytes: ?[]const u8,
) !CreateFullResult {
    if (symlink_target.len == 0 or symlink_target.len >= @min(fs.superblock().sectorsize, @as(u32, 4096))) {
        return fs_mod.FsError.InvalidPath;
    }
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    const do_sync = !fs.writeback_enabled;

    var eff_dos: ?u32 = dos_attrib;
    if (is_dir_symlink) {
        eff_dos = (eff_dos orelse 0) | 0x10;
    }
    var dos_buf: [16]u8 = undefined;
    const dos_str_opt: ?[]const u8 = if (eff_dos) |da| fs_mod.formatDosAttrib(da, &dos_buf) else null;

    var out_subvol: u64 = 0;
    var out_ino: u64 = 0;
    var out_inode: ondisk.InodeItem = .{};

    const Ctx = struct {
        start_sv: u64,
        p: []const u8,
        target: []const u8,
        dos_str: ?[]const u8,
        acl_bytes: ?[]const u8,
        out_sv: *u64,
        out_ino: *u64,
        out_inode: *ondisk.InodeItem,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .start_sv = fs.default_subvol,
        .p = target_path,
        .target = symlink_target,
        .dos_str = dos_str_opt,
        .acl_bytes = acl_bytes,
        .out_sv = &out_subvol,
        .out_ino = &out_ino,
        .out_inode = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.start_sv, ctx.p);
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
                .num_bytes = ctx.target.len,
            };
            const fe_bytes = try fe.marshal(t.allocator);
            try fs_tree.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, fe_bytes);

            var in = created.inode;
            in.size = ctx.target.len;
            in.nbytes = ctx.target.len;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);

            if (ctx.dos_str) |ds| {
                try setXattrTx(t, fs_tree, ino, "user.DOSATTRIB", ds);
            }
            if (ctx.acl_bytes) |acl| {
                try setXattrTx(t, fs_tree, ino, "security.NTACL", acl);
            }

            ctx.out_sv.* = parent.parent.subvol_id;
            ctx.out_ino.* = ino;
            ctx.out_inode.* = in;
        }
    }.exec);

    return .{
        .stat = fs_mod.statInfoFromInode(out_subvol, out_ino, out_inode),
        .xattr_meta = fs.queryXattrMetaByInoLocked(out_subvol, out_ino, false),
    };
}

/// Atomically creates a file or directory together with optional `user.DOSATTRIB`, initial NT EAs,
/// and optional `security.NTACL` in ONE COW transaction so any failure leaves zero half-created files!
pub fn createInodeFull(
    fs: *FS,
    target_path: []const u8,
    mode_in: u32,
    is_dir: bool,
    dos_attrib: ?u32,
    ea_ops: []const EaOp,
    acl_bytes: ?[]const u8,
) !CreateFullResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    const do_sync = !fs.writeback_enabled;

    const mode: u32 = if (is_dir)
        (if (mode_in == 0) default_dir_mode else (c.mode_dir | (mode_in & 0o7777)))
    else
        (if (mode_in == 0) default_file_mode else (c.mode_reg | (mode_in & 0o7777)));
    const ftype: u8 = if (is_dir) c.ft_dir else c.ft_reg_file;

    var dos_buf: [16]u8 = undefined;
    const dos_str_opt: ?[]const u8 = if (dos_attrib) |da| fs_mod.formatDosAttrib(da, &dos_buf) else null;

    var out_subvol: u64 = 0;
    var out_ino: u64 = 0;
    var out_inode: ondisk.InodeItem = .{};

    const Ctx = struct {
        start_sv: u64,
        p: []const u8,
        mode: u32,
        ftype: u8,
        dos_str: ?[]const u8,
        ea_ops: []const EaOp,
        acl_bytes: ?[]const u8,
        out_sv: *u64,
        out_ino: *u64,
        out_inode: *ondisk.InodeItem,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .start_sv = fs.default_subvol,
        .p = target_path,
        .mode = mode,
        .ftype = ftype,
        .dos_str = dos_str_opt,
        .ea_ops = ea_ops,
        .acl_bytes = acl_bytes,
        .out_sv = &out_subvol,
        .out_ino = &out_ino,
        .out_inode = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.start_sv, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const now = ondisk.Timespec.nowUtc();
            const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, ctx.ftype, now);
            if (ctx.dos_str) |ds| {
                try setXattrTx(t, fs_tree, created.ino, "user.DOSATTRIB", ds);
            }
            if (ctx.acl_bytes) |acl| {
                try setXattrTx(t, fs_tree, created.ino, "security.NTACL", acl);
            }
            if (ctx.ea_ops.len > 0) {
                _ = try applyEaOpsTx(t, fs_tree, created.ino, ctx.ea_ops);
            }
            ctx.out_sv.* = parent.parent.subvol_id;
            ctx.out_ino.* = created.ino;
            ctx.out_inode.* = created.inode;
        }
    }.exec);

    return .{
        .stat = fs_mod.statInfoFromInode(out_subvol, out_ino, out_inode),
        .xattr_meta = fs.queryXattrMetaByInoLocked(out_subvol, out_ino, false),
    };
}

/// Atomically overwrites an existing file (truncate to 0 + optional mode/DOSATTRIB + optional replacement EAs)
/// in ONE COW transaction while preserving `user.DOSATTRIB`, `user.ads.*`, and `security.NTACL`.
pub fn overwriteInodeFull(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    new_perm: ?u32,
    dos_attrib: ?u32,
    ea_ops: ?[]const EaOp,
) !SetBasicWithDosResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    var dos_buf: [16]u8 = undefined;
    const dos_str_opt: ?[]const u8 = if (dos_attrib) |da| fs_mod.formatDosAttrib(da, &dos_buf) else null;
    var out_inode: ondisk.InodeItem = .{};

    const Ctx = struct {
        subvol_id: u64,
        ino: u64,
        new_perm: ?u32,
        dos_str: ?[]const u8,
        ea_ops: ?[]const EaOp,
        out_inode: *ondisk.InodeItem,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .subvol_id = subvol_id,
        .ino = ino,
        .new_perm = new_perm,
        .dos_str = dos_str_opt,
        .ea_ops = ea_ops,
        .out_inode = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const cur = try getInodeTx(fs_tree, ctx.ino);
            if (cur.isDir()) return fs_mod.FsError.IsDir;
            if ((cur.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

            const now = ondisk.Timespec.nowUtc();
            try truncateInodeTx(t, ctx.subvol_id, fs_tree, ctx.ino, 0, now);

            if (ctx.dos_str) |ds| {
                try setXattrTx(t, fs_tree, ctx.ino, "user.DOSATTRIB", ds);
            }

            if (ctx.ea_ops) |ops| {
                // Replace only regular user.* NT EAs while preserving user.DOSATTRIB, user.ads.*, and security.NTACL!
                var old_ea_names: std.ArrayList([]u8) = .empty;
                const ScanCtx = struct {
                    alloc: std.mem.Allocator,
                    list: *std.ArrayList([]u8),
                    fn onItem(sctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                        const dis = try ondisk.DirItem.parseAll(sctx.alloc, item.data);
                        for (dis) |di| {
                            if (di.name.len > 5 and std.mem.startsWith(u8, di.name, "user.") and !isInternalEaName(di.name[5..])) {
                                try sctx.list.append(sctx.alloc, try sctx.alloc.dupe(u8, di.name));
                            }
                        }
                    }
                };
                var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &old_ea_names };
                try fs_tree.scanRange(
                    .{ .objectid = ctx.ino, .key_type = c.xattr_item_key, .offset = 0 },
                    .{ .objectid = ctx.ino, .key_type = c.xattr_item_key, .offset = std.math.maxInt(u64) },
                    &sctx,
                    ScanCtx.onItem,
                );
                for (old_ea_names.items) |nm| {
                    _ = try removeXattrTx(t, fs_tree, ctx.ino, nm);
                }
                _ = try applyEaOpsTx(t, fs_tree, ctx.ino, ops);
            }

            var in = try getInodeTx(fs_tree, ctx.ino);
            if (ctx.new_perm) |p| {
                in.mode = (in.mode & c.mode_type_mask) | (p & 0o7777);
            }
            in.mtime = now;
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_b = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
            ctx.out_inode.* = in;
        }
    }.exec);

    return .{
        .stat = fs_mod.statInfoFromInode(subvol_id, ino, out_inode),
        .xattr_meta = fs.queryXattrMetaByInoLocked(subvol_id, ino, false),
    };
}

fn updateDirEntryFileTypeTx(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, child_ino: u64, new_ft: u8) !void {
    const di_key: ondisk.DiskKey = .{ .objectid = parent_ino, .key_type = c.dir_item_key, .offset = csum.nameHash(name) };
    if (try ct.get(di_key)) |hit| {
        const raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const list = try ondisk.DirItem.parseAll(t.allocator, raw);
        var updated: std.ArrayList(ondisk.DirItem) = .empty;
        for (list) |e| {
            var item = e;
            if (std.mem.eql(u8, e.name, name) and e.location.objectid == child_ino) {
                item.file_type = new_ft;
            }
            try updated.append(t.allocator, item);
        }
        const bytes = try ondisk.DirItem.marshalAll(t.allocator, updated.items);
        try ct.put(di_key, bytes);
    }

    // Also update matching DIR_INDEX entry's file_type.
    const IdxScan = struct {
        alloc: std.mem.Allocator,
        name: []const u8,
        child_ino: u64,
        found_key: ?ondisk.DiskKey = null,
        found_item: ?ondisk.DirItem = null,
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            const dis = try ondisk.DirItem.parseAll(ctx.alloc, item.data);
            for (dis) |di| {
                if (std.mem.eql(u8, di.name, ctx.name) and di.location.objectid == ctx.child_ino) {
                    var copy = di;
                    copy.name = try ctx.alloc.dupe(u8, di.name);
                    ctx.found_key = item.key;
                    ctx.found_item = copy;
                    return fs_mod.ScanError.StopScan;
                }
            }
        }
    };
    var sctx: IdxScan = .{ .alloc = t.allocator, .name = name, .child_ino = child_ino };
    try ct.scanRange(
        .{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = 0 },
        .{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
        &sctx,
        IdxScan.onItem,
    );
    if (sctx.found_key) |fk| {
        var fi = sctx.found_item.?;
        fi.file_type = new_ft;
        const ib = try ondisk.DirItem.marshalAll(t.allocator, &.{fi});
        try ct.put(fk, ib);
    }
}

/// Converts an empty file, empty directory, or existing symlink into a Btrfs symlink pointing to `target`.
/// Strictly rejects non-empty regular files and non-empty directories to prevent data loss.
pub fn convertInodeToSymlink(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    link_path: []const u8,
    target: []const u8,
    mark_dir_symlink: bool,
) !fs_mod.XattrMeta {
    if (target.len == 0 or target.len >= @min(fs.superblock().sectorsize, @as(u32, 4096))) {
        return fs_mod.FsError.InvalidPath;
    }
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct {
        start_sv: u64,
        subvol_id: u64,
        ino: u64,
        link_path: []const u8,
        target: []const u8,
        mark_dir: bool,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .start_sv = fs.default_subvol,
        .subvol_id = subvol_id,
        .ino = ino,
        .link_path = link_path,
        .target = target,
        .mark_dir = mark_dir_symlink,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            var in = try getInodeTx(fs_tree, ctx.ino);
            if ((in.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

            if (in.isRegular()) {
                // Strictly reject converting a non-empty regular file into a symlink!
                if (in.size > 0) return fs_mod.FsError.NotEmpty;
                const exts = try listInodeExtentsTx(t, fs_tree, ctx.ino);
                if (exts.items.len > 0) return fs_mod.FsError.NotEmpty;
            } else if (in.isDir()) {
                const EmptyCtx = struct {
                    has_child: bool = false,
                    fn onItem(ectx: *@This(), _: btree.ConstLeafItem) anyerror!void {
                        ectx.has_child = true;
                        return fs_mod.ScanError.StopScan;
                    }
                };
                var ectx: EmptyCtx = .{};
                try fs_tree.scanRange(
                    .{ .objectid = ctx.ino, .key_type = c.dir_index_key, .offset = 0 },
                    .{ .objectid = ctx.ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
                    &ectx,
                    EmptyCtx.onItem,
                );
                if (ectx.has_child) return fs_mod.FsError.NotEmpty;
            } else if (!in.isSymlink()) {
                return fs_mod.FsError.Unsupported;
            }

            const now = ondisk.Timespec.nowUtc();
            // Remove any prior inline symlink extent.
            const old_exts = try listInodeExtentsTx(t, fs_tree, ctx.ino);
            for (old_exts.items) |ofe| {
                _ = try fs_tree.delete(.{ .objectid = ctx.ino, .key_type = c.extent_data_key, .offset = ofe.file_offset });
            }

            const inline_fe: ondisk.FileExtent = .{
                .file_offset = 0,
                .generation = t.gen,
                .ram_bytes = ctx.target.len,
                .compression = c.compress_none,
                .extent_type = c.file_extent_inline,
                .inline_data = ctx.target,
                .num_bytes = ctx.target.len,
            };
            const fe_bytes = try inline_fe.marshal(t.allocator);
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.extent_data_key, .offset = 0 }, fe_bytes);

            const was_dir = in.isDir();
            in.mode = c.mode_symlink | 0o777;
            in.size = ctx.target.len;
            in.nbytes = ctx.target.len;
            in.mtime = now;
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_b = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);

            if (ctx.mark_dir or was_dir) {
                // Persist FILE_ATTRIBUTE_DIRECTORY (0x10) in user.DOSATTRIB so Windows preserves dir symlink flag.
                const xmeta = t.fs.queryXattrMetaByInoLocked(ctx.subvol_id, ctx.ino, false);
                var dos_val: u32 = if (xmeta.has_dos_attrib) xmeta.dos_attrib else 0;
                dos_val |= 0x10;
                var dos_buf: [16]u8 = undefined;
                try setXattrTx(t, fs_tree, ctx.ino, "user.DOSATTRIB", fs_mod.formatDosAttrib(dos_val, &dos_buf));
            }

            if (resolveParent(t, ctx.start_sv, ctx.link_path)) |parent| {
                if (parent.parent.subvol_id == ctx.subvol_id) {
                    try updateDirEntryFileTypeTx(t, fs_tree, parent.parent.ino, parent.name, ctx.ino, c.ft_symlink);
                }
            } else |_| {}
        }
    }.exec);

    return fs.queryXattrMetaByInoLocked(subvol_id, ino, false);
}

/// Clears symlink reparse data on `(subvol_id, ino)` restoring it to an empty file or empty directory.
pub fn clearSymlinkReparse(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    link_path: []const u8,
    restore_as_dir: bool,
) !fs_mod.XattrMeta {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct {
        start_sv: u64,
        subvol_id: u64,
        ino: u64,
        link_path: []const u8,
        restore_as_dir: bool,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .start_sv = fs.default_subvol,
        .subvol_id = subvol_id,
        .ino = ino,
        .link_path = link_path,
        .restore_as_dir = restore_as_dir,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            var in = try getInodeTx(fs_tree, ctx.ino);
            if (!in.isSymlink()) return fs_mod.FsError.NotSymlink;

            const old_exts = try listInodeExtentsTx(t, fs_tree, ctx.ino);
            for (old_exts.items) |ofe| {
                _ = try fs_tree.delete(.{ .objectid = ctx.ino, .key_type = c.extent_data_key, .offset = ofe.file_offset });
            }

            const now = ondisk.Timespec.nowUtc();
            in.mode = if (ctx.restore_as_dir) (c.mode_dir | 0o755) else (c.mode_reg | 0o644);
            in.size = 0;
            in.nbytes = 0;
            in.mtime = now;
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_b = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);

            const new_ft: u8 = if (ctx.restore_as_dir) c.ft_dir else c.ft_reg_file;
            if (resolveParent(t, ctx.start_sv, ctx.link_path)) |parent| {
                if (parent.parent.subvol_id == ctx.subvol_id) {
                    try updateDirEntryFileTypeTx(t, fs_tree, parent.parent.ino, parent.name, ctx.ino, new_ft);
                }
            } else |_| {}
        }
    }.exec);

    return fs.queryXattrMetaByInoLocked(subvol_id, ino, false);
}

fn unlinkInDirKeepOrphanTx(
    t: *Tx,
    subvol_id: u64,
    ct: *CowTree,
    parent_ino: u64,
    name: []const u8,
    now: ondisk.Timespec,
    keep_orphan_if_last_link: bool,
) !UnlinkResult {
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
        return .{ .subvol_id = subvol_id, .ino = child_ino, .became_orphan = false };
    }

    if (keep_orphan_if_last_link and !child_inode.isDir()) {
        // POSIX unlink-while-open: keep inode + extents alive as an orphan until last handle Close!
        child_inode.nlink = 0;
        child_inode.ctime = now;
        child_inode.transid = t.gen;
        child_inode.sequence += 1;
        const c_bytes = child_inode.toBytes();
        try ct.put(.{ .objectid = child_ino, .key_type = c.inode_item_key, .offset = 0 }, &c_bytes);
        try ct.put(.{ .objectid = c.orphan_objectid, .key_type = c.orphan_item_key, .offset = child_ino }, &.{});
        return .{ .subvol_id = subvol_id, .ino = child_ino, .became_orphan = true };
    }

    t.fs.dropDirtyFileLocked(subvol_id, child_ino);
    try deleteInodeItemsTx(t, subvol_id, ct, child_ino);
    return .{ .subvol_id = subvol_id, .ino = child_ino, .became_orphan = false };
}

fn deleteInodeItemsTx(t: *Tx, subvol_id: u64, ct: *CowTree, child_ino: u64) !void {
    _ = try ct.delete(.{ .objectid = c.orphan_objectid, .key_type = c.orphan_item_key, .offset = child_ino });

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
                    try ctx.tx.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, ctx.subvol_id, ctx.child_ino, fe.file_offset -% fe.offset);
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

/// Unlinks exact path `p`; when `keep_orphan_if_last_link` is true and the last link of a non-directory
/// is removed, retains the inode as a Btrfs orphan (`nlink=0` + `ORPHAN_ITEM`) until `purgeOrphanInode`.
pub fn unlinkPathKeepOrphan(fs: *FS, p: []const u8, keep_orphan_if_last_link: bool) !UnlinkResult {
    return unlinkPathKeepOrphanExpected(fs, p, null, null, keep_orphan_if_last_link);
}

/// ZIG-WIN-NAME-IDENTITY: Same as `unlinkPathKeepOrphan`, additionally verifying inside the COW transaction
/// that `p` currently resolves to `(expected_subvol, expected_ino)` before detaching the directory entry!
pub fn unlinkPathKeepOrphanExpected(
    fs: *FS,
    p: []const u8,
    expected_subvol: ?u64,
    expected_ino: ?u64,
    keep_orphan_if_last_link: bool,
) !UnlinkResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    var res: UnlinkResult = .{};
    const Ctx = struct {
        start_sv: u64,
        p: []const u8,
        exp_sv: ?u64,
        exp_ino: ?u64,
        keep_orphan: bool,
        out: *UnlinkResult,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .start_sv = fs.default_subvol,
        .p = p,
        .exp_sv = expected_subvol,
        .exp_ino = expected_ino,
        .keep_orphan = keep_orphan_if_last_link,
        .out = &res,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.start_sv, ctx.p);
            if (ctx.exp_sv) |esv| {
                if (parent.parent.subvol_id != esv) return fs_mod.FsError.NotFound;
            }
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (ctx.exp_ino) |eino| {
                const di = (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name)) orelse return fs_mod.FsError.NotFound;
                if (di.location.key_type != c.inode_item_key or di.location.objectid != eino) {
                    return fs_mod.FsError.NotFound;
                }
            }
            const now = ondisk.Timespec.nowUtc();
            ctx.out.* = try unlinkInDirKeepOrphanTx(t, parent.parent.subvol_id, fs_tree, parent.parent.ino, parent.name, now, ctx.keep_orphan);
        }
    }.exec);
    return res;
}

/// Permanently removes a previously unlinked orphan inode and reclaims all its data extents (called on last handle Close).
/// ZIG-WIN-RENAME-VICTIM: Strictly verifies BOTH `ORPHAN_ITEM` existence AND `inode.nlink == 0` inside the transaction
/// BEFORE dropping dirty data or deleting the inode, so a still-linked inode can NEVER be falsely purged!
pub fn purgeOrphanInode(fs: *FS, subvol_id: u64, ino: u64) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct { subvol_id: u64, ino: u64 };
    try runTxLocked(fs, do_sync, Ctx{ .subvol_id = subvol_id, .ino = ino }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const orphan_hit = (try fs_tree.get(.{
                .objectid = c.orphan_objectid,
                .key_type = c.orphan_item_key,
                .offset = ctx.ino,
            })) orelse return;
            orphan_hit.deinit();

            const cur_in = getInodeTx(fs_tree, ctx.ino) catch return;
            if (cur_in.nlink != 0) {
                // Defensive: inode still has live directory link(s) -> remove stale orphan item only, NEVER delete inode!
                _ = try fs_tree.delete(.{
                    .objectid = c.orphan_objectid,
                    .key_type = c.orphan_item_key,
                    .offset = ctx.ino,
                });
                return;
            }
            t.fs.dropDirtyFileLocked(ctx.subvol_id, ctx.ino);
            try deleteInodeItemsTx(t, ctx.subvol_id, fs_tree, ctx.ino);
        }
    }.exec);
}

/// POSIX rename supporting overwriting an open destination file by retaining the replaced victim as an orphan
/// until its last handle closes.
pub fn renameKeepOrphan(fs: *FS, old_path: []const u8, new_path: []const u8, keep_victim_orphan: bool) !RenameOrphanResult {
    return renameKeepOrphanExpected(fs, old_path, new_path, null, null, keep_victim_orphan);
}

/// ZIG-WIN-NAME-IDENTITY: Same as `renameKeepOrphan`, additionally verifying inside the COW transaction
/// that `old_path` currently resolves to `(expected_src_sv, expected_src_ino)` before moving it!
pub fn renameKeepOrphanExpected(
    fs: *FS,
    old_path: []const u8,
    new_path: []const u8,
    expected_src_sv: ?u64,
    expected_src_ino: ?u64,
    keep_victim_orphan: bool,
) !RenameOrphanResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    var out_res: RenameOrphanResult = .{};
    const Ctx = struct {
        start_sv: u64,
        old_path: []const u8,
        new_path: []const u8,
        exp_sv: ?u64,
        exp_ino: ?u64,
        keep_victim: bool,
        out: *RenameOrphanResult,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .start_sv = fs.default_subvol,
        .old_path = old_path,
        .new_path = new_path,
        .exp_sv = expected_src_sv,
        .exp_ino = expected_src_ino,
        .keep_victim = keep_victim_orphan,
        .out = &out_res,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const old_parent = try resolveParent(t, ctx.start_sv, ctx.old_path);
            const new_parent = try resolveParent(t, ctx.start_sv, ctx.new_path);

            if (old_parent.parent.subvol_id != new_parent.parent.subvol_id) {
                return fs_mod.FsError.Unsupported;
            }
            if (ctx.exp_sv) |esv| {
                if (old_parent.parent.subvol_id != esv) return fs_mod.FsError.NotFound;
            }
            if (old_parent.parent.ino == new_parent.parent.ino and std.mem.eql(u8, old_parent.name, new_parent.name)) {
                return;
            }

            const subvol = old_parent.parent.subvol_id;
            const fs_tree = try t.tree(subvol);

            const src_di = (try lookupInDirTx(t, fs_tree, old_parent.parent.ino, old_parent.name)) orelse return fs_mod.FsError.NotFound;
            if (src_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
            const src_ino = src_di.location.objectid;
            if (ctx.exp_ino) |eino| {
                if (src_ino != eino) return fs_mod.FsError.NotFound;
            }
            const src_ft = src_di.file_type;
            var src_inode = try getInodeTx(fs_tree, src_ino);

            if (src_inode.isDir()) {
                try validateRenameDirAncestryTx(t, subvol, fs_tree, src_ino, new_parent.parent.ino);
            }

            const now = ondisk.Timespec.nowUtc();

            if (try lookupInDirTx(t, fs_tree, new_parent.parent.ino, new_parent.name)) |dst_di| {
                if (dst_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
                const dst_ino = dst_di.location.objectid;
                if (dst_ino == src_ino) return;
                const dst_inode = try getInodeTx(fs_tree, dst_ino);
                if (src_inode.isDir() and !dst_inode.isDir()) return fs_mod.FsError.NotDir;
                if (!src_inode.isDir() and dst_inode.isDir()) return fs_mod.FsError.IsDir;
                const ur = try unlinkInDirKeepOrphanTx(t, subvol, fs_tree, new_parent.parent.ino, new_parent.name, now, ctx.keep_victim);
                ctx.out.* = .{
                    .replaced = true,
                    .replaced_subvol = ur.subvol_id,
                    .replaced_ino = ur.ino,
                    .became_orphan = ur.became_orphan,
                };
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
    return out_res;
}

/// Atomically updates timestamps, POSIX mode bits, and optional `user.DOSATTRIB` on `(subvol_id, ino)`.
/// When `dos_attrib_update == null`, retains the zero-tx writeback fast path.
pub fn setBasicWithDosAttribByIno(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    atime: ?ondisk.Timespec,
    mtime: ?ondisk.Timespec,
    ctime: ?ondisk.Timespec,
    new_perm: ?u32,
    dos_attrib_update: ?u32,
) !SetBasicWithDosResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    if (dos_attrib_update == null) {
        const st = try setBasicByInoLocked(fs, subvol_id, ino, atime, mtime, ctime, new_perm);
        return .{
            .stat = st,
            .xattr_meta = fs.queryXattrMetaByInoLocked(subvol_id, ino, false),
        };
    }

    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    var out_inode: ondisk.InodeItem = .{};
    var dos_buf: [16]u8 = undefined;
    const dos_str = fs_mod.formatDosAttrib(dos_attrib_update.?, &dos_buf);

    const Ctx = struct {
        subvol_id: u64,
        ino: u64,
        atime: ?ondisk.Timespec,
        mtime: ?ondisk.Timespec,
        ctime: ?ondisk.Timespec,
        new_perm: ?u32,
        dos_str: []const u8,
        out: *ondisk.InodeItem,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .subvol_id = subvol_id,
        .ino = ino,
        .atime = atime,
        .mtime = mtime,
        .ctime = ctime,
        .new_perm = new_perm,
        .dos_str = dos_str,
        .out = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            try setXattrTx(t, fs_tree, ctx.ino, "user.DOSATTRIB", ctx.dos_str);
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

    return .{
        .stat = fs_mod.statInfoFromInode(subvol_id, ino, out_inode),
        .xattr_meta = fs.queryXattrMetaByInoLocked(subvol_id, ino, false),
    };
}

/// Sets or updates extended attribute `name` = `value` on `p` (stored in XATTR_ITEM with hash-collision chaining).
pub fn setXattr(fs: *FS, p: []const u8, name: []const u8, value: []const u8) !void {
    if (name.len == 0) return fs_mod.FsError.InvalidPath;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct { subvol_id: u64, p: []const u8, name: []const u8, value: []const u8 };
    try runTxLocked(fs, do_sync, Ctx{ .subvol_id = fs.default_subvol, .p = p, .name = name, .value = value }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const target = try resolvePathTx(t, ctx.subvol_id, ctx.p);
            if (target.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
            const fs_tree = try t.tree(target.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            const xkey: ondisk.DiskKey = .{
                .objectid = target.ino,
                .key_type = c.xattr_item_key,
                .offset = csum.nameHash(ctx.name),
            };
            var list: std.ArrayList(ondisk.DirItem) = .empty;
            var replaced = false;
            if (try fs_tree.get(xkey)) |hit| {
                const raw = blk: {
                    defer hit.deinit();
                    break :blk try t.allocator.dupe(u8, hit.data);
                };
                const existing = try ondisk.DirItem.parseAll(t.allocator, raw);
                for (existing) |e| {
                    if (std.mem.eql(u8, e.name, ctx.name)) {
                        try list.append(t.allocator, .{
                            .location = .{},
                            .transid = t.gen,
                            .data_len = @intCast(ctx.value.len),
                            .name_len = @intCast(ctx.name.len),
                            .file_type = c.ft_xattr,
                            .name = ctx.name,
                            .data = ctx.value,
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
                    .data_len = @intCast(ctx.value.len),
                    .name_len = @intCast(ctx.name.len),
                    .file_type = c.ft_xattr,
                    .name = ctx.name,
                    .data = ctx.value,
                });
            }

            const marshaled = try ondisk.DirItem.marshalAll(t.allocator, list.items);
            if (c.item_size + marshaled.len > fs_tree.maxLeafPayload()) return fs_mod.FsError.NoSpace;
            try fs_tree.put(xkey, marshaled);

            var in = try getInodeTx(fs_tree, target.ino);
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = target.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }.exec);
}

/// Removes extended attribute `name` from `p` (returns FsError.NotFound if absent).
pub fn removeXattr(fs: *FS, p: []const u8, name: []const u8) !void {
    if (name.len == 0) return fs_mod.FsError.InvalidPath;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct { subvol_id: u64, p: []const u8, name: []const u8 };
    try runTxLocked(fs, do_sync, Ctx{ .subvol_id = fs.default_subvol, .p = p, .name = name }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const target = try resolvePathTx(t, ctx.subvol_id, ctx.p);
            if (target.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
            const fs_tree = try t.tree(target.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            const xkey: ondisk.DiskKey = .{
                .objectid = target.ino,
                .key_type = c.xattr_item_key,
                .offset = csum.nameHash(ctx.name),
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
                if (!found and std.mem.eql(u8, e.name, ctx.name)) {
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

            var in = try getInodeTx(fs_tree, target.ino);
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = target.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }.exec);
}

/// Applies Btrfs chattr flags (`+C`, `-C`, `+m`, `-m`) to `p`.
/// `+C`/`-C` toggle INODE_NODATACOW|INODE_NODATASUM; `+m`/`-m` toggle INODE_NOCOMPRESS.
pub fn chattr(fs: *FS, p: []const u8, spec: []const u8) !void {
    var set_mask: u64 = 0;
    var clear_mask: u64 = 0;
    var i: usize = 0;
    while (i < spec.len) {
        const op = spec[i];
        if (op != '+' and op != '-') return fs_mod.FsError.InvalidPath;
        i += 1;
        if (i >= spec.len) return fs_mod.FsError.InvalidPath;
        while (i < spec.len and spec[i] != '+' and spec[i] != '-') : (i += 1) {
            const flag_bit: u64 = switch (spec[i]) {
                'C' => c.inode_nodatacow | c.inode_nodatasum,
                'm' => c.inode_nocompress,
                else => return fs_mod.FsError.InvalidPath,
            };
            if (op == '+') {
                set_mask |= flag_bit;
                clear_mask &= ~flag_bit;
            } else {
                clear_mask |= flag_bit;
                set_mask &= ~flag_bit;
            }
        }
    }
    if (set_mask == 0 and clear_mask == 0) return fs_mod.FsError.InvalidPath;

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct { subvol_id: u64, p: []const u8, set_mask: u64, clear_mask: u64 };
    try runTxLocked(fs, do_sync, Ctx{
        .subvol_id = fs.default_subvol,
        .p = p,
        .set_mask = set_mask,
        .clear_mask = clear_mask,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const target = try resolvePathTx(t, ctx.subvol_id, ctx.p);
            if (target.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
            const fs_tree = try t.tree(target.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            var in = try getInodeTx(fs_tree, target.ino);
            if ((in.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
            const old_nodatasum = (in.flags & c.inode_nodatasum) != 0;
            const new_flags = (in.flags | ctx.set_mask) & ~ctx.clear_mask;
            const new_nodatasum = (new_flags & c.inode_nodatasum) != 0;

            // Keep CSUM_TREE strictly consistent with INODE_NODATASUM if toggled on a non-empty regular file!
            // If an extent is shared (via reflink or snapshot), COW it to a private extent with the new csum state
            // so the other sharer's DATASUM/NODATASUM invariant is never broken!
            if (in.isRegular() and old_nodatasum != new_nodatasum) {
                const exts = try listInodeExtentsTx(t, fs_tree, target.ino);
                const sector_size: u64 = t.fs.sb.sectorsize;
                const csum_sz = try csum.csumSize(t.fs.sb.csum_type);
                const subvol_ri = t.fs.subvols.get(target.subvol_id);
                const last_snap: u64 = if (subvol_ri) |ri| ri.last_snapshot else 0;

                for (exts.items) |fe| {
                    if (fe.extent_type != c.file_extent_reg or fe.disk_bytenr == 0) continue;
                    const refs = try t.queryDataExtentRefs(fe.disk_bytenr, fe.disk_num_bytes);
                    const is_shared = (refs > 1) or (fe.generation <= last_snap);
                    if (is_shared) {
                        const raw = try t.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
                        try t.fs.readDataRangeLocked(fe.disk_bytenr, raw, {}, null);
                        const orig_off = fe.file_offset -% fe.offset;
                        const new_addr = try t.allocDataExtent(raw, target.subvol_id, target.ino, orig_off, !new_nodatasum);
                        try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, target.subvol_id, target.ino, orig_off);
                        var updated_fe = fe;
                        updated_fe.disk_bytenr = new_addr;
                        updated_fe.generation = t.gen;
                        const feb = try updated_fe.marshal(t.allocator);
                        try fs_tree.put(.{ .objectid = target.ino, .key_type = c.extent_data_key, .offset = fe.file_offset }, feb);
                    } else if (new_nodatasum) {
                        try t.queueCsumRemove(fe.disk_bytenr, fe.disk_bytenr + fe.disk_num_bytes);
                    } else {
                        const raw = try t.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
                        try t.fs.readDataRangeLocked(fe.disk_bytenr, raw, {}, null);
                        const num_sectors: usize = @intCast(fe.disk_num_bytes / sector_size);
                        const csums = try t.allocator.alloc(u8, num_sectors * csum_sz);
                        const ss: usize = @intCast(sector_size);
                        for (0..num_sectors) |s| {
                            const sum = try csum.computeCsum(t.fs.sb.csum_type, raw[s * ss .. (s + 1) * ss]);
                            @memcpy(csums[s * csum_sz .. (s + 1) * csum_sz], sum.slice());
                        }
                        try t.queueRawCsumWrite(fe.disk_bytenr, csums);
                    }
                }
            }

            in.flags = new_flags;
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = target.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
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
                try validateRenameDirAncestryTx(t, subvol, fs_tree, src_ino, new_parent.parent.ino);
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
    try fs.checkSubvolWritableLocked(subvol_id);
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

pub const ParentLookup = struct {
    parent: fs_mod.ResolvedInode,
    name: []u8,
};

pub fn resolveParent(t: *Tx, start_subvol: u64, p: []const u8) !ParentLookup {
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

pub fn readOnlyOrActiveTree(t: *Tx, subvol_id: u64) !CowTree {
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

pub fn resolvePathTx(t: *Tx, start_subvol: u64, p: []const u8) !fs_mod.ResolvedInode {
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

pub fn getInodeTx(ct: *CowTree, ino: u64) !ondisk.InodeItem {
    const hit = (try ct.get(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 })) orelse return fs_mod.FsError.NotFound;
    defer hit.deinit();
    return ondisk.InodeItem.parse(hit.data);
}

pub fn lookupInDirTx(t: *Tx, ct: *CowTree, dir_ino: u64, name: []const u8) !?ondisk.DirItem {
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

fn parentOfDirStrictTx(ct: *CowTree, dir_ino: u64) !?u64 {
    const Ctx = struct {
        parent: ?u64 = null,
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            ctx.parent = item.key.offset;
            return fs_mod.ScanError.StopScan;
        }
    };
    var ctx: Ctx = .{};
    try ct.scanRange(
        .{ .objectid = dir_ino, .key_type = c.inode_ref_key, .offset = 0 },
        .{ .objectid = dir_ino, .key_type = c.inode_ref_key, .offset = std.math.maxInt(u64) },
        &ctx,
        Ctx.onItem,
    );
    return ctx.parent;
}

/// ZIG-RENAME-ANCESTRY: Strictly verifies that `dst_parent_ino` is NOT `src_dir_ino` or a descendant
/// of `src_dir_ino` by walking upward all the way to `subvol`'s root directory.
/// Rejects cycles, missing parent refs, read errors, and depth limit exhaustion (never treats exhaustion as safe!).
pub fn validateRenameDirAncestryTx(t: *Tx, subvol: u64, ct: *CowTree, src_dir_ino: u64, dst_parent_ino: u64) !void {
    const sv_ri = t.fs.subvols.get(subvol) orelse return fs_mod.FsError.NotFound;
    const root_dirid = sv_ri.root_dirid;
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var cur = dst_parent_ino;
    const max_depth: usize = 4096;
    var depth: usize = 0;
    while (depth < max_depth) : (depth += 1) {
        if (cur == src_dir_ino) return fs_mod.FsError.InvalidPath;
        if (cur == root_dirid) return;
        if (visited.contains(cur)) return fs_mod.FsError.CorruptFilesystem;
        try visited.put(t.allocator, cur, {});
        const p_ino = (try parentOfDirStrictTx(ct, cur)) orelse return fs_mod.FsError.CorruptFilesystem;
        if (p_ino == cur) return fs_mod.FsError.CorruptFilesystem;
        cur = p_ino;
    }
    return fs_mod.FsError.InvalidPath;
}

/// ZIG-RECEIVE-HOLE: Punches a sparse zero hole in `[off, off + len)` while preserving `inode.size` (FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE).
/// Handles inline extents, unaligned sector edges, shared/compressed/prealloc extents, and explicit hole items when `!incompat_no_holes`.
pub fn punchHoleInodeTx(
    t: *Tx,
    subvol_id: u64,
    ct: *CowTree,
    ino: u64,
    off: u64,
    len: u64,
    now: ondisk.Timespec,
) !void {
    if (len == 0) return;
    var inode = try getInodeTx(ct, ino);
    if (off >= inode.size) return;
    const orig_size = inode.size;
    const end_unclamped = std.math.add(u64, off, len) catch orig_size;
    const hole_end = @min(end_unclamped, orig_size);
    if (hole_end <= off) return;

    const sector_size: u64 = t.fs.sb.sectorsize;

    // 1. Handle inline extent (offset 0) if present.
    if (try ct.get(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 })) |hit| {
        const fe_copy = try ondisk.FileExtent.parse(hit.key.offset, hit.data);
        const inline_dup: ?[]u8 = if (fe_copy.extent_type == c.file_extent_inline)
            try t.allocator.dupe(u8, fe_copy.inline_data)
        else
            null;
        hit.deinit();

        if (inline_dup) |raw_inline| {
            const plain_len: usize = @intCast(fe_copy.ram_bytes);
            var plain = try t.allocator.alloc(u8, plain_len);
            @memset(plain, 0);
            if (fe_copy.compression != c.compress_none) {
                const dec = try compress.decompressExtent(t.allocator, fe_copy.compression, raw_inline, plain_len, @intCast(sector_size));
                @memcpy(plain, dec);
            } else {
                const copy_n = @min(plain.len, raw_inline.len);
                @memcpy(plain[0..copy_n], raw_inline[0..copy_n]);
            }
            const s: usize = @intCast(@min(off, plain.len));
            const e: usize = @intCast(@min(hole_end, plain.len));
            if (e > s) @memset(plain[s..e], 0);

            const new_fe: ondisk.FileExtent = .{
                .file_offset = 0,
                .generation = t.gen,
                .ram_bytes = plain.len,
                .compression = c.compress_none,
                .extent_type = c.file_extent_inline,
                .inline_data = plain,
            };
            const mb = try new_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, mb);
            inode.nbytes = plain.len;
            inode.transid = t.gen;
            inode.sequence += 1;
            inode.mtime = now;
            inode.ctime = now;
            const ib = inode.toBytes();
            try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &ib);
            return;
        }
    }

    // 2. General extent-based file: zero partial leading/trailing sectors via COW write, and drop/trim
    //    complete sector-aligned extents inside [aligned_start, aligned_end).
    const aligned_start = alloc_mod.alignUp(off, sector_size);
    const aligned_end = (hole_end / sector_size) * sector_size;

    if (aligned_start >= aligned_end) {
        // Entire punch falls inside 1 or 2 partial sectors -> write zeroes preserving `orig_size`.
        const zlen: usize = @intCast(hole_end - off);
        const zeros = try t.allocator.alloc(u8, zlen);
        @memset(zeros, 0);
        try writeInodeDataTx(t, subvol_id, ct, ino, zeros, off, now);
        return;
    }

    if (off < aligned_start) {
        const zlen: usize = @intCast(aligned_start - off);
        const zeros = try t.allocator.alloc(u8, zlen);
        @memset(zeros, 0);
        try writeInodeDataTx(t, subvol_id, ct, ino, zeros, off, now);
    }
    if (hole_end > aligned_end) {
        const zlen: usize = @intCast(hole_end - aligned_end);
        const zeros = try t.allocator.alloc(u8, zlen);
        @memset(zeros, 0);
        try writeInodeDataTx(t, subvol_id, ct, ino, zeros, aligned_end, now);
    }

    // Drop/trim/split every existing extent overlapping [aligned_start, aligned_end).
    var exts: std.ArrayList(ondisk.FileExtent) = .empty;
    if (try ct.searchLower(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = aligned_start })) |prev| {
        defer prev.deinit();
        if (prev.key.objectid == ino and prev.key.key_type == c.extent_data_key) {
            const fe = try ondisk.FileExtent.parse(prev.key.offset, prev.data);
            if (fe.file_offset + fe.num_bytes > aligned_start) {
                try exts.append(t.allocator, fe);
            }
        }
    }
    const scan_s = if (exts.items.len == 0) aligned_start else aligned_start + 1;
    if (aligned_end > scan_s) {
        const ScanCtx = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(ondisk.FileExtent),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                try ctx.list.append(ctx.alloc, fe);
            }
        };
        var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &exts };
        try ct.scanRange(
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = scan_s },
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = aligned_end - 1 },
            &sctx,
            ScanCtx.onItem,
        );
    }

    for (exts.items) |fe| {
        const ext_start = fe.file_offset;
        const ext_end = fe.file_offset + fe.num_bytes;
        if (ext_end <= aligned_start or ext_start >= aligned_end) continue;
        const is_real = (fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0;

        if (ext_start >= aligned_start and ext_end <= aligned_end) {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
            if (is_real) {
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
            }
        } else if (ext_start < aligned_start and ext_end <= aligned_end) {
            var trimmed = fe;
            trimmed.generation = t.gen;
            trimmed.num_bytes = aligned_start - ext_start;
            if (!is_real) trimmed.ram_bytes = trimmed.num_bytes;
            const tb = try trimmed.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, tb);
        } else if (ext_start >= aligned_start and ext_end > aligned_end) {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
            const delta = aligned_end - ext_start;
            var trimmed = fe;
            trimmed.file_offset = aligned_end;
            trimmed.generation = t.gen;
            trimmed.num_bytes = ext_end - aligned_end;
            if (is_real) {
                trimmed.offset += delta;
            } else {
                trimmed.ram_bytes = trimmed.num_bytes;
            }
            const tb = try trimmed.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = aligned_end }, tb);
        } else {
            var left_fe = fe;
            left_fe.generation = t.gen;
            left_fe.num_bytes = aligned_start - ext_start;
            if (!is_real) left_fe.ram_bytes = left_fe.num_bytes;
            const lb = try left_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, lb);

            var right_fe = fe;
            right_fe.file_offset = aligned_end;
            right_fe.generation = t.gen;
            right_fe.num_bytes = ext_end - aligned_end;
            if (is_real) {
                right_fe.offset += aligned_end - ext_start;
                try t.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
            } else {
                right_fe.ram_bytes = right_fe.num_bytes;
            }
            const rb = try right_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = aligned_end }, rb);
        }
    }

    inode = try getInodeTx(ct, ino);
    inode.size = orig_size;
    try ensureExplicitHolesIfNeededTx(t, ct, ino, orig_size);
    inode.nbytes = try computeInodeNBytesTx(t, ct, ino);
    inode.transid = t.gen;
    inode.sequence += 1;
    inode.mtime = now;
    inode.ctime = now;
    const ib = inode.toBytes();
    try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &ib);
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

pub fn nextDirIndexTx(ct: *CowTree, dir_ino: u64) !u64 {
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

pub const CreatedInode = struct {
    ino: u64,
    inode: ondisk.InodeItem,
};

pub fn createInodeInDir(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, mode: u32, ftype: u8, now: ondisk.Timespec) !CreatedInode {
    const ino = try allocInodeNumberTx(ct);
    const parent_in = try getInodeTx(ct, parent_ino);
    const inherited_flags = parent_in.flags & (c.inode_nodatacow | c.inode_nodatasum | c.inode_nocompress);
    const new_inode: ondisk.InodeItem = .{
        .generation = t.gen,
        .transid = t.gen,
        .size = 0,
        .nbytes = 0,
        .nlink = 1,
        .mode = mode,
        .flags = inherited_flags,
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

pub fn attachDirEntryTx(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, child_ino: u64, ftype: u8, now: ondisk.Timespec) !void {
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

    // 3. INODE_REF (spills to INODE_EXTREF + IncompatExtendedIref when item size exceeds threshold)
    const max_iref_bytes: usize = @min(@as(usize, 2048), ct.maxLeafPayload() / 2 - c.item_size - 64);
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
    if (ref_bytes.len <= max_iref_bytes) {
        try ct.put(ref_key, ref_bytes);
    } else {
        // Spill into INODE_EXTREF (key: {child_ino, 13, btrfs_extref_hash(parent_ino, name)})
        const ext_key: ondisk.DiskKey = .{
            .objectid = child_ino,
            .key_type = c.inode_extref_key,
            .offset = csum.extrefHash(parent_ino, name),
        };
        var ext_list: std.ArrayList(ondisk.InodeExtRef) = .empty;
        if (try ct.get(ext_key)) |ehit| {
            const raw_ext = blk: {
                defer ehit.deinit();
                break :blk try t.allocator.dupe(u8, ehit.data);
            };
            const existing_ext = try ondisk.InodeExtRef.parseAll(t.allocator, raw_ext);
            try ext_list.appendSlice(t.allocator, existing_ext);
        }
        try ext_list.append(t.allocator, .{
            .parent_objectid = parent_ino,
            .index = dir_idx,
            .name = name,
        });
        const ext_bytes = try ondisk.InodeExtRef.marshalAll(t.allocator, ext_list.items);
        try ct.put(ext_key, ext_bytes);
        t.setIncompatFlag(c.incompat_extended_iref);
    }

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

pub fn detachDirEntryTx(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, now: ondisk.Timespec) !DetachedEntry {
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
        // Check INODE_EXTREF (key: {child_ino, 13, extrefHash(parent_ino, name)})
        const ext_key: ondisk.DiskKey = .{
            .objectid = child_ino,
            .key_type = c.inode_extref_key,
            .offset = csum.extrefHash(parent_ino, name),
        };
        if (try ct.get(ext_key)) |ehit| {
            const raw_ext = blk: {
                defer ehit.deinit();
                break :blk try t.allocator.dupe(u8, ehit.data);
            };
            const ext_refs = try ondisk.InodeExtRef.parseAll(t.allocator, raw_ext);
            var rem_ext: std.ArrayList(ondisk.InodeExtRef) = .empty;
            for (ext_refs) |r| {
                if (!found_idx and r.parent_objectid == parent_ino and std.mem.eql(u8, r.name, name)) {
                    dir_idx = r.index;
                    found_idx = true;
                } else {
                    try rem_ext.append(t.allocator, r);
                }
            }
            if (found_idx) {
                if (rem_ext.items.len == 0) {
                    _ = try ct.delete(ext_key);
                } else {
                    const eb = try ondisk.InodeExtRef.marshalAll(t.allocator, rem_ext.items);
                    try ct.put(ext_key, eb);
                }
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

pub fn unlinkInDirTx(t: *Tx, subvol_id: u64, ct: *CowTree, parent_ino: u64, name: []const u8, now: ondisk.Timespec) !void {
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
                    try ctx.tx.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, ctx.subvol_id, ctx.child_ino, fe.file_offset -% fe.offset);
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

pub fn listInodeExtentsTx(t: *Tx, ct: *CowTree, ino: u64) !std.ArrayList(ondisk.FileExtent) {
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

pub fn promoteInlineToRegularTx(t: *Tx, subvol_id: u64, ct: *CowTree, ino: u64, inode: ondisk.InodeItem) !void {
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
    return writeInodeDataTxWithOpts(t, subvol_id, ct, ino, data, off, now, .{});
}

pub fn writeInodeDataTxWithOpts(t: *Tx, subvol_id: u64, ct: *CowTree, ino: u64, data: []const u8, off: u64, now: ondisk.Timespec, opts: WriteOpts) !void {
    var inode = try getInodeTx(ct, ino);
    if ((inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
    const new_size = @max(inode.size, off + data.len);
    const max_inline = t.fs.maxInlineSize();
    const sector_size: u64 = t.fs.sb.sectorsize;
    const is_nocow = (inode.flags & c.inode_nodatacow) != 0;
    const is_nodatasum = (inode.flags & c.inode_nodatasum) != 0;

    // Effective compression algorithm (respects INODE_NOCOMPRESS and INODE_NODATACOW).
    var comp_algo: u8 = opts.compress orelse t.fs.default_compress;
    if ((inode.flags & (c.inode_nocompress | c.inode_nodatacow)) != 0) {
        comp_algo = c.compress_none;
    }

    var exts = try listInodeExtentsTx(t, ct, ino);

    const can_inline = !is_nocow and new_size <= max_inline and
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

    // True NOCOW in-place overwrite fast path:
    // Allowed ONLY when inode has INODE_NODATACOW|INODE_NODATASUM AND every overlapping extent covering
    // [win_start, win_end) is regular, uncompressed, created AFTER the subvol's last_snapshot, AND unshared (refs == 1).
    // Automatically falls back to COW whenever snapshotted or reflinked!
    if (is_nocow and is_nodatasum and exts.items.len > 0) {
        const subvol_ri = t.fs.subvols.get(subvol_id);
        const last_snap: u64 = if (subvol_ri) |ri| ri.last_snapshot else 0;
        var covered = win_start;
        var can_inplace = true;
        for (exts.items) |fe| {
            const ext_start = fe.file_offset;
            const ext_end = fe.file_offset + fe.num_bytes;
            if (ext_end <= covered) continue;
            if (ext_start > covered) {
                can_inplace = false;
                break;
            }
            if (fe.extent_type != c.file_extent_reg or fe.disk_bytenr == 0 or fe.compression != c.compress_none) {
                can_inplace = false;
                break;
            }
            if (fe.generation <= last_snap) {
                can_inplace = false;
                break;
            }
            // Deep-snapshot safety: verify every tree block from root to the leaf holding this EXTENT_DATA
            // is owned by this subvolume and has tree-block refcount == 1 (never shared by parent/sibling snapshots!).
            const ext_key: ondisk.DiskKey = .{ .objectid = ino, .key_type = c.extent_data_key, .offset = fe.file_offset };
            if (!try ct.isKeyPathUnshared(ext_key)) {
                can_inplace = false;
                break;
            }
            const refs = try t.queryDataExtentRefs(fe.disk_bytenr, fe.disk_num_bytes);
            if (refs != 1) {
                can_inplace = false;
                break;
            }
            covered = @min(ext_end, win_end);
            if (covered >= win_end) break;
        }
        if (can_inplace and covered >= win_end) {
            for (exts.items) |fe| {
                const ext_start = fe.file_offset;
                const ext_end = fe.file_offset + fe.num_bytes;
                if (ext_end <= win_start or ext_start >= win_end) continue;
                const ov_start = @max(ext_start, win_start);
                const ov_end = @min(ext_end, win_end);
                const logical = fe.disk_bytenr + fe.offset + (ov_start - ext_start);
                const src_slice = win_slice[@intCast(ov_start - win_start) .. @intCast(ov_end - win_start)];
                try t.queueRawDataWrite(logical, src_slice);
            }
            inode.size = new_size;
            inode.transid = t.gen;
            inode.sequence += 1;
            inode.mtime = now;
            inode.ctime = now;
            const in_bytes = inode.toBytes();
            try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            return;
        }
    }

    // Split / trim / drop existing extents overlapping [win_start, win_end).
    for (exts.items) |fe| {
        const ext_start = fe.file_offset;
        const ext_end = fe.file_offset + fe.num_bytes;
        if (ext_end <= win_start or ext_start >= win_end) continue;

        const is_real = (fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0;

        if (ext_start >= win_start and ext_end <= win_end) {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
            if (is_real) {
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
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
                try t.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
            } else {
                right_fe.ram_bytes = right_fe.num_bytes;
            }
            const rb = try right_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = win_end }, rb);
        }
    }

    // Allocate new data extents:
    // - Compressed path: split into <= 128 KiB uncompressed windows; write compressed extent + compressed CSUM
    //   only if compressed size saves >= 1 sector, else fall back to uncompressed!
    // - Uncompressed path: up to 8 MiB extents, subdividing gracefully on fragmented free space.
    const with_csum = !is_nodatasum;
    const max_chunk = if (comp_algo != c.compress_none) c.max_compressed_extent else max_data_extent;
    var pos: u64 = 0;
    while (pos < win_len) {
        var chunk_len: u64 = @min(max_chunk, win_len - pos);
        const file_off = win_start + pos;
        const plain_slice = win_slice[@intCast(pos) .. @intCast(pos + chunk_len)];

        if (!is_nocow and @import("simd_bytes.zig").allZero(plain_slice)) {
            pos += chunk_len;
            continue;
        }

        var wrote_compressed = false;
        if (comp_algo != c.compress_none and chunk_len >= 2 * sector_size) {
            if (compress.compressExtent(t.allocator, comp_algo, plain_slice, @intCast(sector_size))) |comp_bytes| {
                const disk_len = alloc_mod.alignUp(comp_bytes.len, sector_size);
                if (disk_len + sector_size <= chunk_len) {
                    const addr = try t.allocDataExtent(comp_bytes, subvol_id, ino, file_off, with_csum);
                    if (comp_algo == c.compress_zstd) {
                        t.setIncompatFlag(c.incompat_compress_zstd);
                    } else if (comp_algo == c.compress_lzo) {
                        t.setIncompatFlag(c.incompat_compress_lzo);
                    }
                    const fe: ondisk.FileExtent = .{
                        .file_offset = file_off,
                        .generation = t.gen,
                        .ram_bytes = chunk_len,
                        .compression = comp_algo,
                        .extent_type = c.file_extent_reg,
                        .disk_bytenr = addr,
                        .disk_num_bytes = disk_len,
                        .offset = 0,
                        .num_bytes = chunk_len,
                    };
                    const feb = try fe.marshal(t.allocator);
                    try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = file_off }, feb);
                    wrote_compressed = true;
                }
            } else |_| {}
        }

        if (!wrote_compressed) {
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
        }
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
    if ((inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
    const old_size = inode.size;
    if (new_size == old_size) return;

    const sector_size: u64 = t.fs.sb.sectorsize;
    var exts = try listInodeExtentsTx(t, ct, ino);

    if (new_size == 0) {
        for (exts.items) |fe| {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = fe.file_offset });
            if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, fe.file_offset -% fe.offset);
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
                    try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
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

pub fn ensureExplicitHolesIfNeededTx(t: *Tx, ct: *CowTree, ino: u64, file_size: u64) !void {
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

pub fn computeInodeNBytesTx(t: *Tx, ct: *CowTree, ino: u64) !u64 {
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
