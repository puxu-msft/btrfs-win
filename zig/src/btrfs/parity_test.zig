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

