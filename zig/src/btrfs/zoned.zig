const std = @import("std");
const blockdev = @import("../blockdev.zig");
const zd_mod = @import("../zoned_dev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const chunk = @import("chunk.zig");
const fs_mod = @import("fs.zig");
const alloc_mod = @import("allocator.zig");
const metrics_mod = @import("metrics.zig");

pub const min_zone_size: u64 = 4 * 1024 * 1024; // 4 MiB
pub const max_zone_size: u64 = 8 * 1024 * 1024 * 1024; // 8 GiB
pub const nr_sb_log_zones: u32 = 2;
pub const sb_log_primary_offset: u64 = 0;
pub const sb_log_first_offset: u64 = 512 * 1024 * 1024 * 1024; // 512 GiB
pub const sb_log_second_offset: u64 = 4096 * 1024 * 1024 * 1024; // 4 TiB
pub const stripe_align: u64 = 65536;

pub fn sbZoneNumber(zone_size: u64, mirror: usize) u32 {
    return switch (mirror) {
        0 => 0,
        1 => @intCast(sb_log_first_offset / zone_size),
        2 => @intCast(sb_log_second_offset / zone_size),
        else => std.math.maxInt(u32),
    };
}

pub fn sbLogExists(zi: zd_mod.ZonedInfo, mirror: usize) bool {
    if (zi.zone_size == 0 or mirror >= c.superblock_offsets.len) return false;
    const z: u64 = sbZoneNumber(zi.zone_size, mirror);
    return z + nr_sb_log_zones <= zi.num_zones;
}

pub fn isReservedZone(zone_start: u64, zone_size: u64) bool {
    if (zone_size == 0) return true;
    const zno = zone_start / zone_size;
    const zone_end = zone_start + zone_size;
    for (c.superblock_offsets, 0..) |legacy_off, mirror| {
        const sb_zone: u64 = sbZoneNumber(zone_size, mirror);
        if (zno >= sb_zone and zno < sb_zone + nr_sb_log_zones) return true;
        if (legacy_off < zone_end and legacy_off + c.superblock_size > zone_start) return true;
    }
    return false;
}

pub fn profileSupported(map_type: u64, has_rst: bool) bool {
    const is_data = (map_type & c.block_group_data) != 0;
    const is_meta = (map_type & c.block_group_metadata) != 0;
    if (is_data and is_meta) return false;
    const prof = map_type & c.block_group_profile_mask;
    if ((prof & (c.block_group_raid5 | c.block_group_raid6)) != 0) return false;
    if (prof == 0) return true;
    if (is_data) {
        return switch (prof) {
            c.block_group_dup,
            c.block_group_raid0,
            c.block_group_raid1,
            c.block_group_raid1c3,
            c.block_group_raid1c4,
            c.block_group_raid10,
            => has_rst,
            else => false,
        };
    }
    return switch (prof) {
        c.block_group_dup,
        c.block_group_raid0,
        c.block_group_raid1,
        c.block_group_raid1c3,
        c.block_group_raid1c4,
        c.block_group_raid10,
        => true,
        else => false,
    };
}

pub fn validateZoneSize(zone_size: u64) fs_mod.FsError!void {
    if (zone_size == 0 or (zone_size & (zone_size - 1)) != 0) return fs_mod.FsError.Unsupported;
    if (zone_size < min_zone_size or zone_size > max_zone_size) return fs_mod.FsError.Unsupported;
    if (zone_size % stripe_align != 0) return fs_mod.FsError.Unsupported;
}

pub const SbWpResult = struct {
    wp: u64,
    reset_idx: ?usize,
    empty_both: bool,
};

pub fn sbLogWritePointer(dev: blockdev.Device, zones: []const zd_mod.ZoneInfo, expected_bytenr: u64) !SbWpResult {
    if (zones.len < 2) return fs_mod.FsError.CorruptFilesystem;
    const z0 = zones[0];
    const z1 = zones[1];
    const empty0 = z0.condition == .empty;
    const empty1 = z1.condition == .empty;
    const full0 = z0.condition == .full;
    const full1 = z1.condition == .full;

    if (empty0 and empty1) {
        return .{ .wp = z0.start, .reset_idx = null, .empty_both = true };
    }
    if (full0 and full1) {
        var raw0: [c.superblock_size]u8 = undefined;
        var raw1: [c.superblock_size]u8 = undefined;
        var sb0: ?ondisk.Superblock = null;
        var sb1: ?ondisk.Superblock = null;
        if (dev.readAt(&raw0, z0.start + z0.capacity - c.superblock_size)) |_| {
            sb0 = ondisk.Superblock.parse(&raw0, expected_bytenr) catch null;
        } else |_| {}
        if (dev.readAt(&raw1, z1.start + z1.capacity - c.superblock_size)) |_| {
            sb1 = ondisk.Superblock.parse(&raw1, expected_bytenr) catch null;
        } else |_| {}

        if (sb0 != null and sb1 != null) {
            if (sb0.?.generation > sb1.?.generation) return .{ .wp = z1.start, .reset_idx = 1, .empty_both = false };
            return .{ .wp = z0.start, .reset_idx = 0, .empty_both = false };
        }
        if (sb0 != null) return .{ .wp = z1.start, .reset_idx = 1, .empty_both = false };
        if (sb1 != null) return .{ .wp = z0.start, .reset_idx = 0, .empty_both = false };
        return fs_mod.FsError.CorruptFilesystem;
    }
    if (!full0 and (empty1 or full1)) {
        return .{ .wp = z0.write_pointer, .reset_idx = null, .empty_both = false };
    }
    if (full0) {
        return .{ .wp = z1.write_pointer, .reset_idx = null, .empty_both = false };
    }
    return fs_mod.FsError.CorruptFilesystem;
}

fn scanBestSuperblockInPair(dev: blockdev.Device, zones: []const zd_mod.ZoneInfo, expected_bytenr: u64) ?ondisk.Superblock {
    var buf: [c.superblock_size]u8 = undefined;
    var best: ?ondisk.Superblock = null;
    for (zones) |z| {
        if (z.condition == .empty or z.condition == .offline) continue;
        const end = if (z.condition == .full or z.write_pointer > z.start + z.capacity)
            z.start + z.capacity
        else
            z.write_pointer;
        if (end < z.start + c.superblock_size) continue;
        const slots = (end - z.start) / c.superblock_size;
        const check_cnt = @min(slots, 16);
        var k: u64 = 1;
        while (k <= check_cnt) : (k += 1) {
            if (dev.readAt(&buf, end - k * c.superblock_size)) |_| {
                if (ondisk.Superblock.parse(&buf, expected_bytenr)) |sb| {
                    if (best == null or sb.generation > best.?.generation) best = sb;
                    break;
                } else |_| {}
            } else |_| {}
        }
    }
    return best;
}

pub const MirrorReadResult = struct {
    exists: bool,
    sb: ?ondisk.Superblock,
};

pub fn readSuperblockMirror(allocator: std.mem.Allocator, dev: blockdev.Device, mirror: usize) !MirrorReadResult {
    const zi = dev.zonedInfo() orelse return .{ .exists = false, .sb = null };
    if (!sbLogExists(zi, mirror)) return .{ .exists = false, .sb = null };

    const expected_bytenr = c.superblock_offsets[mirror];
    const sb_zone_start = @as(u64, sbZoneNumber(zi.zone_size, mirror)) * zi.zone_size;
    const zones = try dev.reportZones(allocator, sb_zone_start, nr_sb_log_zones);
    defer allocator.free(zones);
    if (zones.len < 2) return .{ .exists = false, .sb = null };

    var buf: [c.superblock_size]u8 = undefined;
    if (zones[0].zone_type == .conventional or zones[1].zone_type == .conventional) {
        const conv = if (zones[0].zone_type == .conventional) zones[0] else zones[1];
        var offsets: [2]u64 = .{ conv.start, 0 };
        var cnt: usize = 1;
        if (mirror == 0 and conv.start == 0 and c.superblock_offset_0 + c.superblock_size <= conv.start + conv.capacity) {
            offsets[cnt] = c.superblock_offset_0;
            cnt += 1;
        }
        var best: ?ondisk.Superblock = null;
        for (offsets[0..cnt]) |off| {
            if (dev.readAt(&buf, off)) |_| {
                if (ondisk.Superblock.parse(&buf, expected_bytenr)) |sb| {
                    if (best == null or sb.generation > best.?.generation) best = sb;
                } else |_| {}
            } else |_| {}
        }
        return .{ .exists = true, .sb = best };
    }

    const wp_res = sbLogWritePointer(dev, zones, expected_bytenr) catch {
        return .{ .exists = true, .sb = scanBestSuperblockInPair(dev, zones, expected_bytenr) };
    };
    if (wp_res.empty_both) return .{ .exists = true, .sb = null };

    const read_off: u64 = if (wp_res.wp == zones[0].start)
        zones[1].start + zones[1].capacity - c.superblock_size
    else if (wp_res.wp == zones[1].start)
        zones[0].start + zones[0].capacity - c.superblock_size
    else if (wp_res.wp >= c.superblock_size)
        wp_res.wp - c.superblock_size
    else
        return .{ .exists = true, .sb = null };

    if (dev.readAt(&buf, read_off)) |_| {
        if (ondisk.Superblock.parse(&buf, expected_bytenr)) |sb| {
            return .{ .exists = true, .sb = sb };
        } else |_| {}
    } else |_| {}

    return .{ .exists = true, .sb = scanBestSuperblockInPair(dev, zones, expected_bytenr) };
}

pub fn readBestSuperblock(allocator: std.mem.Allocator, dev: blockdev.Device) !ondisk.Superblock {
    var best: ?ondisk.Superblock = null;
    for (0..c.superblock_offsets.len) |mirror| {
        const res = readSuperblockMirror(allocator, dev, mirror) catch continue;
        if (!res.exists) continue;
        if (res.sb) |sb| {
            if (best == null or sb.generation > best.?.generation) best = sb;
        }
    }
    return best orelse fs_mod.FsError.NoValidSuperblock;
}

pub fn ensureOpenZoneSlot(allocator: std.mem.Allocator, dev: blockdev.Device, target_zone_start: u64) !void {
    const zi = dev.zonedInfo() orelse return;
    if (zi.max_open_zones == 0) return;
    const zones = try dev.reportZones(allocator, 0, zi.num_zones);
    defer allocator.free(zones);
    var open_cnt: u32 = 0;
    var victim: ?u64 = null;
    var res_victim: ?u64 = null;
    for (zones) |z| {
        if (z.zone_type == .conventional) continue;
        if (!z.condition.isOpen()) continue;
        open_cnt += 1;
        if (z.start == target_zone_start) return;
        if (!isReservedZone(z.start, zi.zone_size)) {
            if (victim == null) victim = z.start;
        } else if (res_victim == null) {
            res_victim = z.start;
        }
    }
    if (open_cnt < zi.max_open_zones) return;
    if (victim orelse res_victim) |v| {
        try dev.closeZone(v);
    }
}

pub fn writeSuperblock(
    allocator: std.mem.Allocator,
    dev: blockdev.Device,
    sb: ondisk.Superblock,
    m: ?*metrics_mod.BtrfsMetrics,
    ev: ?*metrics_mod.BtrfsEventLog,
) !void {
    const zi = dev.zonedInfo() orelse return fs_mod.FsError.Unsupported;
    const devid = sb.dev_item.devid;
    var raw_sb: [c.superblock_size]u8 = undefined;

    for (c.superblock_offsets, 0..) |expected_bytenr, mirror| {
        if (!sbLogExists(zi, mirror)) break;
        try sb.marshal(expected_bytenr, &raw_sb);

        const sb_zone_start = @as(u64, sbZoneNumber(zi.zone_size, mirror)) * zi.zone_size;
        const zones = try dev.reportZones(allocator, sb_zone_start, nr_sb_log_zones);
        defer allocator.free(zones);
        if (zones.len < 2) break;

        if (zones[0].zone_type == .conventional) {
            _ = try dev.writeAt(&raw_sb, zones[0].start);
            if (mirror == 0 and zones[0].start == 0 and c.superblock_offset_0 + c.superblock_size <= zones[0].start + zones[0].capacity) {
                _ = try dev.writeAt(&raw_sb, c.superblock_offset_0);
            }
            if (m) |mm| _ = mm.zoned_sb_log_writes.fetchAdd(1, .monotonic);
            continue;
        }
        if (zones[1].zone_type == .conventional) {
            _ = try dev.writeAt(&raw_sb, zones[1].start);
            if (m) |mm| _ = mm.zoned_sb_log_writes.fetchAdd(1, .monotonic);
            continue;
        }

        const wp_res = try sbLogWritePointer(dev, zones, expected_bytenr);
        var wp = wp_res.wp;
        var target_zone = if (wp >= zones[1].start and wp <= zones[1].start + zones[1].capacity) zones[1] else zones[0];
        if (wp_res.reset_idx) |ri| {
            const rz = zones[ri];
            try dev.resetZone(rz.start);
            if (m) |mm| _ = mm.zoned_resets.fetchAdd(1, .monotonic);
            if (ev) |el| el.logZonedZoneReset(devid, rz.start, rz.start / zi.zone_size, "sb_log_wrap");
            target_zone = rz;
            wp = rz.start;
        } else if (wp == target_zone.start and target_zone.condition != .empty) {
            try dev.resetZone(target_zone.start);
            if (m) |mm| _ = mm.zoned_resets.fetchAdd(1, .monotonic);
            if (ev) |el| el.logZonedZoneReset(devid, target_zone.start, target_zone.start / zi.zone_size, "sb_log_wrap");
        }

        try ensureOpenZoneSlot(allocator, dev, target_zone.start);
        _ = dev.writeAt(&raw_sb, wp) catch |err| {
            if (isZonedWriteErr(err)) {
                if (m) |mm| _ = mm.zoned_wp_errors.fetchAdd(1, .monotonic);
                if (ev) |el| el.logZonedWpError(devid, wp, target_zone.write_pointer, c.superblock_size, @errorName(err));
            }
            return err;
        };
        if (m) |mm| _ = mm.zoned_sb_log_writes.fetchAdd(1, .monotonic);
    }
}

fn isZonedWriteErr(err: anyerror) bool {
    return err == blockdev.Error.ZoneUnalignedWrite or
        err == blockdev.Error.ZoneBoundaryViolation or
        err == blockdev.Error.ZoneReadOnlyOrOffline or
        err == blockdev.Error.ZoneResourceLimit;
}

pub fn writePhysical(
    allocator: std.mem.Allocator,
    dev: blockdev.Device,
    devid: u64,
    phys_off: u64,
    data: []const u8,
    m: ?*metrics_mod.BtrfsMetrics,
    ev: ?*metrics_mod.BtrfsEventLog,
) !void {
    if (data.len == 0) return;
    const zi = dev.zonedInfo() orelse {
        _ = try dev.writeAt(data, phys_off);
        return;
    };
    const zone_start = (phys_off / zi.zone_size) * zi.zone_size;
    const zones = try dev.reportZones(allocator, zone_start, 1);
    defer allocator.free(zones);
    if (zones.len == 0 or zones[0].start != zone_start) return blockdev.Error.IoFailed;

    const z = zones[0];
    if (z.zone_type == .conventional) {
        _ = try dev.writeAt(data, phys_off);
        return;
    }

    if (phys_off < z.write_pointer) {
        if (m) |mm| _ = mm.zoned_wp_errors.fetchAdd(1, .monotonic);
        if (ev) |el| el.logZonedWpError(devid, phys_off, z.write_pointer, data.len, "ZoneUnalignedWrite");
        return blockdev.Error.ZoneUnalignedWrite;
    }

    try ensureOpenZoneSlot(allocator, dev, zone_start);

    if (phys_off > z.write_pointer) {
        const gap = phys_off - z.write_pointer;
        const pad_sz: usize = @intCast(@min(gap, 256 * 1024));
        const zeros = allocator.alloc(u8, pad_sz) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(zeros);
        @memset(zeros, 0);
        var cur = z.write_pointer;
        while (cur < phys_off) {
            const step: usize = @intCast(@min(@as(u64, zeros.len), phys_off - cur));
            _ = dev.writeAt(zeros[0..step], cur) catch |err| {
                if (isZonedWriteErr(err)) {
                    if (m) |mm| _ = mm.zoned_wp_errors.fetchAdd(1, .monotonic);
                    if (ev) |el| el.logZonedWpError(devid, cur, cur, step, @errorName(err));
                }
                return err;
            };
            cur += step;
        }
    }

    _ = dev.writeAt(data, phys_off) catch |err| {
        if (isZonedWriteErr(err)) {
            if (m) |mm| _ = mm.zoned_wp_errors.fetchAdd(1, .monotonic);
            if (ev) |el| el.logZonedWpError(devid, phys_off, z.write_pointer, data.len, @errorName(err));
        }
        return err;
    };
}

pub fn writeLogicalZonedAware(fs: *fs_mod.FS, logical: u64, data: []const u8) !void {
    const dev_pool = fs.devicePool();
    if (!fs.is_zoned) {
        try fs.chunks.writeLogical(dev_pool, logical, data);
        return;
    }
    var off: usize = 0;
    while (off < data.len) {
        const seg = try fs.chunks.mapSegment(logical + off, data.len - off);
        const slen: usize = @intCast(seg.length);
        const slice = data[off .. off + slen];
        for (seg.slice()) |copy| {
            const dev = dev_pool.get(copy.devid) orelse return fs_mod.FsError.MissingDevice;
            try writePhysical(fs.allocator, dev, copy.devid, copy.offset, slice, &fs.metrics, fs.event_log);
        }
        off += slen;
    }
}

pub fn isPhysicalOffsetSequential(allocator: std.mem.Allocator, dev: blockdev.Device, phys_off: u64) bool {
    const zi = dev.zonedInfo() orelse return false;
    const zone_start = (phys_off / zi.zone_size) * zi.zone_size;
    const zones = dev.reportZones(allocator, zone_start, 1) catch return true;
    defer allocator.free(zones);
    if (zones.len == 0) return true;
    return zones[0].zone_type.isSequential();
}

pub fn refreshActiveZones(fs: *fs_mod.FS) void {
    if (!fs.is_zoned) return;
    var active: u64 = 0;
    for (fs.devices.items) |slot| {
        const zi = slot.dev.zonedInfo() orelse continue;
        const zones = slot.dev.reportZones(fs.allocator, 0, zi.num_zones) catch continue;
        defer fs.allocator.free(zones);
        for (zones) |z| {
            if (z.zone_type != .conventional and z.condition.isActive()) active += 1;
        }
    }
    fs.metrics.zoned_active_zones.store(active, .monotonic);
}

pub fn initBgState(fs: *fs_mod.FS, bg: *alloc_mod.BgState) !void {
    if (!fs.is_zoned) return;
    const ci = try fs.chunks.findChunk(bg.item.start, bg.item.length);
    if (!profileSupported(ci.chunk_type, fs.has_raid_stripe)) return fs_mod.FsError.Unsupported;
    if (bg.item.length % fs.zone_size != 0) return fs_mod.FsError.CorruptFilesystem;

    const max_alloc_rel: u64 = if (bg.allocated.items.len > 0)
        bg.allocated.items[bg.allocated.items.len - 1].end - bg.item.start
    else
        0;

    var min_cap: u64 = bg.item.length;
    var has_seq = false;
    var seq_off: u64 = 0;
    var seq_set = false;

    for (ci.stripes) |st| {
        const slot = fs.getDeviceSlot(st.devid) orelse return fs_mod.FsError.MissingDevice;
        if (!slot.dev.isZoned()) return fs_mod.FsError.Unsupported;
        if (st.offset % fs.zone_size != 0) return fs_mod.FsError.CorruptFilesystem;
        const zones = try slot.dev.reportZones(fs.allocator, st.offset, 1);
        defer fs.allocator.free(zones);
        if (zones.len == 0) return fs_mod.FsError.CorruptFilesystem;
        const z = zones[0];
        if (z.condition == .offline) return fs_mod.FsError.CorruptFilesystem;

        var stripe_cap = z.capacity;
        if ((ci.chunk_type & c.block_group_raid0) != 0 and ci.stripes.len > 0) {
            stripe_cap = z.capacity * @as(u64, ci.stripes.len);
        } else if ((ci.chunk_type & c.block_group_raid10) != 0 and ci.sub_stripes > 0) {
            stripe_cap = z.capacity * @as(u64, ci.stripes.len / ci.sub_stripes);
        }
        if (stripe_cap < min_cap) min_cap = stripe_cap;

        if (!z.zone_type.isSequential()) continue;
        has_seq = true;
        var off: u64 = switch (z.condition) {
            .empty => 0,
            .full => z.capacity,
            else => if (z.write_pointer > z.start) z.write_pointer - z.start else 0,
        };
        if ((ci.chunk_type & (c.block_group_raid0 | c.block_group_raid10)) != 0) off = max_alloc_rel;
        if (!seq_set or off > seq_off) {
            seq_off = off;
            seq_set = true;
        }
    }

    bg.is_sequential = has_seq;
    bg.zone_capacity = min_cap;
    if (has_seq) {
        if (max_alloc_rel > seq_off) return fs_mod.FsError.CorruptFilesystem;
        bg.alloc_offset = seq_off;
    } else {
        bg.alloc_offset = max_alloc_rel;
    }
    bg.alloc_hint = bg.item.start + bg.alloc_offset;
}
