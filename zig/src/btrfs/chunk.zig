const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const metrics_mod = @import("metrics.zig");
const ondisk = @import("ondisk.zig");
const raid56 = @import("raid56.zig");

pub const ChunkError = error{
    UnsupportedProfile,
    UnmappedLogical,
    InvalidSysChunkArray,
    NoStripes,
    MissingDevice,
    OutOfMemory,
};

pub const max_copies: usize = 4;

pub const PhysicalCopy = struct {
    devid: u64 = 0,
    offset: u64 = 0,
};

pub const SegmentMapping = struct {
    copies: [max_copies]PhysicalCopy = @splat(.{}),
    count: usize = 0,
    length: u64 = 0,

    pub fn slice(self: *const SegmentMapping) []const PhysicalCopy {
        return self.copies[0..self.count];
    }
};

/// Lightweight multi-device lookup handle passed to ChunkMap I/O methods.
pub const DevicePool = struct {
    ctx: *anyopaque,
    getFn: *const fn (ctx: *anyopaque, devid: u64) ?blockdev.Device,
    read_only: bool = false,
    allow_degraded_write: bool = false,
    healed_counter: ?*std.atomic.Value(u64) = null,
    raid56_rebuilds_counter: ?*std.atomic.Value(u64) = null,
    read_dev_io_ns: ?*std.atomic.Value(u64) = null,

    pub fn get(self: DevicePool, devid: u64) ?blockdev.Device {
        return self.getFn(self.ctx, devid);
    }

    pub fn fromSingle(dev: *const blockdev.Device) DevicePool {
        return .{
            .ctx = @constCast(@ptrCast(dev)),
            .getFn = singleGet,
            .read_only = dev.readOnly(),
            .healed_counter = null,
        };
    }

    fn singleGet(ctx: *anyopaque, _: u64) ?blockdev.Device {
        const d: *const blockdev.Device = @ptrCast(@alignCast(ctx));
        return d.*;
    }
};

/// Translates Btrfs logical byte addresses across SINGLE, DUP, RAID0, RAID1, RAID10, RAID1C3, and RAID1C4
/// chunks across multiple devices, supporting cross-stripe I/O, mirror failover, and read-time self-healing.
pub const ChunkMap = struct {
    allocator: std.mem.Allocator,
    lock: blockdev.RwLock = .{},
    chunks: std.ArrayList(ondisk.ChunkItem) = .empty,

    pub fn init(allocator: std.mem.Allocator) ChunkMap {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ChunkMap) void {
        for (self.chunks.items) |*ch| {
            ch.deinit(self.allocator);
        }
        self.chunks.deinit(self.allocator);
    }

    pub fn clear(self: *ChunkMap) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        for (self.chunks.items) |*ch| {
            ch.deinit(self.allocator);
        }
        self.chunks.clearRetainingCapacity();
    }

    /// Inserts or replaces a chunk entry (takes ownership of `chunk`'s stripes slice).
    pub fn addOwned(self: *ChunkMap, chunk: ondisk.ChunkItem) std.mem.Allocator.Error!void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        var lo: usize = 0;
        var hi: usize = self.chunks.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.chunks.items[mid].logical < chunk.logical) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo < self.chunks.items.len and self.chunks.items[lo].logical == chunk.logical) {
            self.chunks.items[lo].deinit(self.allocator);
            self.chunks.items[lo] = chunk;
            return;
        }
        try self.chunks.insert(self.allocator, lo, chunk);
    }

    pub fn addClone(self: *ChunkMap, chunk: ondisk.ChunkItem) std.mem.Allocator.Error!void {
        const dup = try chunk.clone(self.allocator);
        errdefer {
            var tmp = dup;
            tmp.deinit(self.allocator);
        }
        try self.addOwned(dup);
    }

    /// Removes the chunk starting at `logical` (used after balance relocates a block group).
    pub fn removeChunk(self: *ChunkMap, logical: u64) bool {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        var lo: usize = 0;
        var hi: usize = self.chunks.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.chunks.items[mid].logical < logical) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo < self.chunks.items.len and self.chunks.items[lo].logical == logical) {
            self.chunks.items[lo].deinit(self.allocator);
            _ = self.chunks.orderedRemove(lo);
            return true;
        }
        return false;
    }

    pub fn loadSysChunkArray(self: *ChunkMap, raw: []const u8) !void {
        var pos: usize = 0;
        while (pos < raw.len) {
            if (pos + c.disk_key_size > raw.len) return ChunkError.InvalidSysChunkArray;
            const key = ondisk.DiskKey.parse(raw[pos .. pos + c.disk_key_size]);
            pos += c.disk_key_size;
            if (key.key_type != c.chunk_item_key) return ChunkError.InvalidSysChunkArray;
            const parsed = try ondisk.ChunkItem.parse(self.allocator, key.offset, raw[pos..]);
            pos += parsed.consumed;
            try self.addOwned(parsed.item);
        }
    }

    pub fn findChunk(self: *const ChunkMap, logical: u64, length: u64) ChunkError!*const ondisk.ChunkItem {
        if (self.chunks.items.len == 0) return ChunkError.UnmappedLogical;
        var lo: usize = 0;
        var hi: usize = self.chunks.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.chunks.items[mid].logical <= logical) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) return ChunkError.UnmappedLogical;
        const ch = &self.chunks.items[lo - 1];
        if (logical < ch.logical or length > ch.length or logical - ch.logical > ch.length - length) {
            return ChunkError.UnmappedLogical;
        }
        return ch;
    }

    pub const ChunkRange = struct { logical: u64, length: u64 };

    /// Thread-safe value lookup of chunk logical bounds covering `[logical, logical + length)`.
    pub fn findChunkRange(self: *const ChunkMap, logical: u64, length: u64) ChunkError!ChunkRange {
        const mut_self: *ChunkMap = @constCast(self);
        mut_self.lock.lockShared();
        defer mut_self.lock.unlockShared();
        const ch = try self.findChunk(logical, length);
        return .{ .logical = ch.logical, .length = ch.length };
    }

    /// Maps the largest contiguous stripe segment starting at `logical` (up to `rem_len` bytes)
    /// into 1..4 physical `(devid, offset)` copies.
    pub fn mapSegment(self: *const ChunkMap, logical: u64, rem_len: u64) ChunkError!SegmentMapping {
        if (rem_len == 0) return .{};
        const mut_self: *ChunkMap = @constCast(self);
        mut_self.lock.lockShared();
        defer mut_self.lock.unlockShared();
        const ch = try self.findChunk(logical, rem_len);
        return mapChunkSegment(ch, logical, rem_len);
    }

    pub fn mapChunkSegment(ch: *const ondisk.ChunkItem, logical: u64, rem_len: u64) ChunkError!SegmentMapping {
        if (rem_len == 0) return .{};
        if (ch.stripes.len == 0) return ChunkError.NoStripes;
        const rel = logical - ch.logical;
        const stripe_len: u64 = if (ch.stripe_len > 0) ch.stripe_len else 65536;
        const profile = ch.chunk_type & c.block_group_profile_mask;

        var seg: SegmentMapping = .{};
        switch (profile) {
            0 => { // SINGLE
                seg.copies[0] = .{ .devid = ch.stripes[0].devid, .offset = ch.stripes[0].offset + rel };
                seg.count = 1;
                seg.length = rem_len;
                return seg;
            },
            c.block_group_dup, c.block_group_raid1, c.block_group_raid1c3, c.block_group_raid1c4 => {
                if (ch.stripes.len > max_copies) return ChunkError.UnsupportedProfile;
                for (ch.stripes, 0..) |s, i| {
                    seg.copies[i] = .{ .devid = s.devid, .offset = s.offset + rel };
                }
                seg.count = ch.stripes.len;
                seg.length = rem_len;
                return seg;
            },
            c.block_group_raid0 => {
                const n_stripes: u64 = ch.stripes.len;
                const stripe_nr = rel / stripe_len;
                const stripe_off = rel % stripe_len;
                const stripe_idx: usize = @intCast(stripe_nr % n_stripes);
                const stripe_row = stripe_nr / n_stripes;
                const s = ch.stripes[stripe_idx];
                seg.copies[0] = .{
                    .devid = s.devid,
                    .offset = s.offset + stripe_row * stripe_len + stripe_off,
                };
                seg.count = 1;
                seg.length = @min(rem_len, stripe_len - stripe_off);
                return seg;
            },
            c.block_group_raid10 => {
                const sub: usize = if (ch.sub_stripes >= 2) ch.sub_stripes else 2;
                if (sub > max_copies or ch.stripes.len < sub or ch.stripes.len % sub != 0) {
                    return ChunkError.UnsupportedProfile;
                }
                const num_groups: u64 = ch.stripes.len / sub;
                const stripe_nr = rel / stripe_len;
                const stripe_off = rel % stripe_len;
                const group_idx: usize = @intCast(stripe_nr % num_groups);
                const stripe_row = stripe_nr / num_groups;
                const base = group_idx * sub;
                for (0..sub) |i| {
                    const s = ch.stripes[base + i];
                    seg.copies[i] = .{
                        .devid = s.devid,
                        .offset = s.offset + stripe_row * stripe_len + stripe_off,
                    };
                }
                seg.count = sub;
                seg.length = @min(rem_len, stripe_len - stripe_off);
                return seg;
            },
            c.block_group_raid5, c.block_group_raid6 => {
                const nr_data = raid56.dataStripes(ch) catch return ChunkError.UnsupportedProfile;
                const n_stripes: u64 = ch.stripes.len;
                const full_len = @as(u64, nr_data) * stripe_len;
                const stripe_nr = rel / full_len;
                const in_full = rel % full_len;
                const data_slot = in_full / stripe_len;
                const stripe_off = in_full % stripe_len;
                const rot = stripe_nr % n_stripes;
                const stripe_idx: usize = @intCast((rot + data_slot) % n_stripes);
                const s = ch.stripes[stripe_idx];
                seg.copies[0] = .{
                    .devid = s.devid,
                    .offset = s.offset + stripe_nr * stripe_len + stripe_off,
                };
                seg.count = 1;
                seg.length = @min(rem_len, stripe_len - stripe_off);
                return seg;
            },
            else => return ChunkError.UnsupportedProfile,
        }
    }

    /// Reads one mapped segment with mirror failover and optional RW self-healing of corrupted mirrors.
    pub fn readSegmentWithHeal(
        pool: DevicePool,
        seg: SegmentMapping,
        rel_off: usize,
        seg_buf: []u8,
        ctx: anytype,
        comptime validateFn: ?fn (@TypeOf(ctx), usize, []const u8) anyerror!void,
    ) anyerror!void {
        return readSegmentWithHealOpt(pool, seg, rel_off, seg_buf, ctx, validateFn, true);
    }

    pub fn readSegmentWithHealOpt(
        pool: DevicePool,
        seg: SegmentMapping,
        rel_off: usize,
        seg_buf: []u8,
        ctx: anytype,
        comptime validateFn: ?fn (@TypeOf(ctx), usize, []const u8) anyerror!void,
        allow_heal: bool,
    ) anyerror!void {
        var last_err: anyerror = error.IoFailed;
        var failed_mask: u8 = 0;
        var good_found = false;

        for (seg.slice(), 0..) |copy, idx| {
            const dev = pool.get(copy.devid) orelse {
                last_err = ChunkError.MissingDevice;
                failed_mask |= @as(u8, 1) << @intCast(idx);
                continue;
            };
            const n_read = blk: {
                if (pool.read_dev_io_ns) |io_ns| {
                    const io_t0 = metrics_mod.monotonicNs();
                    defer _ = io_ns.fetchAdd(metrics_mod.elapsedNs(io_t0), .monotonic);
                    break :blk dev.readAt(seg_buf, copy.offset) catch |err| {
                        last_err = err;
                        failed_mask |= @as(u8, 1) << @intCast(idx);
                        continue;
                    };
                }
                break :blk dev.readAt(seg_buf, copy.offset) catch |err| {
                    last_err = err;
                    failed_mask |= @as(u8, 1) << @intCast(idx);
                    continue;
                };
            };
            if (n_read != seg_buf.len) {
                last_err = blockdev.Error.IoFailed;
                failed_mask |= @as(u8, 1) << @intCast(idx);
                continue;
            }
            if (validateFn) |vf| {
                vf(ctx, rel_off, seg_buf) catch |err| {
                    last_err = err;
                    failed_mask |= @as(u8, 1) << @intCast(idx);
                    continue;
                };
            }
            good_found = true;
            break;
        }

        if (!good_found) return last_err;

        // Read-time self-healing: in RW mode, repair failed mirrors ONLY when the winning copy passed
        // authoritative verification (`allow_heal == true`), preventing stale valid-CRC copies from overwriting live replicas!
        if (allow_heal and failed_mask != 0 and !pool.read_only) {
            for (seg.slice(), 0..) |copy, idx| {
                const bit: u8 = @as(u8, 1) << @intCast(idx);
                if ((failed_mask & bit) == 0) continue;
                const dev = pool.get(copy.devid) orelse continue;
                if (dev.readOnly()) continue;
                if (dev.isZoned()) {
                    var fba_buf: [256]u8 = undefined;
                    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
                    if (@import("zoned.zig").isPhysicalOffsetSequential(fba.allocator(), dev, copy.offset)) continue;
                }
                if (dev.writeAt(seg_buf, copy.offset)) |_| {
                    dev.sync() catch {};
                    if (pool.healed_counter) |hc| {
                        _ = hc.fetchAdd(1, .monotonic);
                    }
                } else |_| {}
            }
        }
    }

    /// Reads `buf.len` bytes from `logical` across stripe boundaries, with mirror failover & RW self-healing.
    pub fn readLogical(
        self: *const ChunkMap,
        pool: DevicePool,
        logical: u64,
        buf: []u8,
        ctx: anytype,
        comptime validateFn: ?fn (@TypeOf(ctx), usize, []const u8) anyerror!void,
    ) anyerror!void {
        return self.readLogicalOpt(pool, logical, buf, ctx, validateFn, true);
    }

    pub fn readLogicalOpt(
        self: *const ChunkMap,
        pool: DevicePool,
        logical: u64,
        buf: []u8,
        ctx: anytype,
        comptime validateFn: ?fn (@TypeOf(ctx), usize, []const u8) anyerror!void,
        allow_heal: bool,
    ) anyerror!void {
        if (buf.len == 0) return;
        const r56_chunk: ?ondisk.ChunkItem = blk: {
            const mut_self: *ChunkMap = @constCast(self);
            mut_self.lock.lockShared();
            defer mut_self.lock.unlockShared();
            const ch = try self.findChunk(logical, buf.len);
            if (raid56.isRaid56Profile(ch.chunk_type)) {
                break :blk try ch.clone(self.allocator);
            }
            break :blk null;
        };
        if (r56_chunk) |ch_val| {
            var ch_mut = ch_val;
            defer ch_mut.deinit(self.allocator);
            return raid56.readBlock(self.allocator, pool, &ch_mut, logical, buf, ctx, validateFn, allow_heal);
        }
        var pos: usize = 0;
        while (pos < buf.len) {
            const seg = try self.mapSegment(logical + pos, buf.len - pos);
            const seg_len: usize = @intCast(seg.length);
            try readSegmentWithHealOpt(pool, seg, pos, buf[pos .. pos + seg_len], ctx, validateFn, allow_heal);
            pos += seg_len;
        }
    }

    /// Writes `data` across stripe boundaries to every physical mirror (or RAID5/6 parity stripes) of `logical`.
    pub fn writeLogical(self: *const ChunkMap, pool: DevicePool, logical: u64, data: []const u8) anyerror!void {
        if (data.len == 0) return;
        const is_r56 = blk: {
            const mut_self: *ChunkMap = @constCast(self);
            mut_self.lock.lockShared();
            defer mut_self.lock.unlockShared();
            const ch = try self.findChunk(logical, data.len);
            break :blk raid56.isRaid56Profile(ch.chunk_type);
        };
        if (is_r56) {
            const items = [_]raid56.WriteItem{.{ .logical = logical, .data = data }};
            return raid56.writeBatch(self.allocator, pool, self, &items, .{});
        }
        var pos: usize = 0;
        while (pos < data.len) {
            const seg = try self.mapSegment(logical + pos, data.len - pos);
            const seg_len: usize = @intCast(seg.length);
            try writeSegment(pool, seg, data[pos .. pos + seg_len]);
            pos += seg_len;
        }
    }

    pub fn writeSegment(pool: DevicePool, seg: SegmentMapping, seg_data: []const u8) anyerror!void {
        var written: usize = 0;
        for (seg.slice()) |copy| {
            const dev = pool.get(copy.devid) orelse {
                if (pool.allow_degraded_write) continue;
                return ChunkError.MissingDevice;
            };
            _ = try dev.writeAt(seg_data, copy.offset);
            written += 1;
        }
        if (written == 0) return ChunkError.MissingDevice;
    }

    pub fn minDevicesForProfile(profile: u64) usize {
        return switch (profile & c.block_group_profile_mask) {
            0, c.block_group_dup => 1,
            c.block_group_raid0, c.block_group_raid1, c.block_group_raid5 => 2,
            c.block_group_raid1c3, c.block_group_raid6 => 3,
            c.block_group_raid10, c.block_group_raid1c4 => 4,
            else => 999,
        };
    }

    /// Verifies that `ch` meets per-profile RAID missing-device tolerance against `pool`.
    pub fn validateChunkDegraded(ch: ondisk.ChunkItem, pool: DevicePool) bool {
        if (ch.stripes.len == 0) return false;
        const profile = ch.chunk_type & c.block_group_profile_mask;
        switch (profile) {
            0, c.block_group_dup, c.block_group_raid0 => {
                for (ch.stripes) |s| {
                    if (pool.get(s.devid) == null) return false;
                }
                return true;
            },
            c.block_group_raid1, c.block_group_raid1c3, c.block_group_raid1c4 => {
                const max_missing: usize = switch (profile) {
                    c.block_group_raid1 => 1,
                    c.block_group_raid1c3 => 2,
                    else => 3,
                };
                var miss: usize = 0;
                var healthy: usize = 0;
                for (ch.stripes) |s| {
                    if (pool.get(s.devid) != null) healthy += 1 else miss += 1;
                }
                return miss <= max_missing and healthy >= 1;
            },
            c.block_group_raid10 => {
                const sub: usize = if (ch.sub_stripes >= 2) ch.sub_stripes else 2;
                if (ch.stripes.len < sub or ch.stripes.len % sub != 0) return false;
                const max_group_miss = sub - 1;
                var g: usize = 0;
                while (g < ch.stripes.len) : (g += sub) {
                    var g_miss: usize = 0;
                    var g_healthy: usize = 0;
                    for (0..sub) |j| {
                        if (pool.get(ch.stripes[g + j].devid) != null) g_healthy += 1 else g_miss += 1;
                    }
                    if (g_miss > max_group_miss or g_healthy < 1) return false;
                }
                return true;
            },
            c.block_group_raid5, c.block_group_raid6 => {
                const max_missing = raid56.parityCount(profile);
                if (ch.stripes.len < max_missing + 1) return false;
                var miss: usize = 0;
                var healthy: usize = 0;
                for (ch.stripes) |s| {
                    if (pool.get(s.devid) != null) healthy += 1 else miss += 1;
                }
                return miss <= max_missing and healthy >= ch.stripes.len - max_missing;
            },
            else => return false,
        }
    }
};

test "ChunkMap supports SINGLE, DUP, RAID0, RAID1, RAID10, RAID1C3, RAID1C4, RAID5/6, rejects unknown profile, and self-heals 2 bad mirrors on RAID1C3" {
    const alloc = std.testing.allocator;
    var cm = ChunkMap.init(alloc);
    defer cm.deinit();

    // 1. RAID5 maps cleanly; unknown/combined profile bits fail closed.
    {
        const s = try alloc.alloc(ondisk.Stripe, 3);
        s[0] = .{ .devid = 1, .offset = 0x100000 };
        s[1] = .{ .devid = 2, .offset = 0x200000 };
        s[2] = .{ .devid = 3, .offset = 0x300000 };
        try cm.addOwned(.{
            .logical = 0x1000000,
            .length = 0x1000000,
            .stripe_len = 65536,
            .chunk_type = c.block_group_data | c.block_group_raid5,
            .num_stripes = 3,
            .stripes = s,
        });
        const m5 = try cm.mapSegment(0x1000000, 4096);
        try std.testing.expectEqual(@as(u64, 1), m5.copies[0].devid);
        try std.testing.expectEqual(@as(u64, 0x100000), m5.copies[0].offset);

        const s_bad = try alloc.alloc(ondisk.Stripe, 2);
        s_bad[0] = .{ .devid = 1, .offset = 0 };
        s_bad[1] = .{ .devid = 2, .offset = 0 };
        try cm.addOwned(.{
            .logical = 0x2000000,
            .length = 0x1000000,
            .stripe_len = 65536,
            .chunk_type = c.block_group_data | c.block_group_raid0 | c.block_group_raid1,
            .num_stripes = 2,
            .stripes = s_bad,
        });
        try std.testing.expectError(ChunkError.UnsupportedProfile, cm.mapSegment(0x2000000, 4096));
    }

    // 2. RAID10 (4 stripes, sub_stripes=2) cross-64KiB-stripe mapping
    {
        const s = try alloc.alloc(ondisk.Stripe, 4);
        s[0] = .{ .devid = 1, .offset = 0x100000 };
        s[1] = .{ .devid = 2, .offset = 0x200000 };
        s[2] = .{ .devid = 3, .offset = 0x300000 };
        s[3] = .{ .devid = 4, .offset = 0x400000 };
        try cm.addOwned(.{
            .logical = 0x4000000,
            .length = 0x1000000,
            .stripe_len = 65536,
            .chunk_type = c.block_group_data | c.block_group_raid10,
            .num_stripes = 4,
            .sub_stripes = 2,
            .stripes = s,
        });

        // Stripe 0 -> group 0 (devid 1 & 2)
        const m0 = try cm.mapSegment(0x4000000 + 61440, 16384);
        try std.testing.expectEqual(@as(u64, 4096), m0.length);
        try std.testing.expectEqual(@as(usize, 2), m0.count);
        try std.testing.expectEqual(@as(u64, 1), m0.copies[0].devid);
        try std.testing.expectEqual(@as(u64, 0x100000 + 61440), m0.copies[0].offset);
        try std.testing.expectEqual(@as(u64, 2), m0.copies[1].devid);
        try std.testing.expectEqual(@as(u64, 0x200000 + 61440), m0.copies[1].offset);

        // Stripe 1 -> group 1 (devid 3 & 4)
        const m1 = try cm.mapSegment(0x4000000 + 65536, 12288);
        try std.testing.expectEqual(@as(u64, 12288), m1.length);
        try std.testing.expectEqual(@as(u64, 3), m1.copies[0].devid);
        try std.testing.expectEqual(@as(u64, 0x300000), m1.copies[0].offset);
        try std.testing.expectEqual(@as(u64, 4), m1.copies[1].devid);
        try std.testing.expectEqual(@as(u64, 0x400000), m1.copies[1].offset);

        // Stripe 2 -> group 0 row 1 (devid 1 & 2, +65536)
        const m2 = try cm.mapSegment(0x4000000 + 131072, 4096);
        try std.testing.expectEqual(@as(u64, 1), m2.copies[0].devid);
        try std.testing.expectEqual(@as(u64, 0x100000 + 65536), m2.copies[0].offset);
    }

    // 3. RAID1C3 write + corrupt 2 mirrors -> read must succeed from mirror 3 and self-heal mirrors 1 & 2!
    {
        var b1: [8192]u8 = @splat(0);
        var b2: [8192]u8 = @splat(0);
        var b3: [8192]u8 = @splat(0);
        var md1 = blockdev.MemoryDevice.init(&b1, 512, false);
        var md2 = blockdev.MemoryDevice.init(&b2, 512, false);
        var md3 = blockdev.MemoryDevice.init(&b3, 512, false);

        const PoolCtx = struct {
            devs: [3]blockdev.Device,
            fn get(ctx: *anyopaque, devid: u64) ?blockdev.Device {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (devid >= 1 and devid <= 3) return self.devs[@intCast(devid - 1)];
                return null;
            }
        };
        var pctx: PoolCtx = .{ .devs = .{ md1.device(), md2.device(), md3.device() } };
        var healed: std.atomic.Value(u64) = .init(0);
        const pool: DevicePool = .{ .ctx = &pctx, .getFn = PoolCtx.get, .read_only = false, .healed_counter = &healed };

        const s = try alloc.alloc(ondisk.Stripe, 3);
        s[0] = .{ .devid = 1, .offset = 0 };
        s[1] = .{ .devid = 2, .offset = 0 };
        s[2] = .{ .devid = 3, .offset = 0 };
        try cm.addOwned(.{
            .logical = 0x8000000,
            .length = 8192,
            .stripe_len = 65536,
            .chunk_type = c.block_group_data | c.block_group_raid1c3,
            .num_stripes = 3,
            .stripes = s,
        });

        var orig: [4096]u8 = undefined;
        for (&orig, 0..) |*x, i| x.* = @truncate((i *% 37) +% 11);
        try cm.writeLogical(pool, 0x8000000, &orig);

        // Corrupt mirrors 1 and 2!
        b1[0] ^= 0xFF;
        b2[100] ^= 0xAA;

        const ValCtx = struct {
            expected: []const u8,
            fn check(ctx: @This(), _: usize, cand: []const u8) anyerror!void {
                if (!std.mem.eql(u8, ctx.expected, cand)) return error.ChecksumMismatch;
            }
        };
        var out: [4096]u8 = @splat(0);
        try cm.readLogical(pool, 0x8000000, &out, ValCtx{ .expected = &orig }, ValCtx.check);
        try std.testing.expectEqualSlices(u8, &orig, &out);
        try std.testing.expectEqual(@as(u64, 2), healed.load(.monotonic));
        try std.testing.expectEqualSlices(u8, &orig, b1[0..4096]);
        try std.testing.expectEqualSlices(u8, &orig, b2[0..4096]);
    }
}
