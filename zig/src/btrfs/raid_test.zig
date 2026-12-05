const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const wsl_test_util = @import("wsl_test_util.zig");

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

fn runWslBashP5(allocator: std.mem.Allocator, io: std.Io, script: []const u8) ![]u8 {
    try wsl_test_util.requireWslBtrfs(allocator, io);
    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p5");
    const rel_sh = "..\\tmp\\zig-p5\\_p5_oracle.sh";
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
        std.debug.print("WSL Phase 5 oracle FAILED!\nSTDOUT:\n{s}\nSTDERR:\n{s}\n", .{ res.stdout, res.stderr });
        allocator.free(res.stdout);
        return error.WslOracleFailed;
    }
    return res.stdout;
}

fn createMkfsMultiDev(
    allocator: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    num_devs: usize,
    size_mib: usize,
    mkfs_flags: []const u8,
) ![][]u8 {
    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p5");
    const paths = try allocator.alloc([]u8, num_devs);
    var built: usize = 0;
    errdefer {
        for (0..built) |i| allocator.free(paths[i]);
        allocator.free(paths);
    }

    var wsl_paths: std.ArrayList([]u8) = .empty;
    defer {
        for (wsl_paths.items) |wp| allocator.free(wp);
        wsl_paths.deinit(allocator);
    }

    for (0..num_devs) |i| {
        paths[i] = try std.fmt.allocPrint(allocator, "..\\tmp\\zig-p5\\{s}_d{d}.img", .{ prefix, i + 1 });
        built += 1;
        // Touch empty file so realPathFileAlloc works cleanly
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = paths[i], .data = &.{} });
        const abs_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, paths[i], allocator);
        defer allocator.free(abs_raw);
        try wsl_paths.append(allocator, try winToWslPathAlloc(allocator, abs_raw));
    }

    var sb: std.ArrayList(u8) = .empty;
    defer sb.deinit(allocator);
    for (wsl_paths.items) |wp| {
        const line = try std.fmt.allocPrint(allocator, "truncate -s {d}M '{s}'\n", .{ size_mib, wp });
        defer allocator.free(line);
        try sb.appendSlice(allocator, line);
    }
    try sb.appendSlice(allocator, "mkfs.btrfs -q -f ");
    try sb.appendSlice(allocator, mkfs_flags);
    for (wsl_paths.items) |wp| {
        const arg = try std.fmt.allocPrint(allocator, " '{s}'", .{wp});
        defer allocator.free(arg);
        try sb.appendSlice(allocator, arg);
    }
    try sb.append(allocator, '\n');

    const out = try runWslBashP5(allocator, io, sb.items);
    allocator.free(out);
    return paths;
}

fn freePaths(allocator: std.mem.Allocator, paths: [][]u8) void {
    for (paths) |p| allocator.free(p);
    allocator.free(paths);
}

fn buildMultiDevOracleScript(
    allocator: std.mem.Allocator,
    io: std.Io,
    paths: []const []const u8,
    mount_checks: []const u8,
    do_mount: bool,
) ![]u8 {
    var wsl_paths: std.ArrayList([]u8) = .empty;
    defer {
        for (wsl_paths.items) |wp| allocator.free(wp);
        wsl_paths.deinit(allocator);
    }
    for (paths) |p| {
        const abs_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, p, allocator);
        defer allocator.free(abs_raw);
        try wsl_paths.append(allocator, try winToWslPathAlloc(allocator, abs_raw));
    }

    var sb: std.ArrayList(u8) = .empty;
    errdefer sb.deinit(allocator);
    try sb.appendSlice(allocator,
        \\LOOPS=()
        \\MNT=""
        \\cleanup() {
        \\  if [ -n "$MNT" ]; then umount "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true; fi
        \\  for l in "${LOOPS[@]}"; do losetup -d "$l" 2>/dev/null || true; done
        \\}
        \\trap cleanup EXIT
        \\
    );
    for (wsl_paths.items) |wp| {
        const line = try std.fmt.allocPrint(allocator, "LOOPS+=(\"$(losetup -f --show '{s}')\")\n", .{wp});
        defer allocator.free(line);
        try sb.appendSlice(allocator, line);
    }
    try sb.appendSlice(allocator,
        \\btrfs device scan "${LOOPS[@]}"
        \\btrfs check --readonly --check-data-csum "${LOOPS[0]}"
        \\
    );
    if (do_mount) {
        try sb.appendSlice(allocator,
            \\MNT="$(mktemp -d)"
            \\mount -t btrfs -o ro "${LOOPS[0]}" "$MNT"
            \\
        );
    }
    try sb.appendSlice(allocator, mount_checks);
    try sb.append(allocator, '\n');
    return sb.toOwnedSlice(allocator);
}

fn firstExtentOf(fs: *FS, allocator: std.mem.Allocator, p: []const u8) !ondisk.FileExtent {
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
    return ondisk.FileExtent.parse(0, hit.data);
}

test "Phase 5.1: 2-disk RAID0 data + RAID1 metadata cross-stripe RW, dynamic chunk allocation, and Linux 6.18 kernel oracle" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    const paths = try createMkfsMultiDev(alloc, io, "p5_raid0_1", 2, 160, "-d raid0 -m raid1");
    defer freePaths(alloc, paths);

    // 256 KiB file crosses 4 x 64 KiB RAID0 stripes across both disks!
    const payload = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(((i / 4096) * 23 + (i % 199)) & 0xFF);

    // 10 MiB file forces dynamic RAID0 DATA chunk allocation on a 2-disk 160 MiB pool (initial RAID0 data chunk is 16 MiB)
    const big_payload = try alloc.alloc(u8, 20 * 1024 * 1024);
    defer alloc.free(big_payload);
    for (big_payload, 0..) |*b, i| b.* = @truncate(((i >> 12) *% 13 +% (i & 0xFF)) & 0xFF);

    {
        const slice_paths = try alloc.alloc([]const u8, paths.len);
        defer alloc.free(slice_paths);
        for (paths, 0..) |p, i| slice_paths[i] = p;

        var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, slice_paths, false);
        defer ds.close();

        const fs = try FS.openMulti(alloc, ds.devices(), .{});
        defer fs.close();

        try std.testing.expectEqual(@as(usize, 2), fs.devices.items.len);
        try fs.writeFile("/stripe_256k.bin", payload, 0o644);
        try fs.writeFile("/grow_20m.bin", big_payload, 0o644);

        const got = try fs.readFile(alloc, "/stripe_256k.bin");
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, payload, got);

        const got_big = try fs.readFile(alloc, "/grow_20m.bin");
        defer alloc.free(got_big);
        try std.testing.expectEqualSlices(u8, big_payload, got_big);

        const rep = try fs.scrub(false);
        try std.testing.expectEqual(@as(usize, 0), rep.corrupt_mirrors);
        try std.testing.expectEqual(@as(usize, 0), rep.unrepairable_errors);
        _ = try fs.verify();
    }

    const sha_256k = try sha256HexAlloc(alloc, payload);
    defer alloc.free(sha_256k);
    const sha_20m = try sha256HexAlloc(alloc, big_payload);
    defer alloc.free(sha_20m);

    const checks = try std.fmt.allocPrint(alloc,
        \\[ "$(sha256sum "$MNT/stripe_256k.bin" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/grow_20m.bin" | awk '{{print $1}}')" = "{s}" ]
    , .{ sha_256k, sha_20m });
    defer alloc.free(checks);

    const const_paths = try alloc.alloc([]const u8, paths.len);
    defer alloc.free(const_paths);
    for (paths, 0..) |p, i| const_paths[i] = p;

    const script = try buildMultiDevOracleScript(alloc, io, const_paths, checks, true);
    defer alloc.free(script);
    const out = try runWslBashP5(alloc, io, script);
    alloc.free(out);
}

test "Phase 5.2: 2-disk RAID1 corruption injection, read-time self-healing, and scrub -repair" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    const paths = try createMkfsMultiDev(alloc, io, "p5_raid1_heal", 2, 160, "-d raid1 -m raid1");
    defer freePaths(alloc, paths);

    const payload = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(((i *% 53) +% 17) & 0xFF);

    const slice_paths = try alloc.alloc([]const u8, paths.len);
    defer alloc.free(slice_paths);
    for (paths, 0..) |p, i| slice_paths[i] = p;

    // 1. Write file on RAID1
    var data_logical: u64 = 0;
    var root_logical: u64 = 0;
    {
        var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, slice_paths, false);
        defer ds.close();
        const fs = try FS.openMulti(alloc, ds.devices(), .{});
        defer fs.close();

        try fs.writeFile("/heal_me.bin", payload, 0o644);
        const fe = try firstExtentOf(fs, alloc, "/heal_me.bin");
        data_logical = fe.disk_bytenr;
        root_logical = fs.sb.root;

        // Corrupt mirror 0 of BOTH data extent and ROOT_TREE block!
        const dseg = try fs.chunks.mapSegment(data_logical, 4096);
        try std.testing.expectEqual(@as(usize, 2), dseg.count);
        const ddev0 = fs.getDeviceSlot(dseg.copies[0].devid).?.dev;
        var junk: [4096]u8 = @splat(0xDE);
        _ = try ddev0.writeAt(&junk, dseg.copies[0].offset);
        try ddev0.sync();

        const mseg = try fs.chunks.mapSegment(root_logical, fs.sb.nodesize);
        try std.testing.expectEqual(@as(usize, 2), mseg.count);
        const mdev0 = fs.getDeviceSlot(mseg.copies[0].devid).?.dev;
        _ = try mdev0.writeAt(&junk, mseg.copies[0].offset + 256);
        try mdev0.sync();
    }

    // 2. RO scrub MUST detect >= 2 corrupt mirrors without modifying disk!
    {
        var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, slice_paths, true);
        defer ds.close();
        const fs = try FS.openMulti(alloc, ds.devices(), .{});
        defer fs.close();

        const rep = try fs.scrub(false);
        try std.testing.expect(rep.corrupt_mirrors >= 2);
        try std.testing.expectEqual(@as(usize, 0), rep.repaired_mirrors);
        try std.testing.expectEqual(@as(usize, 0), rep.unrepairable_errors);
    }

    // 3. Normal RW read MUST fail over to good mirror AND self-heal corrupted mirrors on disk!
    {
        var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, slice_paths, false);
        defer ds.close();
        const fs = try FS.openMulti(alloc, ds.devices(), .{});
        defer fs.close();

        const got = try fs.readFile(alloc, "/heal_me.bin");
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, payload, got);
        try std.testing.expect(fs.healedBlocks() >= 2);

        // Follow-up RO-equivalent scrub must report 0 corrupt mirrors!
        const rep = try fs.scrub(false);
        try std.testing.expectEqual(@as(usize, 0), rep.corrupt_mirrors);
        try std.testing.expectEqual(@as(usize, 0), rep.unrepairable_errors);

        // Inject another corruption on mirror 1 and verify `scrub(true)` repairs it cleanly!
        const dseg = try fs.chunks.mapSegment(data_logical, 4096);
        const ddev1 = fs.getDeviceSlot(dseg.copies[1].devid).?.dev;
        var junk2: [4096]u8 = @splat(0xAD);
        _ = try ddev1.writeAt(&junk2, dseg.copies[1].offset);
        try ddev1.sync();

        const rep_fix = try fs.scrub(true);
        try std.testing.expectEqual(@as(usize, 1), rep_fix.corrupt_mirrors);
        try std.testing.expectEqual(@as(usize, 1), rep_fix.repaired_mirrors);
        try std.testing.expectEqual(@as(usize, 0), rep_fix.unrepairable_errors);

        const rep_after = try fs.scrub(false);
        try std.testing.expectEqual(@as(usize, 0), rep_after.corrupt_mirrors);
    }

    const sha_p = try sha256HexAlloc(alloc, payload);
    defer alloc.free(sha_p);
    const checks = try std.fmt.allocPrint(alloc,
        \\[ "$(sha256sum "$MNT/heal_me.bin" | awk '{{print $1}}')" = "{s}" ]
    , .{sha_p});
    defer alloc.free(checks);

    const script = try buildMultiDevOracleScript(alloc, io, slice_paths, checks, true);
    defer alloc.free(script);
    const out = try runWslBashP5(alloc, io, script);
    alloc.free(out);
}

test "Phase 5.3: 4-disk RAID10+RAID1C3 (2 bad mirrors self-heal) and 4-disk RAID1C4 (3 bad mirrors scrub -repair)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    const payload = try alloc.alloc(u8, 192 * 1024); // crosses 3 x 64 KiB RAID10 stripes!
    defer alloc.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(((i / 4096) * 41 + (i % 173)) & 0xFF);
    const sha_p = try sha256HexAlloc(alloc, payload);
    defer alloc.free(sha_p);

    // Part A: 4-disk RAID10 data + RAID1C3 metadata; corrupt 2 of 3 mirrors on ROOT_TREE -> read heals both!
    {
        const paths = try createMkfsMultiDev(alloc, io, "p5_r10_c3", 4, 128, "-d raid10 -m raid1c3");
        defer freePaths(alloc, paths);
        const sp = try alloc.alloc([]const u8, paths.len);
        defer alloc.free(sp);
        for (paths, 0..) |p, i| sp[i] = p;

        {
            var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, sp, false);
            defer ds.close();
            const fs = try FS.openMulti(alloc, ds.devices(), .{});
            defer fs.close();
            try std.testing.expectEqual(@as(usize, 4), fs.devices.items.len);
            try fs.writeFile("/raid10_192k.bin", payload, 0o644);

            // Corrupt 2 of 3 mirrors on ROOT_TREE (RAID1C3) and 1 of 2 mirrors on second RAID10 stripe!
            const mseg = try fs.chunks.mapSegment(fs.sb.root, fs.sb.nodesize);
            try std.testing.expectEqual(@as(usize, 3), mseg.count);
            var junk: [512]u8 = @splat(0x77);
            _ = try fs.getDeviceSlot(mseg.copies[0].devid).?.dev.writeAt(&junk, mseg.copies[0].offset + 128);
            _ = try fs.getDeviceSlot(mseg.copies[1].devid).?.dev.writeAt(&junk, mseg.copies[1].offset + 128);

            const fe = try firstExtentOf(fs, alloc, "/raid10_192k.bin");
            const dseg = try fs.chunks.mapSegment(fe.disk_bytenr + 65536, 4096);
            try std.testing.expectEqual(@as(usize, 2), dseg.count);
            _ = try fs.getDeviceSlot(dseg.copies[0].devid).?.dev.writeAt(&junk, dseg.copies[0].offset);
            try fs.syncAllDevices();
        }

        // Reopen RW and read -> MUST survive 2 bad RAID1C3 mirrors + 1 bad RAID10 stripe mirror and self-heal all 3!
        {
            var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, sp, false);
            defer ds.close();
            const fs = try FS.openMulti(alloc, ds.devices(), .{});
            defer fs.close();

            const got = try fs.readFile(alloc, "/raid10_192k.bin");
            defer alloc.free(got);
            try std.testing.expectEqualSlices(u8, payload, got);
            try std.testing.expect(fs.healedBlocks() >= 3);

            const rep = try fs.scrub(false);
            try std.testing.expectEqual(@as(usize, 0), rep.corrupt_mirrors);
            try std.testing.expectEqual(@as(usize, 0), rep.unrepairable_errors);
        }

        const checks = try std.fmt.allocPrint(alloc,
            \\[ "$(sha256sum "$MNT/raid10_192k.bin" | awk '{{print $1}}')" = "{s}" ]
        , .{sha_p});
        defer alloc.free(checks);
        const script = try buildMultiDevOracleScript(alloc, io, sp, checks, true);
        defer alloc.free(script);
        const out = try runWslBashP5(alloc, io, script);
        alloc.free(out);
    }

    // Part B: 4-disk RAID1C4 data + RAID1C4 metadata; corrupt 3 of 4 data mirrors -> scrub -repair heals all 3!
    {
        const paths = try createMkfsMultiDev(alloc, io, "p5_r1c4", 4, 128, "-d raid1c4 -m raid1c4");
        defer freePaths(alloc, paths);
        const sp = try alloc.alloc([]const u8, paths.len);
        defer alloc.free(sp);
        for (paths, 0..) |p, i| sp[i] = p;

        {
            var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, sp, false);
            defer ds.close();
            const fs = try FS.openMulti(alloc, ds.devices(), .{});
            defer fs.close();

            try fs.writeFile("/raid1c4.bin", payload[0..32768], 0o644);
            const fe = try firstExtentOf(fs, alloc, "/raid1c4.bin");
            const dseg = try fs.chunks.mapSegment(fe.disk_bytenr, 4096);
            try std.testing.expectEqual(@as(usize, 4), dseg.count);

            var junk: [4096]u8 = @splat(0xEE);
            for (0..3) |m| {
                _ = try fs.getDeviceSlot(dseg.copies[m].devid).?.dev.writeAt(&junk, dseg.copies[m].offset);
            }
            try fs.syncAllDevices();

            const rep_fix = try fs.scrub(true);
            try std.testing.expectEqual(@as(usize, 3), rep_fix.corrupt_mirrors);
            try std.testing.expectEqual(@as(usize, 3), rep_fix.repaired_mirrors);
            try std.testing.expectEqual(@as(usize, 0), rep_fix.unrepairable_errors);
        }

        const sha_32k = try sha256HexAlloc(alloc, payload[0..32768]);
        defer alloc.free(sha_32k);
        const checks = try std.fmt.allocPrint(alloc,
            \\[ "$(sha256sum "$MNT/raid1c4.bin" | awk '{{print $1}}')" = "{s}" ]
        , .{sha_32k});
        defer alloc.free(checks);
        const script = try buildMultiDevOracleScript(alloc, io, sp, checks, true);
        defer alloc.free(script);
        const out = try runWslBashP5(alloc, io, script);
        alloc.free(out);
    }
}

test "Phase 5.4: online balance (RAID0/RAID1 -> RAID10/RAID1C3 with zstd, reflink, RO/RW snapshots) and discard" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    const paths = try createMkfsMultiDev(alloc, io, "p5_balance", 4, 128, "-d raid0 -m raid1");
    defer freePaths(alloc, paths);
    const sp = try alloc.alloc([]const u8, paths.len);
    defer alloc.free(sp);
    for (paths, 0..) |p, i| sp[i] = p;

    // 160 KiB compressible payload + 128 KiB raw payload
    const comp_data = try alloc.alloc(u8, 160 * 1024);
    defer alloc.free(comp_data);
    const pat = "Phase 5 balance compressed zstd + reflink + snapshot test line 0123456789!\n";
    var pos: usize = 0;
    while (pos < comp_data.len) {
        const take = @min(pat.len, comp_data.len - pos);
        @memcpy(comp_data[pos .. pos + take], pat[0..take]);
        pos += take;
    }

    const raw_data = try alloc.alloc(u8, 128 * 1024);
    defer alloc.free(raw_data);
    for (raw_data, 0..) |*b, i| b.* = @truncate(((i *% 19) +% 3) & 0xFF);

    {
        var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, sp, false);
        defer ds.close();
        const fs = try FS.openMulti(alloc, ds.devices(), .{});
        defer fs.close();

        try fs.writeFileWithOptions("/zstd_orig.txt", comp_data, 0o644, .{ .compress = c.compress_zstd });
        try fs.writeFile("/raw_orig.bin", raw_data, 0o644);
        try fs.cloneFile("/zstd_orig.txt", "/zstd_clone.txt");
        try fs.cloneFile("/raw_orig.bin", "/raw_clone.bin");

        _ = try fs.createSnapshot("/", "/snap_ro", true);
        _ = try fs.createSnapshot("/", "/snap_rw", false);
        try fs.writeFile("/snap_rw/extra.txt", "after-snap-rw", 0o644);

        // Write and remove a temporary file to leave free space inside the block group for discard
        try fs.writeFile("/temp_del.bin", raw_data, 0o644);
        try fs.remove("/temp_del.bin");

        // Balance: convert DATA raid0 -> raid10, METADATA raid1 -> raid1c3!
        const bal = try fs.balance(.{
            .data_profile = c.block_group_raid10,
            .meta_profile = c.block_group_raid1c3,
            .data_usage_max_pct = 100,
        });
        try std.testing.expect(bal.data_chunks_relocated >= 1);
        try std.testing.expect(bal.meta_chunks_relocated >= 1);
        try std.testing.expect(bal.data_extents_moved >= 2);

        // Verify ALL remaining DATA BGs are RAID10 and ALL remaining METADATA (non-SYSTEM) BGs are RAID1C3!
        const bgs = try fs.blockGroups(alloc);
        defer alloc.free(bgs);
        var saw_data = false;
        var saw_meta = false;
        for (bgs) |bg| {
            const prof = bg.flags & c.block_group_profile_mask;
            if ((bg.flags & c.block_group_data) != 0) {
                try std.testing.expectEqual(c.block_group_raid10, prof);
                saw_data = true;
            } else if ((bg.flags & c.block_group_metadata) != 0 and (bg.flags & c.block_group_system) == 0) {
                try std.testing.expectEqual(c.block_group_raid1c3, prof);
                saw_meta = true;
            }
        }
        try std.testing.expect(saw_data);
        try std.testing.expect(saw_meta);

        // Verify compression & reflink sharing survived balance!
        const fe_z1 = try firstExtentOf(fs, alloc, "/zstd_orig.txt");
        const fe_z2 = try firstExtentOf(fs, alloc, "/zstd_clone.txt");
        try std.testing.expectEqual(c.compress_zstd, fe_z1.compression);
        try std.testing.expectEqual(fe_z1.disk_bytenr, fe_z2.disk_bytenr);

        // Run discard across all 4 member disks!
        const disc = try fs.discard();
        try std.testing.expect(disc.extents_discarded >= 4);
        try std.testing.expect(disc.bytes_discarded > 0);

        const sc = try fs.scrub(false);
        try std.testing.expectEqual(@as(usize, 0), sc.corrupt_mirrors);
        try std.testing.expectEqual(@as(usize, 0), sc.unrepairable_errors);
        _ = try fs.verify();
    }

    const sha_comp = try sha256HexAlloc(alloc, comp_data);
    defer alloc.free(sha_comp);
    const sha_raw = try sha256HexAlloc(alloc, raw_data);
    defer alloc.free(sha_raw);

    const checks = try std.fmt.allocPrint(alloc,
        \\[ "$(sha256sum "$MNT/zstd_orig.txt" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/zstd_clone.txt" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/snap_ro/zstd_orig.txt" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/raw_orig.bin" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/raw_clone.bin" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/snap_ro/raw_orig.bin" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(cat "$MNT/snap_rw/extra.txt")" = "after-snap-rw" ]
    , .{ sha_comp, sha_comp, sha_comp, sha_raw, sha_raw, sha_raw });
    defer alloc.free(checks);

    const script = try buildMultiDevOracleScript(alloc, io, sp, checks, true);
    defer alloc.free(script);
    const out = try runWslBashP5(alloc, io, script);
    alloc.free(out);
}

test "Phase 5.5: Linux 6.7+ RAID_STRIPE_TREE (tree 12, key 230) RW, delete/trim, dump-tree -t 12, and btrfs check" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    const paths = try createMkfsMultiDev(alloc, io, "p5_rst", 2, 160, "-d raid0 -m raid1 -O raid-stripe-tree");
    defer freePaths(alloc, paths);
    const sp = try alloc.alloc([]const u8, paths.len);
    defer alloc.free(sp);
    for (paths, 0..) |p, i| sp[i] = p;

    const data1 = try alloc.alloc(u8, 192 * 1024); // crosses 3 x 64 KiB stripes -> 3 RAID_STRIPE_KEY items!
    defer alloc.free(data1);
    for (data1, 0..) |*b, i| b.* = @truncate(((i / 4096) * 29 + (i % 131)) & 0xFF);

    const data2 = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(data2);
    @memset(data2, 0x5C);

    {
        var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, sp, false);
        defer ds.close();
        const fs = try FS.openMulti(alloc, ds.devices(), .{});
        defer fs.close();

        try std.testing.expect((fs.superblock().incompat_flags & c.incompat_raid_stripe_tree) != 0);
        try std.testing.expect(fs.has_raid_stripe);

        try fs.writeFile("/rst_192k.bin", data1, 0o644);
        try fs.writeFile("/rst_temp.bin", data2, 0o644);
        try fs.remove("/rst_temp.bin"); // exercises applyRstRemoves!
        try fs.writeFileWithOptions("/rst_zstd.bin", data2, 0o644, .{ .compress = c.compress_zstd });
    }

    // Reopen RO and verify reads via RAID_STRIPE_TREE + full verify!
    {
        var ds = try blockdev.OpenedDeviceSet.openPaths(alloc, sp, true);
        defer ds.close();
        const fs = try FS.openMulti(alloc, ds.devices(), .{});
        defer fs.close();

        const got1 = try fs.readFile(alloc, "/rst_192k.bin");
        defer alloc.free(got1);
        try std.testing.expectEqualSlices(u8, data1, got1);

        const got2 = try fs.readFile(alloc, "/rst_zstd.bin");
        defer alloc.free(got2);
        try std.testing.expectEqualSlices(u8, data2, got2);

        _ = try fs.verify();
    }

    // WSL2 oracle: btrfs check --readonly --check-data-csum + dump-tree -t 12 must show RAID_STRIPE items!
    const checks =
        \\RST_DUMP="$(btrfs inspect-internal dump-tree -t 12 "${LOOPS[0]}")"
        \\echo "$RST_DUMP" | grep -q "RAID_STRIPE"
        \\echo "$RST_DUMP" | grep -q "encoding: RAID0"
    ;
    const script = try buildMultiDevOracleScript(alloc, io, sp, checks, false);
    defer alloc.free(script);
    const out = try runWslBashP5(alloc, io, script);
    alloc.free(out);
}
