const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const wsl_test_util = @import("wsl_test_util.zig");

const VerifyEntry = struct {
    path: []const u8,
    kind: enum { file, dir },
    size: u64 = 0,
    sha256: []const u8 = "",
};

fn sha256HexAlloc(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const out = try allocator.alloc(u8, 64);
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

fn fillDeterministic(buf: []u8, seed: u64) void {
    var s: u64 = seed ^ 0x9e3779b97f4a7c15;
    var i: usize = 0;
    while (i + 8 <= buf.len) : (i += 8) {
        s ^= s >> 12;
        s ^= s << 25;
        s ^= s >> 27;
        const v = s *% 0x2545F4914F6CDD1D;
        std.mem.writeInt(u64, buf[i..][0..8], v, .little);
    }
    while (i < buf.len) : (i += 1) {
        s = s *% 6364136223846793005 +% 1;
        buf[i] = @truncate(s >> 56);
    }
}

fn copyFixtureToOptTmp(allocator: std.mem.Allocator, io: std.Io, fixture_name: []const u8, out_name: []const u8) ![]u8 {
    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-opt");

    const src_path = try std.fmt.allocPrint(allocator, "..\\tests\\fixtures\\{s}", .{fixture_name});
    defer allocator.free(src_path);

    const dst_path = try std.fmt.allocPrint(allocator, "..\\tmp\\zig-opt\\{s}", .{out_name});
    errdefer allocator.free(dst_path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, src_path, allocator, .limited(256 * 1024 * 1024)) catch {
        return error.SkipZigTest;
    };
    defer allocator.free(raw);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst_path, .data = raw });
    return dst_path;
}

fn verifyWithLinuxOracle(
    allocator: std.mem.Allocator,
    io: std.Io,
    img_path: []const u8,
    manifest_path: []const u8,
    entries: []const VerifyEntry,
    exact: bool,
    rw_probe: bool,
) !void {
    try wsl_test_util.requireWslUbuntu2404Btrfs(allocator, io);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\n  \"exact\": ");
    try buf.appendSlice(allocator, if (exact) "true" else "false");
    try buf.appendSlice(allocator, ",\n  \"entries\": [\n");
    for (entries, 0..) |e, idx| {
        if (idx > 0) try buf.appendSlice(allocator, ",\n");
        switch (e.kind) {
            .dir => {
                const line = try std.fmt.allocPrint(allocator, "    {{\"path\": \"{s}\", \"type\": \"dir\"}}", .{e.path});
                defer allocator.free(line);
                try buf.appendSlice(allocator, line);
            },
            .file => {
                const line = try std.fmt.allocPrint(
                    allocator,
                    "    {{\"path\": \"{s}\", \"type\": \"file\", \"size\": {d}, \"sha256\": \"{s}\"}}",
                    .{ e.path, e.size, e.sha256 },
                );
                defer allocator.free(line);
                try buf.appendSlice(allocator, line);
            },
        }
    }
    try buf.appendSlice(allocator, "\n  ]\n}\n");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest_path, .data = buf.items });

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        "powershell.exe",
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        "..\\tests\\golden.ps1",
        "-Action",
        "verify",
        "-ImagePath",
        img_path,
        "-ManifestPath",
        manifest_path,
    });
    if (rw_probe) try argv.append(allocator, "-RwProbe");

    const res = try std.process.run(allocator, io, .{ .argv = argv.items });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (!res.term.success()) {
        std.debug.print("Linux oracle FAILED for {s}:\nSTDOUT:\n{s}\nSTDERR:\n{s}\n", .{ img_path, res.stdout, res.stderr });
        return error.LinuxOracleVerificationFailed;
    }
}

test "Concurrent multi-threaded reads on uncompressed + compressed images (lock-free OVERLAPPED + sharded caches)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Verify fixtures exist
    const def_path = "..\\tests\\fixtures\\default_crc32c.img";
    const comp_path = "..\\tests\\fixtures\\compressed.img";
    _ = std.Io.Dir.cwd().statFile(io, def_path, .{}) catch return error.SkipZigTest;
    _ = std.Io.Dir.cwd().statFile(io, comp_path, .{}) catch return error.SkipZigTest;

    // 1. 8-thread concurrent read stress on default_crc32c.img (large_1m.bin + many_files)
    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, def_path, true);
        defer dev_holder.close();
        // Deliberately tiny node cache (32 entries) to force heavy concurrent LRU eviction!
        const fs = try FS.openWithOptions(alloc, dev_holder.device(), .{ .node_cache_entries = 32 });
        defer fs.close();

        const expected_large = try fs.readFile(alloc, "/large_1m.bin");
        defer alloc.free(expected_large);
        var large_fi = try fs.stat(alloc, "/large_1m.bin");
        defer large_fi.deinit(alloc);

        const Worker = struct {
            fn run(f: *FS, sv: u64, ino: u64, exp: []const u8, tid: usize, failed: *std.atomic.Value(bool)) void {
                var buf: [65536]u8 = undefined;
                var iter: usize = 0;
                while (iter < 64) : (iter += 1) {
                    const off: u64 = @intCast(((tid * 16384) +% (iter * 4096)) % (exp.len - buf.len));
                    const res = f.readAtByIno(sv, ino, &buf, off) catch {
                        failed.store(true, .release);
                        return;
                    };
                    if (res.bytes_read != buf.len or !std.mem.eql(u8, &buf, exp[@intCast(off) .. @intCast(off + buf.len)])) {
                        failed.store(true, .release);
                        return;
                    }
                    // Also exercise concurrent statByIno
                    const st = f.statByIno(sv, ino, false) catch {
                        failed.store(true, .release);
                        return;
                    };
                    if (st.size != exp.len) {
                        failed.store(true, .release);
                        return;
                    }
                }
            }
        };

        var failed: std.atomic.Value(bool) = .init(false);
        var threads: [8]std.Thread = undefined;
        for (&threads, 0..) |*t, tid| {
            t.* = try std.Thread.spawn(.{}, Worker.run, .{ fs, large_fi.subvol_id, large_fi.ino, expected_large, tid, &failed });
        }
        for (&threads) |*t| t.join();
        try std.testing.expect(!failed.load(.acquire));
    }

    // 2. 8-thread concurrent read stress on compressed.img (zlib/zstd/lzo + CompressedExtentCache)
    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, comp_path, true);
        defer dev_holder.close();
        const fs = try FS.openWithOptions(alloc, dev_holder.device(), .{ .comp_cache_bytes = 2 * 1024 * 1024 });
        defer fs.close();

        const paths = [_][]const u8{ "/zlib/large_text.txt", "/zstd/large_text.txt", "/lzo/large_text.txt" };
        var expected_bufs: [3][]u8 = undefined;
        var infos: [3]fs_mod.FileInfo = undefined;
        for (paths, 0..) |p, i| {
            expected_bufs[i] = try fs.readFile(alloc, p);
            infos[i] = try fs.stat(alloc, p);
        }
        defer for (0..3) |i| {
            alloc.free(expected_bufs[i]);
            infos[i].deinit(alloc);
        };

        const CompWorker = struct {
            fn run(f: *FS, fi_arr: *const [3]fs_mod.FileInfo, exp_arr: *const [3][]u8, tid: usize, failed: *std.atomic.Value(bool)) void {
                var buf: [16384]u8 = undefined;
                var iter: usize = 0;
                while (iter < 48) : (iter += 1) {
                    const which = (tid + iter) % 3;
                    const exp = exp_arr[which];
                    const fi = fi_arr[which];
                    const off: u64 = @intCast(((tid * 4096) +% (iter * 8192)) % (exp.len - buf.len));
                    const res = f.readAtByIno(fi.subvol_id, fi.ino, &buf, off) catch {
                        failed.store(true, .release);
                        return;
                    };
                    if (res.bytes_read != buf.len or !std.mem.eql(u8, &buf, exp[@intCast(off) .. @intCast(off + buf.len)])) {
                        failed.store(true, .release);
                        return;
                    }
                }
            }
        };

        var failed: std.atomic.Value(bool) = .init(false);
        var threads: [8]std.Thread = undefined;
        for (&threads, 0..) |*t, tid| {
            t.* = try std.Thread.spawn(.{}, CompWorker.run, .{ fs, &infos, &expected_bufs, tid, &failed });
        }
        for (&threads) |*t| t.join();
        try std.testing.expect(!failed.load(.acquire));
    }
}

test "Writeback 32 MiB sequential + 500x 4K random overwrite + Truncate/Rename/Delete stress + WSL2 oracle" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslUbuntu2404Btrfs(alloc, io);

    const img_path = try copyFixtureToOptTmp(alloc, io, "rw_base_default.img", "wb_stress_32m.img");
    defer alloc.free(img_path);

    const seq_size: usize = 32 * 1024 * 1024;
    const seq_data = try alloc.alloc(u8, seq_size);
    defer alloc.free(seq_data);
    fillDeterministic(seq_data, 0x1122334455667788);

    const rand_size: usize = 1024 * 1024;
    const rand_expected = try alloc.alloc(u8, rand_size);
    defer alloc.free(rand_expected);
    fillDeterministic(rand_expected, 0xabcdef0123456789);

    const trunc_expected = try alloc.alloc(u8, 12000);
    defer alloc.free(trunc_expected);
    @memset(trunc_expected, 0);
    @memset(trunc_expected[0..5000], 'Z');

    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
        defer dev_holder.close();

        // Enable Writeback with 16 MiB batch threshold (exercises multiple auto-flushes + dynamic chunk alloc)
        const fs = try FS.openWithOptions(alloc, dev_holder.device(), .{
            .writeback = true,
            .dirty_threshold_bytes = 16 * 1024 * 1024,
        });
        defer fs.close();

        // 1. 32 MiB sequential write in 64 KiB chunks (simulating Windows WriteFile stream!)
        const seq_st = try fs.createFileReturningStat("/seq_32m.bin", 0o644);
        var pos: usize = 0;
        while (pos < seq_size) : (pos += 65536) {
            const res = try fs.writeAtByInoExt(seq_st.subvol_id, seq_st.ino, seq_data[pos .. pos + 65536], pos, false, false);
            try std.testing.expectEqual(@as(usize, 65536), res.written);
        }

        // Immediate Read-Your-Own-Writes check across auto-flushed + buffered tail BEFORE explicit flush!
        var probe_buf: [65536]u8 = undefined;
        const r1 = try fs.readAtByIno(seq_st.subvol_id, seq_st.ino, &probe_buf, 0);
        try std.testing.expectEqualSlices(u8, seq_data[0..65536], probe_buf[0..r1.bytes_read]);
        const r2 = try fs.readAtByIno(seq_st.subvol_id, seq_st.ino, &probe_buf, seq_size - 65536);
        try std.testing.expectEqualSlices(u8, seq_data[seq_size - 65536 ..], probe_buf[0..r2.bytes_read]);

        // 2. 500x random 4 KiB overwrites on 1 MiB file (coalesced in writeback buffer)
        const rnd_st = try fs.createFileReturningStat("/rand_4k.bin", 0o644);
        _ = try fs.writeAtByInoExt(rnd_st.subvol_id, rnd_st.ino, rand_expected, 0, false, false);

        var rng: u64 = 0xdeadbeefcafebabe;
        var block_4k: [4096]u8 = undefined;
        for (0..500) |iter| {
            rng = rng *% 6364136223846793005 +% 1442695040888963407;
            const blk_idx: usize = @intCast((rng >> 32) % (rand_size / 4096));
            const off = blk_idx * 4096;
            fillDeterministic(&block_4k, @as(u64, iter) +% rng);
            @memcpy(rand_expected[off .. off + 4096], &block_4k);
            _ = try fs.writeAtByInoExt(rnd_st.subvol_id, rnd_st.ino, &block_4k, off, false, false);
        }

        // 3. Truncate shrink mid-sector + regrow inside writeback
        const tr_st = try fs.createFileReturningStat("/wb_trunc.bin", 0o644);
        var init_tr: [20000]u8 = @splat('Z');
        _ = try fs.writeAtByInoExt(tr_st.subvol_id, tr_st.ino, &init_tr, 0, false, false);
        _ = try fs.truncateByIno(tr_st.subvol_id, tr_st.ino, 5000, false);
        _ = try fs.truncateByIno(tr_st.subvol_id, tr_st.ino, 12000, false);

        // Verify RYOW on truncated file before flush
        const got_tr = try fs.readFile(alloc, "/wb_trunc.bin");
        defer alloc.free(got_tr);
        try std.testing.expectEqualSlices(u8, trunc_expected, got_tr);

        // 4. Rename while buffered + overwrite dirty victim + delete buffered ephemeral file
        try fs.mkdir("/wb_dir", 0o755);
        try fs.writeFile("/wb_dir/src.txt", "dirty-moved-payload", 0o644);
        try fs.writeFile("/wb_dir/victim.txt", "dirty-victim-to-drop", 0o644);
        try fs.rename("/wb_dir/src.txt", "/wb_dir/victim.txt");
        try fs.writeFile("/wb_ephemeral.tmp", "never-hits-disk", 0o644);
        try fs.remove("/wb_ephemeral.tmp");

        // Final explicit durable flush + self-verify
        try fs.flush(true);
        _ = try fs.verify();
    }

    const h_seq = try sha256HexAlloc(alloc, seq_data);
    defer alloc.free(h_seq);
    const h_rnd = try sha256HexAlloc(alloc, rand_expected);
    defer alloc.free(h_rnd);
    const h_tr = try sha256HexAlloc(alloc, trunc_expected);
    defer alloc.free(h_tr);
    const h_moved = try sha256HexAlloc(alloc, "dirty-moved-payload");
    defer alloc.free(h_moved);
    const h_init = try sha256HexAlloc(alloc, "initial readme\n");
    defer alloc.free(h_init);
    const h_child = try sha256HexAlloc(alloc, "existing child\n");
    defer alloc.free(h_child);

    const entries = [_]VerifyEntry{
        .{ .path = "existing_dir", .kind = .dir },
        .{ .path = "existing_dir/child.txt", .kind = .file, .size = 15, .sha256 = h_child },
        .{ .path = "init.txt", .kind = .file, .size = 15, .sha256 = h_init },
        .{ .path = "rand_4k.bin", .kind = .file, .size = rand_size, .sha256 = h_rnd },
        .{ .path = "seq_32m.bin", .kind = .file, .size = seq_size, .sha256 = h_seq },
        .{ .path = "wb_dir", .kind = .dir },
        .{ .path = "wb_dir/victim.txt", .kind = .file, .size = 19, .sha256 = h_moved },
        .{ .path = "wb_trunc.bin", .kind = .file, .size = 12000, .sha256 = h_tr },
    };

    try verifyWithLinuxOracle(alloc, io, img_path, "..\\tmp\\zig-opt\\wb_stress_32m.json", &entries, true, true);
}

test "Strict -sync mode immediate durability (no flush required) + WSL2 oracle" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslUbuntu2404Btrfs(alloc, io);

    const img_path = try copyFixtureToOptTmp(alloc, io, "rw_base_default.img", "strict_sync_mode.img");
    defer alloc.free(img_path);

    const payload = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(payload);
    fillDeterministic(payload, 0xfeedface12345678);

    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
        defer dev_holder.close();

        const fs = try FS.openWithOptions(alloc, dev_holder.device(), .{ .writeback = false });
        defer fs.close();

        const st = try fs.createFileReturningStat("/sync_file.bin", 0o644);
        var pos: usize = 0;
        while (pos < payload.len) : (pos += 65536) {
            _ = try fs.writeAtByInoExt(st.subvol_id, st.ino, payload[pos .. pos + 65536], pos, false, false);
        }
        // In strict sync mode dirty_count_atomic must remain 0 after every write!
        try std.testing.expectEqual(@as(usize, 0), fs.dirty_count_atomic.load(.acquire));

        // Immediately readable from a second independent read-only open WITHOUT calling flush()!
        var ro_dev = try blockdev.OpenedDevice.open(alloc, img_path, true);
        defer ro_dev.close();
        const ro_fs = try FS.open(alloc, ro_dev.device());
        defer ro_fs.close();

        const got = try ro_fs.readFile(alloc, "/sync_file.bin");
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, payload, got);
    }

    const h_pay = try sha256HexAlloc(alloc, payload);
    defer alloc.free(h_pay);
    const entries = [_]VerifyEntry{
        .{ .path = "sync_file.bin", .kind = .file, .size = payload.len, .sha256 = h_pay },
    };
    try verifyWithLinuxOracle(alloc, io, img_path, "..\\tmp\\zig-opt\\strict_sync_mode.json", &entries, false, true);
}
