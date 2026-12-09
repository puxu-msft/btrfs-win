const std = @import("std");
const btree = @import("btree.zig");

/// 64-shard Copy-on-Write map for staged B-tree nodes with atomic refcounted immutable shard slices.
/// Updating `t` touched nodes copies only the `t` affected shards rather than cloning the entire map
/// (eliminating O(K^2) batch staging overhead) while allowing lock-free O(1) shard + binary-search reads.
pub const StagedNodeMap = struct {
    pub const shard_count: usize = 64;
    pub const shard_mask: usize = shard_count - 1;

    pub const Entry = struct {
        key: u64,
        node: *btree.BlockNode,
    };

    const ShardBuf = struct {
        allocator: std.mem.Allocator,
        refcount: std.atomic.Value(u32) = .init(1),
        entries: []Entry,

        fn create(allocator: std.mem.Allocator, entries: []Entry) std.mem.Allocator.Error!*ShardBuf {
            const sb = try allocator.create(ShardBuf);
            sb.* = .{
                .allocator = allocator,
                .refcount = .init(1),
                .entries = entries,
            };
            return sb;
        }

        inline fn acquire(self: *ShardBuf) *ShardBuf {
            _ = self.refcount.fetchAdd(1, .monotonic);
            return self;
        }

        fn release(self: *ShardBuf) void {
            if (self.refcount.fetchSub(1, .acq_rel) == 1) {
                for (self.entries) |e| e.node.release();
                self.allocator.free(self.entries);
                self.allocator.destroy(self);
            }
        }
    };

    shards: [shard_count]?*ShardBuf = @splat(null),

    pub fn empty() StagedNodeMap {
        return .{};
    }

    pub fn deinit(self: *StagedNodeMap) void {
        for (&self.shards) |*slot| {
            if (slot.*) |sb| {
                sb.release();
                slot.* = null;
            }
        }
    }

    pub fn cloneRef(self: *const StagedNodeMap) StagedNodeMap {
        var copy: StagedNodeMap = .{};
        for (self.shards, 0..) |slot, i| {
            if (slot) |sb| copy.shards[i] = sb.acquire();
        }
        return copy;
    }

    inline fn shardIndex(logical: u64) usize {
        const h = (logical >> 12) *% 11400714819323198485;
        return @intCast((h >> 58) & shard_mask);
    }

    /// Lock-free O(1) shard + binary-search lookup. Caller must release the returned BlockNode.
    pub fn get(self: *const StagedNodeMap, logical: u64) ?*btree.BlockNode {
        const sb = self.shards[shardIndex(logical)] orelse return null;
        const entries = sb.entries;
        var lo: usize = 0;
        var hi: usize = entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const k = entries[mid].key;
            if (k == logical) return entries[mid].node.acquire();
            if (k < logical) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return null;
    }

    pub fn count(self: *const StagedNodeMap) usize {
        var total: usize = 0;
        for (self.shards) |slot| {
            if (slot) |sb| total += sb.entries.len;
        }
        return total;
    }

    /// Produces a new StagedNodeMap sharing all untouched shards by refcount and rebuilding ONLY
    /// shards containing `puts` or `removes`. Caller retains ownership of `self`.
    pub fn withUpdates(
        self: *const StagedNodeMap,
        allocator: std.mem.Allocator,
        puts: []const Entry,
        removes: []const u64,
    ) std.mem.Allocator.Error!StagedNodeMap {
        if (puts.len == 0 and removes.len == 0) return self.cloneRef();

        var dirty_mask: u64 = 0;
        for (puts) |p| dirty_mask |= @as(u64, 1) << @intCast(shardIndex(p.key));
        for (removes) |r| dirty_mask |= @as(u64, 1) << @intCast(shardIndex(r));

        var next: StagedNodeMap = .{};
        errdefer next.deinit();

        for (0..shard_count) |s_idx| {
            const bit = @as(u64, 1) << @intCast(s_idx);
            if ((dirty_mask & bit) == 0) {
                if (self.shards[s_idx]) |sb| next.shards[s_idx] = sb.acquire();
                continue;
            }

            var updated: std.ArrayList(Entry) = .empty;
            errdefer {
                for (updated.items) |e| e.node.release();
                updated.deinit(allocator);
            }

            if (self.shards[s_idx]) |old_sb| {
                for (old_sb.entries) |old_e| {
                    var drop = false;
                    for (removes) |r| {
                        if (r == old_e.key) {
                            drop = true;
                            break;
                        }
                    }
                    if (!drop) {
                        for (puts) |p| {
                            if (p.key == old_e.key) {
                                drop = true;
                                break;
                            }
                        }
                    }
                    if (!drop) {
                        try updated.append(allocator, .{ .key = old_e.key, .node = old_e.node.acquire() });
                    }
                }
            }

            for (puts) |p| {
                if (shardIndex(p.key) != s_idx) continue;
                // Deduplicate if same key appears multiple times in `puts` (last wins).
                var replaced = false;
                for (updated.items) |*e| {
                    if (e.key == p.key) {
                        e.node.release();
                        e.node = p.node.acquire();
                        replaced = true;
                        break;
                    }
                }
                if (!replaced) {
                    try updated.append(allocator, .{ .key = p.key, .node = p.node.acquire() });
                }
            }

            if (updated.items.len > 0) {
                std.mem.sort(Entry, updated.items, {}, struct {
                    fn lt(_: void, a: Entry, b: Entry) bool {
                        return a.key < b.key;
                    }
                }.lt);
                const owned = try updated.toOwnedSlice(allocator);
                errdefer {
                    for (owned) |e| e.node.release();
                    allocator.free(owned);
                }
                next.shards[s_idx] = try ShardBuf.create(allocator, owned);
            } else {
                updated.deinit(allocator);
            }
        }

        return next;
    }
};

test "StagedNodeMap COW shard sharing, updates, removals, and zero leaks" {
    const alloc = std.testing.allocator;
    var m0 = StagedNodeMap.empty();
    defer m0.deinit();

    const n1 = try btree.BlockNode.allocRaw(alloc, 4096);
    defer n1.release();
    n1.header.bytenr = 0x10000;
    const n2 = try btree.BlockNode.allocRaw(alloc, 4096);
    defer n2.release();
    n2.header.bytenr = 0x20000;
    const n2_v2 = try btree.BlockNode.allocRaw(alloc, 4096);
    defer n2_v2.release();
    n2_v2.header.bytenr = 0x20000;
    n2_v2.header.generation = 99;

    var m1 = try m0.withUpdates(alloc, &.{
        .{ .key = 0x10000, .node = n1 },
        .{ .key = 0x20000, .node = n2 },
    }, &.{});
    defer m1.deinit();
    try std.testing.expectEqual(@as(usize, 2), m1.count());

    // Update 0x20000 and remove 0x10000 -> m1 remains unchanged, m2 sees new state.
    var m2 = try m1.withUpdates(alloc, &.{.{ .key = 0x20000, .node = n2_v2 }}, &.{0x10000});
    defer m2.deinit();
    try std.testing.expectEqual(@as(usize, 2), m1.count());
    try std.testing.expectEqual(@as(usize, 1), m2.count());

    try std.testing.expect(m2.get(0x10000) == null);
    const got2 = m2.get(0x20000).?;
    defer got2.release();
    try std.testing.expectEqual(@as(u64, 99), got2.header.generation);

    const got1_old = m1.get(0x10000).?;
    defer got1_old.release();
    try std.testing.expectEqual(@as(u64, 0x10000), got1_old.header.bytenr);
}
