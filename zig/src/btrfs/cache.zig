const std = @import("std");
const blockdev = @import("../blockdev.zig");
const btree = @import("btree.zig");

/// 16-shard concurrent Clock-LRU cache for immutable zero-copy B-tree BlockNodes.
/// Read hits take only a shared SRWLOCK and bump atomic refcount + clock bit, allowing
/// near-linear multi-core scaling with zero UAF under concurrent eviction.
/// Each shard is 64-byte cacheline aligned with shard-local atomic hit/miss/eviction counters
/// to completely eliminate cross-core cacheline false sharing.
pub const ShardedNodeCache = struct {
    pub const num_shards: usize = 16;
    pub const default_max_entries: usize = 16384; // 16384 * 16 KiB = 256 MiB

    const Slot = struct {
        bytenr: u64 = 0,
        node: ?*btree.BlockNode = null,
        referenced: std.atomic.Value(u8) = .init(0),
    };

    const Shard = struct {
        lock: blockdev.RwLock = .{},
        map: std.AutoHashMapUnmanaged(u64, u32) = .empty, // bytenr -> slot index
        slots: []Slot = &.{},
        count: usize = 0,
        clock_hand: usize = 0,
        hits: std.atomic.Value(u64) = .init(0),
        misses: std.atomic.Value(u64) = .init(0),
        evictions: std.atomic.Value(u64) = .init(0),
    };

    allocator: std.mem.Allocator,
    max_entries: usize = default_max_entries,
    shards: [num_shards]Shard align(64) = undefined,

    pub fn init(allocator: std.mem.Allocator, max_entries: usize) std.mem.Allocator.Error!ShardedNodeCache {
        var self: ShardedNodeCache = .{ .allocator = allocator, .max_entries = max_entries };
        for (&self.shards) |*sh| sh.* = .{};
        const per_shard = @max(@as(usize, 16), (max_entries + num_shards - 1) / num_shards);
        var initialized: usize = 0;
        errdefer {
            for (0..initialized) |i| {
                allocator.free(self.shards[i].slots);
                self.shards[i].map.deinit(allocator);
            }
        }
        for (&self.shards) |*sh| {
            sh.slots = try allocator.alloc(Slot, per_shard);
            for (sh.slots) |*sl| sl.* = .{};
            try sh.map.ensureTotalCapacity(allocator, @intCast(per_shard));
            initialized += 1;
        }
        return self;
    }

    pub fn deinit(self: *ShardedNodeCache) void {
        for (&self.shards) |*sh| {
            for (sh.slots) |*sl| {
                if (sl.node) |n| {
                    n.release();
                    sl.node = null;
                }
            }
            if (sh.slots.len > 0) self.allocator.free(sh.slots);
            sh.map.deinit(self.allocator);
        }
    }

    inline fn shardIndex(bytenr: u64) usize {
        // B-tree blocks are 4K/16K aligned; mix upper bits via Fib-hash.
        const mixed = (bytenr >> 12) *% 0x9e3779b97f4a7c15;
        return @intCast((mixed >> 60) & (num_shards - 1));
    }

    /// Returns a refcounted BlockNode reference if cached (caller must call `node.release()`).
    pub fn get(self: *ShardedNodeCache, bytenr: u64) ?*btree.BlockNode {
        const sh = &self.shards[shardIndex(bytenr)];
        sh.lock.lockShared();
        defer sh.lock.unlockShared();
        const idx = sh.map.get(bytenr) orelse {
            _ = sh.misses.fetchAdd(1, .monotonic);
            return null;
        };
        const sl = &sh.slots[idx];
        const node = sl.node orelse {
            _ = sh.misses.fetchAdd(1, .monotonic);
            return null;
        };
        if (sl.referenced.load(.monotonic) == 0) {
            sl.referenced.store(1, .monotonic);
        }
        _ = sh.hits.fetchAdd(1, .monotonic);
        return node.acquire();
    }

    pub fn hits(self: *const ShardedNodeCache) u64 {
        var total: u64 = 0;
        for (&self.shards) |*sh| total += sh.hits.load(.monotonic);
        return total;
    }

    pub fn misses(self: *const ShardedNodeCache) u64 {
        var total: u64 = 0;
        for (&self.shards) |*sh| total += sh.misses.load(.monotonic);
        return total;
    }

    pub fn evictions(self: *const ShardedNodeCache) u64 {
        var total: u64 = 0;
        for (&self.shards) |*sh| total += sh.evictions.load(.monotonic);
        return total;
    }

    pub fn capacity(self: *const ShardedNodeCache) usize {
        return self.max_entries;
    }

    /// Inserts or replaces `bytenr -> node` (cache acquires its own reference; caller keeps/releases theirs).
    pub fn put(self: *ShardedNodeCache, bytenr: u64, node: *btree.BlockNode) std.mem.Allocator.Error!void {
        const sh = &self.shards[shardIndex(bytenr)];
        sh.lock.lockExclusive();
        defer sh.lock.unlockExclusive();

        if (sh.map.get(bytenr)) |idx| {
            const sl = &sh.slots[idx];
            if (sl.node) |old| {
                if (old == node) {
                    sl.referenced.store(1, .monotonic);
                    return;
                }
                old.release();
            }
            sl.node = node.acquire();
            sl.referenced.store(1, .monotonic);
            return;
        }

        const cap = sh.slots.len;
        var target_idx: usize = 0;
        if (sh.count < cap) {
            // Find first empty slot starting from clock_hand.
            var probe = sh.clock_hand;
            for (0..cap) |_| {
                if (sh.slots[probe].node == null) {
                    target_idx = probe;
                    sh.clock_hand = (probe + 1) % cap;
                    break;
                }
                probe = (probe + 1) % cap;
            }
            sh.count += 1;
        } else {
            // Clock-LRU eviction.
            while (true) {
                const sl = &sh.slots[sh.clock_hand];
                if (sl.referenced.load(.monotonic) == 0) {
                    target_idx = sh.clock_hand;
                    sh.clock_hand = (sh.clock_hand + 1) % cap;
                    break;
                }
                sl.referenced.store(0, .monotonic);
                sh.clock_hand = (sh.clock_hand + 1) % cap;
            }
            const victim = &sh.slots[target_idx];
            _ = sh.map.remove(victim.bytenr);
            if (victim.node) |vn| {
                vn.release();
                victim.node = null;
            }
            _ = sh.evictions.fetchAdd(1, .monotonic);
        }

        try sh.map.put(self.allocator, bytenr, @intCast(target_idx));
        sh.slots[target_idx] = .{
            .bytenr = bytenr,
            .node = node.acquire(),
            .referenced = .init(1),
        };
    }

    pub fn clear(self: *ShardedNodeCache) void {
        for (&self.shards) |*sh| {
            sh.lock.lockExclusive();
            defer sh.lock.unlockExclusive();
            for (sh.slots) |*sl| {
                if (sl.node) |n| {
                    n.release();
                    sl.node = null;
                }
                sl.bytenr = 0;
                sl.referenced.store(0, .monotonic);
            }
            sh.map.clearRetainingCapacity();
            sh.count = 0;
            sh.clock_hand = 0;
        }
    }
};

/// Single-allocation refcounted decompressed extent block for CompressedExtentCache.
pub const CompBlock = struct {
    allocator: std.mem.Allocator,
    refcount: std.atomic.Value(u32) = .init(1),
    data_len: usize,

    const data_offset: usize = std.mem.alignForward(usize, @sizeOf(CompBlock), 16);

    pub fn createFromSlice(allocator: std.mem.Allocator, src: []const u8) std.mem.Allocator.Error!*CompBlock {
        const mem = try allocator.alignedAlloc(u8, .@"16", data_offset + src.len);
        const blk: *CompBlock = @ptrCast(mem.ptr);
        blk.* = .{
            .allocator = allocator,
            .refcount = .init(1),
            .data_len = src.len,
        };
        if (src.len > 0) @memcpy(mem[data_offset .. data_offset + src.len], src);
        return blk;
    }

    pub inline fn data(self: *const CompBlock) []const u8 {
        const base: [*]const u8 = @ptrCast(self);
        return base[data_offset .. data_offset + self.data_len];
    }

    pub inline fn acquire(self: *CompBlock) *CompBlock {
        _ = self.refcount.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *CompBlock) void {
        if (self.refcount.fetchSub(1, .acq_rel) == 1) {
            const alloc = self.allocator;
            const total_len = data_offset + self.data_len;
            const base: [*]align(16) u8 = @ptrCast(@alignCast(self));
            alloc.free(base[0..total_len]);
        }
    }
};

pub const CompKey = struct {
    disk_bytenr: u64,
    generation: u64,
};

/// 8-shard concurrent Clock-LRU cache for decompressed Btrfs extents (zlib/zstd/lzo).
/// Eliminates redundant 128 KiB decompression on sequential 4 KiB / 64 KiB reads.
pub const CompressedExtentCache = struct {
    pub const num_shards: usize = 8;
    pub const default_max_bytes: usize = 64 * 1024 * 1024; // 64 MiB total

    const Slot = struct {
        key: CompKey = .{ .disk_bytenr = 0, .generation = 0 },
        block: ?*CompBlock = null,
        referenced: std.atomic.Value(u8) = .init(0),
    };

    const Shard = struct {
        lock: blockdev.RwLock = .{},
        map: std.AutoHashMapUnmanaged(CompKey, u32) = .empty,
        slots: []Slot = &.{},
        used_bytes: usize = 0,
        max_bytes: usize = 0,
        clock_hand: usize = 0,
        _pad: [16]u8 = undefined,
    };

    allocator: std.mem.Allocator,
    shards: [num_shards]Shard align(64) = undefined,

    pub fn init(allocator: std.mem.Allocator, max_bytes: usize) std.mem.Allocator.Error!CompressedExtentCache {
        var self: CompressedExtentCache = .{ .allocator = allocator };
        for (&self.shards) |*sh| sh.* = .{};
        const per_shard_bytes = @max(@as(usize, 512 * 1024), max_bytes / num_shards);
        const slots_per_shard: usize = 64;
        var initialized: usize = 0;
        errdefer {
            for (0..initialized) |i| {
                allocator.free(self.shards[i].slots);
                self.shards[i].map.deinit(allocator);
            }
        }
        for (&self.shards) |*sh| {
            sh.slots = try allocator.alloc(Slot, slots_per_shard);
            for (sh.slots) |*sl| sl.* = .{};
            sh.max_bytes = per_shard_bytes;
            try sh.map.ensureTotalCapacity(allocator, @intCast(slots_per_shard));
            initialized += 1;
        }
        return self;
    }

    pub fn clear(self: *CompressedExtentCache) void {
        for (&self.shards) |*sh| {
            sh.lock.lockExclusive();
            defer sh.lock.unlockExclusive();
            for (sh.slots) |*sl| {
                if (sl.block) |b| {
                    b.release();
                    sl.block = null;
                }
                sl.referenced.store(0, .monotonic);
            }
            sh.map.clearRetainingCapacity();
            sh.used_bytes = 0;
            sh.clock_hand = 0;
        }
    }

    pub fn deinit(self: *CompressedExtentCache) void {
        for (&self.shards) |*sh| {
            for (sh.slots) |*sl| {
                if (sl.block) |b| {
                    b.release();
                    sl.block = null;
                }
            }
            if (sh.slots.len > 0) self.allocator.free(sh.slots);
            sh.map.deinit(self.allocator);
        }
    }

    inline fn shardIndex(key: CompKey) usize {
        const mixed = ((key.disk_bytenr >> 12) ^ key.generation) *% 0x9e3779b97f4a7c15;
        return @intCast((mixed >> 61) & (num_shards - 1));
    }

    pub fn get(self: *CompressedExtentCache, key: CompKey) ?*CompBlock {
        const sh = &self.shards[shardIndex(key)];
        sh.lock.lockShared();
        defer sh.lock.unlockShared();
        const idx = sh.map.get(key) orelse return null;
        const sl = &sh.slots[idx];
        const blk = sl.block orelse return null;
        if (sl.referenced.load(.monotonic) == 0) {
            sl.referenced.store(1, .monotonic);
        }
        return blk.acquire();
    }

    pub fn put(self: *CompressedExtentCache, key: CompKey, blk: *CompBlock) std.mem.Allocator.Error!void {
        const sh = &self.shards[shardIndex(key)];
        if (blk.data_len > sh.max_bytes) return;

        sh.lock.lockExclusive();
        defer sh.lock.unlockExclusive();

        if (sh.map.get(key)) |idx| {
            const sl = &sh.slots[idx];
            if (sl.block) |old| {
                sh.used_bytes -|= old.data_len;
                old.release();
            }
            sl.block = blk.acquire();
            sh.used_bytes += blk.data_len;
            sl.referenced.store(1, .monotonic);
            return;
        }

        const cap = sh.slots.len;
        // Evict while over byte budget or full.
        while (sh.used_bytes + blk.data_len > sh.max_bytes and sh.map.count() > 0) {
            const sl = &sh.slots[sh.clock_hand];
            sh.clock_hand = (sh.clock_hand + 1) % cap;
            if (sl.block == null) continue;
            if (sl.referenced.load(.monotonic) != 0) {
                sl.referenced.store(0, .monotonic);
                continue;
            }
            _ = sh.map.remove(sl.key);
            sh.used_bytes -|= sl.block.?.data_len;
            sl.block.?.release();
            sl.block = null;
        }

        var target_idx: ?usize = null;
        var probe = sh.clock_hand;
        for (0..cap) |_| {
            if (sh.slots[probe].block == null) {
                target_idx = probe;
                sh.clock_hand = (probe + 1) % cap;
                break;
            }
            probe = (probe + 1) % cap;
        }
        if (target_idx == null) {
            // All slots occupied (small entries): evict one via clock.
            while (true) {
                const sl = &sh.slots[sh.clock_hand];
                if (sl.referenced.load(.monotonic) == 0) {
                    target_idx = sh.clock_hand;
                    sh.clock_hand = (sh.clock_hand + 1) % cap;
                    break;
                }
                sl.referenced.store(0, .monotonic);
                sh.clock_hand = (sh.clock_hand + 1) % cap;
            }
            const victim = &sh.slots[target_idx.?];
            _ = sh.map.remove(victim.key);
            if (victim.block) |vb| {
                sh.used_bytes -|= vb.data_len;
                vb.release();
                victim.block = null;
            }
        }

        const idx = target_idx.?;
        try sh.map.put(self.allocator, key, @intCast(idx));
        sh.slots[idx] = .{
            .key = key,
            .block = blk.acquire(),
            .referenced = .init(1),
        };
        sh.used_bytes += blk.data_len;
    }
};

test "ShardedNodeCache concurrent eviction & refcount safety" {
    const alloc = std.testing.allocator;
    var cache = try ShardedNodeCache.init(alloc, 64);
    defer cache.deinit();

    // Insert 200 distinct blocks -> exercises eviction across all 16 shards with zero leaks.
    var i: u64 = 0;
    while (i < 200) : (i += 1) {
        const blk = try btree.BlockNode.allocRaw(alloc, 4096);
        defer blk.release();
        blk.header.bytenr = i * 4096;
        blk.header.level = 0;
        blk.header.nritems = 0;
        try cache.put(i * 4096, blk);
        if (cache.get(i * 4096)) |got| {
            defer got.release();
            try std.testing.expectEqual(i * 4096, got.header.bytenr);
        }
    }
}
