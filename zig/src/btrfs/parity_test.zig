const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const vhdx = @import("../vhdx.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const csum = @import("csum.zig");
const compress = @import("compress.zig");
const alloc_mod = @import("allocator.zig");
const wb = @import("writeback.zig");
const fs_mod = @import("fs.zig");
const tx_mod = @import("tx.zig");
const write_ops = @import("write.zig");
const mkfs = @import("mkfs.zig");
const check = @import("check.zig");
const metrics = @import("metrics.zig");
const crash_sim = @import("crash_sim.zig");

test "parity: SpaceAllocator FST-first init, cross-boundary bitmap merge, and corrupt FST fallback" {
    const alloc = std.testing.allocator;

    // 1. Unit test cross-boundary FREE_SPACE_BITMAP decoding & merging!
    {
        var free_ivs: std.ArrayList(alloc_mod.Interval) = .empty;
        defer free_ivs.deinit(alloc);
        const ss: u64 = 4096;
        // Bitmap 1 covers [0x100000, +32 KiB) = 8 sectors: bits 0,1,6,7 free (0b1100_0011 = 0xC3)
        const bm1 = [_]u8{0xC3};
        // Bitmap 2 covers [0x108000, +32 KiB) = 8 sectors: bits 0,1,2 free (0b0000_0111 = 0x07) -> merges with bits 6,7 of bm1!
        const bm2 = [_]u8{0x07};
        try alloc_mod.decodeFreeSpaceBitmap(alloc, 0x100000, 8 * ss, &bm1, ss, &free_ivs);
        try alloc_mod.decodeFreeSpaceBitmap(alloc, 0x108000, 8 * ss, &bm2, ss, &free_ivs);
        try std.testing.expectEqual(@as(usize, 2), free_ivs.items.len);
        try std.testing.expectEqual(alloc_mod.Interval{ .start = 0x100000, .end = 0x102000 }, free_ivs.items[0]);
        // Merged across bitmap boundary: [0x106000, 0x10B000) = 5 contiguous sectors!
        try std.testing.expectEqual(alloc_mod.Interval{ .start = 0x106000, .end = 0x10B000 }, free_ivs.items[1]);
    }

    // 2. Real mkfs volume with FREE_SPACE_TREE: verify FST-first init matches EXTENT_TREE 100%!
    const raw = try alloc.alloc(u8, 64 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{
        .label = "fst-test",
        .free_space_tree = true,
        .block_group_tree = true,
    });

    // Populate files and free some so FST has multiple extents across multiple BGs.
    {
        const fs = try fs_mod.FS.open(alloc, mem.device());
        defer fs.close();
        const buf = try alloc.alloc(u8, 128 * 1024);
        defer alloc.free(buf);
        for (buf, 0..) |*b, i| b.* = @truncate(i *% 17 +% 3);
        try fs.writeFile("/f1.bin", buf, 0o644);
        try fs.writeFile("/f2.bin", buf, 0o644);
        try fs.writeFile("/f3.bin", buf, 0o644);
        try fs.remove("/f2.bin");
        try fs.flush(true);

        // First write initialized SpaceAllocator via FREE_SPACE_TREE!
        try std.testing.expectEqual(metrics.SpaceAllocSource.free_space_tree, fs.metrics.getSpaceAllocSource());
        try std.testing.expect(fs.metrics.space_alloc_nodes_read.load(.monotonic) >= 1);

        // Differential equivalence check vs EXTENT_TREE scan!
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        const fst_sa = try fs.ensureSpaceAllocatorLocked();
        const ext_sa = try alloc_mod.SpaceAllocator.initFromExtentTreeOnly(alloc, fs, null);
        defer ext_sa.deinit();
        try std.testing.expectEqual(ext_sa.groups.items.len, fst_sa.groups.items.len);
        for (fst_sa.groups.items, ext_sa.groups.items) |fb, eb| {
            try std.testing.expectEqual(eb.item.start, fb.item.start);
            try std.testing.expectEqual(eb.item.used, fb.item.used);
            try std.testing.expectEqualSlices(alloc_mod.Interval, eb.allocated.items, fb.allocated.items);
        }
    }

    // 3. Corrupt FREE_SPACE_INFO extent_count -> verify safe fallback to EXTENT_TREE + fallback event log!
    {
        const fs = try fs_mod.FS.open(alloc, mem.device());
        defer fs.close();
        // Corrupt FREE_SPACE_INFO extent_count in FST directly via a transaction!
        {
            fs.lock.lockExclusive();
            defer fs.lock.unlockExclusive();
            const t = try tx_mod.Tx.begin(fs);
            defer t.deinit();
            const fst = try t.tree(c.free_space_tree_objectid);
            const bg0 = t.space.groups.items[0];
            var bad_info: [8]u8 = undefined;
            std.mem.writeInt(u32, bad_info[0..4], 999999, .little); // bogus extent_count
            std.mem.writeInt(u32, bad_info[4..8], 0, .little);
            try fst.put(.{
                .objectid = bg0.item.start,
                .key_type = c.free_space_info_key,
                .offset = bg0.item.length,
            }, &bad_info);
            // Force commit without letting syncFreeSpaceTreeForBg overwrite bg0 (bg0.dirty == false)
            bg0.dirty = false;
            try t.commit(true);
        }
    }
    {
        const ev_path = "parity_fst_fallback_events.jsonl";
        defer std.Io.Dir.cwd().deleteFile(std.testing.io, ev_path) catch {};
        const el = try metrics.BtrfsEventLog.init(alloc, ev_path);
        defer el.deinit();
        const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{ .event_log = el });
        defer fs.close();
        try fs.writeFile("/after_fallback.txt", "recovered safely", 0o644);
        try std.testing.expectEqual(metrics.SpaceAllocSource.extent_tree_fallback, fs.metrics.getSpaceAllocSource());
        const got = try fs.readFile(alloc, "/after_fallback.txt");
        defer alloc.free(got);
        try std.testing.expectEqualStrings("recovered safely", got);
    }
}

test "parity: multi-BG 3-phase convergence, local extent scan, incremental NBytes, and append fast path" {
    const alloc = std.testing.allocator;
    const raw = try alloc.alloc(u8, 128 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{
        .label = "conv-nbytes",
        .free_space_tree = true,
        .block_group_tree = true,
    });

    const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{
        .writeback = true,
        .dirty_threshold_bytes = 64 * 1024 * 1024,
    });
    defer fs.close();

    // Sequential multi-extent appends to a large file: verify append_fast_path_hits & exact NBytes!
    const st0 = try fs.createFileReturningStat("/big.bin", 0o644);
    const chunk = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(chunk);
    for (chunk, 0..) |*b, i| b.* = @truncate((i *% 131) +% 7);

    var off: u64 = 0;
    for (0..40) |_| {
        _ = try fs.writeAtByInoExt(st0.subvol_id, st0.ino, chunk, off, false, false);
        off += chunk.len;
        // Flush periodically so we exercise multiple extents & sequential append fast path across commits!
        if (off % (2 * 1024 * 1024) == 0) try fs.flush(false);
    }
    try fs.flush(true);

    const st_big = try fs.statByIno(st0.subvol_id, st0.ino, false);
    try std.testing.expectEqual(@as(u64, 40 * 256 * 1024), st_big.size);
    try std.testing.expectEqual(@as(u64, 40 * 256 * 1024), st_big.nbytes);
    try std.testing.expect(fs.metrics.append_fast_path_hits.load(.monotonic) >= 4);

    // Partial overwrite in the middle + truncate shrink: verify NBytes remains exact and check -data has 0 errors!
    _ = try fs.writeAtByInoExt(st0.subvol_id, st0.ino, chunk[0..8192], 1024 * 1024, false, false);
    try fs.flush(true);
    const st_mid = try fs.statByIno(st0.subvol_id, st0.ino, false);
    try std.testing.expectEqual(@as(u64, 40 * 256 * 1024), st_mid.nbytes);

    _ = try fs.truncateByIno(st0.subvol_id, st0.ino, 3 * 1024 * 1024 + 500, false);
    try fs.flush(true);
    const st_shrunk = try fs.statByIno(st0.subvol_id, st0.ino, false);
    try std.testing.expectEqual(@as(u64, 3 * 1024 * 1024 + 500), st_shrunk.size);
    try std.testing.expectEqual(@as(u64, 3 * 1024 * 1024 + 4096), st_shrunk.nbytes);

    // Verify 7-dimension offline check with -data reports ZERO errors!
    var report = try check.checkVolume(alloc, &.{mem.device()}, .{ .check_data = true });
    defer report.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), report.errors);
}

test "parity: double-buffered concurrent writeback (dirty > flushing > disk) and rollback merge" {
    const alloc = std.testing.allocator;

    // 1. Unit test DirtyFile rollback merge (`mergeOlderUnderSelf`): newer writes & truncates win!
    {
        const now: ondisk.Timespec = .{ .sec = 100, .nsec = 0 };
        var older = wb.DirtyFile.init(5, 257, 0, 1);
        defer older.deinit(alloc);
        _ = try older.write(alloc, 0, "AAAAAAAAAAAA", now); // 12 bytes of 'A'

        var newer = wb.DirtyFile.initLayeredAfterFlushing(&older, 2);
        defer newer.deinit(alloc);
        _ = try newer.write(alloc, 4, "BBBB", now); // overwrite [4..8) with 'B'
        _ = try newer.write(alloc, 12, "CCCC", now); // append [12..16) with 'C'

        _ = try newer.mergeOlderUnderSelf(alloc, &older);
        try std.testing.expectEqual(@as(u64, 16), newer.virtual_size);
        var out: [16]u8 = undefined;
        newer.overlayRead(0, &out);
        try std.testing.expectEqualStrings("AAAABBBBAAAACCCC", &out);
    }

    // 2. Concurrent async writeback: writer keeps writing to SAME inode while background flusher commits!
    const raw = try alloc.alloc(u8, 64 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{ .label = "async-wb" });

    const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{
        .writeback = true,
        .async_writeback = true,
        .dirty_threshold_bytes = 256 * 1024,
        .dirty_backpressure_bytes = 1024 * 1024,
        .flush_interval_ms = 200,
    });
    defer fs.close();

    const st = try fs.createFileReturningStat("/stream.bin", 0o644);
    var page: [65536]u8 = undefined;
    var off: u64 = 0;
    for (0..48) |idx| {
        @memset(&page, @truncate(idx +% 1));
        _ = try fs.writeAtByInoExt(st.subvol_id, st.ino, &page, off, false, false);
        // Immediate read-your-own-writes across dirty > flushing > disk!
        var probe: [64]u8 = undefined;
        const rr = try fs.readAtByIno(st.subvol_id, st.ino, &probe, off);
        try std.testing.expectEqual(@as(usize, 64), rr.bytes_read);
        try std.testing.expect(std.mem.allEqual(u8, &probe, @truncate(idx +% 1)));
        off += page.len;
    }
    try fs.flush(true);
    try std.testing.expect(fs.metrics.commits_total.load(.monotonic) >= 2);

    // Verify every single 64 KiB page on disk matches!
    var verify_buf: [65536]u8 = undefined;
    for (0..48) |idx| {
        const rr = try fs.readAtByIno(st.subvol_id, st.ino, &verify_buf, @as(u64, idx) * 65536);
        try std.testing.expectEqual(@as(usize, 65536), rr.bytes_read);
        try std.testing.expect(std.mem.allEqual(u8, &verify_buf, @truncate(idx +% 1)));
    }
}

test "parity: 4 KiB entropy micro-probe, parallel compression, 8 MiB incompressible coalescing, and parallel sector csums" {
    const alloc = std.testing.allocator;

    // 1. Entropy micro-probe discriminates compressible vs PRNG incompressible data cleanly.
    const comp_data = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(comp_data);
    for (comp_data, 0..) |*b, i| b.* = @truncate((i % 64) + 'A');
    try std.testing.expect(compress.isLikelyCompressible(comp_data[0 .. 128 * 1024]));

    const rand_data = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(rand_data);
    var prng = std.Random.DefaultPrng.init(0xdeadbeef12345678);
    prng.random().bytes(rand_data);
    try std.testing.expect(!compress.isLikelyCompressible(rand_data[0 .. 128 * 1024]));

    // 2. Parallel sector checksums match single-threaded checksums byte-for-byte for all 4 algorithms!
    for ([_]u16{ c.csum_type_crc32c, c.csum_type_xxhash, c.csum_type_sha256, c.csum_type_blake2 }) |ct| {
        const csz = try csum.csumSize(ct);
        const nsec = rand_data.len / 4096;
        const seq_out = try alloc.alloc(u8, nsec * csz);
        defer alloc.free(seq_out);
        const par_out = try alloc.alloc(u8, nsec * csz);
        defer alloc.free(par_out);
        try csum.computeSectorCsums(ct, rand_data, 4096, seq_out);
        try csum.computeSectorCsumsParallel(ct, rand_data, 4096, par_out);
        try std.testing.expectEqualSlices(u8, seq_out, par_out);
    }

    // 3. End-to-end zstd write of compressible + incompressible files: verify heuristic skips & lossless readback!
    const raw = try alloc.alloc(u8, 64 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{ .label = "comp-par", .csum_type = c.csum_type_blake2 });

    const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{
        .writeback = true,
        .compress = c.compress_zstd,
    });
    defer fs.close();

    try fs.writeFile("/comp.bin", comp_data, 0o644);
    try fs.writeFile("/rand.bin", rand_data, 0o644);
    try fs.flush(true);

    try std.testing.expect(fs.metrics.compress_hits.load(.monotonic) >= 1);
    try std.testing.expect(fs.metrics.compress_heuristic_skips.load(.monotonic) >= 1);

    const got_comp = try fs.readFile(alloc, "/comp.bin");
    defer alloc.free(got_comp);
    try std.testing.expectEqualSlices(u8, comp_data, got_comp);

    const got_rand = try fs.readFile(alloc, "/rand.bin");
    defer alloc.free(got_rand);
    try std.testing.expectEqualSlices(u8, rand_data, got_rand);

    // Verify metrics.json serialization produces valid JSON with all expected top-level sections!
    const snap_in = fs.buildMetricsSnapshotInput(0, null, null, null, 1024, 262_144, false, true);
    const json = try metrics.serializeMetricsSnapshotJson(alloc, snap_in);
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"config\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"startup\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"writeback\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"commit\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"node_cache\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"memory\"") != null);
    var parsed_json = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed_json.deinit();
}

test "parity: VHDX delayed batched BAT publication and concurrent allocated-block R/W" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const path = "parity_bat_batch.vhdx";
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    vhdx.create(alloc, path, 64 * 1024 * 1024, false, true) catch |err| switch (err) {
        vhdx.VhdxError.VirtDiskLoadFailed => return error.SkipZigTest,
        else => return err,
    };

    var d = try vhdx.VhdxDevice.open(alloc, path, false);
    defer d.close();

    var blk_data: [4096]u8 = undefined;
    for (&blk_data, 0..) |*b, i| b.* = @truncate(i *% 53 +% 9);

    // Allocate 6 distinct 2 MiB blocks WITHOUT syncing yet -> batched BAT stays deferred until sync()!
    for (0..6) |i| {
        _ = try d.device().writeAt(&blk_data, @as(u64, i) * 2 * 1024 * 1024);
    }
    try std.testing.expectEqual(@as(u64, 6), d.metrics.blocks_allocated.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), d.metrics.bat_batch_flushes.load(.monotonic));

    // Single sync() publishes all 6 BAT entries in ONE batch flush!
    try d.device().sync();
    try std.testing.expectEqual(@as(u64, 6), d.metrics.bat_entries_published.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), d.metrics.bat_batch_flushes.load(.monotonic));

    // Concurrent multi-thread writes & reads to already-allocated blocks (exercises shared-lock fast path!).
    const Worker = struct {
        dev: blockdev.Device,
        idx: usize,
        failed: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            var wbuf: [4096]u8 = @splat(@truncate(ctx.idx + 0x41));
            var rbuf: [4096]u8 = undefined;
            const off = @as(u64, ctx.idx) * 2 * 1024 * 1024 + 4096;
            for (0..32) |_| {
                _ = ctx.dev.writeAt(&wbuf, off) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                _ = ctx.dev.readAt(&rbuf, off) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                if (!std.mem.eql(u8, &wbuf, &rbuf)) {
                    ctx.failed.store(true, .release);
                    return;
                }
            }
        }
    };
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    for (0..4) |i| {
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{Worker{ .dev = d.device(), .idx = i, .failed = &failed }});
    }
    for (&threads) |*th| th.join();
    try std.testing.expect(!failed.load(.acquire));
}

test "Parity: runMetadataTx staged batching + live StagedNodeMap visibility + OpUndo rollback" {
    const alloc = std.testing.allocator;
    const raw = try alloc.alloc(u8, 64 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{
        .label = "staged-test",
        .free_space_tree = true,
        .csum_type = c.csum_type_blake2,
    });

    {
        const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{
            .writeback = true,
            .async_writeback = false,
            .staged_max_ops = 4096,
            .staged_max_dirty_nodes = 512,
            .staged_max_delayed_refs = 2048,
        });
        defer fs.close();

        try write_ops.mkdir(fs, "/batch", 0o755);
        var name_buf: [64]u8 = undefined;
        for (0..120) |i| {
            const p = try std.fmt.bufPrint(&name_buf, "/batch/file_{d:0>4}.txt", .{i});
            _ = try write_ops.createInodeFull(fs, p, 0o644, false, 0x20, &.{}, null);
        }
        try write_ops.setXattr(fs, "/batch/file_0000.txt", "user.tag", "staged-ok");

        // All 122 metadata ops MUST coalesce in memory with ZERO disk commits so far!
        try std.testing.expectEqual(@as(u64, 0), fs.metrics.commits_total.load(.monotonic));
        try std.testing.expect(fs.has_staged_tx_atomic.load(.acquire));

        // Live readers MUST immediately see all 120 files + xattr via StagedNodeMap BEFORE flush!
        const entries = try fs.readDir(alloc, "/batch");
        defer fs_mod.freeDirEntries(alloc, entries);
        try std.testing.expectEqual(@as(usize, 120), entries.len);

        const xv = try fs.getXattr(alloc, "/batch/file_0000.txt", "user.tag");
        defer alloc.free(xv);
        try std.testing.expectEqualStrings("staged-ok", xv);

        // Trigger mid-batch failing ops: OpUndo MUST roll back ONLY the failed op without losing prior 120 files!
        try std.testing.expectError(fs_mod.FsError.AlreadyExists, write_ops.createFile(fs, "/batch/file_0050.txt", 0o644));
        try std.testing.expectError(fs_mod.FsError.NotFound, write_ops.remove(fs, "/batch/does_not_exist.txt"));

        // Verify staged batch still intact after rollbacks and commits in ONE atomic COW transaction!
        try write_ops.flush(fs, true);
        try std.testing.expectEqual(@as(u64, 1), fs.metrics.commits_total.load(.monotonic));
        try std.testing.expect(!fs.has_staged_tx_atomic.load(.acquire));
    }

    // Reopen and verify offline integrity + full durability!
    var chk = try check.checkVolume(alloc, &.{mem.device()}, .{ .check_data = true });
    defer chk.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), chk.errors);

    const fs2 = try fs_mod.FS.open(alloc, mem.device());
    defer fs2.close();
    const entries2 = try fs2.readDir(alloc, "/batch");
    defer fs_mod.freeDirEntries(alloc, entries2);
    try std.testing.expectEqual(@as(usize, 120), entries2.len);
    const xv2 = try fs2.getXattr(alloc, "/batch/file_0000.txt", "user.tag");
    defer alloc.free(xv2);
    try std.testing.expectEqualStrings("staged-ok", xv2);
}

test "Parity: DirtyFile rollback merge is non-destructive on OOM & sticky error is atomic" {
    const alloc = std.testing.allocator;
    const now = ondisk.Timespec.nowUtc();

    var older = wb.DirtyFile.init(5, 300, 0, 1);
    defer older.deinit(alloc);
    _ = try older.write(alloc, 0, "OLD_PAYLOAD_1234", now);

    var newer = wb.DirtyFile.initLayeredAfterFlushing(&older, 2);
    defer newer.deinit(alloc);
    _ = try newer.write(alloc, 4, "NEW_", now);

    // Force immediate OOM during rollback merge -> NEITHER older nor newer may be destroyed or truncated!
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, newer.mergeOlderUnderSelf(failing.allocator(), &older));

    var out_old: [16]u8 = undefined;
    @memset(&out_old, 0);
    older.overlayRead(0, &out_old);
    try std.testing.expectEqualStrings("OLD_PAYLOAD_1234", &out_old);

    var out_new: [16]u8 = undefined;
    @memcpy(&out_new, &out_old);
    newer.overlayRead(0, &out_new);
    try std.testing.expectEqualStrings("OLD_NEW_OAD_1234", &out_new);

    // Verify atomic sticky write error + forced read-only flags on FS.
    const raw = try alloc.alloc(u8, 64 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{
        .label = "sticky-test",
        .free_space_tree = true,
        .csum_type = c.csum_type_crc32c,
    });
    const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{ .writeback = true });
    defer fs.close();

    try std.testing.expect(fs.hasStickyErrorAtomic() == null);
    fs.recordWriteErrorLocked(error.IoFailed);
    try std.testing.expectEqual(@as(?anyerror, error.IoFailed), fs.hasStickyErrorAtomic());
    try std.testing.expectEqual(@as(?anyerror, error.IoFailed), fs.lastWriteError());
    try std.testing.expectError(error.IoFailed, write_ops.createFile(fs, "/blocked.txt", 0o644));
}

test "Parity: preseeded new-file wb_lock fast path for truncateByIno, writeAtByInoExt, setBasicByIno & pristine skip" {
    const alloc = std.testing.allocator;
    const raw = try alloc.alloc(u8, 64 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{
        .label = "preseed-test",
        .free_space_tree = true,
        .csum_type = c.csum_type_crc32c,
    });

    {
        const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{
            .writeback = true,
            .async_writeback = false,
        });
        defer fs.close();

        // 1. New regular file is preseeded as pristine in dirty_files; set_alloc_only + writeAtByInoExt + setBasicByIno hit fast path.
        const st0 = try write_ops.createFileReturningStat(fs, "/fast.txt", 0o644);
        try std.testing.expectEqual(@as(usize, 1), fs.dirty_count_atomic.load(.acquire));

        const st_alloc = try write_ops.truncateByIno(fs, st0.subvol_id, st0.ino, 4096, true);
        try std.testing.expectEqual(@as(u64, 0), st_alloc.size);

        const wres = try write_ops.writeAtByInoExt(fs, st0.subvol_id, st0.ino, "hello-fast-path!", 0, false, false);
        try std.testing.expectEqual(@as(usize, 16), wres.written);
        try std.testing.expectEqual(@as(u64, 16), wres.stat.size);

        const ts = ondisk.Timespec{ .sec = 1_700_000_000, .nsec = 123 };
        const st_basic = try write_ops.setBasicByIno(fs, st0.subvol_id, st0.ino, null, ts, null, 0o600);
        try std.testing.expectEqual(@as(u64, 16), st_basic.size);
        try std.testing.expectEqual(@as(u32, c.mode_reg | 0o600), st_basic.mode);

        // 2. Rename on a preseeded file MUST refresh cached base_inode (ctime/sequence) seen by truncateByIno!
        const st_ren_0 = try write_ops.createFileReturningStat(fs, "/before_ren.txt", 0o644);
        try write_ops.rename(fs, "/before_ren.txt", "/after_ren.txt");
        const live_after_ren = try fs.statByIno(st_ren_0.subvol_id, st_ren_0.ino, false);
        const fast_after_ren = try write_ops.truncateByIno(fs, st_ren_0.subvol_id, st_ren_0.ino, 4096, true);
        try std.testing.expectEqual(live_after_ren.ctime.sec, fast_after_ren.ctime.sec);
        try std.testing.expectEqual(live_after_ren.ctime.nsec, fast_after_ren.ctime.nsec);

        // 3. Empty file that is NEVER written stays pristine and does not cause extra empty commit after flush.
        _ = try write_ops.createFileReturningStat(fs, "/empty_pristine.txt", 0o644);
        try write_ops.flush(fs, true);
        const commits_after_1 = fs.metrics.commits_total.load(.monotonic);
        try std.testing.expectEqual(@as(u64, 1), commits_after_1);

        // A second flush with no changes must commit 0 transactions.
        try write_ops.flush(fs, false);
        try std.testing.expectEqual(commits_after_1, fs.metrics.commits_total.load(.monotonic));
    }

    var chk = try check.checkVolume(alloc, &.{mem.device()}, .{ .check_data = true });
    defer chk.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), chk.errors);

    const fs2 = try fs_mod.FS.open(alloc, mem.device());
    defer fs2.close();
    const got = try fs2.readFile(alloc, "/fast.txt");
    defer alloc.free(got);
    try std.testing.expectEqualStrings("hello-fast-path!", got);
    const empty_got = try fs2.readFile(alloc, "/empty_pristine.txt");
    defer alloc.free(empty_got);
    try std.testing.expectEqual(@as(usize, 0), empty_got.len);
}

test "Parity: lock-free prepareDirtyBatchOutsideLock + borrow_data zero-copy concurrent R/W & rollback" {
    const alloc = std.testing.allocator;
    const raw = try alloc.alloc(u8, 128 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{
        .label = "prep-zcopy",
        .free_space_tree = true,
        .csum_type = c.csum_type_blake2,
    });

    // 1. Both uncompressed (8 MiB coalesced BLAKE2b) & Zstd compressed paths via decoupled flushWithTrigger
    //    with concurrent same-inode reads and concurrent metadata creates!
    const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{
        .writeback = true,
        .async_writeback = false,
        .compress = c.compress_zstd,
    });
    defer fs.close();

    const comp_sz: usize = 512 * 1024;
    const comp_data = try alloc.alloc(u8, comp_sz);
    defer alloc.free(comp_data);
    for (comp_data, 0..) |*b, i| b.* = @truncate((i % 31) +% 'A');

    const rand_sz: usize = 512 * 1024;
    const rand_data = try alloc.alloc(u8, rand_sz);
    defer alloc.free(rand_data);
    var rng = std.Random.DefaultPrng.init(0xC0DEC0DE);
    rng.random().bytes(rand_data);

    try write_ops.writeFile(fs, "/comp.bin", comp_data, 0o644);
    try write_ops.writeFile(fs, "/rand.bin", rand_data, 0o644);
    try write_ops.flush(fs, true);

    // Verify zero-copy prepared flush persisted byte-for-byte identical data and passed full BLAKE2b check!
    const got_comp = try fs.readFile(alloc, "/comp.bin");
    defer alloc.free(got_comp);
    try std.testing.expectEqualSlices(u8, comp_data, got_comp);

    const got_rand = try fs.readFile(alloc, "/rand.bin");
    defer alloc.free(got_rand);
    try std.testing.expectEqualSlices(u8, rand_data, got_rand);

    // 2. Concurrent metadata create + read while flushWithTrigger prepares & flushes a second batch.
    const st_rand = try fs.stat(alloc, "/rand.bin");
    defer {
        var s = st_rand;
        s.deinit(alloc);
    }
    const upd = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(upd);
    rng.random().bytes(upd);
    _ = try write_ops.writeAtByInoExt(fs, st_rand.subvol_id, st_rand.ino, upd, 0, false, false);

    var meta_ok: std.atomic.Value(bool) = .init(true);
    const MetaWorker = struct {
        fs: *fs_mod.FS,
        ok: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            var name_buf: [32]u8 = undefined;
            for (0..20) |i| {
                const nm = std.fmt.bufPrint(&name_buf, "/meta_{d}.txt", .{i}) catch return;
                write_ops.createFile(ctx.fs, nm, 0o644) catch {
                    ctx.ok.store(false, .release);
                    return;
                };
            }
        }
    };
    const mth = try std.Thread.spawn(.{}, MetaWorker.run, .{MetaWorker{ .fs = fs, .ok = &meta_ok }});
    try write_ops.flush(fs, true);
    mth.join();
    try std.testing.expect(meta_ok.load(.acquire));
    try write_ops.flush(fs, true);

    var chk = try check.checkVolume(alloc, &.{mem.device()}, .{ .check_data = true });
    defer chk.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), chk.errors);

    const got_rand2 = try fs.readFile(alloc, "/rand.bin");
    defer alloc.free(got_rand2);
    try std.testing.expectEqualSlices(u8, upd, got_rand2[0..upd.len]);
    try std.testing.expectEqualSlices(u8, rand_data[upd.len..], got_rand2[upd.len..]);
}

test "Parity: parallel BLAKE2b check -data and readExtentVerifiedLocked single-bit detection & DUP heal" {
    const alloc = std.testing.allocator;

    // 1. Single-replica 512 KiB BLAKE2b extent: exercises seg.count == 1 fast path (no seg_good copy)
    //    + parallel verifySectorCsumsParallel (>= 64 sectors) on both read & offline check -data!
    {
        const raw = try alloc.alloc(u8, 64 * 1024 * 1024);
        defer alloc.free(raw);
        @memset(raw, 0);
        var mem = blockdev.MemoryDevice.init(raw, 512, false);
        _ = try mkfs.format(alloc, &.{mem.device()}, .{
            .label = "b2-single",
            .free_space_tree = true,
            .csum_type = c.csum_type_blake2,
        });

        const payload = try alloc.alloc(u8, 512 * 1024); // 128 sectors (>= 64 parallel threshold)
        defer alloc.free(payload);
        var rng = std.Random.DefaultPrng.init(0x51A6_1E01);
        rng.random().bytes(payload);

        {
            const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{ .writeback = true, .async_writeback = false });
            defer fs.close();
            try write_ops.writeFile(fs, "/big.bin", payload, 0o644);
            try write_ops.flush(fs, true);
        }

        var chk_ok = try check.checkVolume(alloc, &.{mem.device()}, .{ .check_data = true });
        defer chk_ok.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk_ok.errors);

        // Locate physical data offset in image and flip 1 bit in sector #99 -> both read and check -data MUST catch it!
        const needle = payload[99 * 4096 .. 99 * 4096 + 64];
        const hit_off = std.mem.indexOf(u8, raw, needle).?;
        raw[hit_off + 17] ^= 0x01;

        {
            const fs_ro = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{ .read_only = true });
            defer fs_ro.close();
            try std.testing.expectError(csum.CsumError.ChecksumMismatch, fs_ro.readFile(alloc, "/big.bin"));
        }
        var chk_bad = try check.checkVolume(alloc, &.{mem.device()}, .{ .check_data = true });
        defer chk_bad.deinit(alloc);
        try std.testing.expect(chk_bad.errors >= 1);
    }

    // 2. Multi-replica (DATA DUP) 512 KiB BLAKE2b extent: corrupt 1 bit in replica #0 ->
    //    `check -data -repair` detects bad replica via parallel BLAKE2b and repairs from replica #1!
    {
        const raw = try alloc.alloc(u8, 96 * 1024 * 1024);
        defer alloc.free(raw);
        @memset(raw, 0);
        var mem = blockdev.MemoryDevice.init(raw, 512, false);
        _ = try mkfs.format(alloc, &.{mem.device()}, .{
            .label = "b2-dup",
            .free_space_tree = true,
            .csum_type = c.csum_type_blake2,
            .data_profile = c.block_group_dup,
        });

        const payload = try alloc.alloc(u8, 512 * 1024);
        defer alloc.free(payload);
        var rng = std.Random.DefaultPrng.init(0xD00D_2222);
        rng.random().bytes(payload);

        {
            const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{ .writeback = true, .async_writeback = false });
            defer fs.close();
            try write_ops.writeFile(fs, "/dup.bin", payload, 0o644);
            try write_ops.flush(fs, true);
        }

        const needle = payload[77 * 4096 .. 77 * 4096 + 64];
        const first_hit = std.mem.indexOf(u8, raw, needle).?;
        const second_hit = std.mem.indexOfPos(u8, raw, first_hit + 4096, needle);
        try std.testing.expect(second_hit != null);
        raw[first_hit + 5] ^= 0x80;

        // Read with auto-heal enabled repairs replica #0 transparently and returns intact data!
        {
            const fs_heal = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{ .writeback = false });
            defer fs_heal.close();
            const got = try fs_heal.readFile(alloc, "/dup.bin");
            defer alloc.free(got);
            try std.testing.expectEqualSlices(u8, payload, got);
            try std.testing.expect(fs_heal.healedBlocks() >= 1);
        }

        // Corrupt replica #1 and verify `check -data -repair` heals it back to 0 remaining errors!
        raw[second_hit.? + 9] ^= 0x40;
        var chk_rep = try check.checkVolume(alloc, &.{mem.device()}, .{ .check_data = true, .repair = true });
        defer chk_rep.deinit(alloc);
        try std.testing.expect(chk_rep.repaired >= 1);
        try std.testing.expectEqual(@as(usize, 0), chk_rep.remaining);
    }
}

test "Parity: WritebackBufPool 8 MiB warm reuse, small-file compact alloc, rollback safety & zero leaks" {
    const alloc = std.testing.allocator;
    var sim = try crash_sim.CrashSimDevice.init(alloc, 128 * 1024 * 1024, 512);
    defer sim.deinit();
    _ = try mkfs.format(alloc, &.{sim.device()}, .{
        .label = "wb-pool",
        .free_space_tree = true,
        .csum_type = c.csum_type_crc32c,
    });
    sim.markCurrentDurable();

    const fs = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{
        .writeback = true,
        .async_writeback = false,
        .dirty_threshold_bytes = 32 * 1024 * 1024,
        .dirty_backpressure_bytes = 64 * 1024 * 1024,
    });
    defer fs.close();

    const chunk_1m = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(chunk_1m);
    for (chunk_1m, 0..) |*b, i| b.* = @truncate((i *% 31) +% 7);

    // 1. Small file (< 64 KiB) AND disjoint sparse 64 KiB writes MUST stay proportional (never allocate 8 MiB!).
    const st_small = try write_ops.createFileReturningStat(fs, "/small.txt", 0o644);
    _ = try write_ops.writeAtByInoExt(fs, st_small.subvol_id, st_small.ino, "tiny-payload", 0, false, false);
    const chunk_64k = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(chunk_64k);
    @memset(chunk_64k, 0x3C);
    const st_sparse64 = try write_ops.createFileReturningStat(fs, "/sparse64.bin", 0o644);
    _ = try write_ops.writeAtByInoExt(fs, st_sparse64.subvol_id, st_sparse64.ino, chunk_64k, 0, false, false);
    _ = try write_ops.writeAtByInoExt(fs, st_sparse64.subvol_id, st_sparse64.ino, chunk_64k, 512 * 1024, false, false);
    {
        fs.wb_lock.lockShared();
        defer fs.wb_lock.unlockShared();
        const df = fs.dirty_files.getPtr(.{ .subvol_id = st_small.subvol_id, .ino = st_small.ino }).?;
        try std.testing.expect(df.runs.items[0].data.capacity <= wb.initial_run_capacity);
        const df_sp = fs.dirty_files.getPtr(.{ .subvol_id = st_sparse64.subvol_id, .ino = st_sparse64.ino }).?;
        try std.testing.expectEqual(@as(usize, 2), df_sp.runs.items.len);
        try std.testing.expect(df_sp.runs.items[0].data.capacity <= 128 * 1024);
        try std.testing.expect(df_sp.runs.items[1].data.capacity <= 128 * 1024);
        try std.testing.expectEqual(@as(usize, 0), fs.wb_buf_pool.misses);
    }

    // 2. Batch 1: stream 16 MiB (2 x 8 MiB runs) -> misses 2 large buffers, flush recycles both into pool!
    const st_big = try write_ops.createFileReturningStat(fs, "/stream.bin", 0o644);
    for (0..16) |mi| {
        _ = try write_ops.writeAtByInoExt(fs, st_big.subvol_id, st_big.ino, chunk_1m, @as(u64, mi) * chunk_1m.len, false, false);
    }
    try std.testing.expectEqual(@as(usize, 2), fs.wb_buf_pool.misses);
    try write_ops.flush(fs, true);
    try std.testing.expect(fs.wb_buf_pool.recycled >= 2);
    try std.testing.expect(fs.wb_buf_pool.large_len >= 2);

    // 3. Batch 2: overwrite 16 MiB -> MUST hit warm pool buffers with zero new misses!
    const hits_before = fs.wb_buf_pool.hits;
    const misses_before = fs.wb_buf_pool.misses;
    for (0..16) |mi| {
        _ = try write_ops.writeAtByInoExt(fs, st_big.subvol_id, st_big.ino, chunk_1m, @as(u64, mi) * chunk_1m.len, false, false);
    }
    try std.testing.expectEqual(misses_before, fs.wb_buf_pool.misses);
    try std.testing.expect(fs.wb_buf_pool.hits >= hits_before + 2);
    try write_ops.flush(fs, true);

    // 4. Failed flush rollback MUST preserve distinct new bytes and NOT recycle buffers into pool!
    const distinct_1m = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(distinct_1m);
    @memset(distinct_1m, 0xE5);
    const recycled_before_fail = fs.wb_buf_pool.recycled;
    _ = try write_ops.writeAtByInoExt(fs, st_big.subvol_id, st_big.ino, distinct_1m, 0, false, false);
    const next_sync = sim.sync_calls.load(.acquire) + 1;
    sim.fail_sync_on_call.store(next_sync, .release);
    try std.testing.expectError(blockdev.Error.IoFailed, write_ops.flush(fs, true));
    try std.testing.expectEqual(recycled_before_fail, fs.wb_buf_pool.recycled);

    var verify_buf: [4096]u8 = undefined;
    const r = try fs.readAtByIno(st_big.subvol_id, st_big.ino, &verify_buf, 0);
    try std.testing.expectEqual(@as(usize, 4096), r.bytes_read);
    try std.testing.expect(std.mem.allEqual(u8, &verify_buf, 0xE5));
}

test "Parity: skip redundant zero-fill on full-coverage reads while strictly zeroing holes, truncates & inline tails" {
    const alloc = std.testing.allocator;
    const raw = try alloc.alloc(u8, 128 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{
        .label = "read-nozero",
        .free_space_tree = true,
        .csum_type = c.csum_type_crc32c,
    });

    const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{
        .writeback = true,
        .async_writeback = false,
    });
    defer fs.close();

    // 1. Multi-extent full coverage across 8 MiB boundary (10 MiB = 8 MiB + 2 MiB extents) with 0xAA sentinel dst!
    const sz_10m: usize = 10 * 1024 * 1024;
    const big_src = try alloc.alloc(u8, sz_10m);
    defer alloc.free(big_src);
    for (big_src, 0..) |*b, i| b.* = @truncate((i *% 53) +% 19);
    try write_ops.writeFile(fs, "/full10m.bin", big_src, 0o644);
    try write_ops.flush(fs, true);

    // Read across the 8 MiB boundary [7 MiB .. 9 MiB) into a buffer pre-filled with 0xAA!
    const span_dst = try alloc.alloc(u8, 2 * 1024 * 1024);
    defer alloc.free(span_dst);
    @memset(span_dst, 0xAA);
    const rr_span = try fs.readAt("/full10m.bin", span_dst, 7 * 1024 * 1024);
    try std.testing.expectEqual(span_dst.len, rr_span.bytes_read);
    try std.testing.expectEqualSlices(u8, big_src[7 * 1024 * 1024 .. 9 * 1024 * 1024], span_dst);

    // Single-extent full-coverage read [1 MiB .. 2 MiB) into 0xAA sentinel buffer!
    const single_dst = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(single_dst);
    @memset(single_dst, 0xAA);
    const rr_single = try fs.readAt("/full10m.bin", single_dst, 1024 * 1024);
    try std.testing.expectEqual(single_dst.len, rr_single.bytes_read);
    try std.testing.expectEqualSlices(u8, big_src[1024 * 1024 .. 2 * 1024 * 1024], single_dst);

    // 2. Sparse hole file: 64 KiB data + 64 KiB hole + 64 KiB data -> hole MUST be zeroed over 0xAA sentinel!
    const seg64 = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(seg64);
    @memset(seg64, 0x5B);
    const st_sp = try write_ops.createFileReturningStat(fs, "/sparse.bin", 0o644);
    _ = try write_ops.writeAtByInoExt(fs, st_sp.subvol_id, st_sp.ino, seg64, 0, false, false);
    _ = try write_ops.writeAtByInoExt(fs, st_sp.subvol_id, st_sp.ino, seg64, 128 * 1024, false, false);
    try write_ops.flush(fs, true);

    const sp_dst = try alloc.alloc(u8, 192 * 1024);
    defer alloc.free(sp_dst);
    @memset(sp_dst, 0xAA);
    const rr_sp = try fs.readAt("/sparse.bin", sp_dst, 0);
    try std.testing.expectEqual(sp_dst.len, rr_sp.bytes_read);
    try std.testing.expect(std.mem.allEqual(u8, sp_dst[0 .. 64 * 1024], 0x5B));
    try std.testing.expect(std.mem.allEqual(u8, sp_dst[64 * 1024 .. 128 * 1024], 0x00));
    try std.testing.expect(std.mem.allEqual(u8, sp_dst[128 * 1024 .. 192 * 1024], 0x5B));

    // 3. Truncate-grow (both dirty uncommitted and flushed on-disk) MUST zero extended tail over 0xAA sentinel!
    const st_tr = try write_ops.createFileReturningStat(fs, "/grow.bin", 0o644);
    var head4k: [4096]u8 = @splat(0x7C);
    _ = try write_ops.writeAtByInoExt(fs, st_tr.subvol_id, st_tr.ino, &head4k, 0, false, false);
    try write_ops.flush(fs, true);
    _ = try write_ops.truncateByIno(fs, st_tr.subvol_id, st_tr.ino, 16384, false);

    // Dirty truncate-grow read (disk_len < out.len)
    var grow_dst: [16384]u8 = @splat(0xAA);
    const rr_g1 = try fs.readAt("/grow.bin", &grow_dst, 0);
    try std.testing.expectEqual(@as(usize, 16384), rr_g1.bytes_read);
    try std.testing.expect(std.mem.allEqual(u8, grow_dst[0..4096], 0x7C));
    try std.testing.expect(std.mem.allEqual(u8, grow_dst[4096..16384], 0x00));

    // Flushed truncate-grow read
    try write_ops.flush(fs, true);
    @memset(&grow_dst, 0xAA);
    const rr_g2 = try fs.readAt("/grow.bin", &grow_dst, 0);
    try std.testing.expectEqual(@as(usize, 16384), rr_g2.bytes_read);
    try std.testing.expect(std.mem.allEqual(u8, grow_dst[0..4096], 0x7C));
    try std.testing.expect(std.mem.allEqual(u8, grow_dst[4096..16384], 0x00));

    // 4. Inline extent whose recorded ram_bytes (512) exceeds stored inline_data payload (100):
    //    uncovered inline tail [100..512) MUST be strictly zeroed over 0xAA sentinel!
    {
        const st_in = try write_ops.createFileReturningStat(fs, "/inline_tail.bin", 0o644);
        var payload100: [100]u8 = @splat(0x4D);
        _ = try write_ops.writeAtByInoExt(fs, st_in.subvol_id, st_in.ino, &payload100, 0, false, false);
        try write_ops.flush(fs, true);

        {
            fs.lock.lockExclusive();
            defer fs.lock.unlockExclusive();
            const t = try tx_mod.Tx.begin(fs);
            defer t.deinit();
            const ct = try t.tree(st_in.subvol_id);
            const short_inline: ondisk.FileExtent = .{
                .file_offset = 0,
                .generation = t.gen,
                .ram_bytes = 512,
                .compression = c.compress_none,
                .extent_type = c.file_extent_inline,
                .inline_data = &payload100,
            };
            const feb = try short_inline.marshal(t.allocator);
            try ct.put(.{ .objectid = st_in.ino, .key_type = c.extent_data_key, .offset = 0 }, feb);
            var ino_item = try write_ops.getInodeTx(ct, st_in.ino);
            ino_item.size = 512;
            ino_item.nbytes = 512;
            const ib = ino_item.toBytes();
            try ct.put(.{ .objectid = st_in.ino, .key_type = c.inode_item_key, .offset = 0 }, &ib);
            try t.commit(true);
        }

        var in_dst: [512]u8 = @splat(0xAA);
        const rr_in = try fs.readAt("/inline_tail.bin", &in_dst, 0);
        try std.testing.expectEqual(@as(usize, 512), rr_in.bytes_read);
        try std.testing.expect(std.mem.allEqual(u8, in_dst[0..100], 0x4D));
        try std.testing.expect(std.mem.allEqual(u8, in_dst[100..512], 0x00));
    }

    // 5. Aligned NODATASUM read against a short-reading block device MUST fail with IoFailed
    //    rather than silently returning untouched caller sentinel bytes!
    {
        const ShortReadDev = struct {
            const Self = @This();
            inner: blockdev.Device,
            short_reads_on: std.atomic.Value(bool) = .init(false),
            fn device(self: *Self) blockdev.Device {
                return .{ .ptr = self, .vtable = &vt };
            }
            fn readAtImpl(p: *anyopaque, b: []u8, o: u64) blockdev.Error!usize {
                const s: *Self = @ptrCast(@alignCast(p));
                const n = try s.inner.readAt(b, o);
                if (s.short_reads_on.load(.acquire) and b.len == 8192) {
                    return 4096;
                }
                return n;
            }
            fn writeAtImpl(p: *anyopaque, d: []const u8, o: u64) blockdev.Error!usize {
                const s: *Self = @ptrCast(@alignCast(p));
                return s.inner.writeAt(d, o);
            }
            fn discardImpl(p: *anyopaque, o: u64, l: u64) blockdev.Error!void {
                const s: *Self = @ptrCast(@alignCast(p));
                return s.inner.discard(o, l);
            }
            fn sizeImpl(p: *anyopaque) u64 {
                const s: *Self = @ptrCast(@alignCast(p));
                return s.inner.size();
            }
            fn sectorSizeImpl(p: *anyopaque) usize {
                const s: *Self = @ptrCast(@alignCast(p));
                return s.inner.sectorSize();
            }
            fn readOnlyImpl(p: *anyopaque) bool {
                const s: *Self = @ptrCast(@alignCast(p));
                return s.inner.readOnly();
            }
            fn syncImpl(p: *anyopaque) blockdev.Error!void {
                const s: *Self = @ptrCast(@alignCast(p));
                return s.inner.sync();
            }
            fn closeImpl(_: *anyopaque) void {}
            const vt: blockdev.Device.VTable = .{
                .readAt = readAtImpl,
                .writeAt = writeAtImpl,
                .discard = discardImpl,
                .size = sizeImpl,
                .sectorSize = sectorSizeImpl,
                .readOnly = readOnlyImpl,
                .sync = syncImpl,
                .close = closeImpl,
            };
        };

        const raw2 = try alloc.alloc(u8, 64 * 1024 * 1024);
        defer alloc.free(raw2);
        @memset(raw2, 0);
        var md2 = blockdev.MemoryDevice.init(raw2, 512, false);
        _ = try mkfs.format(alloc, &.{md2.device()}, .{
            .label = "short-read",
            .free_space_tree = true,
            .csum_type = c.csum_type_crc32c,
        });
        var sdev: ShortReadDev = .{ .inner = md2.device() };
        const fs_sr = try fs_mod.FS.openWithOptions(alloc, sdev.device(), .{ .writeback = false });
        defer fs_sr.close();

        try write_ops.createFile(fs_sr, "/nodatasum.bin", 0o644);
        try write_ops.chattr(fs_sr, "/nodatasum.bin", "+C");
        var buf8k: [8192]u8 = @splat(0x2A);
        _ = try write_ops.writeAt(fs_sr, "/nodatasum.bin", &buf8k, 0);

        sdev.short_reads_on.store(true, .release);
        var dst8k: [8192]u8 = @splat(0xAA);
        try std.testing.expectError(blockdev.Error.IoFailed, fs_sr.readAt("/nodatasum.bin", &dst8k, 0));
    }
}

test "Parity: small-file anti-starvation backpressure isolation (+16 MiB elastic cap, hard cap still blocks)" {
    const alloc = std.testing.allocator;
    const raw = try alloc.alloc(u8, 64 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{
        .label = "bp-iso",
        .free_space_tree = true,
        .csum_type = c.csum_type_crc32c,
    });

    const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{
        .writeback = true,
        .async_writeback = false,
        .dirty_threshold_bytes = 2 * 1024 * 1024,
        .dirty_backpressure_bytes = 4 * 1024 * 1024,
    });
    defer {
        fs.wb_lock.lockExclusive();
        fs.flushing_bytes_total = 0;
        var fit = fs.flushing_files.valueIterator();
        while (fit.next()) |df| df.deinit(fs.allocator);
        fs.flushing_files.clearRetainingCapacity();
        fs.flushing_count_atomic.store(0, .release);
        fs.async_writeback_enabled = false;
        fs.wb_cond.broadcast();
        fs.wb_lock.unlockExclusive();
        fs.close();
    }

    const st_small = try write_ops.createFileReturningStat(fs, "/small_iso.txt", 0o644);
    const st_bulk = try write_ops.createFileReturningStat(fs, "/bulk_iso.bin", 0o644);
    const st_cross = try write_ops.createFileReturningStat(fs, "/cross_layer.bin", 0o644);
    fs.async_writeback_enabled = true;

    const WriteWorker = struct {
        fs: *fs_mod.FS,
        sv: u64,
        ino: u64,
        off: u64,
        data: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        err: ?anyerror = null,
        written: usize = 0,

        fn run(ctx: *@This()) void {
            if (write_ops.writeAtByInoExt(ctx.fs, ctx.sv, ctx.ino, ctx.data, ctx.off, false, false)) |res| {
                ctx.written = res.written;
            } else |e| {
                ctx.err = e;
            }
            ctx.done.store(true, .release);
        }
    };

    const waitUntilBpTriggerExceeds = struct {
        fn wait(f: *const fs_mod.FS, prev: u64) bool {
            for (0..200) |_| {
                if (f.metrics.trigger_backpressure.load(.acquire) > prev) return true;
                std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
            }
            return false;
        }
    }.wait;

    // 1. Simulate streaming bulk writers saturating dirty_backpressure_bytes (2 MiB dirty + 2 MiB flushing = 4 MiB):
    //    4 KiB small-file write MUST complete immediately without blocking and MUST kick background flusher!
    const bulk_2m = try alloc.alloc(u8, 2 * 1024 * 1024);
    defer alloc.free(bulk_2m);
    @memset(bulk_2m, 'M');
    _ = try write_ops.writeAtByInoExt(fs, st_bulk.subvol_id, st_bulk.ino, bulk_2m, 0, false, false);
    {
        fs.wb_lock.lockExclusive();
        fs.flushing_bytes_total = 2 * 1024 * 1024;
        fs.bg_flusher_kick = false;
        fs.wb_lock.unlockExclusive();
    }
    var buf4k: [4096]u8 = @splat('S');
    const sm_res = try write_ops.writeAtByInoExt(fs, st_small.subvol_id, st_small.ino, &buf4k, 0, false, false);
    try std.testing.expectEqual(@as(usize, 4096), sm_res.written);
    try std.testing.expectEqual(@as(u64, 0), fs.metrics.trigger_backpressure.load(.acquire));
    {
        fs.wb_lock.lockShared();
        defer fs.wb_lock.unlockShared();
        try std.testing.expect(fs.bg_flusher_kick);
    }

    // 2. Bulk write (> 64 KiB) at >= 4 MiB watermark MUST block BEFORE buffering until watermark drops!
    {
        const bulk_128k = try alloc.alloc(u8, 128 * 1024);
        defer alloc.free(bulk_128k);
        @memset(bulk_128k, 'B');
        const dirty_before = fs.dirty_bytes_atomic.load(.acquire);
        const bp_before = fs.metrics.trigger_backpressure.load(.acquire);

        var wctx: WriteWorker = .{ .fs = fs, .sv = st_bulk.subvol_id, .ino = st_bulk.ino, .off = 2 * 1024 * 1024, .data = bulk_128k };
        const bth = try std.Thread.spawn(.{}, WriteWorker.run, .{&wctx});
        var joined = false;
        defer if (!joined) {
            fs.wb_lock.lockExclusive();
            fs.flushing_bytes_total = 0;
            fs.wb_cond.broadcast();
            fs.wb_lock.unlockExclusive();
            bth.join();
        };

        try std.testing.expect(waitUntilBpTriggerExceeds(fs, bp_before));
        try std.testing.expect(!wctx.done.load(.acquire));
        // Pre-admission gate: bytes MUST NOT be buffered while blocked on backpressure!
        try std.testing.expectEqual(dirty_before, fs.dirty_bytes_atomic.load(.acquire));

        fs.wb_lock.lockExclusive();
        fs.flushing_bytes_total = 0;
        fs.wb_cond.broadcast();
        fs.wb_lock.unlockExclusive();
        bth.join();
        joined = true;
        try std.testing.expect(wctx.err == null);
        try std.testing.expectEqual(bulk_128k.len, wctx.written);
    }

    // 3. 64 KiB write on an inode that ALREADY spans dirty + flushing > 256 KiB MUST lose small-file exemption
    //    and block at standard `dirty_backpressure_bytes` (4 MiB)!
    {
        const buf_64k = try alloc.alloc(u8, 64 * 1024);
        defer alloc.free(buf_64k);
        @memset(buf_64k, 'C');
        // Put 224 KiB into flushing_files for st_cross; adding 64 KiB crosses 256 KiB across both layers!
        {
            const buf_224k = try alloc.alloc(u8, 224 * 1024);
            defer alloc.free(buf_224k);
            @memset(buf_224k, 'F');
            const disk_in = blk: {
                fs.lock.lockShared();
                defer fs.lock.unlockShared();
                break :blk try fs.getInodeLocked(st_cross.subvol_id, st_cross.ino);
            };
            var fl_df = wb.DirtyFile.initWithInode(st_cross.subvol_id, st_cross.ino, disk_in, 0);
            errdefer fl_df.deinit(alloc);
            _ = try fl_df.write(alloc, 0, buf_224k, .{});
            fs.wb_lock.lockExclusive();
            try fs.flushing_files.put(alloc, .{ .subvol_id = st_cross.subvol_id, .ino = st_cross.ino }, fl_df);
            fs.flushing_count_atomic.store(fs.flushing_files.count(), .release);
            fs.flushing_bytes_total = 2 * 1024 * 1024;
            fs.wb_lock.unlockExclusive();
        }
        defer {
            fs.wb_lock.lockExclusive();
            if (fs.flushing_files.fetchRemove(.{ .subvol_id = st_cross.subvol_id, .ino = st_cross.ino })) |kv| {
                var old = kv.value;
                old.deinit(alloc);
            }
            fs.flushing_count_atomic.store(fs.flushing_files.count(), .release);
            fs.flushing_bytes_total = 0;
            fs.wb_cond.broadcast();
            fs.wb_lock.unlockExclusive();
        }

        const bp_before = fs.metrics.trigger_backpressure.load(.acquire);
        var wctx: WriteWorker = .{ .fs = fs, .sv = st_cross.subvol_id, .ino = st_cross.ino, .off = 224 * 1024, .data = buf_64k };
        const cth = try std.Thread.spawn(.{}, WriteWorker.run, .{&wctx});
        var joined = false;
        defer if (!joined) {
            fs.wb_lock.lockExclusive();
            fs.flushing_bytes_total = 0;
            fs.wb_cond.broadcast();
            fs.wb_lock.unlockExclusive();
            cth.join();
        };

        try std.testing.expect(waitUntilBpTriggerExceeds(fs, bp_before));
        try std.testing.expect(!wctx.done.load(.acquire));

        fs.wb_lock.lockExclusive();
        fs.flushing_bytes_total = 0;
        fs.wb_cond.broadcast();
        fs.wb_lock.unlockExclusive();
        cth.join();
        joined = true;
        try std.testing.expect(wctx.err == null);
        try std.testing.expectEqual(buf_64k.len, wctx.written);
    }

    // 4. Hard elastic cap (bp + 16 MiB = 20 MiB): even 4 KiB small-file write MUST block BEFORE buffering!
    {
        fs.wb_lock.lockExclusive();
        fs.flushing_bytes_total = 18 * 1024 * 1024;
        fs.wb_lock.unlockExclusive();
        const dirty_before = fs.dirty_bytes_atomic.load(.acquire);
        const bp_before = fs.metrics.trigger_backpressure.load(.acquire);

        var wctx: WriteWorker = .{ .fs = fs, .sv = st_small.subvol_id, .ino = st_small.ino, .off = 4096, .data = &buf4k };
        const sth = try std.Thread.spawn(.{}, WriteWorker.run, .{&wctx});
        var joined = false;
        defer if (!joined) {
            fs.wb_lock.lockExclusive();
            fs.flushing_bytes_total = 0;
            fs.wb_cond.broadcast();
            fs.wb_lock.unlockExclusive();
            sth.join();
        };

        try std.testing.expect(waitUntilBpTriggerExceeds(fs, bp_before));
        try std.testing.expect(!wctx.done.load(.acquire));
        try std.testing.expectEqual(dirty_before, fs.dirty_bytes_atomic.load(.acquire));

        fs.wb_lock.lockExclusive();
        fs.flushing_bytes_total = 0;
        fs.wb_cond.broadcast();
        fs.wb_lock.unlockExclusive();
        sth.join();
        joined = true;
        try std.testing.expect(wctx.err == null);
        try std.testing.expectEqual(@as(usize, 4096), wctx.written);
    }
}

test "Parity: read-path breakdown & WinFsp GetFileInfo/GetSecurity atomic metrics serialize cleanly" {
    const alloc = std.testing.allocator;
    const raw = try alloc.alloc(u8, 64 * 1024 * 1024);
    defer alloc.free(raw);
    @memset(raw, 0);
    var mem = blockdev.MemoryDevice.init(raw, 512, false);
    _ = try mkfs.format(alloc, &.{mem.device()}, .{
        .label = "read-metrics",
        .free_space_tree = true,
        .csum_type = c.csum_type_blake2,
    });

    const payload = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(payload);
    var rng = std.Random.DefaultPrng.init(0x73AD_0001);
    rng.random().bytes(payload);

    {
        const fs = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{ .writeback = true, .async_writeback = false });
        defer fs.close();
        try write_ops.writeFile(fs, "/read_m.bin", payload, 0o644);
        try write_ops.createFile(fs, "/nodatasum_m.bin", 0o644);
        try write_ops.chattr(fs, "/nodatasum_m.bin", "+C");
        _ = try write_ops.writeAt(fs, "/nodatasum_m.bin", payload[0..32768], 0);
        try write_ops.flush(fs, true);
    }

    const fs_ro = try fs_mod.FS.openWithOptions(alloc, mem.device(), .{ .read_only = true });
    defer fs_ro.close();

    // Perform verified BLAKE2b reads -> must record non-zero csum lookup, dev IO, and verify breakdown.
    const dst = try alloc.alloc(u8, payload.len);
    defer alloc.free(dst);
    for (0..8) |_| {
        const rr = try fs_ro.readAt("/read_m.bin", dst, 0);
        try std.testing.expectEqual(payload.len, rr.bytes_read);
    }
    try std.testing.expect(fs_ro.metrics.read_csum_lookup_ns.load(.monotonic) > 0);
    try std.testing.expect(fs_ro.metrics.read_verify_ns.load(.monotonic) > 0);

    // Also perform NODATASUM read -> records dev IO without changing csum lookup or verify counters.
    const lk_before = fs_ro.metrics.read_csum_lookup_ns.load(.monotonic);
    const vf_before = fs_ro.metrics.read_verify_ns.load(.monotonic);
    const rr_nd = try fs_ro.readAt("/nodatasum_m.bin", dst[0..32768], 0);
    try std.testing.expectEqual(@as(usize, 32768), rr_nd.bytes_read);
    try std.testing.expectEqual(lk_before, fs_ro.metrics.read_csum_lookup_ns.load(.monotonic));
    try std.testing.expectEqual(vf_before, fs_ro.metrics.read_verify_ns.load(.monotonic));

    // Verify JSON serialization contains all new WinFsp & read-path fields!
    var wf: metrics.WinFspMetrics = .{};
    _ = wf.get_file_info_calls.fetchAdd(17, .monotonic);
    _ = wf.get_file_info_ns.fetchAdd(34_000, .monotonic);
    _ = wf.get_security_calls.fetchAdd(11, .monotonic);
    _ = wf.get_security_ns.fetchAdd(22_000, .monotonic);
    _ = fs_ro.metrics.read_dev_io_ns.fetchAdd(5_000, .monotonic);

    const json = try metrics.serializeMetricsSnapshotJson(alloc, .{
        .generation = fs_ro.superblock().generation,
        .dirty_bytes_current = 0,
        .flushing_bytes_current = 0,
        .btrfs_metrics = &fs_ro.metrics,
        .node_cache = .{},
        .config = .{},
        .winfsp = &wf,
    });
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"cb_get_file_info_calls\": 17") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"cb_get_file_info_us\": 34") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"cb_get_security_calls\": 11") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"cb_get_security_us\": 22") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"read_csum_lookup_us\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"read_dev_io_us\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"read_verify_us\":") != null);
}


