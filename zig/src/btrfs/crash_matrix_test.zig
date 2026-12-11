const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const vhdx = @import("../vhdx.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const alloc_mod = @import("allocator.zig");
const fs_mod = @import("fs.zig");
const tx_mod = @import("tx.zig");
const write_ops = @import("write.zig");
const mkfs = @import("mkfs.zig");
const check = @import("check.zig");
const crash_sim = @import("crash_sim.zig");
const CrashSimDevice = crash_sim.CrashSimDevice;
const ops = @import("ops.zig");
const subvol_ops = @import("subvol.zig");
const metrics = @import("metrics.zig");

test "DataSafety Invariant 1: PostSbSyncMode power-loss boundary, Open() restart barrier, and close() sync" {
    const alloc = std.testing.allocator;

    // 1. Case-insensitive CLI parsing & strict rejection of invalid values
    try std.testing.expectEqual(metrics.PostSbSyncMode.on_flush, try metrics.PostSbSyncMode.parse("on-flush"));
    try std.testing.expectEqual(metrics.PostSbSyncMode.on_flush, try metrics.PostSbSyncMode.parse("ON-FLUSH"));
    try std.testing.expectEqual(metrics.PostSbSyncMode.always, try metrics.PostSbSyncMode.parse("always"));
    try std.testing.expectEqual(metrics.PostSbSyncMode.always, try metrics.PostSbSyncMode.parse("ALWAYS"));
    try std.testing.expectError(error.InvalidPostSbSync, metrics.PostSbSyncMode.parse(""));
    try std.testing.expectError(error.InvalidPostSbSync, metrics.PostSbSyncMode.parse("never"));
    try std.testing.expectError(error.InvalidPostSbSync, metrics.PostSbSyncMode.parse("on_flush"));

    // 2. `on-flush` real power-loss & process-restart + Open() startup SyncAll barrier verification
    {
        var sim = try CrashSimDevice.init(alloc, 64 * 1024 * 1024, 512);
        defer sim.deinit();
        _ = try mkfs.format(alloc, &.{sim.device()}, .{
            .label = "pss-onflush",
            .free_space_tree = true,
            .csum_type = c.csum_type_crc32c,
        });
        sim.markCurrentDurable();
        sim.resetCounters();

        // Read-only Open() MUST NOT issue a write barrier sync.
        {
            const fs_ro = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{ .read_only = true });
            defer fs_ro.close();
            try std.testing.expectEqual(@as(u64, 0), sim.sync_calls.load(.monotonic));
        }

        // Writable Open() MUST issue an initial startup SyncAll barrier!
        const fs = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{
            .writeback = true,
            .async_writeback = false,
            .post_sb_sync = .on_flush,
        });
        errdefer fs.close();
        try std.testing.expectEqual(@as(u64, 1), sim.sync_calls.load(.monotonic));

        // Durable baseline: version-1 synced to durable media.
        try write_ops.writeFile(fs, "/a.bin", "version-1", 0o644);
        try write_ops.flush(fs, true);

        // Intermediate threshold commit in `on-flush`: pre_sb_sync runs, post_sb_sync is skipped!
        try write_ops.writeFile(fs, "/a.bin", "version-2-unsynced-sb", 0o644);
        try write_ops.flushWithTrigger(fs, false, .threshold);
        try std.testing.expectEqual(@as(u64, 1), fs.metrics.post_sb_sync_skipped.load(.monotonic));
        try std.testing.expect(fs.needsDiskSync());
        try std.testing.expect(sim.hasUnsyncedWrites());

        // Real power-loss snapshot RIGHT NOW: durable media MUST cleanly pass checkVolume with 0 errors
        // and still hold intact `version-1` (zero torn writes, zero lost prior generation)!
        {
            var dur_chk = try sim.verifyDurableImage(alloc, true);
            defer dur_chk.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 0), dur_chk.errors);

            var dur_mem = blockdev.MemoryDevice.init(sim.durable_buf, 512, true);
            const fs_dur = try fs_mod.FS.openWithOptions(alloc, dur_mem.device(), .{ .read_only = true });
            defer fs_dur.close();
            const got_dur = try fs_dur.readFile(alloc, "/a.bin");
            defer alloc.free(got_dur);
            try std.testing.expectEqualStrings("version-1", got_dur);
        }

        // Verify metrics.json exposes post_sb_sync, config.effective_vhdx_log, post_sb_sync_skipped, sb_gen tracking, and pending_pin_bytes!
        const snap_in = fs.buildMetricsSnapshotInput(0, null, null, null, 1024, 262_144, false, true);
        const json = try metrics.serializeMetricsSnapshotJson(alloc, snap_in);
        defer alloc.free(json);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"post_sb_sync\": \"on-flush\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"effective_vhdx_log\": false") != null);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"post_sb_sync_skipped\": 1") != null);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"last_written_sb_gen\":") != null);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"last_synced_sb_gen\":") != null);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"pending_pin_bytes\":") != null);

        var snap_with_log = snap_in;
        snap_with_log.config.effective_vhdx_log = true;
        const json_log = try metrics.serializeMetricsSnapshotJson(alloc, snap_with_log);
        defer alloc.free(json_log);
        try std.testing.expect(std.mem.indexOf(u8, json_log, "\"effective_vhdx_log\": true") != null);

        // FS.close() with dirty_files == 0 but needsDiskSync() == true MUST sync durable media!
        fs.close();
        try std.testing.expect(!sim.hasUnsyncedWrites());

        // Simulate sudden power loss right after close(): version-2 MUST survive intact!
        sim.simulatePowerLoss();
        var post_chk = try sim.verifyDurableImage(alloc, true);
        defer post_chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), post_chk.errors);

        const fs_re = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{ .read_only = true });
        defer fs_re.close();
        const got_v2 = try fs_re.readFile(alloc, "/a.bin");
        defer alloc.free(got_v2);
        try std.testing.expectEqualStrings("version-2-unsynced-sb", got_v2);
    }

    // 3. Process-restart (host OS page cache retains unsynced SB) -> writable Open() startup SyncAll promotes it
    //    to durable media BEFORE returning -> subsequent machine power loss preserves the data!
    {
        var sim = try CrashSimDevice.init(alloc, 64 * 1024 * 1024, 512);
        defer sim.deinit();
        _ = try mkfs.format(alloc, &.{sim.device()}, .{
            .label = "open-barrier",
            .free_space_tree = true,
            .csum_type = c.csum_type_crc32c,
        });
        sim.markCurrentDurable();

        const fs1 = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{
            .writeback = true,
            .async_writeback = false,
            .post_sb_sync = .on_flush,
        });
        try write_ops.writeFile(fs1, "/restart.txt", "cached-before-process-crash", 0o644);
        try write_ops.flushWithTrigger(fs1, false, .threshold);
        try std.testing.expect(sim.hasUnsyncedWrites());
        // Simulate abrupt process crash (skip graceful close sync, keeping volatile_buf intact like OS page cache).
        fs1.setForcedReadOnlyFmt("simulate process exit without final sync", .{});
        fs1.close();
        try std.testing.expect(sim.hasUnsyncedWrites());

        // New writable Open() MUST run startup SyncAll(), promoting cached SB to durable media!
        const fs2 = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{ .writeback = true });
        defer fs2.close();
        try std.testing.expect(!sim.hasUnsyncedWrites());

        // Machine power loss now: data promoted by Open() startup barrier MUST survive!
        sim.simulatePowerLoss();
        const got = try fs2.readFile(alloc, "/restart.txt");
        defer alloc.free(got);
        try std.testing.expectEqualStrings("cached-before-process-crash", got);
    }

    // 4. Default `always`: intermediate flushWithTrigger(false) & flushLockedWithTrigger(false) survive immediate power loss!
    {
        var sim = try CrashSimDevice.init(alloc, 64 * 1024 * 1024, 512);
        defer sim.deinit();
        _ = try mkfs.format(alloc, &.{sim.device()}, .{
            .label = "pss-always",
            .free_space_tree = true,
            .csum_type = c.csum_type_crc32c,
        });
        sim.markCurrentDurable();

        const fs = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{
            .writeback = true,
            .async_writeback = false,
        });
        defer fs.close();
        try std.testing.expectEqual(metrics.PostSbSyncMode.always, fs.post_sb_sync);

        // Decoupled path with do_sync=false -> MUST still persist immediately!
        try write_ops.writeFile(fs, "/b.bin", "always-durable-decoupled", 0o644);
        try write_ops.flushWithTrigger(fs, false, .threshold);
        try std.testing.expect(!sim.hasUnsyncedWrites());
        try std.testing.expect(!fs.needsDiskSync());
        {
            fs.lock.lockShared();
            defer fs.lock.unlockShared();
            try std.testing.expect(!fs.space.?.hasPinnedAwaitingSync());
        }

        // Legacy locked path with do_sync=false -> MUST also persist immediately!
        try write_ops.createFile(fs, "/c.bin", 0o644);
        {
            fs.lock.lockExclusive();
            defer fs.lock.unlockExclusive();
            try write_ops.flushLockedWithTrigger(fs, false, .staged_meta);
            try std.testing.expect(!fs.space.?.hasPinnedAwaitingSync());
        }
        try std.testing.expect(!sim.hasUnsyncedWrites());

        // Simulate instant power loss without calling flush(true): both /b.bin & /c.bin MUST survive with 0 errors!
        sim.simulatePowerLoss();
        var chk = try sim.verifyDurableImage(alloc, true);
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.errors);

        const snap_in = fs.buildMetricsSnapshotInput(0, null, null, null, 1024, 262_144, false, true);
        const json = try metrics.serializeMetricsSnapshotJson(alloc, snap_in);
        defer alloc.free(json);
        try std.testing.expect(std.mem.indexOf(u8, json, "\"post_sb_sync\": \"always\"") != null);
    }
}

test "DataSafety Invariant 2: forced-RO barrier, pre_sb_sync fault abort, and Check(repair) sync error propagation" {
    const alloc = std.testing.allocator;
    var sim = try CrashSimDevice.init(alloc, 128 * 1024 * 1024, 512);
    defer sim.deinit();
    _ = try mkfs.format(alloc, &.{sim.device()}, .{
        .label = "safety-inv2",
        .free_space_tree = true,
        .csum_type = c.csum_type_crc32c,
    });
    sim.markCurrentDurable();

    // 1. Pre-SB barrier fault injection: when pre_sb_sync fails, Superblock MUST NOT be written and
    //    durable media MUST remain 100% consistent at the prior committed generation!
    {
        const fs = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{
            .writeback = true,
            .async_writeback = false,
        });
        defer fs.close();

        try write_ops.writeFile(fs, "/durable.txt", "GOOD_V1", 0o644);
        try write_ops.flush(fs, true);

        const next_sync_idx = sim.sync_calls.load(.acquire) + 1;
        sim.fail_sync_on_call.store(next_sync_idx, .release);
        try write_ops.writeFile(fs, "/durable.txt", "ABORTED_V2", 0o644);
        try std.testing.expectError(blockdev.Error.IoFailed, write_ops.flush(fs, true));

        // Power loss right after failed pre_sb_sync: durable image MUST still be valid GOOD_V1!
        sim.simulatePowerLoss();
        var chk = try sim.verifyDurableImage(alloc, true);
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.errors);

        const fs_ro = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{ .read_only = true });
        defer fs_ro.close();
        const got = try fs_ro.readFile(alloc, "/durable.txt");
        defer alloc.free(got);
        try std.testing.expectEqualStrings("GOOD_V1", got);
    }

    // 2. Forced read-only MUST NEVER turn syncAllDevices() or syncAllDevicesBarrier() into a no-op success!
    {
        sim.resetCounters();
        const fs = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{ .writeback = true });
        defer fs.close();
        fs.setForcedReadOnlyFmt("simulated forced-ro", .{});
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.syncAllDevices());

        const before_bar = sim.sync_calls.load(.monotonic);
        try fs.syncAllDevicesBarrier();
        try std.testing.expectEqual(before_bar + 1, sim.sync_calls.load(.monotonic));
    }

    // 3. Check(repair) MUST propagate sync() failure and NEVER report corrupt SB repaired when sync fails!
    {
        @memset(sim.volatile_buf[c.superblock_offsets[1] .. c.superblock_offsets[1] + 64], 0xEE);
        sim.markCurrentDurable();
        sim.fail_sync_always.store(true, .release);
        try std.testing.expectError(blockdev.Error.IoFailed, check.checkVolume(alloc, &.{sim.device()}, .{ .repair = true }));

        // Power loss discards the unsynced SB repair; after clearing sync fault, repair + sync succeeds durably!
        sim.simulatePowerLoss();
        sim.fail_sync_always.store(false, .release);
        var rep = try check.checkVolume(alloc, &.{sim.device()}, .{ .repair = true });
        defer rep.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), rep.remaining);
        try std.testing.expect(rep.repaired >= 1);

        sim.simulatePowerLoss();
        var dur_ok = try sim.verifyDurableImage(alloc, true);
        defer dur_ok.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), dur_ok.errors);
    }

    // 4. Single valid superblock mirror startup baseline repair:
    //    Corrupt secondary mirror so only primary SB copy is valid -> writable Open() repairs mirrors +
    //    runs second barrier -> now tear/corrupt the ORIGINAL sole valid primary mirror + power loss ->
    //    volume MUST still reopen and pass full check_data from the repaired secondary mirror!
    {
        @memset(sim.volatile_buf[c.superblock_offsets[1] .. c.superblock_offsets[1] + c.superblock_size], 0xDD);
        sim.markCurrentDurable();
        sim.resetCounters();

        const fs_repaired = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{ .writeback = true });
        try std.testing.expect(sim.sync_calls.load(.monotonic) >= 2);
        try std.testing.expect(!sim.hasUnsyncedWrites());
        fs_repaired.close();

        // Tear the original lone valid primary superblock copy and simulate power loss!
        @memset(sim.volatile_buf[c.superblock_offsets[0] .. c.superblock_offsets[0] + c.superblock_size], 0xAA);
        sim.markCurrentDurable();
        sim.simulatePowerLoss();

        const fs_from_backup = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{ .read_only = true });
        defer fs_from_backup.close();
        const got = try fs_from_backup.readFile(alloc, "/durable.txt");
        defer alloc.free(got);
        try std.testing.expectEqualStrings("GOOD_V1", got);
    }

    // 5. Writable multi-device open MUST reject missing member devices (fail-closed with MissingDevice),
    //    while read-only mount remains permitted for degraded inspection!
    {
        var d0 = try CrashSimDevice.init(alloc, 64 * 1024 * 1024, 512);
        defer d0.deinit();
        var d1 = try CrashSimDevice.init(alloc, 64 * 1024 * 1024, 512);
        defer d1.deinit();
        _ = try mkfs.format(alloc, &.{ d0.device(), d1.device() }, .{
            .label = "multi-member-check",
            .free_space_tree = true,
            .csum_type = c.csum_type_crc32c,
            .data_profile = c.block_group_raid1,
            .metadata_profile = c.block_group_raid1,
        });
        d0.markCurrentDurable();
        d1.markCurrentDurable();

        try std.testing.expectError(
            fs_mod.FsError.MissingDevice,
            fs_mod.FS.openMulti(alloc, &.{d0.device()}, .{ .read_only = false }),
        );
        try std.testing.expectError(
            fs_mod.FsError.MissingDevice,
            fs_mod.FS.openMulti(alloc, &.{d0.device()}, .{ .read_only = true }),
        );
        const ro_degraded = try fs_mod.FS.openMulti(alloc, &.{d0.device()}, .{ .read_only = true, .degraded = true });
        ro_degraded.close();
    }
}

test "DataSafety Invariant 3: cross-BG pin preservation, gen retirement, immediate zeroing TRIM, and two-phase Balance" {
    const alloc = std.testing.allocator;
    var sim = try CrashSimDevice.init(alloc, 128 * 1024 * 1024, 512);
    defer sim.deinit();
    _ = try mkfs.format(alloc, &.{sim.device()}, .{
        .label = "safety-inv3",
        .free_space_tree = true,
        .csum_type = c.csum_type_crc32c,
    });
    sim.markCurrentDurable();

    const fs = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{
        .writeback = true,
        .async_writeback = false,
        .post_sb_sync = .on_flush,
    });
    defer fs.close();

    // 1. Pre-publish rollback preserves pinned_awaiting_sync across allocator invalidation, cross-BG spans split
    //    into every intersecting BG, unmapped spans fail closed, and generation retirement only drops <= synced_gen.
    try write_ops.writeFile(fs, "/pin.bin", "first-version-payload", 0o644);
    try write_ops.flush(fs, true);
    try write_ops.writeFile(fs, "/pin.bin", "second-version-payload-replaced", 0o644);
    try write_ops.flush(fs, false);

    {
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        const sp1 = try fs.ensureSpaceAllocatorLocked();
        try std.testing.expect(sp1.hasPinnedAwaitingSync());

        fs.invalidateSpaceAllocatorLocked();
        try std.testing.expect(fs.retained_pinned_awaiting_sync.items.len > 0);

        const sp2 = try fs.ensureSpaceAllocatorLocked();
        try std.testing.expect(sp2.hasPinnedAwaitingSync());

        try std.testing.expect(sp2.groups.items.len >= 2);
        const bg0 = sp2.groups.items[0];
        const bg1 = sp2.groups.items[1];
        if (bg0.item.start + bg0.item.length == bg1.item.start) {
            try sp2.importPinnedAwaitingSync(&.{.{
                .start = bg0.item.start + bg0.item.length - 4096,
                .end = bg1.item.start + 8192,
                .gen = 42,
            }});
            try std.testing.expect(bg0.pinned_awaiting_sync.items.len >= 1);
            try std.testing.expect(bg1.pinned_awaiting_sync.items.len >= 1);
            sp2.retirePinnedUpToGen(41);
            try std.testing.expect(sp2.hasPinnedAwaitingSync());
            sp2.retirePinnedUpToGen(42);
        }

        // Unmapped span MUST fail closed with PinRestoreIncomplete!
        try std.testing.expectError(error.PinRestoreIncomplete, sp2.importPinnedAwaitingSync(&.{
            .{ .start = 0xFFFF_0000_0000, .end = 0xFFFF_0000_4000, .gen = 1 },
        }));

        // discardableFreeSpaceIntervals MUST strictly exclude pinned & pinned_awaiting_sync!
        const test_bg = sp2.groups.items[sp2.groups.items.len - 1];
        const pin_start = test_bg.item.start + 4096;
        const pin_end = pin_start + 8192;
        try alloc_mod.insertPinnedSpan(alloc, &test_bg.pinned_awaiting_sync, .{
            .start = pin_start,
            .end = pin_end,
            .gen = 99,
        });
        const disc_ivs = try alloc_mod.discardableFreeSpaceIntervals(alloc, test_bg, &.{});
        defer alloc.free(disc_ivs);
        for (disc_ivs) |iv| {
            try std.testing.expect(iv.end <= pin_start or iv.start >= pin_end);
        }

        // removeEmptyBlockGroupTx MUST refuse to remove a BG that still has pinned spans!
        const test_bg_start = test_bg.item.start;
        const test_bg_len = test_bg.item.length;
        const saved_used = test_bg.item.used;
        test_bg.item.used = 0;
        {
            const tx_chk = try tx_mod.Tx.begin(fs);
            defer tx_chk.deinit();
            try std.testing.expectError(fs_mod.FsError.Unsupported, tx_chk.removeEmptyBlockGroupTx(test_bg_start, test_bg_len));
        }
        const sp_clean = try fs.ensureSpaceAllocatorLocked();
        const rebuilt_bg = sp_clean.findBg(test_bg_start);
        try std.testing.expect(rebuilt_bg != null);
        rebuilt_bg.?.item.used = saved_used;
        try fs.syncAllDevices();

        // Fail-closed guard: during an in-flight decoupled commit (`in_flight_commit_active == true`),
        // unmappable retained pins MUST NEVER trigger a sync/retirement using provisional sb.generation!
        {
            var sim_fail = try CrashSimDevice.init(alloc, 64 * 1024 * 1024, 512);
            defer sim_fail.deinit();
            _ = try mkfs.format(alloc, &.{sim_fail.device()}, .{
                .label = "pin-inflight",
                .free_space_tree = true,
                .csum_type = c.csum_type_crc32c,
            });
            sim_fail.markCurrentDurable();
            const fs_if = try fs_mod.FS.openWithOptions(alloc, sim_fail.device(), .{ .writeback = true });
            defer fs_if.close();

            fs_if.lock.lockExclusive();
            defer fs_if.lock.unlockExclusive();
            fs_if.invalidateSpaceAllocatorLocked();
            try fs_if.retained_pinned_awaiting_sync.append(alloc, .{
                .start = 0xFFFF_0000_0000,
                .end = 0xFFFF_0000_4000,
                .gen = fs_if.sb.generation + 5,
            });
            fs_if.in_flight_commit_active.store(true, .release);
            const syncs_before = sim_fail.sync_calls.load(.monotonic);
            try std.testing.expectError(error.PinRestoreIncomplete, fs_if.ensureSpaceAllocatorLocked());
            fs_if.in_flight_commit_active.store(false, .release);
            try std.testing.expectEqual(syncs_before, sim_fail.sync_calls.load(.monotonic));
            try std.testing.expect(fs_if.isReadOnlyForcedAtomic());
            try std.testing.expectEqual(@as(usize, 1), fs_if.retained_pinned_awaiting_sync.items.len);
        }
    }

    // 2. Real immediate-zeroing TRIM (ops.discard) + two-phase Balance followed by sudden power loss!
    const payload = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(payload);
    for (payload, 0..) |*b, idx| b.* = @truncate(idx *% 37 +% 13);
    try write_ops.writeFile(fs, "/keep.bin", payload, 0o644);
    try write_ops.writeFile(fs, "/temp.bin", payload, 0o644);
    try write_ops.flush(fs, false);
    try write_ops.remove(fs, "/temp.bin");
    try write_ops.flush(fs, false);

    const drep = try ops.discard(fs);
    try std.testing.expect(drep.bytes_discarded > 0);
    _ = try ops.balance(fs, .{ .data_usage_max_pct = 100 });

    // Sudden power loss right after discard + balance: durable image MUST pass full check_data with 0 errors!
    sim.simulatePowerLoss();
    var chk = try sim.verifyDurableImage(alloc, true);
    defer chk.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), chk.errors);

    const got = try fs.readFile(alloc, "/keep.bin");
    defer alloc.free(got);
    try std.testing.expectEqualSlices(u8, payload, got);
}

test "DataSafety Invariant 4: concurrent RO subvol admission gate, ctime ordering, and VHDX journal/differencing safety" {
    const alloc = std.testing.allocator;
    var sim = try CrashSimDevice.init(alloc, 64 * 1024 * 1024, 512);
    defer sim.deinit();
    _ = try mkfs.format(alloc, &.{sim.device()}, .{
        .label = "safety-inv4",
        .free_space_tree = true,
        .csum_type = c.csum_type_crc32c,
    });
    sim.markCurrentDurable();

    const fs = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{
        .writeback = true,
        .async_writeback = false,
    });
    defer fs.close();

    // 1. Concurrent writers racing against setSubvolumeReadOnly(..., true) MUST never slip a dirty mutation
    //    past the drain or latch a global sticky_write_err!
    _ = try subvol_ops.createSubvolume(fs, "/sv_race");
    const st = try write_ops.createFileReturningStat(fs, "/sv_race/f.txt", 0o644);
    _ = try write_ops.writeAtByInoExt(fs, st.subvol_id, st.ino, "init", 0, false, false);

    var stop_flag: std.atomic.Value(bool) = .init(false);
    var unexpected_err: std.atomic.Value(bool) = .init(false);
    const WriterCtx = struct {
        fs: *fs_mod.FS,
        sv: u64,
        ino: u64,
        stop: *std.atomic.Value(bool),
        bad: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            var iter: usize = 0;
            while (!ctx.stop.load(.acquire) and iter < 400) : (iter += 1) {
                _ = write_ops.writeAtByInoExt(ctx.fs, ctx.sv, ctx.ino, "race", 0, false, false) catch |err| {
                    if (err != fs_mod.FsError.ReadOnlyFs) ctx.bad.store(true, .release);
                    break;
                };
                _ = write_ops.truncateByIno(ctx.fs, ctx.sv, ctx.ino, 4, true) catch |err| {
                    if (err != fs_mod.FsError.ReadOnlyFs) ctx.bad.store(true, .release);
                    break;
                };
            }
        }
    };
    const wth = try std.Thread.spawn(.{}, WriterCtx.run, .{WriterCtx{
        .fs = fs,
        .sv = st.subvol_id,
        .ino = st.ino,
        .stop = &stop_flag,
        .bad = &unexpected_err,
    }});
    try subvol_ops.setSubvolumeReadOnly(fs, "/sv_race", true);
    stop_flag.store(true, .release);
    wth.join();

    try std.testing.expect(!unexpected_err.load(.acquire));
    try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, write_ops.writeAtByInoExt(fs, st.subvol_id, st.ino, "after-ro", 0, false, false));
    try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, write_ops.truncateByIno(fs, st.subvol_id, st.ino, 0, false));
    try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, write_ops.setBasicByIno(fs, st.subvol_id, st.ino, null, null, null, 0o600));
    try write_ops.flush(fs, true);
    try std.testing.expect(fs.hasStickyErrorAtomic() == null);

    // 1b. Mounting a healthy read-only subvolume (policy RO, no write error) MUST allow clean unmount
    //     (`flushAndSyncForClose()` succeeds with exit 0!), whereas write-failure forced-RO still errors!
    {
        const fs_ro_sv = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{ .writeback = true });
        defer fs_ro_sv.close();
        _ = try fs_ro_sv.setMountSubvol("/sv_race");
        try std.testing.expect(fs_ro_sv.isReadOnly());
        try std.testing.expect(fs_ro_sv.hasStickyErrorAtomic() == null);
        try fs_ro_sv.flushAndSyncForClose();

        fs_ro_sv.setForcedReadOnlyFmt("simulated write failure forced-ro", .{});
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs_ro_sv.flushAndSyncForClose());
    }

    // 2. ctime ordering: earlier buffered auto-write MUST NOT overwrite a later in-place xattr ctime on stat or flush,
    //    WHEREAS an explicit older ctime requested via setBasicByIno MUST be preserved across flush!
    const st2 = try write_ops.createFileReturningStat(fs, "/ctime_ord.txt", 0o644);
    _ = try write_ops.writeAtByInoExt(fs, st2.subvol_id, st2.ino, "data", 0, false, false);
    {
        fs.wb_lock.lockExclusive();
        defer fs.wb_lock.unlockExclusive();
        if (fs.dirty_files.getPtr(.{ .subvol_id = st2.subvol_id, .ino = st2.ino })) |df| {
            df.ctime = .{ .sec = 1_600_000_000, .nsec = 0 };
            df.ctime_explicit = false;
        }
    }
    try write_ops.setXattrByIno(fs, st2.subvol_id, st2.ino, "user.k", "v");
    const st_after_xattr = try fs.statByIno(st2.subvol_id, st2.ino, false);
    try std.testing.expect(st_after_xattr.ctime.sec > 1_600_000_000);

    try write_ops.flush(fs, true);
    const st_after_flush = try fs.statByIno(st2.subvol_id, st2.ino, false);
    try std.testing.expectEqual(st_after_xattr.ctime.sec, st_after_flush.ctime.sec);

    // Explicit older ctime via setBasicByIno MUST survive flush(true) even though live inode ctime is newer!
    const st3 = try write_ops.createFileReturningStat(fs, "/ctime_explicit.txt", 0o644);
    _ = try write_ops.writeAtByInoExt(fs, st3.subvol_id, st3.ino, "payload", 0, false, false);
    const explicit_old_ct: ondisk.Timespec = .{ .sec = 1_550_000_000, .nsec = 42 };
    const st_set = try write_ops.setBasicByIno(fs, st3.subvol_id, st3.ino, null, null, explicit_old_ct, null);
    try std.testing.expectEqual(explicit_old_ct.sec, st_set.ctime.sec);
    try std.testing.expectEqual(explicit_old_ct.nsec, st_set.ctime.nsec);
    try write_ops.flush(fs, true);
    const st3_flushed = try fs.statByIno(st3.subvol_id, st3.ino, false);
    try std.testing.expectEqual(explicit_old_ct.sec, st3_flushed.ctime.sec);
    try std.testing.expectEqual(explicit_old_ct.nsec, st3_flushed.ctime.nsec);

    var chk = try sim.verifyDurableImage(alloc, true);
    defer chk.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), chk.errors);

    // 3. Windows VHDX: differencing write ordering, compactWithOptions (journaled default + opt-out), and fail-closed
    //    rejection when journal is explicitly requested on a VHDX with no usable log region!
    if (comptime builtin.os.tag == .windows) {
        const parent_path = "parity_vhdx_inv4_parent.vhdx";
        const child_path = "parity_vhdx_inv4_child.avhdx";
        defer std.Io.Dir.cwd().deleteFile(std.testing.io, child_path) catch {};
        defer std.Io.Dir.cwd().deleteFile(std.testing.io, parent_path) catch {};

        vhdx.create(alloc, parent_path, 64 * 1024 * 1024, false, true) catch |err| switch (err) {
            vhdx.VhdxError.VirtDiskLoadFailed => return,
            else => return err,
        };
        _ = try vhdx.compactWithOptions(alloc, parent_path, .{ .enable_log_journal = true });
        _ = try vhdx.compactWithOptions(alloc, parent_path, .{ .enable_log_journal = false });

        // Differencing VHDX child write (exercises payload flush -> bitmap flush -> BAT order) & reopen readback.
        try vhdx.createDifferencing(alloc, parent_path, child_path, true);
        {
            var cdev = try vhdx.VhdxDevice.openWithOptions(alloc, child_path, false, .{ .enable_log_journal = false });
            defer cdev.close();
            var wbuf: [4096]u8 = @splat(0x5A);
            _ = try cdev.device().writeAt(&wbuf, 0x20000);
            try cdev.device().sync();
        }
        {
            var cdev2 = try vhdx.VhdxDevice.openWithOptions(alloc, child_path, true, .{});
            defer cdev2.close();
            var rbuf: [4096]u8 = undefined;
            _ = try cdev2.device().readAt(&rbuf, 0x20000);
            try std.testing.expectEqual(@as(u8, 0x5A), rbuf[0]);
            try std.testing.expectEqual(@as(u8, 0x5A), rbuf[4095]);
        }

        // Zero LogLength in parent VHDX headers & recompute CRC -> requesting journal MUST fail closed!
        {
            var file = try std.Io.Dir.cwd().openFile(std.testing.io, parent_path, .{ .mode = .read_write });
            defer file.close(std.testing.io);
            const hdr_offs = [_]u64{ 0x10000, 0x20000 };
            var hdr_buf: [4096]u8 = undefined;
            for (hdr_offs) |off| {
                const n = try file.readPositionalAll(std.testing.io, &hdr_buf, off);
                try std.testing.expectEqual(@as(usize, 4096), n);
                std.mem.writeInt(u32, hdr_buf[0x44..0x48], 0, .little);
                std.mem.writeInt(u32, hdr_buf[4..8], 0, .little);
                const crc = std.hash.crc.@"CRC-32/ISCSI".hash(&hdr_buf);
                std.mem.writeInt(u32, hdr_buf[4..8], crc, .little);
                try file.writePositionalAll(std.testing.io, &hdr_buf, off);
            }
        }
        try std.testing.expectError(blockdev.Error.IoFailed, vhdx.VhdxDevice.openWithOptions(alloc, parent_path, false, .{ .enable_log_journal = true }));
        try std.testing.expectError(vhdx.VhdxError.IoFailed, vhdx.compactWithOptions(alloc, parent_path, .{ .enable_log_journal = true }));
        var opt_out = try vhdx.VhdxDevice.openWithOptions(alloc, parent_path, false, .{ .enable_log_journal = false });
        opt_out.close();
    }
}

test "Tx CommitState lifecycle: commitLocked/commitDecoupled state transitions and pre-publish rollback" {
    const alloc = std.testing.allocator;
    var sim = try CrashSimDevice.init(alloc, 64 * 1024 * 1024, 512);
    defer sim.deinit();
    _ = try mkfs.format(alloc, &.{sim.device()}, .{
        .label = "tx-lifecycle",
        .free_space_tree = true,
        .csum_type = c.csum_type_crc32c,
    });
    sim.markCurrentDurable();

    const fs = try fs_mod.FS.openWithOptions(alloc, sim.device(), .{
        .writeback = true,
        .async_writeback = false,
        .post_sb_sync = .on_flush,
    });
    defer fs.close();

    // 1. commitLocked(.flush_policy) under on-flush transitions to .written_unsynced (published, needsDiskSync).
    {
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        const t = try tx_mod.Tx.begin(fs);
        defer t.deinit();
        try std.testing.expectEqual(tx_mod.CommitState.uncommitted, t.commit_state);
        try t.commitLocked(.flush_policy);
        try std.testing.expectEqual(tx_mod.CommitState.written_unsynced, t.commit_state);
        try std.testing.expect(t.commit_state.isPublished());
    }
    try std.testing.expect(fs.needsDiskSync());

    // 2. commitLocked(.durable) transitions to .committed and clears needsDiskSync.
    {
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        const t = try tx_mod.Tx.begin(fs);
        defer t.deinit();
        try t.commitLocked(.durable);
        try std.testing.expectEqual(tx_mod.CommitState.committed, t.commit_state);
    }
    try std.testing.expect(!fs.needsDiskSync());

    // 3. commitDecoupled(.durable) normal publish + pre-SB fault clean rollback to .uncommitted (zero leaks).
    {
        fs.commit_lock.lockExclusive();
        defer fs.commit_lock.unlockExclusive();
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        const t = try tx_mod.Tx.begin(fs);
        defer t.deinit();
        try t.commitDecoupled(.durable);
        try std.testing.expectEqual(tx_mod.CommitState.committed, t.commit_state);
        try std.testing.expect(!fs.has_in_flight_nodes_atomic.load(.acquire));
    }

    {
        const pre_gen = fs.superblock().generation;
        const fail_call = sim.sync_calls.load(.acquire) + 1;
        sim.fail_sync_on_call.store(fail_call, .release);

        fs.commit_lock.lockExclusive();
        defer fs.commit_lock.unlockExclusive();
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        const t = try tx_mod.Tx.begin(fs);
        defer t.deinit();
        try std.testing.expectError(blockdev.Error.IoFailed, t.commitDecoupled(.durable));
        try std.testing.expectEqual(tx_mod.CommitState.uncommitted, t.commit_state);
        try std.testing.expect(!t.commit_state.isPublished());
        try std.testing.expectEqual(pre_gen, fs.sb.generation);
        try std.testing.expect(!fs.has_in_flight_nodes_atomic.load(.acquire));
    }

    // 4. Staged acknowledged metadata MUST remain visible under forced-RO when decoupled pre-SB sync fails!
    {
        try write_ops.createFile(fs, "/acked_staged.txt", 0o644);
        const fail_call = sim.sync_calls.load(.acquire) + 1;
        sim.fail_sync_on_call.store(fail_call, .release);

        try std.testing.expectError(blockdev.Error.IoFailed, write_ops.flush(fs, true));
        try std.testing.expect(fs.isReadOnlyForcedAtomic());
        var st = try fs.stat(alloc, "/acked_staged.txt");
        st.deinit(alloc);
    }
}
