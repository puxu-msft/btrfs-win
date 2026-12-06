const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const mkfs = @import("mkfs.zig");
const check = @import("check.zig");
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const write_mod = @import("write.zig");
const verity = @import("verity.zig");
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

fn compressiblePayload(allocator: std.mem.Allocator, prefix: []const u8, length: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, length + 64);
    var idx: usize = 0;
    while (out.items.len < length) : (idx += 1) {
        var lbuf: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&lbuf, "{s}_ROW_{d:0>5}_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n", .{ prefix, idx }) catch unreachable;
        try out.appendSlice(allocator, line);
    }
    out.shrinkRetainingCapacity(length);
    return out.toOwnedSlice(allocator);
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

fn runWslBashP8(allocator: std.mem.Allocator, io: std.Io, tag: []const u8, script: []const u8) ![]u8 {
    try wsl_test_util.requireWslBtrfs(allocator, io);
    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p8");
    const rel_sh = try std.fmt.allocPrint(allocator, "..\\tmp\\zig-p8\\_p8_{s}.sh", .{tag});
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
        std.debug.print("WSL Phase 8 oracle failed ({s})!\nSTDOUT:\n{s}\nSTDERR:\n{s}\n", .{ tag, res.stdout, res.stderr });
        allocator.free(res.stdout);
        return error.WslOracleFailed;
    }
    return res.stdout;
}

test "Phase 8 unit: offline 7-dim check & -repair (SB mirror, DUP tree mirror, RAID1 data mirror, DEV/BG/SB used, FST, inode nlink/nbytes/dir size)" {
    const alloc = std.testing.allocator;

    // Part A: Single-device 72 MiB DUP volume (has both SB offset 0 at 64 KiB and SB offset 1 at 64 MiB).
    const img = try alloc.alloc(u8, 72 * 1024 * 1024);
    defer alloc.free(img);
    @memset(img, 0);
    var mem_dev = blockdev.MemoryDevice.init(img, 512, false);
    const dev = mem_dev.device();

    _ = try mkfs.format(alloc, &.{dev}, mkfs.defaultMkfsOptions());

    // Fresh empty mkfs volume (empty CSUM_TREE leaf with nritems=0) must pass check cleanly!
    {
        var empty_chk = try check.checkVolume(alloc, &.{dev}, .{ .repair = false, .check_data = true });
        defer empty_chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), empty_chk.errors);
    }

    const payload = try deterministicPayload(alloc, "p8_check_data", 40 * 1024);
    defer alloc.free(payload);

    // Populate files, dirs, hardlinks, subvol, snapshot.
    var target_ino: u64 = 0;
    var dir_ino: u64 = 0;
    var target_meta_bytenr: u64 = 0;
    {
        const fs = try FS.open(alloc, dev);
        defer fs.close();
        try fs.mkdir("/docs", 0o755);
        try fs.writeFile("/docs/alpha.bin", payload, 0o644);
        try fs.link("/docs/alpha.bin", "/docs/alpha_hl.bin");
        _ = try fs.createSubvolume("/sv1");
        try fs.writeFile("/sv1/sub.txt", "subvolume content\n", 0o644);
        _ = try fs.createSnapshot("/sv1", "/sv1_snap", true);

        var fi = try fs.stat(alloc, "/docs/alpha.bin");
        defer fi.deinit(alloc);
        target_ino = fi.ino;
        var dfi = try fs.stat(alloc, "/docs");
        defer dfi.deinit(alloc);
        dir_ino = dfi.ino;
        target_meta_bytenr = fs.superblock().root;
    }

    // Baseline check MUST report 0 errors across all 7 dimensions!
    {
        var base = try check.checkVolume(alloc, &.{dev}, .{ .repair = false, .check_data = true });
        defer base.deinit(alloc);
        if (base.errors != 0) {
            for (base.issues.items) |it| std.debug.print("BASE ISSUE [dim {d}] rep={}: {s}\n", .{ it.dim, it.repaired, it.message });
        }
        try std.testing.expectEqual(@as(usize, 0), base.errors);
        try std.testing.expectEqual(@as(usize, 0), base.remaining);
    }

    // Inject multiple deterministic corruptions via a deliberate raw Tx + direct mirror/SB corruption:
    //  - Dim 2: wrong DEV_ITEM.bytes_used
    //  - Dim 4: wrong BLOCK_GROUP_ITEM.used & wrong SB.bytes_used
    //  - Dim 5: delete FREE_SPACE_EXTENT from FREE_SPACE_TREE
    //  - Dim 7: wrong file inode.nlink, file inode.nbytes, and directory inode.size
    {
        const fs = try FS.open(alloc, dev);
        defer fs.close();
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();

        const t = try Tx.begin(fs);
        defer t.deinit();

        // Corrupt file inode nlink & nbytes + dir inode size in FS_TREE.
        const fs_tree = try t.tree(c.fs_tree_objectid);
        var fin = try write_mod.getInodeTx(fs_tree, target_ino);
        fin.nlink = 99;
        fin.nbytes = 12345;
        const fin_b = fin.toBytes();
        try fs_tree.put(.{ .objectid = target_ino, .key_type = c.inode_item_key, .offset = 0 }, &fin_b);

        var din = try write_mod.getInodeTx(fs_tree, dir_ino);
        din.size = 777;
        const din_b = din.toBytes();
        try fs_tree.put(.{ .objectid = dir_ino, .key_type = c.inode_item_key, .offset = 0 }, &din_b);

        // Corrupt DEV_ITEM.bytes_used in CHUNK_TREE.
        const chunk_tree = try t.tree(c.chunk_tree_objectid);
        const dk: ondisk.DiskKey = .{ .objectid = c.dev_items_objectid, .key_type = c.dev_item_key, .offset = 1 };
        const dhit = (try chunk_tree.get(dk)).?;
        var di = blk: {
            defer dhit.deinit();
            break :blk try ondisk.DevItem.parse(dhit.data);
        };
        di.bytes_used += 1024 * 1024;
        var dibuf: [c.dev_item_size]u8 = undefined;
        di.write(&dibuf);
        try chunk_tree.put(dk, &dibuf);
        fs.devices.items[0].dev_item.bytes_used = di.bytes_used;

        try t.commit(true);

        // Now corrupt BLOCK_GROUP_ITEM.used (first BG) and FST in one more raw commit, plus SB.bytes_used!
        const t2 = try Tx.begin(fs);
        defer t2.deinit();
        const ext_tree = try t2.tree(c.extent_tree_objectid);
        const bg0 = t2.space.groups.items[0].item;
        var bad_bg = bg0;
        bad_bg.used += 4096;
        const bad_bg_b = bad_bg.toBytes();
        try ext_tree.put(.{ .objectid = bg0.start, .key_type = c.block_group_item_key, .offset = bg0.length }, &bad_bg_b);

        // Corrupt FREE_SPACE_TREE for bg0 by deleting its FREE_SPACE_INFO!
        const fst = try t2.tree(c.free_space_tree_objectid);
        _ = try fst.delete(.{ .objectid = bg0.start, .key_type = c.free_space_info_key, .offset = bg0.length });

        try t2.commit(true);

        // Corrupt SB.bytes_used cleanly (valid csum) on SB offset 0, and trash SB offset 1 completely!
        var sb_bad = fs.sb;
        sb_bad.bytes_used += 8192;
        var raw_sb: [c.superblock_size]u8 = undefined;
        try sb_bad.marshal(c.superblock_offset_0, &raw_sb);
        _ = try dev.writeAt(&raw_sb, c.superblock_offset_0);

        var trash_sb: [c.superblock_size]u8 = @splat(0xAA);
        _ = try dev.writeAt(&trash_sb, c.superblock_offset_1);

        // Corrupt mirror #1 of the active ROOT_TREE block (DUP profile has 2 copies)!
        target_meta_bytenr = fs.sb.root;
        const seg = try fs.chunks.mapSegment(target_meta_bytenr, fs.sb.nodesize);
        try std.testing.expectEqual(@as(usize, 2), seg.count);
        var bad_bytes: [64]u8 = @splat(0x5A);
        _ = try dev.writeAt(&bad_bytes, seg.copies[1].offset + 128);
    }

    // 1. Dry-run check MUST detect issues across Dims 1, 2, 3, 4, 5, 7!
    {
        var dry = try check.checkVolume(alloc, &.{dev}, .{ .repair = false, .check_data = true });
        defer dry.deinit(alloc);
        try std.testing.expect(dry.errors >= 8);
        try std.testing.expectEqual(@as(usize, 0), dry.repaired);
        try std.testing.expectEqual(dry.errors, dry.remaining);
        try std.testing.expect(dry.dim_errors[0] >= 1); // Dim 1: backup SB
        try std.testing.expect(dry.dim_errors[1] >= 1); // Dim 2: DEV_ITEM.bytes_used
        try std.testing.expect(dry.dim_errors[2] >= 1); // Dim 3: DUP tree mirror #1
        try std.testing.expect(dry.dim_errors[3] >= 2); // Dim 4: BG.used + SB.bytes_used
        try std.testing.expect(dry.dim_errors[4] >= 1); // Dim 5: FREE_SPACE_TREE
        try std.testing.expect(dry.dim_errors[6] >= 3); // Dim 7: nlink + nbytes + dir size
    }

    // 2. check -repair -data MUST fix all injected faults with remaining == 0!
    {
        var rep = try check.checkVolume(alloc, &.{dev}, .{ .repair = true, .check_data = true });
        defer rep.deinit(alloc);
        try std.testing.expect(rep.repaired >= 8);
        try std.testing.expectEqual(@as(usize, 0), rep.remaining);
    }

    // 3. Re-run dry-run check -> 0 errors, and verify user data intact!
    {
        var post = try check.checkVolume(alloc, &.{dev}, .{ .repair = false, .check_data = true });
        defer post.deinit(alloc);
        if (post.errors != 0) {
            for (post.issues.items) |it| std.debug.print("POST ISSUE [dim {d}] rep={}: {s}\n", .{ it.dim, it.repaired, it.message });
        }
        try std.testing.expectEqual(@as(usize, 0), post.errors);
        try std.testing.expectEqual(@as(usize, 0), post.remaining);

        const fs = try FS.open(alloc, dev);
        defer fs.close();
        const got = try fs.readFile(alloc, "/docs/alpha.bin");
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, payload, got);
        _ = try fs.verify();
    }

    // Part B: 2-disk RAID1 data mirror corruption -> Dim 6 `-data` detects and `-repair` heals!
    {
        const d1_buf = try alloc.alloc(u8, 32 * 1024 * 1024);
        defer alloc.free(d1_buf);
        const d2_buf = try alloc.alloc(u8, 32 * 1024 * 1024);
        defer alloc.free(d2_buf);
        @memset(d1_buf, 0);
        @memset(d2_buf, 0);
        var m1 = blockdev.MemoryDevice.init(d1_buf, 512, false);
        var m2 = blockdev.MemoryDevice.init(d2_buf, 512, false);
        const devs = [_]blockdev.Device{ m1.device(), m2.device() };

        var opts = mkfs.defaultMkfsOptions();
        opts.data_profile = c.block_group_raid1;
        opts.metadata_profile = c.block_group_raid1;
        _ = try mkfs.format(alloc, &devs, opts);

        var data_phys_off: u64 = 0;
        var data_phys_devid: u64 = 0;
        {
            const fs = try FS.openMulti(alloc, &devs, .{});
            defer fs.close();
            try fs.writeFile("/mirror.bin", payload, 0o644);

            // Locate mirror #1 of /mirror.bin's data extent and corrupt it directly.
            fs.lock.lockShared();
            defer fs.lock.unlockShared();
            var r = try fs.resolvePathLocked(alloc, fs.default_subvol, "/mirror.bin");
            defer r.deinit(alloc);
            const ri = fs.subvols.get(r.subvol_id).?;
            const hit = (try fs.search(ri.bytenr, .{ .objectid = r.ino, .key_type = c.extent_data_key, .offset = 0 })).?;
            defer hit.deinit();
            const fe = try ondisk.FileExtent.parse(0, hit.data);
            const seg = try fs.chunks.mapSegment(fe.disk_bytenr, 4096);
            try std.testing.expectEqual(@as(usize, 2), seg.count);
            data_phys_devid = seg.copies[1].devid;
            data_phys_off = seg.copies[1].offset;
        }
        var junk: [4096]u8 = @splat(0xDE);
        const target_dev = if (data_phys_devid == 1) m1.device() else m2.device();
        _ = try target_dev.writeAt(&junk, data_phys_off);

        var dry_d = try check.checkVolume(alloc, &devs, .{ .repair = false, .check_data = true });
        defer dry_d.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), dry_d.dim_errors[5]); // Dim 6
        try std.testing.expectEqual(@as(usize, 1), dry_d.remaining);

        var fix_d = try check.checkVolume(alloc, &devs, .{ .repair = true, .check_data = true });
        defer fix_d.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), fix_d.repaired);
        try std.testing.expectEqual(@as(usize, 0), fix_d.remaining);

        var clean_d = try check.checkVolume(alloc, &devs, .{ .repair = false, .check_data = true });
        defer clean_d.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), clean_d.errors);
    }
}

test "Phase 8 unit: graceful read-only degradation (unknown CompatROFlags, corrupt log_root) and unknown IncompatFlags rejection" {
    const alloc = std.testing.allocator;
    const base_img = try alloc.alloc(u8, 32 * 1024 * 1024);
    defer alloc.free(base_img);
    @memset(base_img, 0);
    {
        var md = blockdev.MemoryDevice.init(base_img, 512, false);
        _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());
        const fs = try FS.open(alloc, md.device());
        defer fs.close();
        try fs.writeFile("/hello.txt", "phase8-ro-degrade\n", 0o644);
    }

    // Case 1: Unknown CompatROFlags (bit 31) -> graceful forced read-only, NOT mount failure!
    {
        const img = try alloc.dupe(u8, base_img);
        defer alloc.free(img);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        const dev = md.device();
        var raw_sb: [c.superblock_size]u8 = undefined;
        _ = try dev.readAt(&raw_sb, c.superblock_offset_0);
        var sb = try ondisk.Superblock.parse(&raw_sb, c.superblock_offset_0);
        sb.compat_ro_flags |= (@as(u64, 1) << 31);
        try sb.marshal(c.superblock_offset_0, &raw_sb);
        _ = try dev.writeAt(&raw_sb, c.superblock_offset_0);

        const fs = try FS.open(alloc, dev);
        defer fs.close();
        try std.testing.expect(fs.isReadOnly());
        try std.testing.expect(fs.isReadOnlyForced());
        try std.testing.expect(std.mem.indexOf(u8, fs.readOnlyReason(), "compat_ro_flags") != null);

        const data = try fs.readFile(alloc, "/hello.txt");
        defer alloc.free(data);
        try std.testing.expectEqualStrings("phase8-ro-degrade\n", data);
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.writeFile("/nope.txt", "x", 0o644));

        // Offline check -repair MUST also reject forced-RO unknown compat_ro_flags without mutating superblock!
        var sb_before: [c.superblock_size]u8 = undefined;
        _ = try dev.readAt(&sb_before, c.superblock_offset_0);
        try std.testing.expectError(
            fs_mod.FsError.ReadOnlyFs,
            check.checkVolume(alloc, &.{dev}, .{ .repair = true, .check_data = false }),
        );
        var sb_after: [c.superblock_size]u8 = undefined;
        _ = try dev.readAt(&sb_after, c.superblock_offset_0);
        try std.testing.expectEqualSlices(u8, &sb_before, &sb_after);
    }

    // Case 2: Corrupt/unreplayable log_root -> graceful forced read-only without mutating disk!
    {
        const img = try alloc.dupe(u8, base_img);
        defer alloc.free(img);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        const dev = md.device();
        var raw_sb: [c.superblock_size]u8 = undefined;
        _ = try dev.readAt(&raw_sb, c.superblock_offset_0);
        var sb = try ondisk.Superblock.parse(&raw_sb, c.superblock_offset_0);
        sb.log_root = 0xdeadbeef0000;
        sb.log_root_transid = sb.generation + 1;
        try sb.marshal(c.superblock_offset_0, &raw_sb);
        _ = try dev.writeAt(&raw_sb, c.superblock_offset_0);

        const fs = try FS.open(alloc, dev);
        defer fs.close();
        try std.testing.expect(fs.isReadOnly());
        try std.testing.expect(fs.isReadOnlyForced());
        try std.testing.expect(std.mem.indexOf(u8, fs.readOnlyReason(), "log_root") != null);
        // Superblock log_root must NOT have been wiped on disk.
        try std.testing.expectEqual(@as(u64, 0xdeadbeef0000), fs.superblock().log_root);
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.writeFile("/nope.txt", "x", 0o644));

        const data = try fs.readFile(alloc, "/hello.txt");
        defer alloc.free(data);
        try std.testing.expectEqualStrings("phase8-ro-degrade\n", data);
        try std.testing.expectError(
            fs_mod.FsError.ReadOnlyFs,
            check.checkVolume(alloc, &.{dev}, .{ .repair = true, .check_data = false }),
        );
    }

    // Case 3: Unknown IncompatFlags (bit 30) -> safely rejected with FsError.Unsupported!
    {
        const img = try alloc.dupe(u8, base_img);
        defer alloc.free(img);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        const dev = md.device();
        var raw_sb: [c.superblock_size]u8 = undefined;
        _ = try dev.readAt(&raw_sb, c.superblock_offset_0);
        var sb = try ondisk.Superblock.parse(&raw_sb, c.superblock_offset_0);
        sb.incompat_flags |= (@as(u64, 1) << 30);
        try sb.marshal(c.superblock_offset_0, &raw_sb);
        _ = try dev.writeAt(&raw_sb, c.superblock_offset_0);

        try std.testing.expectError(fs_mod.FsError.Unsupported, FS.open(alloc, dev));
    }
}

test "Phase 8 unit: 16 KiB and 64 KiB large sectors (mkfs, COW RW, zlib/lzo/zstd, fs-verity, scrub, offline check)" {
    const alloc = std.testing.allocator;
    const raw_payload = try deterministicPayload(alloc, "p8_big_sector_raw", 200 * 1024 + 333);
    defer alloc.free(raw_payload);
    const comp_payload = try compressiblePayload(alloc, "P8_BIG_SECTOR_COMP", 256 * 1024);
    defer alloc.free(comp_payload);

    for ([_]u32{ 16384, 65536 }) |ss| {
        const img = try alloc.alloc(u8, 64 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        const dev = md.device();

        var opts = mkfs.defaultMkfsOptions();
        opts.sector_size = ss;
        opts.node_size = 0; // auto-elevate to @max(16384, ss)
        const rep = try mkfs.format(alloc, &.{dev}, opts);
        try std.testing.expectEqual(ss, rep.sector_size);
        try std.testing.expectEqual(ss, rep.node_size);

        {
            const fs = try FS.open(alloc, dev);
            defer fs.close();

            try fs.mkdir("/big", 0o755);
            try fs.writeFile("/big/raw.bin", raw_payload, 0o644);
            // Partial overwrite crossing sector boundaries!
            const patch = try deterministicPayload(alloc, "p8_patch", 20 * 1024);
            defer alloc.free(patch);
            const expected_raw = try alloc.dupe(u8, raw_payload);
            defer alloc.free(expected_raw);
            @memcpy(expected_raw[ss - 123 .. ss - 123 + patch.len], patch);
            _ = try fs.writeAt("/big/raw.bin", patch, ss - 123);

            try fs.writeFileWithOptions("/big/zlib.txt", comp_payload, 0o644, .{ .compress = c.compress_zlib });
            try fs.writeFileWithOptions("/big/lzo.txt", comp_payload, 0o644, .{ .compress = c.compress_lzo });
            try fs.writeFileWithOptions("/big/zstd.txt", comp_payload, 0o644, .{ .compress = c.compress_zstd });

            // Verify reads for raw + all 3 compressed formats.
            const got_raw = try fs.readFile(alloc, "/big/raw.bin");
            defer alloc.free(got_raw);
            try std.testing.expectEqualSlices(u8, expected_raw, got_raw);
            for ([_][]const u8{ "/big/zlib.txt", "/big/lzo.txt", "/big/zstd.txt" }) |cp| {
                const got_c = try fs.readFile(alloc, cp);
                defer alloc.free(got_c);
                try std.testing.expectEqualSlices(u8, comp_payload, got_c);
            }

            // Enable & measure fs-verity on large-sector file!
            const d_en = try fs.enableVerity("/big/raw.bin");
            const d_ms = try fs.measureVerity("/big/raw.bin");
            try std.testing.expectEqualStrings(&d_en, &d_ms);
            const expected_v = try verity.computeFsVerityDigest(alloc, expected_raw);
            try std.testing.expectEqualStrings(&expected_v, &d_ms);
            const got_v = try fs.readFile(alloc, "/big/raw.bin");
            defer alloc.free(got_v);
            try std.testing.expectEqualSlices(u8, expected_raw, got_v);

            // Scrub & internal verify.
            const srep = try fs.scrub(false);
            try std.testing.expectEqual(@as(usize, 0), srep.corrupt_mirrors);
            try std.testing.expectEqual(@as(usize, 0), srep.unrepairable_errors);
            _ = try fs.verify();
        }

        // Offline 7-dim check with `-data` MUST pass with 0 errors!
        var crep = try check.checkVolume(alloc, &.{dev}, .{ .repair = false, .check_data = true });
        defer crep.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), crep.errors);
    }
}

test "Phase 8 WSL2: bidirectional 16 KiB & 64 KiB large sector interop with Linux 6.18 mkfs.btrfs and btrfs check" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslBtrfs(alloc, io);

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p8");
    const raw_payload = try deterministicPayload(alloc, "p8_wsl_big_raw", 192 * 1024 + 511);
    defer alloc.free(raw_payload);
    const comp_payload = try compressiblePayload(alloc, "P8_WSL_BIG_COMP", 256 * 1024);
    defer alloc.free(comp_payload);

    for ([_]u32{ 16384, 65536 }) |ss| {
        // Direction A: Zig native `mkfs -sectorsize 16384|65536` -> Zig RW + compress + verity -> Linux 6.18 `btrfs check --readonly --check-data-csum`!
        const zig_img = try std.fmt.allocPrint(alloc, "..\\tmp\\zig-p8\\zig_s{d}.img", .{ss});
        defer alloc.free(zig_img);
        defer std.Io.Dir.cwd().deleteFile(io, zig_img) catch {};

        var opts = mkfs.defaultMkfsOptions();
        opts.sector_size = ss;
        opts.node_size = ss;
        opts.label = "zig-bigsec";
        _ = try mkfs.prepareAndFormatPaths(alloc, &.{zig_img}, 96 * 1024 * 1024, false, false, true, opts);

        {
            var dset = try blockdev.OpenedDeviceSet.openPaths(alloc, &.{zig_img}, false);
            defer dset.close();
            const fs = try FS.openMulti(alloc, dset.devices(), .{});
            defer fs.close();

            try fs.mkdir("/data", 0o755);
            try fs.writeFile("/data/raw.bin", raw_payload, 0o644);
            try fs.writeFileWithOptions("/data/zstd.txt", comp_payload, 0o644, .{ .compress = c.compress_zstd });
            try fs.writeFileWithOptions("/data/zlib.txt", comp_payload, 0o644, .{ .compress = c.compress_zlib });
            try fs.writeFileWithOptions("/data/lzo.txt", comp_payload, 0o644, .{ .compress = c.compress_lzo });
            _ = try fs.createSubvolume("/sv");
            try fs.writeFile("/sv/v.bin", raw_payload[0..65536], 0o644);
            _ = try fs.enableVerity("/sv/v.bin");
            _ = try fs.createSnapshot("/sv", "/sv_ro", true);
        }

        // Offline Zig check must report 0 errors.
        {
            var dset = try blockdev.OpenedDeviceSet.openPaths(alloc, &.{zig_img}, true);
            defer dset.close();
            var crep = try check.checkVolume(alloc, dset.devices(), .{ .repair = false, .check_data = true });
            defer crep.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 0), crep.errors);
        }

        // Linux 6.18 btrfs check --readonly --check-data-csum must pass 0 errors!
        {
            const abs_raw = try std.Io.Dir.cwd().realPathFileAlloc(io, zig_img, alloc);
            defer alloc.free(abs_raw);
            const wsl_img = try winToWslPathAlloc(alloc, abs_raw);
            defer alloc.free(wsl_img);
            const script = try std.fmt.allocPrint(alloc, "btrfs check --readonly --check-data-csum '{s}'\n", .{wsl_img});
            defer alloc.free(script);
            const tag = try std.fmt.allocPrint(alloc, "zig_s{d}", .{ss});
            defer alloc.free(tag);
            const out = try runWslBashP8(alloc, io, tag, script);
            alloc.free(out);
        }

        // Direction B: Linux 6.18 `mkfs.btrfs -s 16384|65536` -> Zig RW + compress + check -> Linux 6.18 `btrfs check --readonly --check-data-csum`!
        const lin_img = try std.fmt.allocPrint(alloc, "..\\tmp\\zig-p8\\lin_s{d}.img", .{ss});
        defer alloc.free(lin_img);
        defer std.Io.Dir.cwd().deleteFile(io, lin_img) catch {};
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lin_img, .data = &.{} });
        const abs_lin = try std.Io.Dir.cwd().realPathFileAlloc(io, lin_img, alloc);
        defer alloc.free(abs_lin);
        const wsl_lin = try winToWslPathAlloc(alloc, abs_lin);
        defer alloc.free(wsl_lin);

        {
            const mk_script = try std.fmt.allocPrint(alloc,
                \\truncate -s 128M '{s}'
                \\mkfs.btrfs -q -f -s {d} -n {d} '{s}'
                \\
            , .{ wsl_lin, ss, ss, wsl_lin });
            defer alloc.free(mk_script);
            const tag = try std.fmt.allocPrint(alloc, "mk_lin_s{d}", .{ss});
            defer alloc.free(tag);
            const out = try runWslBashP8(alloc, io, tag, mk_script);
            alloc.free(out);
        }

        {
            var dset = try blockdev.OpenedDeviceSet.openPaths(alloc, &.{lin_img}, false);
            defer dset.close();
            const fs = try FS.openMulti(alloc, dset.devices(), .{});
            defer fs.close();
            try std.testing.expectEqual(ss, fs.superblock().sectorsize);
            try fs.writeFile("/from_zig.bin", raw_payload, 0o644);
            try fs.writeFileWithOptions("/from_zig_zstd.txt", comp_payload, 0o644, .{ .compress = c.compress_zstd });
            try fs.writeFileWithOptions("/from_zig_lzo.txt", comp_payload, 0o644, .{ .compress = c.compress_lzo });
            const got = try fs.readFile(alloc, "/from_zig_lzo.txt");
            defer alloc.free(got);
            try std.testing.expectEqualSlices(u8, comp_payload, got);
        }

        {
            var dset = try blockdev.OpenedDeviceSet.openPaths(alloc, &.{lin_img}, true);
            defer dset.close();
            var crep = try check.checkVolume(alloc, dset.devices(), .{ .repair = false, .check_data = true });
            defer crep.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 0), crep.errors);
        }

        {
            const chk_script = try std.fmt.allocPrint(alloc, "btrfs check --readonly --check-data-csum '{s}'\n", .{wsl_lin});
            defer alloc.free(chk_script);
            const tag = try std.fmt.allocPrint(alloc, "chk_lin_s{d}", .{ss});
            defer alloc.free(tag);
            const out = try runWslBashP8(alloc, io, tag, chk_script);
            alloc.free(out);
        }
    }
}
