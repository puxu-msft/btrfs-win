const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const raid56 = @import("raid56.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const mkfs = @import("mkfs.zig");
const ops = @import("ops.zig");
const check_mod = @import("check.zig");
const lifecycle = @import("lifecycle.zig");
const alloc_mod = @import("allocator.zig");

const MemPool = struct {
    allocator: std.mem.Allocator,
    bufs: [][]u8,
    mems: []blockdev.MemoryDevice,
    devs: []blockdev.Device,

    fn init(allocator: std.mem.Allocator, count: usize, size_mib: usize) !MemPool {
        const bufs = try allocator.alloc([]u8, count);
        var b_ok: usize = 0;
        errdefer {
            for (0..b_ok) |i| allocator.free(bufs[i]);
            allocator.free(bufs);
        }
        const mems = try allocator.alloc(blockdev.MemoryDevice, count);
        errdefer allocator.free(mems);
        const devs = try allocator.alloc(blockdev.Device, count);
        errdefer allocator.free(devs);

        for (0..count) |i| {
            bufs[i] = try allocator.alloc(u8, size_mib * 1024 * 1024);
            @memset(bufs[i], 0);
            b_ok = i + 1;
            mems[i] = blockdev.MemoryDevice.init(bufs[i], 512, false);
            devs[i] = mems[i].device();
        }
        return .{ .allocator = allocator, .bufs = bufs, .mems = mems, .devs = devs };
    }

    fn deinit(self: *MemPool) void {
        for (self.bufs) |b| self.allocator.free(b);
        self.allocator.free(self.bufs);
        self.allocator.free(self.mems);
        self.allocator.free(self.devs);
    }

    fn corrupt(self: *MemPool, devid: u64, phys_off: u64, len: usize, mask: u8) void {
        const b = self.bufs[@intCast(devid - 1)];
        const off: usize = @intCast(phys_off);
        for (b[off .. off + len]) |*x| x.* ^= mask;
    }
};

fn makePattern(allocator: std.mem.Allocator, seed: u32, len: usize) ![]u8 {
    const out = try allocator.alloc(u8, len);
    var h: u32 = 2166136261 ^ seed;
    for (out, 0..) |*x, i| {
        h ^= h << 13;
        h ^= h >> 17;
        h ^= h << 5;
        x.* = @truncate(h ^ @as(u32, @truncate(i)));
    }
    return out;
}

fn findFirstRegExtent(fs: *FS, alloc: std.mem.Allocator, path: []const u8) !struct { logical: u64, length: u64 } {
    const st = try fs.stat(alloc, path);
    defer alloc.free(st.name);
    const ri = fs.subvols.get(st.subvol_id) orelse return error.NotFound;
    const Ctx = struct {
        logical: u64 = 0,
        length: u64 = 0,
        fn onItem(ctx: *@This(), item: @import("btree.zig").ConstLeafItem) anyerror!void {
            const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
            if (fe.extent_type == c.file_extent_reg and fe.disk_bytenr != 0 and ctx.logical == 0) {
                ctx.logical = fe.disk_bytenr;
                ctx.length = fe.disk_num_bytes;
            }
        }
    };
    var ctx: Ctx = .{};
    try fs.scanRange(
        ri.bytenr,
        .{ .objectid = st.ino, .key_type = c.extent_data_key, .offset = 0 },
        .{ .objectid = st.ino, .key_type = c.extent_data_key, .offset = std.math.maxInt(u64) },
        &ctx,
        Ctx.onItem,
    );
    if (ctx.logical == 0) return error.NotFound;
    return .{ .logical = ctx.logical, .length = ctx.length };
}

test "raid56 mkfs rejects RST combination and enforces min device counts" {
    const alloc = std.testing.allocator;
    var p3 = try MemPool.init(alloc, 3, 64);
    defer p3.deinit();
    try std.testing.expectError(mkfs.MkfsError.InvalidFeature, mkfs.format(alloc, p3.devs, .{
        .data_profile = c.block_group_raid5,
        .metadata_profile = c.block_group_raid5,
        .raid_stripe_tree = true,
    }));

    try std.testing.expectError(mkfs.MkfsError.InsufficientDevices, mkfs.format(alloc, p3.devs[0..1], .{
        .data_profile = c.block_group_raid5,
    }));
    try std.testing.expectError(mkfs.MkfsError.InsufficientDevices, mkfs.format(alloc, p3.devs[0..2], .{
        .data_profile = c.block_group_raid6,
    }));
}

test "raid5 3-disk full lifecycle: mkfs, R/W, degraded, scrub -repair (data+meta+pure P parity), check -data" {
    const alloc = std.testing.allocator;
    var pool = try MemPool.init(alloc, 3, 96);
    defer pool.deinit();

    const rep = try mkfs.format(alloc, pool.devs, .{
        .label = "zig-r5",
        .data_profile = c.block_group_raid5,
        .metadata_profile = c.block_group_raid5,
    });
    try std.testing.expect((rep.incompat_flags & c.incompat_raid56) != 0);

    const big_data = try makePattern(alloc, 101, 768 * 1024);
    defer alloc.free(big_data);
    const small_data = try makePattern(alloc, 202, 12 * 1024);
    defer alloc.free(small_data);

    var data_sl: raid56.Slice = undefined;
    var p_loc: raid56.StripeLoc = undefined;
    var root_sl: raid56.Slice = undefined;

    {
        var fs = try FS.openMulti(alloc, pool.devs, .{ .writeback = false });
        defer fs.close();

        try fs.writeFile("/big.bin", big_data, 0o644);
        try fs.writeFile("/small.bin", small_data, 0o644);
        try fs.flush(true);

        try std.testing.expect(fs.metrics.raid56_full_stripe_writes.load(.monotonic) > 0);
        const sc_ok = try fs.scrub(false);
        try std.testing.expectEqual(@as(usize, 0), sc_ok.totalErrors());

        const ext = try findFirstRegExtent(fs, alloc, "/big.bin");
        const data_ch = try fs.chunks.findChunk(ext.logical, ext.length);
        const d_slices = try raid56.splitSlices(alloc, data_ch, ext.logical, ext.length);
        defer alloc.free(d_slices);
        data_sl = d_slices[0];
        var d_rfs = try raid56.mapFullStripe(alloc, data_ch, data_sl.stripe_nr);
        defer d_rfs.deinit(alloc);
        p_loc = d_rfs.p;

        const root_addr = fs.sb.root;
        const meta_ch = try fs.chunks.findChunk(root_addr, fs.sb.nodesize);
        const m_slices = try raid56.splitSlices(alloc, meta_ch, root_addr, fs.sb.nodesize);
        defer alloc.free(m_slices);
        root_sl = m_slices[0];
    }

    // Healthy check -data
    {
        var chk = try check_mod.checkVolume(alloc, pool.devs, .{ .check_data = true });
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.errors);
    }

    // 1. Degraded RO with 1 missing disk (disk 2 missing).
    {
        const two_devs = [_]blockdev.Device{ pool.devs[0], pool.devs[2] };
        var dfs = try FS.openMulti(alloc, &two_devs, .{ .degraded = true });
        defer dfs.close();
        try std.testing.expect(dfs.isReadOnly());
        try std.testing.expect(dfs.isDegraded());

        const got_big = try dfs.readFile(alloc, "/big.bin");
        defer alloc.free(got_big);
        try std.testing.expectEqualSlices(u8, big_data, got_big);

        const got_small = try dfs.readFile(alloc, "/small.bin");
        defer alloc.free(got_small);
        try std.testing.expectEqualSlices(u8, small_data, got_small);

        var dchk = try check_mod.checkVolume(alloc, &two_devs, .{ .check_data = true, .degraded = true });
        defer dchk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), dchk.errors);
    }

    // 2. Degraded with 2 missing disks MUST fail closed!
    try std.testing.expectError(fs_mod.FsError.MissingDevice, FS.openMulti(alloc, pool.devs[0..1], .{ .degraded = true }));

    // 3. Inject silent corruption on BOTH data stripe AND root tree block -> scrub detects -> scrub -repair fixes!
    pool.corrupt(data_sl.devid, data_sl.phys_off, 4096, 0xA5);
    pool.corrupt(root_sl.devid, root_sl.phys_off + 64, 128, 0xA5);

    {
        // Open RO first (no self-heal) -> verify live read recovers AND scrub detects both errors!
        var ro_fs = try FS.openMulti(alloc, pool.devs, .{ .read_only = true });
        defer ro_fs.close();
        const got_live = try ro_fs.readFile(alloc, "/big.bin");
        defer alloc.free(got_live);
        try std.testing.expectEqualSlices(u8, big_data, got_live);
        const sc_ro = try ro_fs.scrub(false);
        try std.testing.expect(sc_ro.corrupt_mirrors >= 2);
    }

    {
        var fs = try FS.openMulti(alloc, pool.devs, .{ .writeback = false, .disable_read_heal = true });
        defer fs.close();
        const sc_rep = try fs.scrub(true);
        try std.testing.expectEqual(@as(usize, 0), sc_rep.unrepairable_errors);
        try std.testing.expect(sc_rep.repaired_mirrors >= 2);
        const sc_clean = try fs.scrub(false);
        try std.testing.expectEqual(@as(usize, 0), sc_clean.totalErrors());

        // 4. Pure P parity corruption -> scrub detects parity_errors -> scrub -repair fixes P!
        pool.corrupt(p_loc.devid, p_loc.phys_off + data_sl.in_stripe_off, 4096, 0x5A);
        const sc_p = try fs.scrub(false);
        try std.testing.expect(sc_p.parity_errors > 0);
        try std.testing.expectEqual(@as(usize, 0), sc_p.corrupt_mirrors);
        const sc_p_rep = try fs.scrub(true);
        try std.testing.expect(sc_p_rep.parity_repaired > 0);
        try std.testing.expectEqual(@as(usize, 0), sc_p_rep.unrepairable_errors);
        const sc_p_clean = try fs.scrub(false);
        try std.testing.expectEqual(@as(usize, 0), sc_p_clean.totalErrors());
    }

    {
        var chk2 = try check_mod.checkVolume(alloc, pool.devs, .{ .check_data = true });
        defer chk2.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk2.errors);
    }
}

test "raid6 4-disk dual-fault matrix, balance conversions, discard, resize, and device remove missing" {
    const alloc = std.testing.allocator;
    var pool = try MemPool.init(alloc, 4, 96);
    defer pool.deinit();

    _ = try mkfs.format(alloc, pool.devs, .{
        .label = "zig-r6",
        .data_profile = c.block_group_raid1,
        .metadata_profile = c.block_group_raid1,
    });

    const big_data = try makePattern(alloc, 303, 1024 * 1024);
    defer alloc.free(big_data);
    const extra_data = try makePattern(alloc, 404, 24 * 1024);
    defer alloc.free(extra_data);

    var rfs0_d0: raid56.StripeLoc = undefined;
    var rfs0_d1: raid56.StripeLoc = undefined;
    var rfs1_d0: raid56.StripeLoc = undefined;
    var rfs1_p: raid56.StripeLoc = undefined;
    var rfs2_d1: raid56.StripeLoc = undefined;
    var rfs2_q: raid56.StripeLoc = undefined;
    var rfs3_p: raid56.StripeLoc = undefined;
    var rfs3_q: raid56.StripeLoc = undefined;

    {
        var fs = try FS.openMulti(alloc, pool.devs, .{ .writeback = false });
        defer fs.close();
        try fs.writeFile("/r6.bin", big_data, 0o644);
        try fs.writeFile("/tmp.bin", extra_data, 0o644);
        try fs.flush(true);

        // Balance: RAID1 -> RAID5 -> RAID6 (data + metadata + system)!
        _ = try fs.balance(.{ .data_profile = c.block_group_raid5, .meta_profile = c.block_group_raid5 });
        try std.testing.expect((fs.sb.incompat_flags & c.incompat_raid56) != 0);
        _ = try fs.balance(.{ .data_profile = c.block_group_raid6, .meta_profile = c.block_group_raid6 });

        // Delete /tmp.bin and discard -> must preserve RAID6 parity!
        try fs.remove("/tmp.bin");
        try fs.flush(true);
        _ = try fs.discard();
        const sc_d = try fs.scrub(false);
        try std.testing.expectEqual(@as(usize, 0), sc_d.totalErrors());

        // Resize shrink & grow on devid=1 of RAID6!
        _ = try lifecycle.resizeDevice(fs, 1, "64M");
        _ = try lifecycle.resizeDevice(fs, 1, "max");

        const ext = try findFirstRegExtent(fs, alloc, "/r6.bin");
        const data_ch = try fs.chunks.findChunk(ext.logical, ext.length);
        const nr_data = try raid56.dataStripes(data_ch);
        const full_len = @as(u64, nr_data) * data_ch.stripe_len;
        const first_covered = alloc_mod.alignUp(ext.logical - data_ch.logical, full_len) / full_len;

        var f0 = try raid56.mapFullStripe(alloc, data_ch, first_covered);
        defer f0.deinit(alloc);
        var f1 = try raid56.mapFullStripe(alloc, data_ch, first_covered + 1);
        defer f1.deinit(alloc);
        var f2 = try raid56.mapFullStripe(alloc, data_ch, first_covered + 2);
        defer f2.deinit(alloc);
        var f3 = try raid56.mapFullStripe(alloc, data_ch, first_covered + 3);
        defer f3.deinit(alloc);

        rfs0_d0 = f0.data[0];
        rfs0_d1 = f0.data[1];
        rfs1_d0 = f1.data[0];
        rfs1_p = f1.p;
        rfs2_d1 = f2.data[1];
        rfs2_q = f2.q;
        rfs3_p = f3.p;
        rfs3_q = f3.q;
    }

    // 1. Degraded RO with TWO missing disks!
    {
        const two_devs = [_]blockdev.Device{ pool.devs[0], pool.devs[2] };
        var dfs = try FS.openMulti(alloc, &two_devs, .{ .degraded = true });
        defer dfs.close();
        const got = try dfs.readFile(alloc, "/r6.bin");
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, big_data, got);

        var dchk = try check_mod.checkVolume(alloc, &two_devs, .{ .check_data = true, .degraded = true });
        defer dchk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), dchk.errors);
    }

    // 2. Inject ALL FOUR dual-fault classes simultaneously (Data+Data, Data+P, Data+Q, P+Q)!
    pool.corrupt(rfs0_d0.devid, rfs0_d0.phys_off, 4096, 0x5C);
    pool.corrupt(rfs0_d1.devid, rfs0_d1.phys_off, 4096, 0x5C);
    pool.corrupt(rfs1_d0.devid, rfs1_d0.phys_off, 4096, 0x5C);
    pool.corrupt(rfs1_p.devid, rfs1_p.phys_off, 4096, 0x5C);
    pool.corrupt(rfs2_d1.devid, rfs2_d1.phys_off, 4096, 0x5C);
    pool.corrupt(rfs2_q.devid, rfs2_q.phys_off, 4096, 0x5C);
    pool.corrupt(rfs3_p.devid, rfs3_p.phys_off, 4096, 0x5C);
    pool.corrupt(rfs3_q.devid, rfs3_q.phys_off, 4096, 0x5C);

    {
        var ro_fs = try FS.openMulti(alloc, pool.devs, .{ .read_only = true });
        defer ro_fs.close();
        const got_live = try ro_fs.readFile(alloc, "/r6.bin");
        defer alloc.free(got_live);
        try std.testing.expectEqualSlices(u8, big_data, got_live);
    }
    {
        var fs = try FS.openMulti(alloc, pool.devs, .{ .writeback = false });
        defer fs.close();
        const sc_bad = try fs.scrub(false);
        try std.testing.expect(sc_bad.corrupt_mirrors >= 4 and sc_bad.parity_errors >= 4);
        const sc_rep = try fs.scrub(true);
        try std.testing.expectEqual(@as(usize, 0), sc_rep.unrepairable_errors);
        try std.testing.expect(sc_rep.repaired_mirrors >= 4 and sc_rep.parity_repaired >= 4);
        const sc_clean = try fs.scrub(false);
        try std.testing.expectEqual(@as(usize, 0), sc_clean.totalErrors());
    }

    // 3. Degraded-RW with 1 missing disk -> write new file -> device remove missing (4 -> 3 healthy RAID6)!
    {
        const three_devs = pool.devs[0..3];
        var deg_rw = try FS.openMulti(alloc, three_devs, .{ .degraded = true, .degraded_rw = true, .writeback = false });
        defer deg_rw.close();
        try deg_rw.writeFile("/rescued.bin", extra_data, 0o644);
        try deg_rw.flush(true);

        const target = try lifecycle.resolveDeviceTarget(deg_rw, "missing", &.{}, three_devs);
        try std.testing.expect(target.is_missing);
        try std.testing.expectEqual(@as(u64, 4), target.devid);
        const rm_rep = try lifecycle.removeDevice(deg_rw, target.devid, target.is_missing);
        try std.testing.expectEqual(@as(u64, 3), rm_rep.num_devices);

        // Removing another disk from 3-disk RAID6 MUST fail closed!
        try std.testing.expectError(lifecycle.LifecycleError.InsufficientDevicesForProfile, lifecycle.removeDevice(deg_rw, 3, false));
    }

    // Re-open 3 survivors non-degraded and run full check -data!
    {
        const three_devs = pool.devs[0..3];
        var h3 = try FS.openMulti(alloc, three_devs, .{ .writeback = false });
        defer h3.close();
        try std.testing.expect(!h3.isDegraded());
        const got1 = try h3.readFile(alloc, "/r6.bin");
        defer alloc.free(got1);
        try std.testing.expectEqualSlices(u8, big_data, got1);
        const got2 = try h3.readFile(alloc, "/rescued.bin");
        defer alloc.free(got2);
        try std.testing.expectEqualSlices(u8, extra_data, got2);
    }
    {
        var chk3 = try check_mod.checkVolume(alloc, pool.devs[0..3], .{ .check_data = true });
        defer chk3.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk3.errors);
    }
}
