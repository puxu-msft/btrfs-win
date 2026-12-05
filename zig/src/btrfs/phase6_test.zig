const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const quota = @import("quota.zig");
const verity = @import("verity.zig");
const sendrecv = @import("sendrecv.zig");

fn deterministicPayload(allocator: std.mem.Allocator, seed: []const u8, length: usize) ![]u8 {
    const out = try allocator.alloc(u8, length);
    var pos: usize = 0;
    var counter: usize = 0;
    var msg_buf: [128]u8 = undefined;
    while (pos < length) : (counter += 1) {
        const msg = std.fmt.bufPrint(&msg_buf, "{s}:{d}", .{ seed, counter }) catch unreachable;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(msg, &digest, .{});
        const take = @min(digest.len, length - pos);
        @memcpy(out[pos .. pos + take], digest[0..take]);
        pos += take;
    }
    return out;
}

fn copyFixtureToP6Tmp(allocator: std.mem.Allocator, io: std.Io, fixture_name: []const u8, out_name: []const u8) ![]u8 {
    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p6b");

    const src_path = try std.fmt.allocPrint(allocator, "..\\tests\\fixtures\\{s}", .{fixture_name});
    defer allocator.free(src_path);

    const dst_path = try std.fmt.allocPrint(allocator, "..\\tmp\\zig-p6b\\{s}", .{out_name});
    errdefer allocator.free(dst_path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, src_path, allocator, .limited(256 * 1024 * 1024)) catch {
        return error.SkipZigTest;
    };
    defer allocator.free(raw);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst_path, .data = raw });
    return dst_path;
}

fn deleteTmpFile(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

fn firstExtentPhysOffset(fs: *FS, allocator: std.mem.Allocator, p: []const u8) !u64 {
    fs.lock.lockShared();
    defer fs.lock.unlockShared();
    var r = try fs.resolvePathLocked(allocator, fs.default_subvol, p);
    defer r.deinit(allocator);
    const ri = fs.subvols.get(r.subvol_id) orelse return fs_mod.FsError.NotFound;
    const hit = (try fs.search(ri.bytenr, .{
        .objectid = r.ino,
        .key_type = c.extent_data_key,
        .offset = 0,
    })) orelse return fs_mod.FsError.NotFound;
    defer hit.deinit();
    const fe = try ondisk.FileExtent.parse(0, hit.data);
    if (fe.extent_type != c.file_extent_reg or fe.disk_bytenr == 0) return fs_mod.FsError.CorruptFilesystem;
    const seg = try fs.chunks.mapSegment(fe.disk_bytenr, 4096);
    return seg.copies[0].offset;
}

test "Phase 6B unit: btrfs-stream CRC32C, quota item roundtrip, and fs-verity Merkle digests" {
    const allocator = std.testing.allocator;

    // 1. Verify btrfs-stream CRC32C (raw seed=0, no final invert) matches reference software bit loop across lengths.
    var sample: [4096]u8 = undefined;
    for (&sample, 0..) |*b, i| b.* = @truncate((i *% 73) +% 19);
    for ([_]usize{ 0, 1, 10, 17, 100, 768, 769, 3072, 4096 }) |n| {
        var sw_crc: u32 = 0;
        for (sample[0..n]) |byte| {
            sw_crc ^= byte;
            for (0..8) |_| {
                sw_crc = if ((sw_crc & 1) != 0) (sw_crc >> 1) ^ 0x82f63b78 else (sw_crc >> 1);
            }
        }
        try std.testing.expectEqual(sw_crc, sendrecv.sendStreamCrc32c(sample[0..n]));
    }

    // 2. Quota on-disk 40B item roundtrip.
    const qs: quota.QgroupStatus = .{ .version = 1, .generation = 42, .flags = 9, .rescan = 0, .enable_gen = 12 };
    try std.testing.expectEqual(qs, try quota.QgroupStatus.parse(&qs.toBytes()));
    const qi: quota.QgroupInfo = .{ .generation = 42, .referenced = 65536, .referenced_compressed = 0, .exclusive = 65536, .exclusive_compressed = 0 };
    try std.testing.expectEqual(qi, try quota.QgroupInfo.parse(&qi.toBytes()));
    const ql: quota.QgroupLimit = .{ .flags = c.qgroup_limit_max_rfer | c.qgroup_limit_max_excl, .max_referenced = 204800, .max_exclusive = 131072 };
    try std.testing.expectEqual(ql, try quota.QgroupLimit.parse(&ql.toBytes()));

    var qbuf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0/256", quota.formatQgroupId(256, &qbuf));
    try std.testing.expectEqualStrings("1/5", quota.formatQgroupId((@as(u64, 1) << 48) | 5, &qbuf));

    // 3. fs-verity empty file digest matches Linux kernel reference constant:
    //    SHA256(version=1, alg=1, log_bs=12, salt_size=0, sig_size=0, data_size=0, root_hash=0^32, pad=0)
    const empty_digest = try verity.computeFsVerityDigest(allocator, &.{});
    try std.testing.expectEqualStrings("sha256:3d248ca542a24fc62d1c43b916eae5016878e2533c88238480b26128a1f1af95", &empty_digest);

    // 4. Multi-level fs-verity Merkle tree (600 KiB = 150 blocks -> 2 levels) builds cleanly without leaks.
    const multi = try deterministicPayload(allocator, "p6_unit_merkle", 600 * 1024);
    defer allocator.free(multi);
    var built = try verity.buildFsVerityMerkle(allocator, multi);
    defer built.deinit(allocator);
    // 150 data blocks -> 2 leaf Merkle blocks + 1 root Merkle block = 3 * 4096 bytes.
    try std.testing.expectEqual(@as(usize, 3 * 4096), built.merkle_bytes.len);
}

test "Phase 6B: fs-verity enable, measure, read-only lock, and single-byte tamper detection (including NODATASUM)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const img_path = try copyFixtureToP6Tmp(allocator, io, "rw_base_default.img", "p6b_verity.img");
    defer allocator.free(img_path);
    defer deleteTmpFile(io, img_path);

    const small = try deterministicPayload(allocator, "zig_ver_small", 2500);
    defer allocator.free(small);
    const multi = try deterministicPayload(allocator, "zig_ver_multi", 600 * 1024);
    defer allocator.free(multi);

    var d_empty: verity.DigestString = undefined;
    var d_small: verity.DigestString = undefined;
    var d_multi: verity.DigestString = undefined;
    var d_nocsum: verity.DigestString = undefined;
    var phys_nocsum: u64 = 0;

    {
        var dev = try blockdev.FileDevice.open(allocator, img_path, false);
        defer dev.close();
        const fs = try FS.open(allocator, dev.device());
        defer fs.close();

        try fs.writeFile("/v_empty.bin", &.{}, 0o644);
        try fs.writeFile("/v_small.bin", small, 0o644);
        try fs.writeFile("/v_multi.bin", multi, 0o644);
        // Also test a NODATASUM (+C) file so tamper detection is proven to come from fs-verity Merkle verification!
        try fs.writeFileWithOptions("/v_nocsum.bin", multi, 0o644, .{ .nocow = true });

        d_empty = try fs.enableVerity("/v_empty.bin");
        d_small = try fs.enableVerity("/v_small.bin");
        d_multi = try fs.enableVerity("/v_multi.bin");
        d_nocsum = try fs.enableVerity("/v_nocsum.bin");

        const ref_empty = try verity.computeFsVerityDigest(allocator, &.{});
        const ref_small = try verity.computeFsVerityDigest(allocator, small);
        const ref_multi = try verity.computeFsVerityDigest(allocator, multi);
        try std.testing.expectEqualStrings(&ref_empty, &d_empty);
        try std.testing.expectEqualStrings(&ref_small, &d_small);
        try std.testing.expectEqualStrings(&ref_multi, &d_multi);
        try std.testing.expectEqualStrings(&ref_multi, &d_nocsum);

        try std.testing.expectEqualStrings(&d_empty, &(try fs.measureVerity("/v_empty.bin")));
        try std.testing.expectEqualStrings(&d_small, &(try fs.measureVerity("/v_small.bin")));
        try std.testing.expectEqualStrings(&d_multi, &(try fs.measureVerity("/v_multi.bin")));
        try std.testing.expectEqualStrings(&d_nocsum, &(try fs.measureVerity("/v_nocsum.bin")));

        // Normal readback (full & partial unaligned readAt) succeeds on verity files.
        const got_multi = try fs.readFile(allocator, "/v_multi.bin");
        defer allocator.free(got_multi);
        try std.testing.expectEqualSlices(u8, multi, got_multi);

        var partial: [5000]u8 = undefined;
        const pres = try fs.readAt("/v_multi.bin", &partial, 12345);
        try std.testing.expectEqual(@as(usize, 5000), pres.bytes_read);
        try std.testing.expectEqualSlices(u8, multi[12345 .. 12345 + 5000], &partial);

        // Mutations on verity files MUST fail with ReadOnlyFs.
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.writeFile("/v_multi.bin", "hack", 0o644));
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.writeAt("/v_multi.bin", "hack", 0));
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.truncate("/v_multi.bin", 100));
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.chattr("/v_multi.bin", "+C"));
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.cloneFile("/v_small.bin", "/v_multi.bin"));

        try std.testing.expect((fs.superblock().compat_ro_flags & c.compat_ro_verity) != 0);
        phys_nocsum = try firstExtentPhysOffset(fs, allocator, "/v_nocsum.bin");
    }

    // Tamper 1 byte in NODATASUM verity file directly on disk!
    {
        var raw_dev = try blockdev.FileDevice.open(allocator, img_path, false);
        defer raw_dev.close();
        var b1: [1]u8 = undefined;
        _ = try raw_dev.device().readAt(&b1, phys_nocsum + 77);
        b1[0] ^= 0xFF;
        _ = try raw_dev.device().writeAt(&b1, phys_nocsum + 77);
        try raw_dev.device().sync();
    }

    // Reopen RO -> measureVerity & readFile MUST reject tampered NODATASUM file with VerityCorrupt!
    {
        var ro_dev = try blockdev.FileDevice.open(allocator, img_path, true);
        defer ro_dev.close();
        const fs = try FS.open(allocator, ro_dev.device());
        defer fs.close();

        try std.testing.expectError(verity.VerityError.VerityCorrupt, fs.measureVerity("/v_nocsum.bin"));
        try std.testing.expectError(verity.VerityError.VerityCorrupt, fs.readFile(allocator, "/v_nocsum.bin"));
        // Untampered sibling file still measures & reads cleanly.
        try std.testing.expectEqualStrings(&d_multi, &(try fs.measureVerity("/v_multi.bin")));
    }
}

test "Phase 6B: squota late enable, qgroup limit enforcement, atomic rollback, and subvol set-default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const img_path = try copyFixtureToP6Tmp(allocator, io, "rw_base_default.img", "p6b_squota.img");
    defer allocator.free(img_path);
    defer deleteTmpFile(io, img_path);

    const b32k = try deterministicPayload(allocator, "sq_32k", 32 * 1024);
    defer allocator.free(b32k);
    const b64k = try deterministicPayload(allocator, "sq_64k", 64 * 1024);
    defer allocator.free(b64k);
    const b256k = try deterministicPayload(allocator, "sq_256k", 256 * 1024);
    defer allocator.free(b256k);

    var lim_id: u64 = 0;
    {
        var dev = try blockdev.FileDevice.open(allocator, img_path, false);
        defer dev.close();
        const fs = try FS.open(allocator, dev.device());
        defer fs.close();

        var rep0 = try fs.quotaShow(allocator);
        defer rep0.deinit(allocator);
        try std.testing.expect(!rep0.enabled);

        try fs.quotaEnable(true);
        try std.testing.expect((fs.superblock().incompat_flags & c.incompat_simple_quota) != 0);

        lim_id = try fs.createSubvolume("/lim");
        const set_id = try fs.quotaSetLimit("/lim", 131072, 131072);
        try std.testing.expectEqual(lim_id, set_id);

        try fs.writeFile("/lim/ok1.bin", b32k, 0o644);
        // Exceeding 131072B limit MUST fail with QuotaExceeded and roll back cleanly (no stray file)!
        try std.testing.expectError(fs_mod.FsError.QuotaExceeded, fs.writeFile("/lim/over.bin", b256k, 0o644));
        try std.testing.expectError(fs_mod.FsError.NotFound, fs.stat(allocator, "/lim/over.bin"));

        // Another 64 KiB write still fits under 131072B (16 KiB root + 32 KiB + 64 KiB = 112 KiB <= 128 KiB).
        try fs.writeFile("/lim/ok2.bin", b64k, 0o644);

        var rep1 = try fs.quotaShow(allocator);
        defer rep1.deinit(allocator);
        try std.testing.expect(rep1.enabled and rep1.simple_mode);
        var found_lim = false;
        for (rep1.groups) |g| {
            if (g.qgroupid == lim_id) {
                found_lim = true;
                try std.testing.expectEqual(@as(u64, 131072), g.limit.max_referenced);
                try std.testing.expectEqual(@as(u64, 131072), g.limit.max_exclusive);
                try std.testing.expect(g.info.referenced >= 96 * 1024);
            }
        }
        try std.testing.expect(found_lim);

        // Set default subvolume to /lim and verify persistence across reopen!
        const def_id = try fs.setDefaultSubvol("/lim");
        try std.testing.expectEqual(lim_id, def_id);
        try std.testing.expectEqual(lim_id, fs.defaultSubvolId());
        _ = try fs.verify();
    }

    // Reopen and verify default subvolume + quota state persisted cleanly.
    {
        var ro_dev = try blockdev.FileDevice.open(allocator, img_path, true);
        defer ro_dev.close();
        const fs = try FS.open(allocator, ro_dev.device());
        defer fs.close();

        try std.testing.expectEqual(lim_id, fs.defaultSubvolId());
        const got_ok1 = try fs.readFile(allocator, "/ok1.bin");
        defer allocator.free(got_ok1);
        try std.testing.expectEqualSlices(u8, b32k, got_ok1);

        var rep = try fs.quotaShow(allocator);
        defer rep.deinit(allocator);
        try std.testing.expect(rep.enabled and rep.simple_mode);
        _ = try fs.verify();
    }
}

test "Phase 6B: btrfs send & receive loopback (v1 full, -p incremental, v2 compressed, CLONE, hardlink, xattr, CRC guard)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const src_img = try copyFixtureToP6Tmp(allocator, io, "rw_base_default.img", "p6b_send_src.img");
    defer allocator.free(src_img);
    defer deleteTmpFile(io, src_img);

    const dst_img = try copyFixtureToP6Tmp(allocator, io, "rw_base_default.img", "p6b_recv_dst.img");
    defer allocator.free(dst_img);
    defer deleteTmpFile(io, dst_img);

    // Highly compressible 160 KiB payload + 40 KiB incompressible random payload.
    var comp_list: std.ArrayList(u8) = .empty;
    defer comp_list.deinit(allocator);
    var line_idx: usize = 0;
    while (comp_list.items.len < 160 * 1024) : (line_idx += 1) {
        var lbuf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&lbuf, "ZIG_SEND_ZSTD_LINE_{d:0>6}_ZZZZZZZZZZZZZZZZZZZZZZZZ\n", .{line_idx}) catch unreachable;
        try comp_list.appendSlice(allocator, line);
    }
    const comp_data = comp_list.items[0 .. 160 * 1024];
    const raw_data = try deterministicPayload(allocator, "zig_send_raw", 40 * 1024);
    defer allocator.free(raw_data);
    const inc_data = "incremental-update-from-zig\n";

    var stream_v1_full: std.Io.Writer.Allocating = .init(allocator);
    defer stream_v1_full.deinit();
    var stream_v1_inc: std.Io.Writer.Allocating = .init(allocator);
    defer stream_v1_inc.deinit();
    var stream_v2_comp: std.Io.Writer.Allocating = .init(allocator);
    defer stream_v2_comp.deinit();

    // Build source subvolumes & emit all 3 streams.
    {
        var sdev = try blockdev.FileDevice.open(allocator, src_img, false);
        defer sdev.close();
        const sfs = try FS.open(allocator, sdev.device());
        defer sfs.close();

        _ = try sfs.createSubvolume("/work");
        try sfs.mkdir("/work/d", 0o755);
        try sfs.writeFileWithOptions("/work/comp.bin", comp_data, 0o644, .{ .compress = c.compress_zstd });
        try sfs.cloneFile("/work/comp.bin", "/work/comp_clone.bin");
        try sfs.writeFile("/work/d/raw.bin", raw_data, 0o644);
        try sfs.link("/work/d/raw.bin", "/work/d/raw_hl.bin");
        try sfs.symlink("d/raw.bin", "/work/sym.lnk");
        try sfs.setXattr("/work/comp.bin", "user.sender", "zig-v1");
        _ = try sfs.createSnapshot("/work", "/s1", true);

        try sfs.writeFile("/work/d/inc.txt", inc_data, 0o644);
        try sfs.remove("/work/d/raw_hl.bin");
        try sfs.setXattr("/work/comp.bin", "user.sender", "zig-v2");
        _ = try sfs.createSnapshot("/work", "/s2", true);

        try sfs.send("/s1", &stream_v1_full.writer, .{ .proto = 1 });
        try sfs.send("/s2", &stream_v1_inc.writer, .{ .parent_path = "/s1", .proto = 1 });
        try sfs.send("/s1", &stream_v2_comp.writer, .{ .proto = 2, .compressed = true });

        // Compressed v2 stream must be significantly smaller than uncompressed v1 stream!
        try std.testing.expect(stream_v2_comp.written().len * 3 < stream_v1_full.written().len);
        // Incremental stream must be much smaller than full stream!
        try std.testing.expect(stream_v1_inc.written().len * 5 < stream_v1_full.written().len);
    }

    // Receive all 3 streams into destination image & verify exact reconstruction + RO sealing + CRC guard.
    {
        var ddev = try blockdev.FileDevice.open(allocator, dst_img, false);
        defer ddev.close();
        const dfs = try FS.open(allocator, ddev.device());
        defer dfs.close();

        try dfs.mkdir("/r1", 0o755);
        try dfs.mkdir("/r2", 0o755);

        var r1_full: std.Io.Reader = .fixed(stream_v1_full.written());
        var rep1 = try dfs.receive("/r1", &r1_full);
        defer rep1.deinit(allocator);
        try std.testing.expectEqual(@as(u32, 1), rep1.proto);

        var r1_inc: std.Io.Reader = .fixed(stream_v1_inc.written());
        var rep2 = try dfs.receive("/r1", &r1_inc);
        defer rep2.deinit(allocator);
        try std.testing.expectEqual(@as(u32, 1), rep2.proto);

        var r2_comp: std.Io.Reader = .fixed(stream_v2_comp.written());
        var rep3 = try dfs.receive("/r2", &r2_comp);
        defer rep3.deinit(allocator);
        try std.testing.expectEqual(@as(u32, 2), rep3.proto);

        // Verify v1 full contents, clone, hardlink, symlink, xattr.
        const g_comp = try dfs.readFile(allocator, "/r1/s1/comp.bin");
        defer allocator.free(g_comp);
        try std.testing.expectEqualSlices(u8, comp_data, g_comp);

        const g_clone = try dfs.readFile(allocator, "/r1/s1/comp_clone.bin");
        defer allocator.free(g_clone);
        try std.testing.expectEqualSlices(u8, comp_data, g_clone);

        const g_raw = try dfs.readFile(allocator, "/r1/s1/d/raw.bin");
        defer allocator.free(g_raw);
        try std.testing.expectEqualSlices(u8, raw_data, g_raw);

        const g_hl = try dfs.readFile(allocator, "/r1/s1/d/raw_hl.bin");
        defer allocator.free(g_hl);
        try std.testing.expectEqualSlices(u8, raw_data, g_hl);

        var fi_raw = try dfs.stat(allocator, "/r1/s1/d/raw.bin");
        defer fi_raw.deinit(allocator);
        var fi_hl = try dfs.stat(allocator, "/r1/s1/d/raw_hl.bin");
        defer fi_hl.deinit(allocator);
        try std.testing.expectEqual(fi_raw.ino, fi_hl.ino);
        try std.testing.expectEqual(@as(u32, 2), fi_raw.nlink);

        const sym_tgt = try dfs.readLink(allocator, "/r1/s1/sym.lnk");
        defer allocator.free(sym_tgt);
        try std.testing.expectEqualStrings("d/raw.bin", sym_tgt);

        const xa1 = try dfs.getXattr(allocator, "/r1/s1/comp.bin", "user.sender");
        defer allocator.free(xa1);
        try std.testing.expectEqualStrings("zig-v1", xa1);

        // Verify v1 incremental contents, unlink, updated xattr.
        const g_inc = try dfs.readFile(allocator, "/r1/s2/d/inc.txt");
        defer allocator.free(g_inc);
        try std.testing.expectEqualStrings(inc_data, g_inc);
        try std.testing.expectError(fs_mod.FsError.NotFound, dfs.stat(allocator, "/r1/s2/d/raw_hl.bin"));

        const xa2 = try dfs.getXattr(allocator, "/r1/s2/comp.bin", "user.sender");
        defer allocator.free(xa2);
        try std.testing.expectEqualStrings("zig-v2", xa2);

        // Verify v2 compressed contents.
        const g_v2 = try dfs.readFile(allocator, "/r2/s1/comp.bin");
        defer allocator.free(g_v2);
        try std.testing.expectEqualSlices(u8, comp_data, g_v2);

        // Verify received subvolume is sealed read-only.
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, dfs.writeFile("/r1/s1/blocked.txt", "no", 0o644));

        // Verify CRC32C tamper guard rejects a corrupted stream frame (both first command and END command).
        try dfs.mkdir("/r_bad", 0o755);
        const corrupt_first = try allocator.dupe(u8, stream_v1_full.written());
        defer allocator.free(corrupt_first);
        // Flip a byte inside the first command's CRC32C field (bytes 23..26).
        corrupt_first[24] ^= 0x55;
        var r_bad1: std.Io.Reader = .fixed(corrupt_first);
        try std.testing.expectError(sendrecv.SendRecvError.StreamCrcMismatch, dfs.receive("/r_bad", &r_bad1));

        const corrupt_tail = try allocator.dupe(u8, stream_v1_full.written());
        defer allocator.free(corrupt_tail);
        // Flip the last byte of the END command's CRC32C field.
        corrupt_tail[corrupt_tail.len - 1] ^= 0x55;
        var r_bad2: std.Io.Reader = .fixed(corrupt_tail);
        try std.testing.expectError(sendrecv.SendRecvError.StreamCrcMismatch, dfs.receive("/r_bad", &r_bad2));

        _ = try dfs.verify();
    }
}
