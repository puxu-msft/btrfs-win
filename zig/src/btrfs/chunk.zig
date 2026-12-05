const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");

pub const ChunkError = error{
    UnsupportedProfile,
    UnmappedLogical,
    InvalidSysChunkArray,
    NoStripes,
    OutOfMemory,
};

pub const PhysicalMapping = struct {
    offsets: [2]u64 = .{ 0, 0 },
    count: usize = 0,

    pub fn slice(self: *const PhysicalMapping) []const u64 {
        return self.offsets[0..self.count];
    }
};

/// Translates Btrfs logical byte addresses to physical byte offsets on a single device (SINGLE / DUP).
pub const ChunkMap = struct {
    allocator: std.mem.Allocator,
    devid: u64,
    chunks: std.ArrayList(ondisk.ChunkItem) = .empty,

    pub fn init(allocator: std.mem.Allocator, devid: u64) ChunkMap {
        return .{ .allocator = allocator, .devid = devid };
    }

    pub fn deinit(self: *ChunkMap) void {
        for (self.chunks.items) |*ch| {
            ch.deinit(self.allocator);
        }
        self.chunks.deinit(self.allocator);
    }

    pub fn clear(self: *ChunkMap) void {
        for (self.chunks.items) |*ch| {
            ch.deinit(self.allocator);
        }
        self.chunks.clearRetainingCapacity();
    }

    /// Inserts or replaces a chunk entry (takes ownership of `chunk`'s stripes slice).
    pub fn addOwned(self: *ChunkMap, chunk: ondisk.ChunkItem) std.mem.Allocator.Error!void {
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

    pub fn mapPhysical(self: *const ChunkMap, logical: u64, length: u64) ChunkError!PhysicalMapping {
        const ch = try self.findChunk(logical, length);
        const profile = ch.chunk_type & c.block_group_profile_mask;
        if (profile != 0 and profile != c.block_group_dup) {
            return ChunkError.UnsupportedProfile;
        }
        if (ch.stripes.len == 0) return ChunkError.NoStripes;
        if (ch.stripes.len > 2) return ChunkError.UnsupportedProfile;

        const rel = logical - ch.logical;
        var mapping: PhysicalMapping = .{};
        for (ch.stripes) |s| {
            if (self.devid != 0 and s.devid != self.devid) {
                return ChunkError.UnsupportedProfile;
            }
            mapping.offsets[mapping.count] = s.offset + rel;
            mapping.count += 1;
        }
        return mapping;
    }

    /// Reads `buf.len` bytes from `logical`, trying redundant DUP stripes if `validate` fails.
    pub fn readLogical(
        self: *const ChunkMap,
        dev: blockdev.Device,
        logical: u64,
        buf: []u8,
        ctx: anytype,
        comptime validateFn: ?fn (@TypeOf(ctx), []const u8) anyerror!void,
    ) anyerror!void {
        const mapping = try self.mapPhysical(logical, buf.len);
        var last_err: anyerror = error.IoFailed;
        for (mapping.slice()) |phys| {
            _ = dev.readAt(buf, phys) catch |err| {
                last_err = err;
                continue;
            };
            if (validateFn) |vf| {
                vf(ctx, buf) catch |err| {
                    last_err = err;
                    continue;
                };
            }
            return;
        }
        return last_err;
    }

    /// Writes `data` to every physical mirror of `logical` (both stripes for DUP).
    pub fn writeLogical(self: *const ChunkMap, dev: blockdev.Device, logical: u64, data: []const u8) !void {
        const mapping = try self.mapPhysical(logical, data.len);
        for (mapping.slice()) |phys| {
            _ = try dev.writeAt(data, phys);
        }
    }
};

test "ChunkMap rejects RAID5 profile" {
    var cm = ChunkMap.init(std.testing.allocator, 1);
    defer cm.deinit();

    const stripes = try std.testing.allocator.alloc(ondisk.Stripe, 3);
    stripes[0] = .{ .devid = 1, .offset = 0 };
    stripes[1] = .{ .devid = 2, .offset = 0 };
    stripes[2] = .{ .devid = 3, .offset = 0 };
    try cm.addOwned(.{
        .logical = 0x1000000,
        .length = 0x1000000,
        .chunk_type = c.block_group_data | c.block_group_raid5,
        .num_stripes = 3,
        .stripes = stripes,
    });

    try std.testing.expectError(ChunkError.UnsupportedProfile, cm.mapPhysical(0x1000000, 4096));
}
