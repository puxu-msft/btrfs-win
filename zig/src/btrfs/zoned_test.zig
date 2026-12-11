const std = @import("std");
const blockdev = @import("../blockdev.zig");
const zd_mod = @import("../zoned_dev.zig");
const c = @import("constants.zig");
const fs_mod = @import("fs.zig");
const mkfs = @import("mkfs.zig");
const write_ops = @import("write.zig");
const subvol_ops = @import("subvol.zig");
const ops = @import("ops.zig");
const verity = @import("verity.zig");
const sendrecv = @import("sendrecv.zig");
const check = @import("check.zig");
const metrics_mod = @import("metrics.zig");
const zoned = @import("zoned.zig");

test "Zoned Btrfs full SWR and mixed Conv+SWR full lifecycle" {
    const allocator = std.testing.allocator;
    const conv_cases = [_]u32{ 0, 2 };
    for (conv_cases) |conv_zones| {
        const emu = try zd_mod.EmulatedZonedDevice.createMemory(allocator, 16 * 8 * 1024 * 1024, .{
            .model = .host_managed,
            .zone_size = 8 * 1024 * 1024,
            .sector_size = 4096,
            .conv_zones = conv_zones,
            .max_open_zones = 4,
        });
        defer emu.destroy();

        var mopts = mkfs.defaultMkfsOptions();
        mopts.label = "zig-zoned";
        mopts.simple_quota = true;
        const mrep = try mkfs.format(allocator, &.{emu.device()}, mopts);
        try std.testing.expect((mrep.incompat_flags & c.incompat_zoned) != 0);

        // Plain MemoryDevice without ZonedVTable must fail to open an INCOMPAT_ZONED image!
        var plain_mem = blockdev.MemoryDevice.init(emu.backing.mem.buf, 4096, true);
        if (fs_mod.FS.open(allocator, plain_mem.device())) |bad_fs| {
            bad_fs.close();
            return error.TestExpectedError;
        } else |_| {}

        const fs = try fs_mod.FS.openWithOptions(allocator, emu.device(), .{
            .compress = c.compress_zstd,
        });
        defer fs.close();
        try std.testing.expect(fs.is_zoned);
        try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), fs.zone_size);

        try write_ops.writeFile(fs, "/test.txt", "hello zig zoned", 0o644);
        // NOCOW must be rejected on zoned FS!
        try std.testing.expectError(fs_mod.FsError.Unsupported, write_ops.chattr(fs, "/test.txt", "+C"));
        var nocow_buf: [8192]u8 = @splat('N');
        try std.testing.expectError(
            fs_mod.FsError.Unsupported,
            write_ops.writeFileWithOptions(fs, "/nocow.bin", &nocow_buf, 0o644, .{ .nocow = true }),
        );

        const pattern = "ZIG-ZONED-HM-SMR-BTRFS-ZSTD-0123456789\n";
        const comp_data = try allocator.alloc(u8, pattern.len * 1024);
        defer allocator.free(comp_data);
        for (0..1024) |i| @memcpy(comp_data[i * pattern.len .. (i + 1) * pattern.len], pattern);

        try write_ops.writeFile(fs, "/comp.bin", comp_data, 0o644);
        try subvol_ops.cloneFile(fs, "/comp.bin", "/comp_ref.bin");
        _ = try subvol_ops.createSubvolume(fs, "/sv1");
        try write_ops.writeFile(fs, "/sv1/inside.bin", comp_data[0..16384], 0o644);
        _ = try subvol_ops.createSnapshot(fs, "/sv1", "/sv1_ro", true);

        // Send/Receive round-trip
        var send_w: std.Io.Writer.Allocating = .init(allocator);
        defer send_w.deinit();
        try sendrecv.send(fs, "/sv1_ro", &send_w.writer, .{});
        try write_ops.mkdir(fs, "/recv", 0o755);
        var recv_r = std.Io.Reader.fixed(send_w.written());
        var recv_rep = try sendrecv.receive(fs, "/recv", &recv_r);
        recv_rep.deinit(allocator);

        // fs-verity
        _ = try verity.enableVerity(fs, "/comp.bin");
        try write_ops.flush(fs, true);

        // Verify DUP chunks use 2 distinct zones
        for (fs.chunks.chunks.items) |ch| {
            if ((ch.chunk_type & c.block_group_dup) != 0) {
                try std.testing.expectEqual(@as(usize, 2), ch.stripes.len);
                try std.testing.expect(ch.stripes[0].offset != ch.stripes[1].offset);
            }
        }

        // Verify metrics JSON includes zoned section
        const snap_in = fs.buildMetricsSnapshotInput(0, null, null, null, 0, 0, false, true);
        const mj = try metrics_mod.serializeMetricsSnapshotJson(allocator, snap_in);
        defer allocator.free(mj);
        try std.testing.expect(std.mem.indexOf(u8, mj, "\"zoned\":") != null);
        try std.testing.expect(std.mem.indexOf(u8, mj, "\"enabled\": true") != null);
        try std.testing.expect(std.mem.indexOf(u8, mj, "\"zoned_wp_errors\": 0") != null);

        const got = try fs.readFile(allocator, "/comp.bin");
        defer allocator.free(got);
        try std.testing.expectEqualSlices(u8, comp_data, got);

        const got_ref = try fs.readFile(allocator, "/comp_ref.bin");
        defer allocator.free(got_ref);
        try std.testing.expectEqualSlices(u8, comp_data, got_ref);

        const got_recv = try fs.readFile(allocator, "/recv/sv1_ro/inside.bin");
        defer allocator.free(got_recv);
        try std.testing.expectEqualSlices(u8, comp_data[0..16384], got_recv);

        var chk = try check.checkVolume(allocator, &.{emu.device()}, .{ .check_data = true });
        defer chk.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), chk.errors);
    }
}

test "Zoned Btrfs ResetZone reclaim over 2x total capacity" {
    const allocator = std.testing.allocator;
    const zone_size: u64 = 4 * 1024 * 1024;
    const total_bytes: u64 = 16 * zone_size; // 64 MiB

    const emu = try zd_mod.EmulatedZonedDevice.createMemory(allocator, total_bytes, .{
        .model = .host_managed,
        .zone_size = zone_size,
        .sector_size = 4096,
        .conv_zones = 0,
        .max_open_zones = 8,
    });
    defer emu.destroy();

    _ = try mkfs.format(allocator, &.{emu.device()}, mkfs.defaultMkfsOptions());
    const fs = try fs_mod.FS.open(allocator, emu.device());
    defer fs.close();

    const payload = try allocator.alloc(u8, 2 * 1024 * 1024);
    defer allocator.free(payload);

    var total_written: u64 = 0;
    var name_buf: [64]u8 = undefined;
    for (0..9) |round| {
        for (payload, 0..) |*b, idx| {
            b.* = @truncate((idx * 31 + round * 17 + (idx >> 8)) & 0xFF);
        }
        for (0..8) |f| {
            const name = try std.fmt.bufPrint(&name_buf, "/r{d}_f{d}.bin", .{ round, f });
            try write_ops.writeFile(fs, name, payload, 0o644);
            total_written += payload.len;
        }
        try write_ops.flush(fs, true);

        for (0..4) |f| {
            const name = try std.fmt.bufPrint(&name_buf, "/r{d}_f{d}.bin", .{ round, f });
            try write_ops.remove(fs, name);
        }
        try write_ops.flush(fs, true);
        _ = try ops.balance(fs, .{ .data_usage_max_pct = 100 });

        for (4..8) |f| {
            const name = try std.fmt.bufPrint(&name_buf, "/r{d}_f{d}.bin", .{ round, f });
            const got = try fs.readFile(allocator, name);
            defer allocator.free(got);
            try std.testing.expectEqualSlices(u8, payload, got);
            try write_ops.remove(fs, name);
        }
        try write_ops.flush(fs, true);
    }

    try std.testing.expect(total_written > 2 * total_bytes);
    try std.testing.expect(fs.metrics.zoned_resets.load(.monotonic) >= 10);
    try std.testing.expectEqual(@as(u64, 0), fs.metrics.zoned_wp_errors.load(.monotonic));

    var chk = try check.checkVolume(allocator, &.{emu.device()}, .{ .check_data = true });
    defer chk.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), chk.errors);
}

test "Zoned Btrfs dual-zone superblock circular log switch and wrap ResetZone" {
    const allocator = std.testing.allocator;
    const zone_size: u64 = 4 * 1024 * 1024;
    const slots_per_z: u64 = zone_size / c.superblock_size;

    const emu = try zd_mod.EmulatedZonedDevice.createMemory(allocator, 12 * zone_size, .{
        .model = .host_managed,
        .zone_size = zone_size,
        .sector_size = 4096,
        .conv_zones = 0,
        .max_open_zones = 8,
    });
    defer emu.destroy();

    _ = try mkfs.format(allocator, &.{emu.device()}, mkfs.defaultMkfsOptions());
    var want_gen: u64 = 0;
    {
        const fs = try fs_mod.FS.open(allocator, emu.device());
        defer fs.close();

        try write_ops.writeFile(fs, "/anchor.txt", "zig-dual-zone-sb-wrap", 0o644);
        try write_ops.flush(fs, true);

        var sb = fs.superblock();
        const z01_a = try emu.device().reportZones(allocator, 0, 2);
        const z0_used = (z01_a[0].write_pointer - z01_a[0].start) / c.superblock_size;
        allocator.free(z01_a);
        var s = z0_used;
        while (s < slots_per_z - 2) : (s += 1) {
            try zoned.writeSuperblock(allocator, emu.device(), sb, &fs.metrics, null);
        }
        var nb: [32]u8 = undefined;
        for (0..3) |k| {
            const p = try std.fmt.bufPrint(&nb, "/sw_{d}.txt", .{k});
            try write_ops.writeFile(fs, p, "switch", 0o644);
            try write_ops.flush(fs, true);
        }
        const z01_b = try emu.device().reportZones(allocator, 0, 2);
        defer allocator.free(z01_b);
        try std.testing.expectEqual(zd_mod.ZoneCondition.full, z01_b[0].condition);
        try std.testing.expectEqual(zd_mod.ZoneCondition.implicit_open, z01_b[1].condition);

        sb = fs.superblock();
        const z1_used = (z01_b[1].write_pointer - z01_b[1].start) / c.superblock_size;
        s = z1_used;
        while (s < slots_per_z - 2) : (s += 1) {
            try zoned.writeSuperblock(allocator, emu.device(), sb, &fs.metrics, null);
        }
        const resets_before = fs.metrics.zoned_resets.load(.monotonic);
        for (0..4) |k| {
            const p = try std.fmt.bufPrint(&nb, "/wrap_{d}.txt", .{k});
            try write_ops.writeFile(fs, p, "wrapped", 0o644);
            try write_ops.flush(fs, true);
        }
        want_gen = fs.superblock().generation;
        try std.testing.expect(fs.metrics.zoned_resets.load(.monotonic) > resets_before);
    }

    const z_after = try emu.device().reportZones(allocator, 0, 2);
    defer allocator.free(z_after);
    try std.testing.expectEqual(zd_mod.ZoneCondition.implicit_open, z_after[0].condition);
    try std.testing.expectEqual(zd_mod.ZoneCondition.full, z_after[1].condition);

    const fs2 = try fs_mod.FS.open(allocator, emu.device());
    defer fs2.close();
    try std.testing.expectEqual(want_gen, fs2.superblock().generation);
    const got = try fs2.readFile(allocator, "/anchor.txt");
    defer allocator.free(got);
    try std.testing.expectEqualStrings("zig-dual-zone-sb-wrap", got);

    var chk = try check.checkVolume(allocator, &.{emu.device()}, .{ .check_data = true });
    defer chk.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), chk.errors);
}

test "Zoned Btrfs scrub -repair via COW zone relocation and profile rejections" {
    const allocator = std.testing.allocator;
    const zone_size: u64 = 4 * 1024 * 1024;
    const emu = try zd_mod.EmulatedZonedDevice.createMemory(allocator, 16 * zone_size, .{
        .model = .host_managed,
        .zone_size = zone_size,
        .sector_size = 4096,
        .conv_zones = 0,
        .max_open_zones = 8,
    });
    defer emu.destroy();

    // 1. Mixed-bg rejected on zoned
    var mopts = mkfs.defaultMkfsOptions();
    mopts.mixed_bg = true;
    try std.testing.expectError(mkfs.MkfsError.InvalidFeature, mkfs.format(allocator, &.{emu.device()}, mopts));

    // 2. DATA|DUP without RST rejected
    var dopts = mkfs.defaultMkfsOptions();
    dopts.data_profile = c.block_group_dup;
    try std.testing.expectError(mkfs.MkfsError.InvalidProfile, mkfs.format(allocator, &.{emu.device()}, dopts));

    // 3. Standard zoned format + scrub -repair on tampered METADATA|DUP SWR copy
    _ = try mkfs.format(allocator, &.{emu.device()}, mkfs.defaultMkfsOptions());
    var corrupt_phys: u64 = 0;
    {
        const fs = try fs_mod.FS.open(allocator, emu.device());
        defer fs.close();
        try write_ops.writeFile(fs, "/important.txt", "zig-scrub-hmsmr", 0o644);
        try write_ops.flush(fs, true);
        const seg = try fs.chunks.mapSegment(fs.sb.root, fs.sb.nodesize);
        try std.testing.expectEqual(@as(usize, 2), seg.count);
        corrupt_phys = seg.copies[1].offset;
    }
    // Tamper directly in backing memory (simulating silent media bitflip)
    emu.backing.mem.buf[@intCast(corrupt_phys + 128)] ^= 0xFF;

    const fs2 = try fs_mod.FS.open(allocator, emu.device());
    defer fs2.close();
    const srep = try ops.scrub(fs2, true);
    try std.testing.expect(srep.corrupt_mirrors >= 1);
    try std.testing.expectEqual(srep.corrupt_mirrors, srep.repaired_mirrors);
    try std.testing.expectEqual(@as(usize, 0), srep.unrepairable_errors);
    try std.testing.expectEqual(@as(u64, 0), fs2.metrics.zoned_wp_errors.load(.monotonic));

    const srep2 = try ops.scrub(fs2, false);
    try std.testing.expectEqual(@as(usize, 0), srep2.corrupt_mirrors);
    var chk = try check.checkVolume(allocator, &.{emu.device()}, .{ .check_data = true });
    defer chk.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), chk.errors);
    const got = try fs2.readFile(allocator, "/important.txt");
    defer allocator.free(got);
    try std.testing.expectEqualStrings("zig-scrub-hmsmr", got);
}
