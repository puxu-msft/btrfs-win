const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const mkfs = @import("mkfs.zig");
const write_mod = @import("write.zig");
const check = @import("check.zig");
const rescue = @import("rescue.zig");
const sendrecv = @import("sendrecv.zig");
const metrics = @import("metrics.zig");

const InspectedExt = struct {
    extent_type: u8,
    compression: u8,
    ram_bytes: u64,
    inline_len: usize,
};

fn inspectFileExtents(alloc: std.mem.Allocator, fs: *FS, path: []const u8) !struct { inode: ondisk.InodeItem, exts: []InspectedExt } {
    if (!fs.isReadOnly()) try fs.flush(true);
    fs.lock.lockShared();
    defer fs.lock.unlockShared();

    var resolved = try fs.resolvePathLocked(alloc, fs.defaultSubvolId(), path);
    defer resolved.deinit(alloc);
    const ri = fs.getSubvolRootLocked(resolved.subvol_id) orelse return error.MissingSubvol;

    const Ctx = struct {
        alloc: std.mem.Allocator,
        list: std.ArrayList(InspectedExt) = .empty,
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
            try ctx.list.append(ctx.alloc, .{
                .extent_type = fe.extent_type,
                .compression = fe.compression,
                .ram_bytes = fe.ram_bytes,
                .inline_len = fe.inline_data.len,
            });
        }
    };
    var ctx: Ctx = .{ .alloc = alloc };
    errdefer ctx.list.deinit(alloc);
    try fs.scanRange(
        ri.bytenr,
        .{ .objectid = resolved.ino, .key_type = c.extent_data_key, .offset = 0 },
        .{ .objectid = resolved.ino, .key_type = c.extent_data_key, .offset = std.math.maxInt(u64) },
        &ctx,
        Ctx.onItem,
    );
    return .{ .inode = resolved.item, .exts = try ctx.list.toOwnedSlice(alloc) };
}

fn makeCompressible(alloc: std.mem.Allocator, len: usize, tag: []const u8) ![]u8 {
    var pat_buf: [128]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "BTRFS_ZIG_INLINE_{s}_0123456789_ABCDEF!\n", .{tag}) catch unreachable;
    const out = try alloc.alloc(u8, len);
    for (out, 0..) |*b, i| b.* = pat[i % pat.len];
    return out;
}

fn makeRandom(alloc: std.mem.Allocator, len: usize, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const out = try alloc.alloc(u8, len);
    prng.random().bytes(out);
    return out;
}

fn stampAllSuperblocksLogRoot(dev: blockdev.Device, log_root: u64, transid: u64, level: u8) !void {
    var raw: [c.superblock_size]u8 = undefined;
    _ = try dev.readAt(&raw, c.superblock_offset_0);
    var sb = try ondisk.Superblock.parse(&raw, c.superblock_offset_0);
    sb.log_root = log_root;
    sb.log_root_transid = transid;
    sb.log_root_level = level;
    for (c.superblock_offsets) |off| {
        if (off + c.superblock_size > dev.size()) continue;
        try sb.marshal(off, &raw);
        _ = try dev.writeAt(&raw, off);
    }
    try dev.sync();
}

test "Issue #7: compressed inline extents (zstd, zlib, lzo) lifecycle, boundaries, and metrics" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        algo: u8,
        incompat: u64,
    }{
        .{ .name = "zstd", .algo = c.compress_zstd, .incompat = c.incompat_compress_zstd },
        .{ .name = "zlib", .algo = c.compress_zlib, .incompat = 0 },
        .{ .name = "lzo", .algo = c.compress_lzo, .incompat = c.incompat_compress_lzo },
    };

    for (cases) |tc| {
        const img = try alloc.alloc(u8, 64 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);

        var md = blockdev.MemoryDevice.init(img, 512, false);
        const dev = md.device();
        _ = try mkfs.format(alloc, &.{dev}, mkfs.defaultMkfsOptions());

        const fs = try FS.openWithOptions(alloc, dev, .{
            .compress = tc.algo,
            .writeback = true,
            .async_writeback = false,
        });
        defer fs.close();

        // 1. Compressible small files across thresholds: 1200B, 2048B, 3420B, 4096B
        const sizes = [_]usize{ 1200, 2048, 3420, 4096 };
        var comp_1200: []u8 = &.{};
        defer alloc.free(comp_1200);
        var comp_2048: []u8 = &.{};
        defer alloc.free(comp_2048);
        var comp_3420: []u8 = &.{};
        defer alloc.free(comp_3420);
        var comp_4096: []u8 = &.{};
        defer alloc.free(comp_4096);

        for (sizes) |sz| {
            var pbuf: [64]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "/comp_{d}.txt", .{sz}) catch unreachable;
            const data = try makeCompressible(alloc, sz, tc.name);
            switch (sz) {
                1200 => comp_1200 = data,
                2048 => comp_2048 = data,
                3420 => comp_3420 = data,
                4096 => comp_4096 = data,
                else => unreachable,
            }
            try fs.writeFile(p, data, 0o644);
        }

        // 2. Over sectorSize (4097B) -> regular extent
        const over_4097 = try makeCompressible(alloc, 4097, tc.name);
        defer alloc.free(over_4097);
        try fs.writeFile("/over_4097.txt", over_4097, 0o644);

        // 3. Incompressible fallbacks: 1024B random -> uncompressed inline; 3072B random -> regular
        const rand_1024 = try makeRandom(alloc, 1024, @as(u64, 100) + tc.algo);
        defer alloc.free(rand_1024);
        try fs.writeFile("/rand_1024.bin", rand_1024, 0o644);

        const rand_3072 = try makeRandom(alloc, 3072, @as(u64, 200) + tc.algo);
        defer alloc.free(rand_3072);
        try fs.writeFile("/rand_3072.bin", rand_3072, 0o644);

        // 4. INODE_NOCOMPRESS (+m) and INODE_NODATACOW (+C)
        try fs.createFile("/nocomp.txt", 0o644);
        try fs.chattr("/nocomp.txt", "+m");
        _ = try fs.writeAt("/nocomp.txt", comp_1200, 0);

        try write_mod.writeFileWithOptions(fs, "/nocow.txt", comp_1200, 0o644, .{ .nocow = true });

        try fs.flush(true);

        if (tc.incompat != 0) {
            try std.testing.expect((fs.superblock().incompat_flags & tc.incompat) != 0);
        }

        for (sizes) |sz| {
            var pbuf: [64]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "/comp_{d}.txt", .{sz}) catch unreachable;
            const info = try inspectFileExtents(alloc, fs, p);
            defer alloc.free(info.exts);
            try std.testing.expectEqual(@as(usize, 1), info.exts.len);
            try std.testing.expectEqual(c.file_extent_inline, info.exts[0].extent_type);
            try std.testing.expectEqual(tc.algo, info.exts[0].compression);
            try std.testing.expectEqual(@as(u64, sz), info.exts[0].ram_bytes);
            try std.testing.expectEqual(@as(u64, sz), info.inode.size);
            try std.testing.expectEqual(@as(u64, sz), info.inode.nbytes);
            try std.testing.expect(info.exts[0].inline_len < sz);
        }

        {
            const info = try inspectFileExtents(alloc, fs, "/over_4097.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_reg, info.exts[0].extent_type);
        }
        {
            const info = try inspectFileExtents(alloc, fs, "/rand_1024.bin");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_inline, info.exts[0].extent_type);
            try std.testing.expectEqual(c.compress_none, info.exts[0].compression);
            try std.testing.expectEqual(@as(u64, 1024), info.inode.nbytes);
        }
        {
            const info = try inspectFileExtents(alloc, fs, "/rand_3072.bin");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_reg, info.exts[0].extent_type);
        }
        {
            const info = try inspectFileExtents(alloc, fs, "/nocomp.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_inline, info.exts[0].extent_type);
            try std.testing.expectEqual(c.compress_none, info.exts[0].compression);
        }
        {
            const info = try inspectFileExtents(alloc, fs, "/nocow.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_reg, info.exts[0].extent_type);
        }

        // 5. Partial mid-file overwrite on /comp_3420.txt -> stays compressed inline!
        const patch = "PATCHED_MID_SECTION!";
        _ = try fs.writeAt("/comp_3420.txt", patch, 500);
        @memcpy(comp_3420[500 .. 500 + patch.len], patch);
        {
            const info = try inspectFileExtents(alloc, fs, "/comp_3420.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(@as(usize, 1), info.exts.len);
            try std.testing.expectEqual(c.file_extent_inline, info.exts[0].extent_type);
            try std.testing.expectEqual(tc.algo, info.exts[0].compression);
            try std.testing.expectEqual(@as(u64, 3420), info.inode.nbytes);
        }

        // 6. Overwrite /comp_3420.txt with random 3420B -> promotes cleanly to regular!
        const rand_over = try makeRandom(alloc, 3420, @as(u64, 300) + tc.algo);
        defer alloc.free(rand_over);
        _ = try fs.writeAt("/comp_3420.txt", rand_over, 0);
        {
            const info = try inspectFileExtents(alloc, fs, "/comp_3420.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_reg, info.exts[0].extent_type);
            try std.testing.expectEqual(@as(u64, 4096), info.inode.nbytes);
        }

        // 7. Append past sectorSize on /comp_1200.txt -> promotes inline to regular with exact nbytes!
        const tail = try makeRandom(alloc, 5000, @as(u64, 400) + tc.algo);
        defer alloc.free(tail);
        _ = try fs.writeAt("/comp_1200.txt", tail, 1200);
        {
            const info = try inspectFileExtents(alloc, fs, "/comp_1200.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_reg, info.exts[0].extent_type);
            try std.testing.expectEqual(@as(u64, 6200), info.inode.size);
            try std.testing.expectEqual(@as(u64, 8192), info.inode.nbytes);
        }

        // 8. Truncate shrink on /comp_4096.txt (4096 -> 1500), reflink clone, and grow /comp_2048.txt (2048 -> 3000 -> 6000)
        try fs.truncate("/comp_4096.txt", 1500);
        {
            const info = try inspectFileExtents(alloc, fs, "/comp_4096.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_inline, info.exts[0].extent_type);
            try std.testing.expectEqual(tc.algo, info.exts[0].compression);
            try std.testing.expectEqual(@as(u64, 1500), info.inode.nbytes);
        }

        try fs.cloneFile("/comp_4096.txt", "/cloned_inline.txt");
        {
            const info = try inspectFileExtents(alloc, fs, "/cloned_inline.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_inline, info.exts[0].extent_type);
            try std.testing.expectEqual(tc.algo, info.exts[0].compression);
            try std.testing.expectEqual(@as(u64, 1500), info.inode.nbytes);
        }

        // chattr +C on a compressed inline file must promote to regular with exact nbytes == 4096!
        try fs.chattr("/cloned_inline.txt", "+C");
        {
            const info = try inspectFileExtents(alloc, fs, "/cloned_inline.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_reg, info.exts[0].extent_type);
            try std.testing.expectEqual(@as(u64, 4096), info.inode.nbytes);
        }

        try fs.truncate("/comp_2048.txt", 3000);
        {
            const info = try inspectFileExtents(alloc, fs, "/comp_2048.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_inline, info.exts[0].extent_type);
            try std.testing.expectEqual(tc.algo, info.exts[0].compression);
            try std.testing.expectEqual(@as(u64, 3000), info.inode.nbytes);
        }

        try fs.truncate("/comp_2048.txt", 6000);
        {
            const info = try inspectFileExtents(alloc, fs, "/comp_2048.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(c.file_extent_reg, info.exts[0].extent_type);
            try std.testing.expectEqual(@as(u64, 6000), info.inode.size);
            try std.testing.expectEqual(@as(u64, 4096), info.inode.nbytes);
        }

        // Verify readback, verify(), check(-data), and metrics JSON
        const got_clone = try fs.readFile(alloc, "/cloned_inline.txt");
        defer alloc.free(got_clone);
        try std.testing.expectEqualSlices(u8, comp_4096[0..1500], got_clone);

        const got_3420 = try fs.readFile(alloc, "/comp_3420.txt");
        defer alloc.free(got_3420);
        try std.testing.expectEqualSlices(u8, rand_over, got_3420);

        const got_1200 = try fs.readFile(alloc, "/comp_1200.txt");
        defer alloc.free(got_1200);
        try std.testing.expectEqualSlices(u8, comp_1200, got_1200[0..1200]);
        try std.testing.expectEqualSlices(u8, tail, got_1200[1200..6200]);

        _ = try fs.verify();
        var chk = try check.checkVolume(alloc, &.{dev}, .{ .check_data = true });
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.errors);
        try std.testing.expectEqual(@as(usize, 0), chk.remaining);

        try std.testing.expect(fs.metrics.compress_inline_hits.load(.monotonic) >= 4);
        const snap_in = fs.buildMetricsSnapshotInput(0, null, null, null, 1024, 262_144, false, true);
        const snap_json = try metrics.serializeMetricsSnapshotJson(alloc, snap_in);
        defer alloc.free(snap_json);
        try std.testing.expect(std.mem.indexOf(u8, snap_json, "\"compress_inline_hits\":") != null);
    }

    // Regression: 64 KiB sector compressed inline extent sent via Send v1 (u16 TLV chunking).
    {
        const img64 = try alloc.alloc(u8, 128 * 1024 * 1024);
        defer alloc.free(img64);
        @memset(img64, 0);
        var md64 = blockdev.MemoryDevice.init(img64, 512, false);
        const dev64 = md64.device();
        var mk64 = mkfs.defaultMkfsOptions();
        mk64.sector_size = 65536;
        mk64.node_size = 65536;
        _ = try mkfs.format(alloc, &.{dev64}, mk64);

        const fs64 = try FS.openWithOptions(alloc, dev64, .{
            .compress = c.compress_zstd,
            .writeback = true,
            .async_writeback = false,
        });
        defer fs64.close();

        _ = try fs64.createSubvolume("/sv64");
        const payload64 = try makeCompressible(alloc, 65536, "v1_64k");
        defer alloc.free(payload64);
        try fs64.writeFile("/sv64/full64k.txt", payload64, 0o644);
        try fs64.flush(true);
        {
            const info = try inspectFileExtents(alloc, fs64, "/sv64/full64k.txt");
            defer alloc.free(info.exts);
            try std.testing.expectEqual(@as(usize, 1), info.exts.len);
            try std.testing.expectEqual(c.file_extent_inline, info.exts[0].extent_type);
            try std.testing.expectEqual(c.compress_zstd, info.exts[0].compression);
            try std.testing.expectEqual(@as(u64, 65536), info.inode.nbytes);
        }
        try fs64.setSubvolumeReadOnly("/sv64", true);
        var stream_w = std.Io.Writer.Allocating.init(alloc);
        defer stream_w.deinit();
        try sendrecv.send(fs64, "/sv64", &stream_w.writer, .{ .proto = 1 });
        try fs64.mkdir("/recv64", 0o755);
        var stream_r = std.Io.Reader.fixed(stream_w.written());
        var rrep = try sendrecv.receive(fs64, "/recv64", &stream_r);
        rrep.deinit(alloc);
        const got64 = try fs64.readFile(alloc, "/recv64/sv64/full64k.txt");
        defer alloc.free(got64);
        try std.testing.expectEqualSlices(u8, payload64, got64);
    }
}

test "Issue #8: rescue zero-log double confirmation guards, corrupt log_root, and multi-device" {
    const alloc = std.testing.allocator;

    // 1. Single-disk SHA256 volume with corrupt log_root
    const img = try alloc.alloc(u8, 128 * 1024 * 1024);
    defer alloc.free(img);
    @memset(img, 0);
    var md = blockdev.MemoryDevice.init(img, 512, false);
    const dev = md.device();

    var mk_opts = mkfs.defaultMkfsOptions();
    mk_opts.csum_type = c.csum_type_sha256;
    _ = try mkfs.format(alloc, &.{dev}, mk_opts);
    {
        const fs = try FS.open(alloc, dev);
        defer fs.close();
        try fs.writeFile("/before.txt", "safe-before-crash", 0o644);
        try fs.flush(true);
    }

    // Already clean -> no-op with zero bytes changed
    const clean_snap = try alloc.dupe(u8, img);
    defer alloc.free(clean_snap);
    {
        const rep = try rescue.zeroLog(alloc, &.{dev}, .{});
        try std.testing.expect(rep.already_clean);
        try std.testing.expectEqual(@as(usize, 0), rep.superblocks_updated);
    }
    try std.testing.expectEqualSlices(u8, clean_snap, img);

    // Stamp corrupt log_root onto both primary (64K) and backup (64M) superblocks
    try stampAllSuperblocksLogRoot(dev, 0xdeadbeef000, 99, 1);
    const dirty_snap = try alloc.dupe(u8, img);
    defer alloc.free(dirty_snap);

    // Guardrail A: Normal Open MUST force RO and leave disk untouched
    {
        const fs = try FS.open(alloc, dev);
        defer fs.close();
        try std.testing.expect(fs.isReadOnly());
        try std.testing.expect(fs.isReadOnlyForced());
        try std.testing.expectEqual(@as(u64, 0xdeadbeef000), fs.superblock().log_root);
    }
    try std.testing.expectEqualSlices(u8, dirty_snap, img);

    // Guardrail B: Missing either confirmation flag -> ConfirmationRequired, zero bytes written
    const bad_opts = [_]rescue.ZeroLogOptions{
        .{},
        .{ .confirm = true, .understand_data_loss = false },
        .{ .confirm = false, .understand_data_loss = true },
    };
    for (bad_opts) |o| {
        try std.testing.expectError(rescue.RescueError.ConfirmationRequired, rescue.zeroLog(alloc, &.{dev}, o));
        try std.testing.expectEqualSlices(u8, dirty_snap, img);
    }

    // Guardrail C: Dry-run -> succeeds, reports mirrors, zero bytes written
    {
        const rep = try rescue.zeroLog(alloc, &.{dev}, .{ .dry_run = true });
        try std.testing.expect(rep.dry_run);
        try std.testing.expect(!rep.already_clean);
        try std.testing.expectEqual(@as(usize, 0), rep.superblocks_updated);
        try std.testing.expectEqual(@as(usize, 2), rep.target_superblocks);
        try std.testing.expectEqual(@as(u64, 0xdeadbeef000), rep.previous_log_root);
    }
    try std.testing.expectEqualSlices(u8, dirty_snap, img);

    // Guardrail D: Unknown compat_ro_flags -> fail-closed rejected
    {
        const bad_img = try alloc.dupe(u8, img);
        defer alloc.free(bad_img);
        var bad_md = blockdev.MemoryDevice.init(bad_img, 512, false);
        const bad_dev = bad_md.device();
        var raw_sb: [c.superblock_size]u8 = undefined;
        _ = try bad_dev.readAt(&raw_sb, c.superblock_offset_0);
        var sb = try ondisk.Superblock.parse(&raw_sb, c.superblock_offset_0);
        sb.compat_ro_flags |= (@as(u64, 1) << 60);
        for (c.superblock_offsets) |off| {
            if (off + c.superblock_size > bad_dev.size()) continue;
            try sb.marshal(off, &raw_sb);
            _ = try bad_dev.writeAt(&raw_sb, off);
        }
        const before_bad = try alloc.dupe(u8, bad_img);
        defer alloc.free(before_bad);
        try std.testing.expectError(
            rescue.RescueError.UnsupportedFeature,
            rescue.zeroLog(alloc, &.{bad_dev}, .{ .confirm = true, .understand_data_loss = true }),
        );
        try std.testing.expectEqualSlices(u8, before_bad, bad_img);
    }

    // Confirmed zero-log -> clears primary & backup mirrors, restores RW, passes check(-data)!
    {
        const rep = try rescue.zeroLog(alloc, &.{dev}, .{ .confirm = true, .understand_data_loss = true });
        try std.testing.expectEqual(@as(usize, 1), rep.devices_updated);
        try std.testing.expectEqual(@as(usize, 2), rep.superblocks_updated);
        try std.testing.expectEqual(@as(u64, 0xdeadbeef000), rep.previous_log_root);

        var raw_sb: [c.superblock_size]u8 = undefined;
        for ([_]u64{ c.superblock_offset_0, c.superblock_offset_1 }) |off| {
            _ = try dev.readAt(&raw_sb, off);
            const parsed = try ondisk.Superblock.parse(&raw_sb, off);
            try std.testing.expectEqual(@as(u64, 0), parsed.log_root);
            try std.testing.expectEqual(@as(u64, 0), parsed.log_root_transid);
            try std.testing.expectEqual(@as(u8, 0), parsed.log_root_level);
        }
    }
    {
        const fs = try FS.open(alloc, dev);
        defer fs.close();
        try std.testing.expect(!fs.isReadOnly());
        try std.testing.expect(!fs.isReadOnlyForced());
        try fs.writeFile("/after.txt", "rw-restored", 0o644);
        try fs.flush(true);
        var chk = try check.checkVolume(alloc, &.{dev}, .{ .check_data = true });
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.errors);
    }

    // 2. Multi-device (2-disk RAID1) zero-log
    const d1_buf = try alloc.alloc(u8, 128 * 1024 * 1024);
    defer alloc.free(d1_buf);
    @memset(d1_buf, 0);
    const d2_buf = try alloc.alloc(u8, 128 * 1024 * 1024);
    defer alloc.free(d2_buf);
    @memset(d2_buf, 0);
    var md1 = blockdev.MemoryDevice.init(d1_buf, 512, false);
    var md2 = blockdev.MemoryDevice.init(d2_buf, 512, false);
    const devs2 = [_]blockdev.Device{ md1.device(), md2.device() };

    var mk2 = mkfs.defaultMkfsOptions();
    mk2.data_profile = c.block_group_raid1;
    mk2.metadata_profile = c.block_group_raid1;
    _ = try mkfs.format(alloc, &devs2, mk2);
    try stampAllSuperblocksLogRoot(devs2[0], 0xfeedface000, 77, 0);
    try stampAllSuperblocksLogRoot(devs2[1], 0xfeedface000, 77, 0);

    // Incomplete single disk MUST be rejected fail-closed!
    try std.testing.expectError(
        rescue.RescueError.IncompleteVolume,
        rescue.zeroLog(alloc, &.{devs2[0]}, .{ .confirm = true, .understand_data_loss = true }),
    );

    const rep2 = try rescue.zeroLog(alloc, &devs2, .{ .confirm = true, .understand_data_loss = true });
    try std.testing.expectEqual(@as(usize, 2), rep2.devices_updated);
    try std.testing.expectEqual(@as(usize, 4), rep2.superblocks_updated);

    {
        const fs = try FS.openMulti(alloc, &devs2, .{});
        defer fs.close();
        try std.testing.expect(!fs.isReadOnly());
        try fs.writeFile("/raid_after.txt", "multi-ok", 0o644);
        try fs.flush(true);
        var chk = try check.checkVolume(alloc, &devs2, .{ .check_data = true });
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.errors);
    }
}
