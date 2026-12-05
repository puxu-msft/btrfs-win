const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const vhdx = @import("../vhdx.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const mkfs = @import("mkfs.zig");
const wsl_test_util = @import("wsl_test_util.zig");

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

fn winToWslPathAlloc(allocator: std.mem.Allocator, win_path_in: []const u8) ![]u8 {
    var p = win_path_in;
    if (std.mem.startsWith(u8, p, "\\\\?\\")) p = p[4..];
    if (p.len >= 2 and p[1] == ':') {
        const drive = std.ascii.toLower(p[0]);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "/mnt/");
        try out.append(allocator, drive);
        for (p[2..]) |ch| {
            try out.append(allocator, if (ch == '\\') '/' else ch);
        }
        return out.toOwnedSlice(allocator);
    }
    return allocator.dupe(u8, p);
}

fn runWslBash(allocator: std.mem.Allocator, io: std.Io, tag: []const u8, script: []const u8) ![]u8 {
    try wsl_test_util.requireWslBtrfs(allocator, io);
    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-mkfs");
    const rel_sh = try std.fmt.allocPrint(allocator, "..\\tmp\\zig-mkfs\\_oracle_{s}.sh", .{tag});
    defer allocator.free(rel_sh);
    defer std.Io.Dir.cwd().deleteFile(io, rel_sh) catch {};

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = rel_sh, .data = script });
    const abs_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_sh, allocator);
    defer allocator.free(abs_raw);
    const wsl_sh = try winToWslPathAlloc(allocator, abs_raw);
    defer allocator.free(wsl_sh);

    const ps_cmd = try std.fmt.allocPrint(
        allocator,
        "'' | wsl -u root -- bash -euo pipefail '{s}'; exit $LASTEXITCODE",
        .{wsl_sh},
    );
    defer allocator.free(ps_cmd);

    const res = try std.process.run(allocator, io, .{
        .argv = &.{ "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_cmd },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    defer allocator.free(res.stderr);
    if (!res.term.success()) {
        std.debug.print("WSL mkfs oracle failed ({s})!\nSTDOUT:\n{s}\nSTDERR:\n{s}\n", .{ tag, res.stdout, res.stderr });
        allocator.free(res.stdout);
        return error.WslOracleFailed;
    }
    return res.stdout;
}

const ExpectedFile = struct {
    rel_path: []const u8,
    sha256: []const u8,
};

fn verifyMultiDevWsl(
    allocator: std.mem.Allocator,
    io: std.Io,
    tag: []const u8,
    paths: []const []const u8,
    expected: []const ExpectedFile,
    mount_kernel: bool,
    rw_probe: bool,
) ![]u8 {
    var sb: std.ArrayList(u8) = .empty;
    defer sb.deinit(allocator);

    try sb.appendSlice(allocator,
        \\set -euo pipefail
        \\WORK=/tmp/zig-mkfs-verify-$$
        \\mkdir -p "$WORK/mnt"
        \\LOOPS=()
        \\cleanup() {
        \\  umount "$WORK/mnt" 2>/dev/null || true
        \\  for l in "${LOOPS[@]}"; do losetup -d "$l" 2>/dev/null || true; done
        \\  rm -rf "$WORK"
        \\}
        \\trap cleanup EXIT
        \\
    );

    for (paths, 0..) |p, idx| {
        const abs_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, p, allocator);
        defer allocator.free(abs_raw);
        const wsl_p = try winToWslPathAlloc(allocator, abs_raw);
        defer allocator.free(wsl_p);
        const line = try std.fmt.allocPrint(
            allocator,
            "cp '{s}' \"$WORK/d{d}.img\"\nL=$(losetup -f --show \"$WORK/d{d}.img\")\nLOOPS+=(\"$L\")\n",
            .{ wsl_p, idx + 1, idx + 1 },
        );
        defer allocator.free(line);
        try sb.appendSlice(allocator, line);
    }

    try sb.appendSlice(allocator,
        \\btrfs device scan "${LOOPS[@]}"
        \\btrfs check --readonly --check-data-csum "${LOOPS[0]}"
        \\
    );

    if (mount_kernel) {
        try sb.appendSlice(allocator, "mount -t btrfs -o ro \"${LOOPS[0]}\" \"$WORK/mnt\"\n");
        for (expected) |ef| {
            const trimmed = std.mem.trimStart(u8, ef.rel_path, "/");
            const check_line = try std.fmt.allocPrint(
                allocator,
                "test \"$(sha256sum \"$WORK/mnt/{s}\" | awk '{{print $1}}')\" = \"{s}\"\n",
                .{ trimmed, ef.sha256 },
            );
            defer allocator.free(check_line);
            try sb.appendSlice(allocator, check_line);
        }
        try sb.appendSlice(allocator, "umount \"$WORK/mnt\"\n");

        if (rw_probe) {
            try sb.appendSlice(allocator,
                \\mount -t btrfs -o rw "${LOOPS[0]}" "$WORK/mnt"
                \\dd if=/dev/urandom of="$WORK/mnt/linux_rw_probe.bin" bs=4096 count=32 status=none
                \\sync
                \\umount "$WORK/mnt"
                \\btrfs check --readonly --check-data-csum "${LOOPS[0]}"
                \\
            );
        }
    }

    return runWslBash(allocator, io, tag, sb.items);
}

test "Phase 7B unit: parseByteSize, parseCsumType, parseMkfsFeatures, and force overwrite guard" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(@as(u64, 64 * 1024 * 1024), try mkfs.parseByteSize("64M"));
    try std.testing.expectEqual(@as(u64, 128 * 1024 * 1024), try mkfs.parseByteSize("128MiB"));
    try std.testing.expectEqual(@as(u64, 1024 * 1024 * 1024), try mkfs.parseByteSize("1G"));
    try std.testing.expectEqual(@as(u64, 4096), try mkfs.parseByteSize("4K"));
    try std.testing.expectEqual(@as(u64, 16777216), try mkfs.parseByteSize("16777216"));
    try std.testing.expectError(mkfs.MkfsError.InvalidByteSize, mkfs.parseByteSize(""));

    try std.testing.expectEqual(c.csum_type_crc32c, try mkfs.parseCsumType("crc32c"));
    try std.testing.expectEqual(c.csum_type_xxhash, try mkfs.parseCsumType("xxhash"));
    try std.testing.expectEqual(c.csum_type_sha256, try mkfs.parseCsumType("sha256"));
    try std.testing.expectEqual(c.csum_type_blake2, try mkfs.parseCsumType("blake2"));
    try std.testing.expectError(mkfs.MkfsError.InvalidCsumType, mkfs.parseCsumType("md5"));

    var opts = mkfs.defaultMkfsOptions();
    try mkfs.parseMkfsFeatures("block-group-tree,squota,^free-space-tree,mixed-bg,raid-stripe-tree", &opts);
    try std.testing.expect(opts.block_group_tree);
    try std.testing.expect(opts.simple_quota);
    try std.testing.expect(!opts.free_space_tree);
    try std.testing.expect(opts.mixed_bg);
    try std.testing.expect(opts.raid_stripe_tree);
    try std.testing.expectError(mkfs.MkfsError.InvalidFeature, mkfs.parseMkfsFeatures("bogus-feature", &opts));

    // Verify force=false protects already-formatted Btrfs images from accidental overwrite.
    try std.Io.Dir.cwd().createDirPath(io, "../tmp/zig-mkfs");
    const guard_path = "../tmp/zig-mkfs/force_guard.img";
    defer std.Io.Dir.cwd().deleteFile(io, guard_path) catch {};

    _ = try mkfs.prepareAndFormatPaths(allocator, &.{guard_path}, 32 * 1024 * 1024, false, false, true, mkfs.defaultMkfsOptions());
    try std.testing.expectError(
        mkfs.MkfsError.AlreadyFormatted,
        mkfs.prepareAndFormatPaths(allocator, &.{guard_path}, 0, false, false, false, mkfs.defaultMkfsOptions()),
    );
}

test "Phase 7B: native mkfs 11-matrix against WSL2 Linux 6.18 btrfs check + kernel RW mount" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(allocator, io);

    const payload = try deterministicPayload(allocator, "zig_p7_mkfs_data", 192 * 1024);
    defer allocator.free(payload);

    var comp_list: std.ArrayList(u8) = .empty;
    defer comp_list.deinit(allocator);
    var line_idx: usize = 0;
    while (comp_list.items.len < 160 * 1024) : (line_idx += 1) {
        var lbuf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&lbuf, "ZIG_MKFS_ZSTD_ROW_{d:0>5}_ZZZZZZZZZZZZZZZZZZZZZZZZZZZZ\n", .{line_idx}) catch unreachable;
        try comp_list.appendSlice(allocator, line);
    }
    const comp_data = comp_list.items[0 .. 160 * 1024];

    const sha_raw = try sha256HexAlloc(allocator, payload);
    defer allocator.free(sha_raw);
    const sha_comp = try sha256HexAlloc(allocator, comp_data);
    defer allocator.free(sha_comp);
    const sha_sv = try sha256HexAlloc(allocator, payload[0 .. 64 * 1024]);
    defer allocator.free(sha_sv);

    const MatrixCase = struct {
        name: []const u8,
        num_devs: usize,
        size_mib: u64,
        csum_name: []const u8,
        data_prof: ?[]const u8 = null,
        meta_prof: ?[]const u8 = null,
        features: []const u8 = "",
        mount_kernel: bool = true,
        expect_quota: bool = false,
    };

    const cases = [_]MatrixCase{
        .{ .name = "single_default_crc32c", .num_devs = 1, .size_mib = 128, .csum_name = "crc32c" },
        .{ .name = "single_xxhash", .num_devs = 1, .size_mib = 128, .csum_name = "xxhash" },
        .{ .name = "single_sha256", .num_devs = 1, .size_mib = 128, .csum_name = "sha256" },
        .{ .name = "single_blake2", .num_devs = 1, .size_mib = 128, .csum_name = "blake2" },
        .{ .name = "single_bgt", .num_devs = 1, .size_mib = 128, .csum_name = "crc32c", .features = "block-group-tree" },
        .{ .name = "single_squota", .num_devs = 1, .size_mib = 128, .csum_name = "crc32c", .features = "squota", .expect_quota = true },
        .{ .name = "single_mixed_bg", .num_devs = 1, .size_mib = 64, .csum_name = "crc32c", .features = "mixed-bg" },
        .{ .name = "multi_2dev_raid1", .num_devs = 2, .size_mib = 128, .csum_name = "crc32c", .data_prof = "raid1", .meta_prof = "raid1" },
        .{ .name = "multi_2dev_raid0_raid1", .num_devs = 2, .size_mib = 128, .csum_name = "crc32c", .data_prof = "raid0", .meta_prof = "raid1" },
        .{ .name = "multi_4dev_raid10_raid1c3", .num_devs = 4, .size_mib = 128, .csum_name = "crc32c", .data_prof = "raid10", .meta_prof = "raid1c3" },
        .{ .name = "multi_2dev_rst", .num_devs = 2, .size_mib = 128, .csum_name = "crc32c", .data_prof = "raid0", .meta_prof = "raid1", .features = "raid-stripe-tree", .mount_kernel = false },
    };

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-mkfs");

    for (cases) |tc| {
        const owned_paths = try allocator.alloc([]u8, tc.num_devs);
        defer allocator.free(owned_paths);
        var built_paths: usize = 0;
        defer {
            for (owned_paths[0..built_paths]) |p| {
                std.Io.Dir.cwd().deleteFile(io, p) catch {};
                allocator.free(p);
            }
        }
        const path_slices = try allocator.alloc([]const u8, tc.num_devs);
        defer allocator.free(path_slices);

        for (0..tc.num_devs) |i| {
            owned_paths[i] = try std.fmt.allocPrint(allocator, "..\\tmp\\zig-mkfs\\{s}_d{d}.img", .{ tc.name, i + 1 });
            path_slices[i] = owned_paths[i];
            built_paths += 1;
        }

        var opts = mkfs.defaultMkfsOptions();
        const label_str = try std.fmt.allocPrint(allocator, "mkfs-{s}", .{tc.name});
        defer allocator.free(label_str);
        opts.label = label_str;
        opts.csum_type = try mkfs.parseCsumType(tc.csum_name);
        if (tc.data_prof) |dp| opts.data_profile = ondisk.parseRaidProfile(dp).?;
        if (tc.meta_prof) |mp| opts.metadata_profile = ondisk.parseRaidProfile(mp).?;
        try mkfs.parseMkfsFeatures(tc.features, &opts);

        const rep = try mkfs.prepareAndFormatPaths(allocator, path_slices, tc.size_mib * 1024 * 1024, false, false, true, opts);
        try std.testing.expectEqual(tc.num_devs, rep.num_devices);

        // Step 1: Verify freshly formatted empty volume passes Linux 6.18 btrfs check BEFORE any writes!
        const empty_tag = try std.fmt.allocPrint(allocator, "{s}_empty", .{tc.name});
        defer allocator.free(empty_tag);
        const out_empty = try verifyMultiDevWsl(allocator, io, empty_tag, path_slices, &.{}, tc.mount_kernel, false);
        defer allocator.free(out_empty);
        if (tc.expect_quota) {
            try std.testing.expect(std.mem.indexOf(u8, out_empty, "checking quota groups skipped") == null);
        }

        // Step 2: Open with Zig engine, write regular + zstd compressed + subvol + snapshot, verify & close!
        {
            var dset = try blockdev.OpenedDeviceSet.openPaths(allocator, path_slices, false);
            defer dset.close();
            const fs = try FS.openMulti(allocator, dset.devices(), .{});
            defer fs.close();

            try fs.mkdir("/app", 0o755);
            try fs.writeFile("/app/raw.bin", payload, 0o644);
            try fs.writeFileWithOptions("/app/comp.bin", comp_data, 0o644, .{ .compress = c.compress_zstd });
            _ = try fs.createSubvolume("/sv");
            try fs.writeFile("/sv/item.bin", payload[0 .. 64 * 1024], 0o644);
            _ = try fs.createSnapshot("/sv", "/sv_snap", true);
            _ = try fs.verify();
        }

        // Step 3: Verify populated volume passes Linux 6.18 btrfs check + kernel RO SHA-256 + RW probe!
        const pop_tag = try std.fmt.allocPrint(allocator, "{s}_pop", .{tc.name});
        defer allocator.free(pop_tag);
        const expected = [_]ExpectedFile{
            .{ .rel_path = "/app/raw.bin", .sha256 = sha_raw },
            .{ .rel_path = "/app/comp.bin", .sha256 = sha_comp },
            .{ .rel_path = "/sv/item.bin", .sha256 = sha_sv },
            .{ .rel_path = "/sv_snap/item.bin", .sha256 = sha_sv },
        };
        const out_pop = try verifyMultiDevWsl(allocator, io, pop_tag, path_slices, &expected, tc.mount_kernel, tc.mount_kernel);
        defer allocator.free(out_pop);
        if (tc.expect_quota) {
            try std.testing.expect(std.mem.indexOf(u8, out_pop, "checking quota groups skipped") == null);
        }
    }
}

test "Phase 7B: Windows native VHDX 1.0 (dynamic & fixed) mkfs, transparent Btrfs RW, and verify" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-mkfs");
    const payload = try deterministicPayload(allocator, "zig_vhdx_btrfs_file", 128 * 1024);
    defer allocator.free(payload);

    for ([_]bool{ false, true }) |fixed| {
        const vhdx_path = if (fixed) "..\\tmp\\zig-mkfs\\btrfs_fixed.vhdx" else "..\\tmp\\zig-mkfs\\btrfs_dynamic.vhdx";
        defer std.Io.Dir.cwd().deleteFile(io, vhdx_path) catch {};

        var opts = mkfs.defaultMkfsOptions();
        opts.label = if (fixed) "zig-vhdx-fix" else "zig-vhdx-dyn";
        const rep = try mkfs.prepareAndFormatPaths(allocator, &.{vhdx_path}, 128 * 1024 * 1024, true, fixed, true, opts);
        try std.testing.expectEqual(@as(usize, 1), rep.num_devices);
        try std.testing.expect(vhdx.hasVhdxSignature(allocator, vhdx_path));

        // Open RW transparently through OpenedDeviceSet -> write files + subvol + snapshot!
        {
            var dset = try blockdev.OpenedDeviceSet.openPaths(allocator, &.{vhdx_path}, false);
            defer dset.close();
            const fs = try FS.openMulti(allocator, dset.devices(), .{});
            defer fs.close();

            try fs.writeFile("/from_vhdx.bin", payload, 0o644);
            _ = try fs.createSubvolume("/sv_vhdx");
            try fs.writeFile("/sv_vhdx/hello.txt", "hello-from-zig-vhdx\n", 0o644);
            _ = try fs.createSnapshot("/sv_vhdx", "/sv_vhdx_snap", true);
            _ = try fs.verify();
        }

        // Reopen RO transparently through OpenedDeviceSet -> verify exact readback & full B-tree/csum integrity!
        {
            var dset = try blockdev.OpenedDeviceSet.openPaths(allocator, &.{vhdx_path}, true);
            defer dset.close();
            const fs = try FS.openMulti(allocator, dset.devices(), .{});
            defer fs.close();

            const got = try fs.readFile(allocator, "/from_vhdx.bin");
            defer allocator.free(got);
            try std.testing.expectEqualSlices(u8, payload, got);

            const snap_txt = try fs.readFile(allocator, "/sv_vhdx_snap/hello.txt");
            defer allocator.free(snap_txt);
            try std.testing.expectEqualStrings("hello-from-zig-vhdx\n", snap_txt);

            _ = try fs.verify();
        }
    }
}
