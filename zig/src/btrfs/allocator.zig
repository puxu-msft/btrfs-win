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
    /// Freed spans from prior async (`do_sync=false`) commits that must stay pinned until the next
    /// device barrier confirms their publishing superblock is durable (ZIG-TX-ORDER).
    pinned_awaiting_sync: std.ArrayList(Interval) = .empty,
    alloc_hint: u64 = 0,
    dirty: bool = false,
    ro_relocating: bool = false,

    pub fn deinit(self: *BgState, allocator: std.mem.Allocator) void {
        self.allocated.deinit(allocator);
        self.pinned.deinit(allocator);
        self.pinned_awaiting_sync.deinit(allocator);
    }
};

pub fn alignUp(v: u64, alignment: u64) u64 {
    if (alignment <= 1) return v;
    return ((v + alignment - 1) / alignment) * alignment;
}

/// Inserts `iv` into a sorted non-overlapping list in-place using binary search, merging adjacent/overlapping spans.
pub fn insertInterval(allocator: std.mem.Allocator, list: *std.ArrayList(Interval), iv_in: Interval) std.mem.Allocator.Error!void {
    if (iv_in.end <= iv_in.start) return;
    var iv = iv_in;
    const items = list.items;

    // Fast path: appending at or adjacent to the last interval (common in sequential allocation).
    if (items.len > 0) {
        const last = &items[items.len - 1];
        if (iv.start > last.end) {
            try list.append(allocator, iv);
            return;
        }
        if (iv.start == last.end) {
            last.end = iv.end;
            return;
        }
    }

    // Binary search: first interval with cur.end >= iv.start.
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].end < iv.start) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    const first = lo;

    // Find all intervals touching or overlapping [iv.start, iv.end].
    var last_idx = first;
    while (last_idx < items.len and items[last_idx].start <= iv.end) : (last_idx += 1) {
        if (items[last_idx].start < iv.start) iv.start = items[last_idx].start;
        if (items[last_idx].end > iv.end) iv.end = items[last_idx].end;
    }

    if (first == last_idx) {
        try list.insert(allocator, first, iv);
        return;
    }

    list.items[first] = iv;
    const remove_count = last_idx - first - 1;
    if (remove_count > 0) {
        const tail_start = first + 1 + remove_count;
        const tail_len = list.items.len - tail_start;
        if (tail_len > 0) {
            std.mem.copyForwards(Interval, list.items[first + 1 .. first + 1 + tail_len], list.items[tail_start..]);
        }
        list.shrinkRetainingCapacity(list.items.len - remove_count);
    }
}

/// Subtracts `iv` from a sorted non-overlapping list in-place using binary search, returning total bytes removed.
pub fn removeInterval(allocator: std.mem.Allocator, list: *std.ArrayList(Interval), iv: Interval) std.mem.Allocator.Error!u64 {
    if (iv.end <= iv.start or list.items.len == 0) return 0;

    // Binary search: first interval with cur.end > iv.start.
    var lo: usize = 0;
    var hi: usize = list.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (list.items[mid].end <= iv.start) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if (lo >= list.items.len or list.items[lo].start >= iv.end) return 0;

    // Common case: single interval fully contains `iv` (splits into 0, 1, or 2 pieces).
    const cur = list.items[lo];
    if (cur.start <= iv.start and cur.end >= iv.end) {
        const removed = iv.end - iv.start;
        if (cur.start == iv.start and cur.end == iv.end) {
            _ = list.orderedRemove(lo);
        } else if (cur.start == iv.start) {
            list.items[lo].start = iv.end;
        } else if (cur.end == iv.end) {
            list.items[lo].end = iv.start;
        } else {
            list.items[lo].end = iv.start;
            try list.insert(allocator, lo + 1, .{ .start = iv.end, .end = cur.end });
        }
        return removed;
    }

    // General multi-interval removal fallback.
    var res: std.ArrayList(Interval) = .empty;
    errdefer res.deinit(allocator);
    try res.ensureTotalCapacity(allocator, list.items.len + 1);

    var removed: u64 = 0;
    for (list.items) |item| {
        if (item.end <= iv.start or item.start >= iv.end) {
            res.appendAssumeCapacity(item);
            continue;
        }
        const ov_start = @max(item.start, iv.start);
        const ov_end = @min(item.end, iv.end);
        removed += ov_end - ov_start;
        if (item.start < iv.start) {
            res.appendAssumeCapacity(.{ .start = item.start, .end = iv.start });
        }
        if (item.end > iv.end) {
            res.appendAssumeCapacity(.{ .start = iv.end, .end = item.end });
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
            st.* = .{ .item = bg, .alloc_hint = bg.start };
            try self.groups.append(allocator, st);
        }

        // Scan all existing allocated extents from EXTENT_TREE into their owning block groups.
        const node_size: u64 = fs.sb.nodesize;
        const Ctx = struct {
            sa: *SpaceAllocator,
            node_size: u64,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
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
            bg.alloc_hint = if (bg.allocated.items.len > 0) bg.allocated.items[bg.allocated.items.len - 1].end else bg.item.start;
        }
        return self;
    }

    /// Called after a device barrier sync succeeds: any previously published superblocks are now durable,
    /// so extents awaiting sync can be safely unpinned for future reuse (ZIG-TX-ORDER).
    pub fn onDevicesSynced(self: *SpaceAllocator) void {
        for (self.groups.items) |bg| {
            bg.pinned_awaiting_sync.clearRetainingCapacity();
        }
    }

    /// Called after a transaction commits its Superblock:
    /// - When `sb_synced == true`, the new Superblock is durable, so all pinned spans can be unpinned immediately.
    /// - When `sb_synced == false`, move current `pinned` into `pinned_awaiting_sync` (no-fail when pre-reserved)
    ///   so future transactions cannot overwrite extents still referenced by the last durable Superblock!
    pub fn preparePendingSyncPins(self: *SpaceAllocator) std.mem.Allocator.Error!void {
        for (self.groups.items) |bg| {
            if (bg.pinned.items.len > 0) {
                try bg.pinned_awaiting_sync.ensureUnusedCapacity(self.allocator, bg.pinned.items.len);
            }
        }
    }

    pub fn onTxCommitted(self: *SpaceAllocator, sb_synced: bool) void {
        for (self.groups.items) |bg| {
            if (sb_synced) {
                bg.pinned.clearRetainingCapacity();
                bg.pinned_awaiting_sync.clearRetainingCapacity();
            } else if (bg.pinned.items.len > 0) {
                if (bg.pinned_awaiting_sync.items.len == 0) {
                    const tmp = bg.pinned_awaiting_sync;
                    bg.pinned_awaiting_sync = bg.pinned;
                    bg.pinned = tmp;
                } else {
                    for (bg.pinned.items) |iv| {
                        bg.pinned_awaiting_sync.appendAssumeCapacity(iv);
                    }
                    std.mem.sort(Interval, bg.pinned_awaiting_sync.items, {}, Interval.lessThan);
                    var w: usize = 0;
                    for (bg.pinned_awaiting_sync.items) |iv| {
                        if (w == 0 or bg.pinned_awaiting_sync.items[w - 1].end < iv.start) {
                            bg.pinned_awaiting_sync.items[w] = iv;
                            w += 1;
                        } else if (iv.end > bg.pinned_awaiting_sync.items[w - 1].end) {
                            bg.pinned_awaiting_sync.items[w - 1].end = iv.end;
                        }
                    }
                    bg.pinned_awaiting_sync.shrinkRetainingCapacity(w);
                    bg.pinned.clearRetainingCapacity();
                }
            }
            bg.dirty = false;
        }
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
        bg.* = .{ .item = item, .alloc_hint = item.start, .dirty = true };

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

    pub fn removeBg(self: *SpaceAllocator, start_addr: u64) bool {
        for (self.groups.items, 0..) |bg, idx| {
            if (bg.item.start == start_addr) {
                bg.deinit(self.allocator);
                self.allocator.destroy(bg);
                _ = self.groups.orderedRemove(idx);
                return true;
            }
        }
        return false;
    }

    pub fn totalUsedBytes(self: *const SpaceAllocator) u64 {
        var total: u64 = 0;
        for (self.groups.items) |bg| total += bg.item.used;
        return total;
    }

    fn overlapsSuperblock(self: *const SpaceAllocator, logical: u64, length: u64) bool {
        var pos: u64 = 0;
        while (pos < length) {
            const seg = self.fs.chunks.mapSegment(logical + pos, length - pos) catch return true;
            if (seg.length == 0) return true;
            for (seg.slice()) |copy| {
                const p_start = copy.offset;
                const p_end = copy.offset + seg.length;
                for (c.superblock_offsets) |sb_off| {
                    const sb_end = sb_off + c.superblock_size;
                    if (p_start < sb_end and p_end > sb_off) return true;
                }
            }
            pos += seg.length;
        }
        return false;
    }

    fn findGapInSlice(self: *const SpaceAllocator, busy: []const Interval, start_addr: u64, end_addr: u64, length: u64, alignment: u64) ?u64 {
        if (start_addr + length > end_addr) return null;
        var cursor = alignUp(start_addr, alignment);
        // Binary search first busy interval with end > cursor.
        var lo: usize = 0;
        var hi: usize = busy.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (busy[mid].end <= cursor) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        var busy_idx = lo;
        while (cursor + length <= end_addr) {
            while (busy_idx < busy.len and busy[busy_idx].end <= cursor) : (busy_idx += 1) {}
            if (busy_idx < busy.len and busy[busy_idx].start < cursor + length) {
                cursor = alignUp(busy[busy_idx].end, alignment);
                continue;
            }
            if (self.overlapsSuperblock(cursor, length)) {
                cursor = alignUp(cursor + c.superblock_size, alignment);
                continue;
            }
            return cursor;
        }
        return null;
    }

    pub fn allocRange(self: *SpaceAllocator, required_type: u64, length: u64, align_in: u64) !u64 {
        return self.allocRangeWithProfile(required_type, null, length, align_in);
    }

    pub fn allocRangeWithProfile(self: *SpaceAllocator, required_type: u64, required_profile: ?u64, length: u64, align_in: u64) !u64 {
        const alignment = if (align_in == 0) @as(u64, self.fs.sb.sectorsize) else align_in;
        for (self.groups.items) |bg| {
            if (bg.ro_relocating) continue;
            if ((bg.item.flags & required_type) == 0) continue;
            if (required_profile) |rp| {
                if ((bg.item.flags & c.block_group_profile_mask) != rp) continue;
            }
            if (bg.item.length - bg.item.used < length) continue;

            const bg_start = bg.item.start;
            const bg_end = bg.item.start + bg.item.length;
            const hint = if (bg.alloc_hint >= bg_start and bg.alloc_hint < bg_end) bg.alloc_hint else bg_start;

            // Zero-allocation fast path when no intervals are pinned in this BG.
            const has_pins = bg.pinned.items.len > 0 or bg.pinned_awaiting_sync.items.len > 0;
            const found: ?u64 = if (!has_pins) blk: {
                if (self.findGapInSlice(bg.allocated.items, hint, bg_end, length, alignment)) |addr| break :blk addr;
                if (hint > bg_start) break :blk self.findGapInSlice(bg.allocated.items, bg_start, bg_end, length, alignment);
                break :blk null;
            } else blk: {
                const busy1 = try unionIntervals(self.allocator, bg.allocated.items, bg.pinned.items);
                defer self.allocator.free(busy1);
                const busy = if (bg.pinned_awaiting_sync.items.len > 0)
                    try unionIntervals(self.allocator, busy1, bg.pinned_awaiting_sync.items)
                else
                    null;
                defer if (busy) |b| self.allocator.free(b);
                const eff_busy = busy orelse busy1;
                if (self.findGapInSlice(eff_busy, hint, bg_end, length, alignment)) |addr| break :blk addr;
                if (hint > bg_start) break :blk self.findGapInSlice(eff_busy, bg_start, bg_end, length, alignment);
                break :blk null;
            };

            if (found) |cursor| {
                try insertInterval(self.allocator, &bg.allocated, .{ .start = cursor, .end = cursor + length });
                bg.item.used += length;
                bg.alloc_hint = cursor + length;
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

    /// Marks an existing logical range (e.g. replayed from a dirty log tree) as allocated in its block group.
    pub fn reserveRange(self: *SpaceAllocator, addr: u64, length: u64) !void {
        if (length == 0) return;
        const bg = self.findBg(addr) orelse return fs_mod.FsError.CorruptFilesystem;
        var before: u64 = 0;
        for (bg.allocated.items) |iv| before += iv.end - iv.start;
        try insertInterval(self.allocator, &bg.allocated, .{ .start = addr, .end = addr + length });
        var after: u64 = 0;
        for (bg.allocated.items) |iv| after += iv.end - iv.start;
        if (after > before) {
            bg.item.used += after - before;
            bg.dirty = true;
        }
    }

    /// Pins a range until the current transaction commits (prevents allocating over log tree blocks during replay).
    pub fn pinRange(self: *SpaceAllocator, addr: u64, length: u64) !void {
        if (length == 0) return;
        const bg = self.findBg(addr) orelse return;
        try insertInterval(self.allocator, &bg.pinned, .{ .start = addr, .end = addr + length });
    }
};
