const std = @import("std");
const blockdev = @import("../blockdev.zig");
const btrfs = @import("../btrfs/btrfs.zig");
const DirStamp = btrfs.fs.DirStamp;
const WinFspMetrics = btrfs.metrics.WinFspMetrics;

/// Bounded LRU directory case-folding index cache for WinFsp case-insensitive path resolution.
/// Eliminates O(M^2) full-directory scans during bulk small-file creation and lookup while guaranteeing
/// strict consistency via incremental mutation sync and per-directory `DirStamp` validation.
/// Supports case-colliding names (`Foo` and `foo` coexisting in the same Btrfs directory).
pub const DirCaseCache = struct {
    pub const default_max_dirs: usize = 1024;
    pub const default_max_total_entries: usize = 262_144;

    pub const DirKey = struct {
        subvol_id: u64,
        dir_ino: u64,
    };

    const CaseBucket = struct {
        primary: []u8,
        collisions: std.ArrayList([]u8) = .empty,

        fn deinit(self: *CaseBucket, allocator: std.mem.Allocator) void {
            allocator.free(self.primary);
            for (self.collisions.items) |s| allocator.free(s);
            self.collisions.deinit(allocator);
        }

        fn match(self: *const CaseBucket, requested: []const u8) []const u8 {
            if (self.collisions.items.len == 0 or std.mem.eql(u8, self.primary, requested)) {
                return self.primary;
            }
            for (self.collisions.items) |cand| {
                if (std.mem.eql(u8, cand, requested)) return cand;
            }
            return self.primary;
        }
    };

    const DirEntry = struct {
        key: DirKey,
        stamp: DirStamp,
        case_sensitive: bool = false,
        map: std.StringHashMapUnmanaged(CaseBucket) = .empty, // ASCII-lowered key -> CaseBucket
        entry_count: usize = 0,
        prev: ?*DirEntry = null,
        next: ?*DirEntry = null,

        fn deinit(self: *DirEntry, allocator: std.mem.Allocator) void {
            var it = self.map.iterator();
            while (it.next()) |e| {
                allocator.free(e.key_ptr.*);
                e.value_ptr.deinit(allocator);
            }
            self.map.deinit(allocator);
        }
    };

    allocator: std.mem.Allocator,
    lock: blockdev.RwLock = .{},
    dirs: std.AutoHashMapUnmanaged(DirKey, *DirEntry) = .empty,
    metrics: ?*WinFspMetrics = null,
    max_dirs: usize,
    max_total_entries: usize,
    head: ?*DirEntry = null,
    tail: ?*DirEntry = null,
    total_entries: usize = 0,

    pub fn init(allocator: std.mem.Allocator, wf_metrics: ?*WinFspMetrics, max_dirs: usize, max_total_entries: usize) DirCaseCache {
        return .{
            .allocator = allocator,
            .metrics = wf_metrics,
            .max_dirs = @max(@as(usize, 1), max_dirs),
            .max_total_entries = @max(@as(usize, 1), max_total_entries),
        };
    }

    pub fn deinit(self: *DirCaseCache) void {
        self.clear();
        self.dirs.deinit(self.allocator);
    }

    pub fn cachedDirCount(self: *DirCaseCache) usize {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.dirs.count();
    }

    pub fn totalEntryCount(self: *DirCaseCache) usize {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.total_entries;
    }

    fn allocLowerAscii(allocator: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]u8 {
        const out = try allocator.alloc(u8, s.len);
        btrfs.simd_bytes.lowerAscii(s, out);
        return out;
    }

    fn lowerIntoBuf(s: []const u8, buf: []u8) []const u8 {
        const n = @min(s.len, buf.len);
        btrfs.simd_bytes.lowerAscii(s[0..n], buf[0..n]);
        return buf[0..n];
    }

    /// Looks up `requested_name` case-insensitively inside `(subvol_id, dir_ino)` validated by `current_stamp`.
    /// On cache miss, invokes `scan_fn(scan_ctx)` OUTSIDE `self.lock` to populate the directory index.
    /// Returns a newly allocated exact name slice if found, or `null` if absent.
    pub fn lookupOrLoad(
        self: *DirCaseCache,
        out_alloc: std.mem.Allocator,
        subvol_id: u64,
        dir_ino: u64,
        current_stamp: DirStamp,
        requested_name: []const u8,
        scan_ctx: anytype,
        comptime scan_fn: fn (@TypeOf(scan_ctx), std.mem.Allocator) anyerror![][]u8,
    ) !?[]u8 {
        const DummyCs = struct {
            fn load(_: @TypeOf(scan_ctx)) bool {
                return false;
            }
        };
        return self.lookupOrLoadWithCaseFlag(out_alloc, subvol_id, dir_ino, current_stamp, requested_name, scan_ctx, DummyCs.load, scan_fn);
    }

    pub fn lookupOrLoadWithCaseFlag(
        self: *DirCaseCache,
        out_alloc: std.mem.Allocator,
        subvol_id: u64,
        dir_ino: u64,
        current_stamp: DirStamp,
        requested_name: []const u8,
        scan_ctx: anytype,
        comptime load_cs_fn: fn (@TypeOf(scan_ctx)) bool,
        comptime scan_fn: fn (@TypeOf(scan_ctx), std.mem.Allocator) anyerror![][]u8,
    ) !?[]u8 {
        const key: DirKey = .{ .subvol_id = subvol_id, .dir_ino = dir_ino };
        var stack_lower: [512]u8 = undefined;
        const heap_lower: ?[]u8 = if (requested_name.len > stack_lower.len)
            try self.allocator.alloc(u8, requested_name.len)
        else
            null;
        defer if (heap_lower) |hl| self.allocator.free(hl);
        const lower_req = if (heap_lower) |hl| blk: {
            btrfs.simd_bytes.lowerAscii(requested_name, hl);
            break :blk hl;
        } else lowerIntoBuf(requested_name, &stack_lower);

        {
            self.lock.lockExclusive();
            defer self.lock.unlockExclusive();
            if (self.dirs.get(key)) |existing| {
                if (existing.stamp.eql(current_stamp)) {
                    self.moveToHeadLocked(existing);
                    if (self.metrics) |m| _ = m.case_cache_hits.fetchAdd(1, .monotonic);
                    if (existing.case_sensitive) return null;
                    if (existing.map.getPtr(lower_req)) |bucket| {
                        return try out_alloc.dupe(u8, bucket.match(requested_name));
                    }
                    return null;
                }
                // Stamp changed externally: evict stale entry.
                self.removeEntryLocked(existing);
                self.publishEntryMetricLocked();
            }
        }

        if (self.metrics) |m| {
            _ = m.case_cache_misses.fetchAdd(1, .monotonic);
        }

        if (load_cs_fn(scan_ctx)) {
            const new_entry = try self.allocator.create(DirEntry);
            new_entry.* = .{
                .key = key,
                .stamp = current_stamp,
                .case_sensitive = true,
                .entry_count = 0,
            };
            self.lock.lockExclusive();
            defer self.lock.unlockExclusive();
            if (self.dirs.get(key)) |race_entry| {
                if (race_entry.stamp.eql(current_stamp) or
                    (race_entry.stamp.inode_gen == current_stamp.inode_gen and race_entry.stamp.sequence > current_stamp.sequence))
                {
                    self.moveToHeadLocked(race_entry);
                    self.allocator.destroy(new_entry);
                    return null;
                }
                self.removeEntryLocked(race_entry);
            }
            self.dirs.put(self.allocator, key, new_entry) catch {
                self.allocator.destroy(new_entry);
                return null;
            };
            self.addToHeadLocked(new_entry);
            self.evictIfOverBudgetLocked(new_entry);
            self.publishEntryMetricLocked();
            return null;
        }

        if (self.metrics) |m| {
            _ = m.case_cache_dir_scans.fetchAdd(1, .monotonic);
        }

        // Perform B-tree directory scan and map construction completely OUTSIDE `self.lock`!
        const names = try scan_fn(scan_ctx, self.allocator);
        defer {
            for (names) |n| self.allocator.free(n);
            self.allocator.free(names);
        }

        var map: std.StringHashMapUnmanaged(CaseBucket) = .empty;
        var map_transferred = false;
        errdefer if (!map_transferred) {
            var it = map.iterator();
            while (it.next()) |e| {
                self.allocator.free(e.key_ptr.*);
                e.value_ptr.deinit(self.allocator);
            }
            map.deinit(self.allocator);
        };
        if (names.len > 0) {
            try map.ensureTotalCapacity(self.allocator, @intCast(@max(names.len, 8)));
        }

        var entry_count: usize = 0;
        for (names) |name| {
            if (try addNameToMap(self.allocator, &map, name)) {
                entry_count += 1;
            }
        }

        const matched_dup: ?[]u8 = if (map.getPtr(lower_req)) |bucket|
            try out_alloc.dupe(u8, bucket.match(requested_name))
        else
            null;
        errdefer if (matched_dup) |md| out_alloc.free(md);

        if (entry_count > self.max_total_entries) {
            // Directory alone exceeds total cache budget; return result without caching.
            var it = map.iterator();
            while (it.next()) |e| {
                self.allocator.free(e.key_ptr.*);
                e.value_ptr.deinit(self.allocator);
            }
            map.deinit(self.allocator);
            return matched_dup;
        }

        const new_entry = try self.allocator.create(DirEntry);
        new_entry.* = .{
            .key = key,
            .stamp = current_stamp,
            .case_sensitive = false,
            .map = map,
            .entry_count = entry_count,
        };
        map_transferred = true;

        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.dirs.get(key)) |race_entry| {
            if (race_entry.stamp.eql(current_stamp) or
                (race_entry.stamp.inode_gen == current_stamp.inode_gen and race_entry.stamp.sequence > current_stamp.sequence))
            {
                self.moveToHeadLocked(race_entry);
                new_entry.deinit(self.allocator);
                self.allocator.destroy(new_entry);
                return matched_dup;
            }
            self.removeEntryLocked(race_entry);
        }

        self.dirs.put(self.allocator, key, new_entry) catch {
            new_entry.deinit(self.allocator);
            self.allocator.destroy(new_entry);
            return matched_dup;
        };
        self.addToHeadLocked(new_entry);
        self.total_entries += entry_count;
        self.evictIfOverBudgetLocked(new_entry);
        self.publishEntryMetricLocked();
        return matched_dup;
    }

    pub fn onEntryAdded(self: *DirCaseCache, subvol_id: u64, dir_ino: u64, new_stamp: DirStamp, exact_name: []const u8) void {
        if (exact_name.len == 0) return;
        const key: DirKey = .{ .subvol_id = subvol_id, .dir_ino = dir_ino };
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        const entry = self.dirs.get(key) orelse return;
        if (entry.case_sensitive) {
            entry.stamp = new_stamp;
            self.moveToHeadLocked(entry);
            return;
        }
        if (addNameToMap(self.allocator, &entry.map, exact_name) catch {
            self.removeEntryLocked(entry);
            self.publishEntryMetricLocked();
            return;
        }) {
            entry.entry_count += 1;
            self.total_entries += 1;
        }
        entry.stamp = new_stamp;
        self.moveToHeadLocked(entry);
        if (entry.entry_count > self.max_total_entries) {
            self.removeEntryLocked(entry);
        } else {
            self.evictIfOverBudgetLocked(entry);
        }
        self.publishEntryMetricLocked();
    }

    pub fn onEntryRemoved(self: *DirCaseCache, subvol_id: u64, dir_ino: u64, new_stamp: DirStamp, exact_name: []const u8) void {
        if (exact_name.len == 0) return;
        const key: DirKey = .{ .subvol_id = subvol_id, .dir_ino = dir_ino };
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        const entry = self.dirs.get(key) orelse return;
        if (entry.case_sensitive) {
            entry.stamp = new_stamp;
            self.moveToHeadLocked(entry);
            return;
        }
        if (removeNameFromMap(self.allocator, &entry.map, exact_name)) {
            entry.entry_count -|= 1;
            self.total_entries -|= 1;
        }
        entry.stamp = new_stamp;
        self.moveToHeadLocked(entry);
        self.publishEntryMetricLocked();
    }

    pub fn onEntryRenamedSameDir(
        self: *DirCaseCache,
        subvol_id: u64,
        dir_ino: u64,
        new_stamp: DirStamp,
        old_name: []const u8,
        new_name: []const u8,
    ) void {
        const key: DirKey = .{ .subvol_id = subvol_id, .dir_ino = dir_ino };
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        const entry = self.dirs.get(key) orelse return;
        if (entry.case_sensitive) {
            entry.stamp = new_stamp;
            self.moveToHeadLocked(entry);
            return;
        }
        if (old_name.len > 0 and removeNameFromMap(self.allocator, &entry.map, old_name)) {
            entry.entry_count -|= 1;
            self.total_entries -|= 1;
        }
        if (new_name.len > 0) {
            if (addNameToMap(self.allocator, &entry.map, new_name) catch {
                self.removeEntryLocked(entry);
                self.publishEntryMetricLocked();
                return;
            }) {
                entry.entry_count += 1;
                self.total_entries += 1;
            }
        }
        entry.stamp = new_stamp;
        self.moveToHeadLocked(entry);
        if (entry.entry_count > self.max_total_entries) {
            self.removeEntryLocked(entry);
        } else {
            self.evictIfOverBudgetLocked(entry);
        }
        self.publishEntryMetricLocked();
    }

    pub fn invalidateDir(self: *DirCaseCache, subvol_id: u64, dir_ino: u64) void {
        const key: DirKey = .{ .subvol_id = subvol_id, .dir_ino = dir_ino };
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.dirs.get(key)) |entry| {
            self.removeEntryLocked(entry);
            self.publishEntryMetricLocked();
        }
    }

    pub fn clear(self: *DirCaseCache) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        var it = self.dirs.valueIterator();
        while (it.next()) |ep| {
            ep.*.deinit(self.allocator);
            self.allocator.destroy(ep.*);
        }
        self.dirs.clearRetainingCapacity();
        self.head = null;
        self.tail = null;
        self.total_entries = 0;
        self.publishEntryMetricLocked();
    }

    fn publishEntryMetricLocked(self: *const DirCaseCache) void {
        if (self.metrics) |m| {
            m.case_cache_entries.store(self.total_entries, .monotonic);
        }
    }

    fn addNameToMap(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(CaseBucket), exact_name: []const u8) std.mem.Allocator.Error!bool {
        const lower_key = try allocLowerAscii(allocator, exact_name);
        if (map.getPtr(lower_key)) |bucket| {
            allocator.free(lower_key);
            if (std.mem.eql(u8, bucket.primary, exact_name)) return false;
            for (bucket.collisions.items) |c| {
                if (std.mem.eql(u8, c, exact_name)) return false;
            }
            const dup = try allocator.dupe(u8, exact_name);
            errdefer allocator.free(dup);
            try bucket.collisions.append(allocator, dup);
            return true;
        }
        errdefer allocator.free(lower_key);
        const primary_dup = try allocator.dupe(u8, exact_name);
        errdefer allocator.free(primary_dup);
        try map.put(allocator, lower_key, .{ .primary = primary_dup });
        return true;
    }

    fn removeNameFromMap(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(CaseBucket), exact_name: []const u8) bool {
        var stack_lower: [512]u8 = undefined;
        const heap_lower: ?[]u8 = if (exact_name.len > stack_lower.len)
            allocator.alloc(u8, exact_name.len) catch return false
        else
            null;
        defer if (heap_lower) |hl| allocator.free(hl);
        const lower_key = if (heap_lower) |hl| blk: {
            btrfs.simd_bytes.lowerAscii(exact_name, hl);
            break :blk hl;
        } else lowerIntoBuf(exact_name, &stack_lower);

        const bucket = map.getPtr(lower_key) orelse return false;
        if (std.mem.eql(u8, bucket.primary, exact_name)) {
            if (bucket.collisions.items.len > 0) {
                allocator.free(bucket.primary);
                bucket.primary = bucket.collisions.orderedRemove(0);
                return true;
            }
            if (map.fetchRemove(lower_key)) |kv| {
                allocator.free(kv.key);
                var b = kv.value;
                b.deinit(allocator);
                return true;
            }
            return false;
        }
        for (bucket.collisions.items, 0..) |c, i| {
            if (std.mem.eql(u8, c, exact_name)) {
                allocator.free(c);
                _ = bucket.collisions.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    fn addToHeadLocked(self: *DirCaseCache, entry: *DirEntry) void {
        entry.prev = null;
        entry.next = self.head;
        if (self.head) |h| {
            h.prev = entry;
        } else {
            self.tail = entry;
        }
        self.head = entry;
    }

    fn moveToHeadLocked(self: *DirCaseCache, entry: *DirEntry) void {
        if (self.head == entry) return;
        self.unlinkLocked(entry);
        self.addToHeadLocked(entry);
    }

    fn unlinkLocked(self: *DirCaseCache, entry: *DirEntry) void {
        if (entry.prev) |p| {
            p.next = entry.next;
        } else {
            self.head = entry.next;
        }
        if (entry.next) |n| {
            n.prev = entry.prev;
        } else {
            self.tail = entry.prev;
        }
        entry.prev = null;
        entry.next = null;
    }

    fn removeEntryLocked(self: *DirCaseCache, entry: *DirEntry) void {
        _ = self.dirs.remove(entry.key);
        self.unlinkLocked(entry);
        self.total_entries -|= entry.entry_count;
        entry.deinit(self.allocator);
        self.allocator.destroy(entry);
    }

    fn evictIfOverBudgetLocked(self: *DirCaseCache, protect: ?*DirEntry) void {
        while ((self.dirs.count() > self.max_dirs or self.total_entries > self.max_total_entries) and self.tail != null) {
            var victim = self.tail.?;
            if (victim == protect) {
                victim = victim.prev orelse break;
            }
            self.removeEntryLocked(victim);
        }
    }
};

test "DirCaseCache collision buckets (Foo/foo), DirStamp invalidation, incremental sync, and LRU eviction" {
    const alloc = std.testing.allocator;
    var wf_metrics: WinFspMetrics = .{};
    var cache = DirCaseCache.init(alloc, &wf_metrics, 2, 10);
    defer cache.deinit();

    const Scanner = struct {
        names: []const []const u8,
        calls: *usize,
        fn scan(ctx: @This(), a: std.mem.Allocator) anyerror![][]u8 {
            ctx.calls.* += 1;
            var out = try a.alloc([]u8, ctx.names.len);
            for (ctx.names, 0..) |n, i| out[i] = try a.dupe(u8, n);
            return out;
        }
    };

    var scans: usize = 0;
    const stamp1: DirStamp = .{ .inode_gen = 1, .sequence = 10, .size = 100, .mtime_sec = 50, .mtime_nsec = 0 };
    const scanner1: Scanner = .{ .names = &.{ "Foo", "foo", "Bar.txt" }, .calls = &scans };

    // Miss loads directory and handles Foo/foo collision exact preference!
    const m1 = (try cache.lookupOrLoad(alloc, 5, 256, stamp1, "foo", scanner1, Scanner.scan)).?;
    defer alloc.free(m1);
    try std.testing.expectEqualStrings("foo", m1);
    try std.testing.expectEqual(@as(usize, 1), scans);

    const m2 = (try cache.lookupOrLoad(alloc, 5, 256, stamp1, "Foo", scanner1, Scanner.scan)).?;
    defer alloc.free(m2);
    try std.testing.expectEqualStrings("Foo", m2);
    try std.testing.expectEqual(@as(usize, 1), scans); // cache hit!

    const m3 = (try cache.lookupOrLoad(alloc, 5, 256, stamp1, "BAR.TXT", scanner1, Scanner.scan)).?;
    defer alloc.free(m3);
    try std.testing.expectEqualStrings("Bar.txt", m3);
    try std.testing.expectEqual(@as(u64, 2), wf_metrics.case_cache_hits.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), wf_metrics.case_cache_misses.load(.monotonic));

    // Incremental add + remove updates stamp & entries without re-scanning!
    const stamp2: DirStamp = .{ .inode_gen = 1, .sequence = 11, .size = 120, .mtime_sec = 51, .mtime_nsec = 0 };
    cache.onEntryAdded(5, 256, stamp2, "NewFile.BIN");
    const m4 = (try cache.lookupOrLoad(alloc, 5, 256, stamp2, "newfile.bin", scanner1, Scanner.scan)).?;
    defer alloc.free(m4);
    try std.testing.expectEqualStrings("NewFile.BIN", m4);
    try std.testing.expectEqual(@as(usize, 1), scans);

    const stamp3: DirStamp = .{ .inode_gen = 1, .sequence = 12, .size = 100, .mtime_sec = 52, .mtime_nsec = 0 };
    cache.onEntryRemoved(5, 256, stamp3, "Foo");
    const m5 = (try cache.lookupOrLoad(alloc, 5, 256, stamp3, "FOO", scanner1, Scanner.scan)).?;
    defer alloc.free(m5);
    try std.testing.expectEqualStrings("foo", m5); // promoted collision!

    // External DirStamp change invalidates stale entry and forces rescan.
    const stamp_ext: DirStamp = .{ .inode_gen = 1, .sequence = 99, .size = 100, .mtime_sec = 99, .mtime_nsec = 0 };
    const m6 = (try cache.lookupOrLoad(alloc, 5, 256, stamp_ext, "Foo", scanner1, Scanner.scan)).?;
    defer alloc.free(m6);
    try std.testing.expectEqualStrings("Foo", m6);
    try std.testing.expectEqual(@as(usize, 2), scans);

    // LRU dir budget = 2: inserting dir 257 and 258 evicts LRU dir!
    _ = try cache.lookupOrLoad(alloc, 5, 257, stamp1, "x", scanner1, Scanner.scan);
    _ = try cache.lookupOrLoad(alloc, 5, 258, stamp1, "x", scanner1, Scanner.scan);
    try std.testing.expectEqual(@as(usize, 2), cache.cachedDirCount());
}
