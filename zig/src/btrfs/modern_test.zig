const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const alloc_mod = @import("allocator.zig");
const wsl_test_util = @import("wsl_test_util.zig");

fn copyFixtureToP4Tmp(allocator: std.mem.Allocator, io: std.Io, fixture_name: []const u8, out_name: []const u8) ![]u8 {
    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p4");

    const src_path = try std.fmt.allocPrint(allocator, "..\\tests\\fixtures\\{s}", .{fixture_name});
    defer allocator.free(src_path);

    const dst_path = try std.fmt.allocPrint(allocator, "..\\tmp\\zig-p4\\{s}", .{out_name});
    errdefer allocator.free(dst_path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, src_path, allocator, .limited(256 * 1024 * 1024)) catch {
        return error.SkipZigTest;
    };
    defer allocator.free(raw);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst_path, .data = raw });
    return dst_path;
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

fn runWslBash(allocator: std.mem.Allocator, io: std.Io, script: []const u8) ![]u8 {
    try wsl_test_util.requireWslBtrfs(allocator, io);
    // Write LF-only bash script to tmp\zig-p4 and invoke via PowerShell piping empty stdin so wsl.exe never hangs!
    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p4");
    const rel_sh = "..\\tmp\\zig-p4\\_oracle_check.sh";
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
        std.debug.print("WSL oracle command failed!\nSTDOUT:\n{s}\nSTDERR:\n{s}\n", .{ res.stdout, res.stderr });
        allocator.free(res.stdout);
        return error.WslOracleFailed;
    }
    return res.stdout;
}

fn verifyBtrfsCheckOnly(allocator: std.mem.Allocator, io: std.Io, rel_img_from_zig: []const u8) !void {
    const abs_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_img_from_zig, allocator);
    defer allocator.free(abs_raw);
    const wsl_img = try winToWslPathAlloc(allocator, abs_raw);
    defer allocator.free(wsl_img);

    const script = try std.fmt.allocPrint(allocator,
        \\btrfs check --readonly --check-data-csum '{s}'
        \\
    , .{wsl_img});
    defer allocator.free(script);

    const out = try runWslBash(allocator, io, script);
    allocator.free(out);
}

fn firstFileExtentOf(fs: *FS, allocator: std.mem.Allocator, p: []const u8) !ondisk.FileExtent {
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

test "Phase 4.1: transparent compressed writes (zlib, lzo, zstd), incompressible fallback, +m nocompress, and Linux kernel decode" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    const img_path = try copyFixtureToP4Tmp(alloc, io, "rw_base_default.img", "p4_compress.img");
    defer alloc.free(img_path);

    // Build 200 KiB compressible payload (spans > 128 KiB -> exercises multi-extent compressed writes!)
    const comp_payload = try alloc.alloc(u8, 200 * 1024);
    defer alloc.free(comp_payload);
    const line = "btrfs-win pure-Zig Phase 4 transparent compression payload line 0123456789 ABCDEF!\n";
    var p: usize = 0;
    while (p < comp_payload.len) {
        const take = @min(line.len, comp_payload.len - p);
        @memcpy(comp_payload[p .. p + take], line[0..take]);
        p += take;
    }

    // Build 32 KiB incompressible pseudorandom payload
    const rand_payload = try alloc.alloc(u8, 32 * 1024);
    defer alloc.free(rand_payload);
    var prng = std.Random.DefaultPrng.init(0x98765432);
    prng.random().bytes(rand_payload);

    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
        defer dev_holder.close();
        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        try fs.writeFileWithOptions("/comp_zlib.txt", comp_payload, 0o644, .{ .compress = c.compress_zlib });
        try fs.writeFileWithOptions("/comp_lzo.txt", comp_payload, 0o644, .{ .compress = c.compress_lzo });
        try fs.writeFileWithOptions("/comp_zstd.txt", comp_payload, 0o644, .{ .compress = c.compress_zstd });
        try fs.writeFileWithOptions("/incomp_zstd.bin", rand_payload, 0o644, .{ .compress = c.compress_zstd });

        // Test +m (INODE_NOCOMPRESS) overrides default mount compression!
        try fs.createFile("/nocomp_file.txt", 0o644);
        try fs.chattr("/nocomp_file.txt", "+m");
        fs.setDefaultCompress(c.compress_zstd);
        try fs.writeFile("/nocomp_file.txt", comp_payload[0..65536], 0o644);

        // Verify on-disk FileExtent compression fields and superblock incompat flags
        const fe_zlib = try firstFileExtentOf(fs, alloc, "/comp_zlib.txt");
        const fe_lzo = try firstFileExtentOf(fs, alloc, "/comp_lzo.txt");
        const fe_zstd = try firstFileExtentOf(fs, alloc, "/comp_zstd.txt");
        const fe_incomp = try firstFileExtentOf(fs, alloc, "/incomp_zstd.bin");
        const fe_nocomp = try firstFileExtentOf(fs, alloc, "/nocomp_file.txt");

        try std.testing.expectEqual(c.compress_zlib, fe_zlib.compression);
        try std.testing.expect(fe_zlib.disk_num_bytes < fe_zlib.ram_bytes);
        try std.testing.expectEqual(c.compress_lzo, fe_lzo.compression);
        try std.testing.expect(fe_lzo.disk_num_bytes < fe_lzo.ram_bytes);
        try std.testing.expectEqual(c.compress_zstd, fe_zstd.compression);
        try std.testing.expect(fe_zstd.disk_num_bytes < fe_zstd.ram_bytes);
        try std.testing.expectEqual(c.compress_none, fe_incomp.compression);
        try std.testing.expectEqual(c.compress_none, fe_nocomp.compression);

        const sb = fs.superblock();
        try std.testing.expect((sb.incompat_flags & c.incompat_compress_lzo) != 0);
        try std.testing.expect((sb.incompat_flags & c.incompat_compress_zstd) != 0);

        // Self-read & full verify
        for ([_][]const u8{ "/comp_zlib.txt", "/comp_lzo.txt", "/comp_zstd.txt" }) |fp| {
            const got = try fs.readFile(alloc, fp);
            defer alloc.free(got);
            try std.testing.expectEqualSlices(u8, comp_payload, got);
        }
        const got_rnd = try fs.readFile(alloc, "/incomp_zstd.bin");
        defer alloc.free(got_rnd);
        try std.testing.expectEqualSlices(u8, rand_payload, got_rnd);
        _ = try fs.verify();
    }

    // WSL2 Linux kernel oracle: btrfs check + inspect-internal compression types + kernel mount SHA-256!
    const abs_img_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, img_path, alloc);
    defer alloc.free(abs_img_raw);
    const wsl_img = try winToWslPathAlloc(alloc, abs_img_raw);
    defer alloc.free(wsl_img);
    const comp_sha = try sha256HexAlloc(alloc, comp_payload);
    defer alloc.free(comp_sha);
    const rnd_sha = try sha256HexAlloc(alloc, rand_payload);
    defer alloc.free(rnd_sha);
    const nocomp_sha = try sha256HexAlloc(alloc, comp_payload[0..65536]);
    defer alloc.free(nocomp_sha);

    const script = try std.fmt.allocPrint(alloc,
        \\IMG='{s}'
        \\btrfs check --readonly --check-data-csum "$IMG"
        \\DUMP="$(btrfs inspect-internal dump-tree -t 5 "$IMG")"
        \\echo "$DUMP" | grep -q "compression 1 (zlib)"
        \\echo "$DUMP" | grep -q "compression 2 (lzo)"
        \\echo "$DUMP" | grep -q "compression 3 (zstd)"
        \\MNT="$(mktemp -d)"
        \\trap 'umount "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true' EXIT
        \\mount -o loop,ro "$IMG" "$MNT"
        \\for f in comp_zlib.txt comp_lzo.txt comp_zstd.txt; do
        \\  GOT="$(sha256sum "$MNT/$f" | awk '{{print $1}}')"
        \\  [ "$GOT" = "{s}" ] || {{ echo "SHA mismatch for $f: $GOT"; exit 1; }}
        \\done
        \\GOT_RND="$(sha256sum "$MNT/incomp_zstd.bin" | awk '{{print $1}}')"
        \\[ "$GOT_RND" = "{s}" ]
        \\GOT_NC="$(sha256sum "$MNT/nocomp_file.txt" | awk '{{print $1}}')"
        \\[ "$GOT_NC" = "{s}" ]
        \\
    , .{ wsl_img, comp_sha, rnd_sha, nocomp_sha });
    defer alloc.free(script);

    const out = try runWslBash(alloc, io, script);
    alloc.free(out);
}

test "Phase 4.2: subvolume create, multi-level COW snapshot & divergence, set-ro, delete, and Linux kernel oracle" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    const img_path = try copyFixtureToP4Tmp(alloc, io, "rw_base_default.img", "p4_subvol.img");
    defer alloc.free(img_path);

    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
        defer dev_holder.close();
        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        // 1. Create /sv1 and populate 220 files (forces multi-level B-tree height >= 2!)
        const sv1_id = try fs.createSubvolume("/sv1");
        try std.testing.expect(sv1_id >= c.first_free_objectid);

        fs.setWriteback(true);
        var name_buf: [64]u8 = undefined;
        var data_buf: [5120]u8 = undefined;
        for (0..220) |i| {
            const p = try std.fmt.bufPrint(&name_buf, "/sv1/file_{d:0>3}.bin", .{i});
            @memset(&data_buf, @truncate(i & 0xFF));
            std.mem.writeInt(u32, data_buf[0..4], @intCast(i), .little);
            try fs.writeFile(p, &data_buf, 0o644);
        }
        try fs.flush(true);
        fs.setWriteback(false);

        // 2. Snapshot /sv1 -> /snap_rw (writable) and /snap_ro (read-only), and / -> /root_snap
        _ = try fs.createSnapshot("/sv1", "/snap_rw", false);
        _ = try fs.createSnapshot("/sv1", "/snap_ro", true);
        _ = try fs.createSnapshot("/", "/root_snap", true);

        // Verify read-only snapshot rejects writes
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.writeFile("/snap_ro/blocked.txt", "no", 0o644));

        // Toggle set-ro false -> write -> set-ro true -> verify blocked again
        try fs.setSubvolumeReadOnly("/snap_ro", false);
        try fs.writeFile("/snap_ro/unfrozen.txt", "unfrozen-ok", 0o644);
        try fs.setSubvolumeReadOnly("/snap_ro", true);
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.writeFile("/snap_ro/blocked2.txt", "no", 0o644));

        // 3. Heavily diverge /sv1 AND /snap_rw across shared multi-level tree blocks!
        for (0..60) |i| {
            const p = try std.fmt.bufPrint(&name_buf, "/sv1/file_{d:0>3}.bin", .{i});
            if (i % 2 == 0) {
                try fs.writeFile(p, "sv1-mutated-data", 0o644);
            } else {
                try fs.remove(p);
            }
        }
        for (60..120) |i| {
            const p = try std.fmt.bufPrint(&name_buf, "/snap_rw/file_{d:0>3}.bin", .{i});
            if (i % 2 == 0) {
                try fs.writeFile(p, "snap-rw-mutated-data", 0o644);
            } else {
                try fs.remove(p);
            }
        }
        try fs.writeFile("/snap_rw/only_in_snap_rw.txt", "gen2-marker", 0o644);

        // 4. Snapshot of snapshot (/snap_rw -> /snap_gen2)!
        _ = try fs.createSnapshot("/snap_rw", "/snap_gen2", false);

        // 5. Reject deleting root subvol or subvol with nested child subvolume!
        try std.testing.expectError(fs_mod.FsError.Unsupported, fs.deleteSubvolume("/"));
        _ = try fs.createSubvolume("/sv1/nested_child");
        try std.testing.expectError(fs_mod.FsError.NotEmpty, fs.deleteSubvolume("/sv1"));

        // Delete nested child -> delete /sv1 -> delete /snap_rw (shared refs must keep /snap_gen2 & /snap_ro 100% intact!)
        try fs.deleteSubvolume("/sv1/nested_child");
        try fs.deleteSubvolume("/sv1");
        try fs.deleteSubvolume("/snap_rw");

        // Verify /snap_ro still has original file_000.bin and unfrozen.txt, and /snap_gen2 has mutated file_060.bin!
        const ro_f0 = try fs.readFile(alloc, "/snap_ro/file_000.bin");
        defer alloc.free(ro_f0);
        try std.testing.expectEqual(@as(usize, 5120), ro_f0.len);
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, ro_f0[0..4], .little));

        const g2_f60 = try fs.readFile(alloc, "/snap_gen2/file_060.bin");
        defer alloc.free(g2_f60);
        try std.testing.expectEqualStrings("snap-rw-mutated-data", g2_f60);

        const g2_f0 = try fs.readFile(alloc, "/snap_gen2/file_000.bin");
        defer alloc.free(g2_f0);
        try std.testing.expectEqual(@as(usize, 5120), g2_f0.len);

        _ = try fs.verify();
    }

    const abs_img_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, img_path, alloc);
    defer alloc.free(abs_img_raw);
    const wsl_img = try winToWslPathAlloc(alloc, abs_img_raw);
    defer alloc.free(wsl_img);
    const script = try std.fmt.allocPrint(alloc,
        \\IMG='{s}'
        \\btrfs check --readonly --check-data-csum "$IMG"
        \\MNT="$(mktemp -d)"
        \\trap 'umount "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true' EXIT
        \\mount -o loop,ro "$IMG" "$MNT"
        \\SVLIST="$(btrfs subvolume list "$MNT")"
        \\echo "$SVLIST" | grep -q "snap_ro"
        \\echo "$SVLIST" | grep -q "snap_gen2"
        \\echo "$SVLIST" | grep -q "root_snap"
        \\[ ! -e "$MNT/sv1" ]
        \\[ ! -e "$MNT/snap_rw" ]
        \\[ "$(cat "$MNT/snap_ro/unfrozen.txt")" = "unfrozen-ok" ]
        \\[ "$(cat "$MNT/snap_gen2/file_060.bin")" = "snap-rw-mutated-data" ]
        \\[ "$(cat "$MNT/snap_gen2/only_in_snap_rw.txt")" = "gen2-marker" ]
        \\[ "$(stat -c %s "$MNT/snap_ro/file_000.bin")" = "5120" ]
        \\[ "$(stat -c %s "$MNT/snap_gen2/file_219.bin")" = "5120" ]
        \\
    , .{wsl_img});
    defer alloc.free(script);

    const out = try runWslBash(alloc, io, script);
    alloc.free(out);
}

test "Phase 4.3: Reflink zero-copy cloning (full, partial wrapping offset, compressed, COW divergence, source delete)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    const img_path = try copyFixtureToP4Tmp(alloc, io, "rw_base_default.img", "p4_reflink.img");
    defer alloc.free(img_path);

    const orig = try alloc.alloc(u8, 192 * 1024);
    defer alloc.free(orig);
    for (orig, 0..) |*b, i| b.* = @truncate(((i / 4096) * 17 + (i % 251)) & 0xFF);

    const comp_orig = try alloc.alloc(u8, 192 * 1024);
    defer alloc.free(comp_orig);
    const pat = "Reflink compressed zstd shared extent test payload 0123456789!\n";
    var pos: usize = 0;
    while (pos < comp_orig.len) {
        const take = @min(pat.len, comp_orig.len - pos);
        @memcpy(comp_orig[pos .. pos + take], pat[0..take]);
        pos += take;
    }

    var expected_clone_full = try alloc.dupe(u8, orig);
    defer alloc.free(expected_clone_full);
    @memset(expected_clone_full[4096..8192], 0xEE);

    var expected_clone_zstd = try alloc.dupe(u8, comp_orig);
    defer alloc.free(expected_clone_zstd);
    @memset(expected_clone_zstd[8192..12288], 0xCC);

    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
        defer dev_holder.close();
        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        try fs.writeFile("/orig.bin", orig, 0o644);
        try fs.writeFileWithOptions("/orig_zstd.bin", comp_orig, 0o644, .{ .compress = c.compress_zstd });

        try fs.cloneFile("/orig.bin", "/clone_full.bin");
        try fs.cloneFile("/orig_zstd.bin", "/clone_zstd.bin");
        // Partial range where dst_off (0) < src_off (65536): tests wrapping u64 EXTENT_DATA_REF.offset!
        try fs.cloneRange("/orig.bin", "/clone_range.bin", 65536, 0, 65536);

        // Verify zero-copy physical extent sharing!
        const fe_orig = try firstFileExtentOf(fs, alloc, "/orig.bin");
        const fe_clone = try firstFileExtentOf(fs, alloc, "/clone_full.bin");
        try std.testing.expectEqual(fe_orig.disk_bytenr, fe_clone.disk_bytenr);

        const fe_zorig = try firstFileExtentOf(fs, alloc, "/orig_zstd.bin");
        const fe_zclone = try firstFileExtentOf(fs, alloc, "/clone_zstd.bin");
        try std.testing.expectEqual(fe_zorig.disk_bytenr, fe_zclone.disk_bytenr);
        try std.testing.expectEqual(c.compress_zstd, fe_zclone.compression);

        // Mutate clones -> COW must isolate originals!
        var patch_ee: [4096]u8 = @splat(0xEE);
        var patch_cc: [4096]u8 = @splat(0xCC);
        _ = try fs.writeAt("/clone_full.bin", &patch_ee, 4096);
        _ = try fs.writeAt("/clone_zstd.bin", &patch_cc, 8192);

        const orig_after = try fs.readFile(alloc, "/orig.bin");
        defer alloc.free(orig_after);
        try std.testing.expectEqualSlices(u8, orig, orig_after);

        const zorig_after = try fs.readFile(alloc, "/orig_zstd.bin");
        defer alloc.free(zorig_after);
        try std.testing.expectEqualSlices(u8, comp_orig, zorig_after);

        // Delete /orig.bin -> /clone_full.bin and /clone_range.bin must remain 100% intact!
        try fs.remove("/orig.bin");
        _ = try fs.verify();
    }

    const abs_img_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, img_path, alloc);
    defer alloc.free(abs_img_raw);
    const wsl_img = try winToWslPathAlloc(alloc, abs_img_raw);
    defer alloc.free(wsl_img);
    const full_sha = try sha256HexAlloc(alloc, expected_clone_full);
    defer alloc.free(full_sha);
    const range_sha = try sha256HexAlloc(alloc, orig[65536..131072]);
    defer alloc.free(range_sha);
    const zorig_sha = try sha256HexAlloc(alloc, comp_orig);
    defer alloc.free(zorig_sha);
    const zclone_sha = try sha256HexAlloc(alloc, expected_clone_zstd);
    defer alloc.free(zclone_sha);

    const script = try std.fmt.allocPrint(alloc,
        \\IMG='{s}'
        \\btrfs check --readonly --check-data-csum "$IMG"
        \\MNT="$(mktemp -d)"
        \\trap 'umount "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true' EXIT
        \\mount -o loop,ro "$IMG" "$MNT"
        \\[ ! -e "$MNT/orig.bin" ]
        \\[ "$(sha256sum "$MNT/clone_full.bin" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/clone_range.bin" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/orig_zstd.bin" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/clone_zstd.bin" | awk '{{print $1}}')" = "{s}" ]
        \\
    , .{ wsl_img, full_sha, range_sha, zorig_sha, zclone_sha });
    defer alloc.free(script);

    const out = try runWslBash(alloc, io, script);
    alloc.free(out);
}

test "Phase 4.4: Hard links (cross-dir + INODE_EXTREF), XATTR_ITEM + getfattr, and chattr +C/-C/+m + NOCOW snapshot COW fallback" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    const img_path = try copyFixtureToP4Tmp(alloc, io, "rw_base_default.img", "p4_hl_xattr_nocow.img");
    defer alloc.free(img_path);

    const nocow_v1 = try alloc.alloc(u8, 32768);
    defer alloc.free(nocow_v1);
    @memset(nocow_v1, 0x11);

    const nocow_v2 = try alloc.dupe(u8, nocow_v1);
    defer alloc.free(nocow_v2);
    @memset(nocow_v2[4096..12288], 0x22);

    const nocow_v3 = try alloc.dupe(u8, nocow_v2);
    defer alloc.free(nocow_v3);
    @memset(nocow_v3[4096..12288], 0x33);

    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
        defer dev_holder.close();
        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        // 1. Hard links: cross-dir + 80 long-named links in /hl_dir to trigger INODE_EXTREF overflow!
        try fs.mkdir("/hl_dir", 0o755);
        try fs.writeFile("/hl_base.txt", "hardlink-shared-body", 0o644);
        try fs.link("/hl_base.txt", "/hl_dir/hl_cross.txt");

        var lbuf: [128]u8 = undefined;
        for (0..80) |i| {
            const lp = try std.fmt.bufPrint(&lbuf, "/hl_dir/extref_hardlink_entry_{d:0>3}_xxxxxxxxxxxxxxxxxxxx", .{i});
            try fs.link("/hl_base.txt", lp);
        }
        {
            var st = try fs.stat(alloc, "/hl_base.txt");
            defer st.deinit(alloc);
            try std.testing.expectEqual(@as(u32, 82), st.nlink);
        }
        try std.testing.expect((fs.superblock().incompat_flags & c.incompat_extended_iref) != 0);

        // Unlink original + 20 extref links -> nlink must drop cleanly to 61 and data must survive!
        try fs.remove("/hl_base.txt");
        for (60..80) |i| {
            const lp = try std.fmt.bufPrint(&lbuf, "/hl_dir/extref_hardlink_entry_{d:0>3}_xxxxxxxxxxxxxxxxxxxx", .{i});
            try fs.remove(lp);
        }
        {
            var st = try fs.stat(alloc, "/hl_dir/hl_cross.txt");
            defer st.deinit(alloc);
            try std.testing.expectEqual(@as(u32, 61), st.nlink);
            const body = try fs.readFile(alloc, "/hl_dir/hl_cross.txt");
            defer alloc.free(body);
            try std.testing.expectEqualStrings("hardlink-shared-body", body);
        }

        // 2. XATTR_ITEM: set, update, list, get, rm
        try fs.setXattr("/hl_dir/hl_cross.txt", "user.author", "old-val");
        try fs.setXattr("/hl_dir/hl_cross.txt", "user.author", "btrfs-win-zig");
        try fs.setXattr("/hl_dir/hl_cross.txt", "user.phase", "phase4");
        try fs.setXattr("/hl_dir/hl_cross.txt", "user.temp", "delete-me");
        try fs.removeXattr("/hl_dir/hl_cross.txt", "user.temp");

        const xnames = try fs.listXattrs(alloc, "/hl_dir/hl_cross.txt");
        defer {
            for (xnames) |n| alloc.free(n);
            alloc.free(xnames);
        }
        try std.testing.expectEqual(@as(usize, 2), xnames.len);
        try std.testing.expectEqualStrings("user.author", xnames[0]);
        try std.testing.expectEqualStrings("user.phase", xnames[1]);
        const xval = try fs.getXattr(alloc, "/hl_dir/hl_cross.txt", "user.author");
        defer alloc.free(xval);
        try std.testing.expectEqualStrings("btrfs-win-zig", xval);

        // 3. NOCOW (+C): in-place overwrite when exclusive, automatic COW fallback after snapshot!
        try fs.writeFileWithOptions("/nocow.bin", nocow_v1, 0o644, .{ .nocow = true });
        const fe1 = try firstFileExtentOf(fs, alloc, "/nocow.bin");

        var patch22: [8192]u8 = @splat(0x22);
        _ = try fs.writeAt("/nocow.bin", &patch22, 4096);
        const fe2 = try firstFileExtentOf(fs, alloc, "/nocow.bin");
        // Exclusive NOCOW overwrite MUST keep exact same physical disk_bytenr!
        try std.testing.expectEqual(fe1.disk_bytenr, fe2.disk_bytenr);

        // Snapshot `/` -> `/snap_nocow`
        _ = try fs.createSnapshot("/", "/snap_nocow", true);

        // Overwrite again AFTER snapshot -> MUST automatically fall back to COW!
        var patch33: [8192]u8 = @splat(0x33);
        _ = try fs.writeAt("/nocow.bin", &patch33, 4096);

        const live_nocow = try fs.readFile(alloc, "/nocow.bin");
        defer alloc.free(live_nocow);
        try std.testing.expectEqualSlices(u8, nocow_v3, live_nocow);

        const snap_nocow = try fs.readFile(alloc, "/snap_nocow/nocow.bin");
        defer alloc.free(snap_nocow);
        try std.testing.expectEqualSlices(u8, nocow_v2, snap_nocow);

        // 4. Directory +C flag inheritance & -C toggle on file
        try fs.mkdir("/nocow_dir", 0o755);
        try fs.chattr("/nocow_dir", "+C");
        try fs.writeFile("/nocow_dir/inherited.bin", nocow_v1, 0o644);
        {
            var st_inh = try fs.stat(alloc, "/nocow_dir/inherited.bin");
            defer st_inh.deinit(alloc);
            try std.testing.expect((st_inh.flags & c.inode_nodatacow) != 0);
            try std.testing.expect((st_inh.flags & c.inode_nodatasum) != 0);
        }
        // Toggle -C on non-empty file -> must generate CSUM_TREE entries so btrfs check passes!
        try fs.chattr("/nocow_dir/inherited.bin", "-C");
        {
            var st_clr = try fs.stat(alloc, "/nocow_dir/inherited.bin");
            defer st_clr.deinit(alloc);
            try std.testing.expectEqual(@as(u64, 0), st_clr.flags & (c.inode_nodatacow | c.inode_nodatasum));
        }

        _ = try fs.verify();
    }

    const abs_img_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, img_path, alloc);
    defer alloc.free(abs_img_raw);
    const wsl_img = try winToWslPathAlloc(alloc, abs_img_raw);
    defer alloc.free(wsl_img);
    const v2_sha = try sha256HexAlloc(alloc, nocow_v2);
    defer alloc.free(v2_sha);
    const v3_sha = try sha256HexAlloc(alloc, nocow_v3);
    defer alloc.free(v3_sha);

    const script = try std.fmt.allocPrint(alloc,
        \\IMG='{s}'
        \\btrfs check --readonly --check-data-csum "$IMG"
        \\DUMP="$(btrfs inspect-internal dump-tree -t 5 "$IMG")"
        \\echo "$DUMP" | grep -q "INODE_EXTREF"
        \\MNT="$(mktemp -d)"
        \\trap 'umount "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true' EXIT
        \\mount -o loop,ro "$IMG" "$MNT"
        \\[ "$(stat -c %h "$MNT/hl_dir/hl_cross.txt")" = "61" ]
        \\INO1="$(stat -c %i "$MNT/hl_dir/hl_cross.txt")"
        \\INO2="$(stat -c %i "$MNT/hl_dir/extref_hardlink_entry_059_xxxxxxxxxxxxxxxxxxxx")"
        \\[ "$INO1" = "$INO2" ]
        \\[ "$(getfattr --only-values -n user.author "$MNT/hl_dir/hl_cross.txt")" = "btrfs-win-zig" ]
        \\[ "$(getfattr --only-values -n user.phase "$MNT/hl_dir/hl_cross.txt")" = "phase4" ]
        \\! getfattr -n user.temp "$MNT/hl_dir/hl_cross.txt" 2>/dev/null
        \\lsattr "$MNT/nocow.bin" | awk '{{print $1}}' | grep -q "C"
        \\[ "$(sha256sum "$MNT/nocow.bin" | awk '{{print $1}}')" = "{s}" ]
        \\[ "$(sha256sum "$MNT/snap_nocow/nocow.bin" | awk '{{print $1}}')" = "{s}" ]
        \\
    , .{ wsl_img, v3_sha, v2_sha });
    defer alloc.free(script);

    const out = try runWslBash(alloc, io, script);
    alloc.free(out);
}

test "Phase 4.5: dirty log_root detection, fsync log replay, and corrupt log_root safe cleanup" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    // Case A: Construct a valid synthetic fsync log tree (root-of-log-trees -> subvol 5 log tree -> new logged file + xattr + data + csum)
    const img_valid = try copyFixtureToP4Tmp(alloc, io, "rw_base_default.img", "p4_log_valid.img");
    defer alloc.free(img_valid);

    const logged_data = try alloc.alloc(u8, 8192);
    defer alloc.free(logged_data);
    for (logged_data, 0..) |*b, i| b.* = @truncate((i *% 31) +% 5);

    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_valid, false);
        defer dev_holder.close();
        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        // Use SpaceAllocator only to find 2 free metadata blocks + 1 free 8 KiB data extent WITHOUT committing EXTENT_TREE!
        fs.lock.lockExclusive();
        const sa = try fs.ensureSpaceAllocatorLocked();
        const log_root_addr = try sa.allocRange(c.block_group_metadata, fs.sb.nodesize, fs.sb.nodesize);
        const sv_log_addr = try sa.allocRange(c.block_group_metadata, fs.sb.nodesize, fs.sb.nodesize);
        const data_addr = try sa.allocRange(c.block_group_data, logged_data.len, fs.sb.sectorsize);
        const log_gen = fs.sb.generation + 1;
        const meta_uuid = fs.sb.effectiveMetadataUuid();
        const chunk_uuid = fs.chunk_tree_uuid;
        const nodesize = fs.sb.nodesize;
        const csum_type = fs.sb.csum_type;

        // Write logged data bytes directly to free data extent
        const pool = fs.devicePool();
        try fs.chunks.writeLogical(pool, data_addr, logged_data);

        // Compute csums for the 2 sectors
        const csum_sz = try csum.csumSize(csum_type);
        const csum_buf = try alloc.alloc(u8, 2 * csum_sz);
        defer alloc.free(csum_buf);
        for (0..2) |s| {
            const sum = try csum.computeCsum(csum_type, logged_data[s * 4096 .. (s + 1) * 4096]);
            @memcpy(csum_buf[s * csum_sz .. (s + 1) * csum_sz], sum.slice());
        }

        // Build subvol 5 log leaf node with INODE_ITEM(9000), INODE_REF(9000, 256, "fsync_recovered.bin"),
        // XATTR_ITEM(9000, "user.log"="replayed"), EXTENT_DATA(9000, 0), and EXTENT_CSUM(-10, data_addr)
        var sv_log_node: btree.TreeNode = .{
            .header = .{
                .fsid = meta_uuid,
                .bytenr = sv_log_addr,
                .flags = c.header_flag_written | c.header_backref_rev1,
                .chunk_tree_uuid = chunk_uuid,
                .generation = log_gen,
                .owner = c.fs_tree_objectid,
                .level = 0,
            },
        };
        defer sv_log_node.deinit(alloc);

        const now = ondisk.Timespec.nowUtc();
        const log_ino: u64 = 9000;
        const log_inode: ondisk.InodeItem = .{
            .generation = log_gen,
            .transid = log_gen,
            .size = logged_data.len,
            .nbytes = logged_data.len,
            .nlink = 1,
            .mode = c.mode_reg | 0o644,
            .sequence = 1,
            .atime = now,
            .ctime = now,
            .mtime = now,
            .otime = now,
        };
        const in_b = try alloc.dupe(u8, &log_inode.toBytes());
        const iref_b = try ondisk.InodeRef.marshalAll(alloc, &.{.{ .index = 2, .name = "fsync_recovered.bin" }});
        const xattr_b = try ondisk.DirItem.marshalAll(alloc, &.{.{
            .location = .{},
            .transid = log_gen,
            .data_len = 8,
            .name_len = 8,
            .file_type = c.ft_xattr,
            .name = "user.log",
            .data = "replayed",
        }});
        const fe_b = try (ondisk.FileExtent{
            .file_offset = 0,
            .generation = log_gen,
            .ram_bytes = logged_data.len,
            .compression = c.compress_none,
            .extent_type = c.file_extent_reg,
            .disk_bytenr = data_addr,
            .disk_num_bytes = logged_data.len,
            .offset = 0,
            .num_bytes = logged_data.len,
        }).marshal(alloc);
        const csum_dup = try alloc.dupe(u8, csum_buf);

        try sv_log_node.items.append(alloc, .{ .key = .{ .objectid = log_ino, .key_type = c.inode_item_key, .offset = 0 }, .data = in_b });
        try sv_log_node.items.append(alloc, .{ .key = .{ .objectid = log_ino, .key_type = c.inode_ref_key, .offset = 256 }, .data = iref_b });
        try sv_log_node.items.append(alloc, .{ .key = .{ .objectid = log_ino, .key_type = c.xattr_item_key, .offset = csum.nameHash("user.log") }, .data = xattr_b });
        try sv_log_node.items.append(alloc, .{ .key = .{ .objectid = log_ino, .key_type = c.extent_data_key, .offset = 0 }, .data = fe_b });
        try sv_log_node.items.append(alloc, .{ .key = .{ .objectid = c.extent_csum_objectid, .key_type = c.extent_csum_key, .offset = data_addr }, .data = csum_dup });

        const sv_blk = try btree.marshalToBlockNode(alloc, &sv_log_node, nodesize, csum_type);
        defer sv_blk.release();
        try fs.chunks.writeLogical(pool, sv_log_addr, sv_blk.rawBuf());

        // Build root-of-log-trees leaf pointing to subvol 5's log leaf
        var log_root_node: btree.TreeNode = .{
            .header = .{
                .fsid = meta_uuid,
                .bytenr = log_root_addr,
                .flags = c.header_flag_written | c.header_backref_rev1,
                .chunk_tree_uuid = chunk_uuid,
                .generation = log_gen,
                .owner = c.tree_log_objectid,
                .level = 0,
            },
        };
        defer log_root_node.deinit(alloc);
        const sv_log_ri: ondisk.RootItem = .{
            .generation = log_gen,
            .bytenr = sv_log_addr,
            .level = 0,
            .is_v2 = true,
            .generation_v2 = log_gen,
        };
        try log_root_node.items.append(alloc, .{
            .key = .{ .objectid = c.fs_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
            .data = try sv_log_ri.marshal(alloc),
        });

        const lr_blk = try btree.marshalToBlockNode(alloc, &log_root_node, nodesize, csum_type);
        defer lr_blk.release();
        try fs.chunks.writeLogical(pool, log_root_addr, lr_blk.rawBuf());

        // Stamp sb.log_root != 0 directly onto superblocks (simulating crash right after fsync!)
        var dirty_sb = fs.sb;
        dirty_sb.log_root = log_root_addr;
        dirty_sb.log_root_transid = log_gen;
        dirty_sb.log_root_level = 0;
        var raw_sb: [c.superblock_size]u8 = undefined;
        for (c.superblock_offsets) |off| {
            if (off + c.superblock_size > fs.dev.size()) continue;
            try dirty_sb.marshal(off, &raw_sb);
            _ = try fs.dev.writeAt(&raw_sb, off);
        }
        try fs.dev.sync();
        fs.lock.unlockExclusive();
    }

    // Reopen RW -> must automatically detect, replay, and zero sb.log_root!
    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_valid, false);
        defer dev_holder.close();
        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        try std.testing.expect(fs.recovered_dirty_log);
        try std.testing.expectEqual(@as(u64, 0), fs.superblock().log_root);
        try std.testing.expectEqual(@as(u64, 0), fs.superblock().log_root_transid);

        const rec = try fs.readFile(alloc, "/fsync_recovered.bin");
        defer alloc.free(rec);
        try std.testing.expectEqualSlices(u8, logged_data, rec);

        const xval = try fs.getXattr(alloc, "/fsync_recovered.bin", "user.log");
        defer alloc.free(xval);
        try std.testing.expectEqualStrings("replayed", xval);

        _ = try fs.verify();
    }
    try verifyBtrfsCheckOnly(alloc, io, img_valid);

    // Case B: Corrupt/torn log_root -> must gracefully degrade to forced read-only mode without mutating disk!
    const img_corrupt = try copyFixtureToP4Tmp(alloc, io, "rw_base_default.img", "p4_log_corrupt.img");
    defer alloc.free(img_corrupt);
    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_corrupt, false);
        defer dev_holder.close();
        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        var dirty_sb = fs.superblock();
        dirty_sb.log_root = 0xdeadbeef0000; // invalid/unmapped address
        dirty_sb.log_root_transid = dirty_sb.generation + 1;
        dirty_sb.log_root_level = 0;
        var raw_sb: [c.superblock_size]u8 = undefined;
        for (c.superblock_offsets) |off| {
            if (off + c.superblock_size > dev_holder.device().size()) continue;
            try dirty_sb.marshal(off, &raw_sb);
            _ = try dev_holder.device().writeAt(&raw_sb, off);
        }
        try dev_holder.device().sync();
    }
    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_corrupt, false);
        defer dev_holder.close();
        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        try std.testing.expect(!fs.recovered_dirty_log);
        try std.testing.expect(fs.isReadOnly());
        try std.testing.expect(fs.isReadOnlyForced());
        try std.testing.expect(std.mem.indexOf(u8, fs.readOnlyReason(), "log_root") != null);
        // Existing files remain readable while writes are safely rejected with ReadOnlyFs.
        const init_txt = try fs.readFile(alloc, "/init.txt");
        defer alloc.free(init_txt);
        try std.testing.expect(init_txt.len > 0);
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.writeFile("/should_fail.txt", "no", 0o644));
    }
}
