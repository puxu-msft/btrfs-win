const std = @import("std");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;

pub const Interval = struct {
    start: u64,
    end: u64, // exclusive

    pub fn lessThan(_: void, a: Interval, b: Interval) bool {
        if (a.start != b.start) return a.start < b.start;
        return a.end < b.end;
    }
};

pub const BgState = struct {
    item: ondisk.BlockGroupItem,
    allocated: std.ArrayList(Interval) = .empty,
    pinned: std.ArrayList(Interval) = .empty,
    dirty: bool = false,

    pub fn deinit(self: *BgState, allocator: std.mem.Allocator) void {
        self.allocated.deinit(allocator);
        self.pinned.deinit(allocator);
    }
};

pub fn alignUp(v: u64, alignment: u64) u64 {
    if (alignment <= 1) return v;
    return ((v + alignment - 1) / alignment) * alignment;
}

/// Inserts `iv` into a sorted non-overlapping list, merging overlapping or adjacent intervals.
pub fn insertInterval(allocator: std.mem.Allocator, list: *std.ArrayList(Interval), iv_in: Interval) std.mem.Allocator.Error!void {
    if (iv_in.end <= iv_in.start) return;
    var iv = iv_in;
    var res: std.ArrayList(Interval) = .empty;
    errdefer res.deinit(allocator);
    try res.ensureTotalCapacity(allocator, list.items.len + 1);

    var inserted = false;
    for (list.items) |cur| {
        if (cur.end < iv.start) {
            try res.append(allocator, cur);
        } else if (iv.end < cur.start) {
            if (!inserted) {
                try res.append(allocator, iv);
                inserted = true;
            }
            try res.append(allocator, cur);
        } else {
            if (cur.start < iv.start) iv.start = cur.start;
            if (cur.end > iv.end) iv.end = cur.end;
        }
    }
    if (!inserted) {
        try res.append(allocator, iv);
    }
    list.deinit(allocator);
    list.* = res;
}

/// Subtracts `iv` from a sorted non-overlapping list and returns total bytes removed.
pub fn removeInterval(allocator: std.mem.Allocator, list: *std.ArrayList(Interval), iv: Interval) std.mem.Allocator.Error!u64 {
    if (iv.end <= iv.start) return 0;
    var res: std.ArrayList(Interval) = .empty;
    errdefer res.deinit(allocator);
    try res.ensureTotalCapacity(allocator, list.items.len + 1);

    var removed: u64 = 0;
    for (list.items) |cur| {
        if (cur.end <= iv.start or cur.start >= iv.end) {
            try res.append(allocator, cur);
            continue;
        }
        const ov_start = @max(cur.start, iv.start);
        const ov_end = @min(cur.end, iv.end);
        removed += ov_end - ov_start;
        if (cur.start < iv.start) {
            try res.append(allocator, .{ .start = cur.start, .end = iv.start });
        }
        if (cur.end > iv.end) {
            try res.append(allocator, .{ .start = iv.end, .end = cur.end });
        }
    }
    list.deinit(allocator);
    list.* = res;
    return removed;
}

pub fn unionIntervals(allocator: std.mem.Allocator, a: []const Interval, b: []const Interval) std.mem.Allocator.Error![]Interval {
    if (a.len == 0 and b.len == 0) return try allocator.alloc(Interval, 0);
    var all: std.ArrayList(Interval) = .empty;
    defer all.deinit(allocator);
    try all.ensureTotalCapacity(allocator, a.len + b.len);
    try all.appendSlice(allocator, a);
    try all.appendSlice(allocator, b);
    std.mem.sort(Interval, all.items, {}, Interval.lessThan);

    var merged: std.ArrayList(Interval) = .empty;
    errdefer merged.deinit(allocator);
    for (all.items) |iv| {
        if (merged.items.len == 0 or merged.items[merged.items.len - 1].end < iv.start) {
            try merged.append(allocator, iv);
        } else if (iv.end > merged.items[merged.items.len - 1].end) {
            merged.items[merged.items.len - 1].end = iv.end;
        }
    }
    return merged.toOwnedSlice(allocator);
}

/// Returns the exact free-space intervals inside `bg` (complement of `bg.allocated`).
pub fn freeSpaceIntervals(allocator: std.mem.Allocator, bg: *const BgState) std.mem.Allocator.Error![]Interval {
    const bg_start = bg.item.start;
    const bg_end = bg.item.start + bg.item.length;
    var free: std.ArrayList(Interval) = .empty;
    errdefer free.deinit(allocator);

    var cur = bg_start;
    for (bg.allocated.items) |iv| {
        if (iv.start > cur) {
            try free.append(allocator, .{ .start = cur, .end = iv.start });
        }
        if (iv.end > cur) cur = iv.end;
    }
    if (cur < bg_end) {
        try free.append(allocator, .{ .start = cur, .end = bg_end });
    }
    return free.toOwnedSlice(allocator);
}

pub const SpaceAllocator = struct {
    allocator: std.mem.Allocator,
    fs: *FS,
    groups: std.ArrayList(*BgState) = .empty,

    pub fn init(allocator: std.mem.Allocator, fs: *FS) !*SpaceAllocator {
        const bgs = try fs.loadBlockGroupsLocked(allocator);
        defer allocator.free(bgs);
        std.mem.sort(ondisk.BlockGroupItem, bgs, {}, struct {
            fn lt(_: void, a: ondisk.BlockGroupItem, b: ondisk.BlockGroupItem) bool {
                return a.start < b.start;
            }
        }.lt);

        const self = try allocator.create(SpaceAllocator);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .fs = fs };
        errdefer self.deinitInner();

        try self.groups.ensureTotalCapacity(allocator, bgs.len);
        for (bgs) |bg| {
            const st = try allocator.create(BgState);
            st.* = .{ .item = bg };
            try self.groups.append(allocator, st);
        }

        // Scan all existing allocated extents from EXTENT_TREE into their owning block groups.
        const node_size: u64 = fs.sb.nodesize;
        const Ctx = struct {
            sa: *SpaceAllocator,
            node_size: u64,
            fn onItem(ctx: *@This(), item: btree.LeafItem) anyerror!void {
                const length: u64 = switch (item.key.key_type) {
                    c.extent_item_key => item.key.offset,
                    c.metadata_item_key => ctx.node_size,
                    else => return,
                };
                const bg = ctx.sa.findBg(item.key.objectid) orelse return fs_mod.FsError.CorruptFilesystem;
                try insertInterval(ctx.sa.allocator, &bg.allocated, .{
                    .start = item.key.objectid,
                    .end = item.key.objectid + length,
                });
            }
        };
        var ctx: Ctx = .{ .sa = self, .node_size = node_size };
        try fs.scanRange(
            fs.extent_root.bytenr,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &ctx,
            Ctx.onItem,
        );

        for (self.groups.items) |bg| {
            var sum: u64 = 0;
            for (bg.allocated.items) |iv| sum += iv.end - iv.start;
            bg.item.used = sum;
        }
        return self;
    }

    pub fn deinit(self: *SpaceAllocator) void {
        const alloc = self.allocator;
        self.deinitInner();
        alloc.destroy(self);
    }

    fn deinitInner(self: *SpaceAllocator) void {
        for (self.groups.items) |bg| {
            bg.deinit(self.allocator);
            self.allocator.destroy(bg);
        }
        self.groups.deinit(self.allocator);
    }

    pub fn findBg(self: *const SpaceAllocator, addr: u64) ?*BgState {
        var lo: usize = 0;
        var hi: usize = self.groups.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.groups.items[mid].item.start <= addr) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) return null;
        const bg = self.groups.items[lo - 1];
        if (addr >= bg.item.start and addr < bg.item.start + bg.item.length) return bg;
        return null;
    }

    pub fn addBg(self: *SpaceAllocator, item: ondisk.BlockGroupItem) std.mem.Allocator.Error!*BgState {
        const bg = try self.allocator.create(BgState);
        errdefer self.allocator.destroy(bg);
        bg.* = .{ .item = item, .dirty = true };

        var lo: usize = 0;
        var hi: usize = self.groups.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.groups.items[mid].item.start < item.start) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        try self.groups.insert(self.allocator, lo, bg);
        return bg;
    }

    pub fn totalUsedBytes(self: *const SpaceAllocator) u64 {
        var total: u64 = 0;
        for (self.groups.items) |bg| total += bg.item.used;
        return total;
    }

    fn overlapsSuperblock(self: *const SpaceAllocator, logical: u64, length: u64) bool {
        const mapping = self.fs.chunks.mapPhysical(logical, length) catch return true;
        for (mapping.slice()) |phys| {
            const p_start = phys;
            const p_end = phys + length;
            for (c.superblock_offsets) |sb_off| {
                const sb_end = sb_off + c.superblock_size;
                if (p_start < sb_end and p_end > sb_off) return true;
            }
        }
        return false;
    }

    pub fn allocRange(self: *SpaceAllocator, required_type: u64, length: u64, align_in: u64) !u64 {
        const alignment = if (align_in == 0) @as(u64, self.fs.sb.sectorsize) else align_in;
        for (self.groups.items) |bg| {
            if ((bg.item.flags & required_type) == 0) continue;
            if (bg.item.length - bg.item.used < length) continue;

            const busy = try unionIntervals(self.allocator, bg.allocated.items, bg.pinned.items);
            defer self.allocator.free(busy);

            const bg_start = bg.item.start;
            const bg_end = bg.item.start + bg.item.length;

            var cursor = alignUp(bg_start, alignment);
            var busy_idx: usize = 0;
            while (cursor + length <= bg_end) {
                while (busy_idx < busy.len and busy[busy_idx].end <= cursor) : (busy_idx += 1) {}
                if (busy_idx < busy.len and busy[busy_idx].start < cursor + length) {
                    cursor = alignUp(busy[busy_idx].end, alignment);
                    continue;
                }
                if (self.overlapsSuperblock(cursor, length)) {
                    cursor = alignUp(cursor + c.superblock_size, alignment);
                    continue;
                }
                try insertInterval(self.allocator, &bg.allocated, .{ .start = cursor, .end = cursor + length });
                bg.item.used += length;
                bg.dirty = true;
                return cursor;
            }
        }
        return fs_mod.FsError.NoSpace;
    }

    pub fn freeRange(self: *SpaceAllocator, addr: u64, length: u64, pin: bool) !void {
        const bg = self.findBg(addr) orelse return fs_mod.FsError.CorruptFilesystem;
        const removed = try removeInterval(self.allocator, &bg.allocated, .{ .start = addr, .end = addr + length });
        if (removed > 0) {
            bg.item.used = if (bg.item.used >= removed) bg.item.used - removed else 0;
            bg.dirty = true;
        }
        if (pin) {
            try insertInterval(self.allocator, &bg.pinned, .{ .start = addr, .end = addr + length });
        }
    }
};
