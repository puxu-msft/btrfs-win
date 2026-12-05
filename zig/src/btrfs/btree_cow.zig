const std = @import("std");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const tx_mod = @import("tx.zig");

/// Copy-on-Write B-tree mutation handle scoped to a single transaction.
/// Maintains exact Btrfs invariants: COW on prior-gen nodes, in-place mutation on current-gen
/// nodes, leaf/internal splits, sibling merges, and single-child root collapse.
pub const CowTree = struct {
    tx: *tx_mod.Tx,
    owner: u64,
    root: u64,
    level: u8,
    bytes_used: u64,
    dirty: bool = false,

    pub fn maxLeafPayload(self: *const CowTree) usize {
        return @as(usize, self.tx.fs.sb.nodesize) - c.header_size;
    }

    pub fn maxKeyPtrs(self: *const CowTree) usize {
        return (@as(usize, self.tx.fs.sb.nodesize) - c.header_size) / c.key_ptr_size;
    }

    fn leafBytes(items: []const btree.LeafItem) usize {
        var n: usize = 0;
        for (items) |it| n += c.item_size + it.data.len;
        return n;
    }

    pub fn readNode(self: *CowTree, bytenr: u64) !*btree.TreeNode {
        if (self.tx.dirty_nodes.get(bytenr)) |n| return n;
        return self.tx.fs.readNode(bytenr);
    }

    fn cowNode(self: *CowTree, bytenr: u64) !*btree.TreeNode {
        const orig = try self.readNode(bytenr);
        if (orig.header.generation == self.tx.gen) {
            try self.tx.dirty_nodes.put(self.tx.allocator, bytenr, orig);
            self.dirty = true;
            return orig;
        }

        const new_bytenr = try self.tx.allocTreeBlock(self.owner);
        const cloned = try orig.clone(self.tx.allocator);
        errdefer {
            cloned.deinit(self.tx.allocator);
            self.tx.allocator.destroy(cloned);
        }
        cloned.header.bytenr = new_bytenr;
        cloned.header.generation = self.tx.gen;
        cloned.header.owner = self.owner;
        cloned.header.flags = c.header_flag_written | c.header_backref_rev1;
        cloned.header.fsid = self.tx.fs.sb.effectiveMetadataUuid();
        cloned.header.chunk_tree_uuid = self.tx.fs.chunk_tree_uuid;

        try self.tx.dirty_nodes.put(self.tx.allocator, new_bytenr, cloned);
        try self.tx.queueTreeAlloc(new_bytenr, self.owner, cloned.header.level, cloned.firstKey());
        try self.tx.queueTreeFree(bytenr, self.owner, orig.header.level, orig.header.generation);
        self.dirty = true;
        return cloned;
    }

    fn allocNewNode(self: *CowTree, level: u8) !*btree.TreeNode {
        const bytenr = try self.tx.allocTreeBlock(self.owner);
        const node = try self.tx.allocator.create(btree.TreeNode);
        errdefer self.tx.allocator.destroy(node);
        node.* = .{
            .header = .{
                .fsid = self.tx.fs.sb.effectiveMetadataUuid(),
                .bytenr = bytenr,
                .flags = c.header_flag_written | c.header_backref_rev1,
                .chunk_tree_uuid = self.tx.fs.chunk_tree_uuid,
                .generation = self.tx.gen,
                .owner = self.owner,
                .level = level,
            },
        };
        try self.tx.dirty_nodes.put(self.tx.allocator, bytenr, node);
        self.bytes_used += self.tx.fs.sb.nodesize;
        self.dirty = true;
        return node;
    }

    fn freeNode(self: *CowTree, node: *btree.TreeNode) !void {
        const bytenr = node.header.bytenr;
        const level = node.header.level;
        const orig_gen = node.header.generation;
        if (self.tx.dirty_nodes.fetchRemove(bytenr)) |kv| {
            kv.value.deinit(self.tx.allocator);
            self.tx.allocator.destroy(kv.value);
        }
        try self.tx.queueTreeFree(bytenr, self.owner, level, orig_gen);
        const node_size: u64 = self.tx.fs.sb.nodesize;
        if (self.bytes_used >= node_size) self.bytes_used -= node_size;
        self.dirty = true;
    }

    pub fn get(self: *CowTree, target: ondisk.DiskKey) !?btree.LeafItem {
        var cur = self.root;
        while (true) {
            const node = try self.readNode(cur);
            if (node.header.level == 0) {
                const idx = btree.lowerBoundItems(node.items.items, target);
                if (idx < node.items.items.len and node.items.items[idx].key.eql(target)) {
                    return node.items.items[idx];
                }
                return null;
            }
            if (node.key_ptrs.items.len == 0) return null;
            const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, target);
            if (ub == 0) return null;
            cur = node.key_ptrs.items[ub - 1].blockptr;
        }
    }

    pub fn searchLower(self: *CowTree, target: ondisk.DiskKey) !?btree.LeafItem {
        return self.searchLowerNode(self.root, target);
    }

    fn searchLowerNode(self: *CowTree, bytenr: u64, target: ondisk.DiskKey) anyerror!?btree.LeafItem {
        const node = try self.readNode(bytenr);
        if (node.header.level == 0) {
            const ub = btree.upperBoundItems(node.items.items, target);
            if (ub == 0) return null;
            return node.items.items[ub - 1];
        }
        if (node.key_ptrs.items.len == 0) return null;
        const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, target);
        if (ub == 0) return null;
        var i: usize = ub;
        while (i > 0) {
            i -= 1;
            if (try self.searchLowerNode(node.key_ptrs.items[i].blockptr, target)) |it| return it;
        }
        return null;
    }

    pub fn scanRange(
        self: *CowTree,
        min_key: ondisk.DiskKey,
        max_key: ondisk.DiskKey,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), btree.LeafItem) anyerror!void,
    ) anyerror!void {
        self.scanRangeNode(self.root, min_key, max_key, ctx, callback) catch |err| {
            if (err == fs_mod.ScanError.StopScan) return;
            return err;
        };
    }

    fn scanRangeNode(
        self: *CowTree,
        bytenr: u64,
        min_key: ondisk.DiskKey,
        max_key: ondisk.DiskKey,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), btree.LeafItem) anyerror!void,
    ) anyerror!void {
        const node = try self.readNode(bytenr);
        if (node.header.level == 0) {
            const start = btree.lowerBoundItems(node.items.items, min_key);
            for (node.items.items[start..]) |item| {
                if (item.key.order(max_key) == .gt) return fs_mod.ScanError.StopScan;
                try callback(ctx, item);
            }
            return;
        }
        if (node.key_ptrs.items.len == 0) return;
        const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, min_key);
        const start: usize = if (ub > 0) ub - 1 else 0;
        for (node.key_ptrs.items[start..]) |kp| {
            if (kp.key.order(max_key) == .gt) return fs_mod.ScanError.StopScan;
            try self.scanRangeNode(kp.blockptr, min_key, max_key, ctx, callback);
        }
    }

    pub fn put(self: *CowTree, key: ondisk.DiskKey, data: []const u8) !void {
        if (c.item_size + data.len > self.maxLeafPayload()) return btree.TreeError.NodeOverflow;

        const res = try self.putRec(self.root, key, data);
        if (res.right) |right_sib| {
            const new_root = try self.allocNewNode(res.left.header.level + 1);
            try new_root.key_ptrs.appendSlice(self.tx.allocator, &.{
                .{ .key = res.left.firstKey(), .blockptr = res.left.header.bytenr, .generation = res.left.header.generation },
                .{ .key = right_sib.firstKey(), .blockptr = right_sib.header.bytenr, .generation = right_sib.header.generation },
            });
            try self.tx.queueTreeAlloc(new_root.header.bytenr, self.owner, new_root.header.level, new_root.firstKey());
            self.root = new_root.header.bytenr;
            self.level = new_root.header.level;
        } else {
            self.root = res.left.header.bytenr;
            self.level = res.left.header.level;
        }
    }

    const PutResult = struct {
        left: *btree.TreeNode,
        right: ?*btree.TreeNode,
    };

    fn putRec(self: *CowTree, bytenr: u64, key: ondisk.DiskKey, data: []const u8) anyerror!PutResult {
        const node = try self.cowNode(bytenr);
        if (node.header.level == 0) {
            const owned_data: []u8 = if (data.len > 0) try self.tx.allocator.dupe(u8, data) else &.{};
            const idx = btree.lowerBoundItems(node.items.items, key);
            if (idx < node.items.items.len and node.items.items[idx].key.eql(key)) {
                if (node.items.items[idx].data.len > 0) self.tx.allocator.free(node.items.items[idx].data);
                node.items.items[idx].data = owned_data;
            } else {
                node.items.insert(self.tx.allocator, idx, .{ .key = key, .data = owned_data }) catch |err| {
                    if (owned_data.len > 0) self.tx.allocator.free(owned_data);
                    return err;
                };
            }

            if (leafBytes(node.items.items) <= self.maxLeafPayload()) {
                return .{ .left = node, .right = null };
            }

            const split_idx = chooseLeafSplit(node.items.items, self.maxLeafPayload());
            const sib = try self.allocNewNode(0);
            try sib.items.appendSlice(self.tx.allocator, node.items.items[split_idx..]);
            node.items.shrinkRetainingCapacity(split_idx);
            try self.tx.queueTreeAlloc(sib.header.bytenr, self.owner, 0, sib.firstKey());
            return .{ .left = node, .right = sib };
        }

        const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, key);
        const idx: usize = if (ub > 0) ub - 1 else 0;

        const child_res = try self.putRec(node.key_ptrs.items[idx].blockptr, key, data);
        node.key_ptrs.items[idx] = .{
            .key = child_res.left.firstKey(),
            .blockptr = child_res.left.header.bytenr,
            .generation = child_res.left.header.generation,
        };

        if (child_res.right) |child_right| {
            const kp: ondisk.KeyPtr = .{
                .key = child_right.firstKey(),
                .blockptr = child_right.header.bytenr,
                .generation = child_right.header.generation,
            };
            try node.key_ptrs.insert(self.tx.allocator, idx + 1, kp);
            if (node.key_ptrs.items.len > self.maxKeyPtrs()) {
                const mid = node.key_ptrs.items.len / 2;
                const sib = try self.allocNewNode(node.header.level);
                try sib.key_ptrs.appendSlice(self.tx.allocator, node.key_ptrs.items[mid..]);
                node.key_ptrs.shrinkRetainingCapacity(mid);
                try self.tx.queueTreeAlloc(sib.header.bytenr, self.owner, sib.header.level, sib.firstKey());
                return .{ .left = node, .right = sib };
            }
        }
        return .{ .left = node, .right = null };
    }

    fn chooseLeafSplit(items: []const btree.LeafItem, max_bytes: usize) usize {
        const total = leafBytes(items);
        const target = total / 2;
        var left_bytes: usize = 0;
        var best: usize = 1;
        var best_dist: usize = total + 1;
        for (1..items.len) |i| {
            left_bytes += c.item_size + items[i - 1].data.len;
            const right_bytes = total - left_bytes;
            if (left_bytes <= max_bytes and right_bytes <= max_bytes) {
                const dist = if (left_bytes >= target) left_bytes - target else target - left_bytes;
                if (dist < best_dist) {
                    best_dist = dist;
                    best = i;
                }
            }
        }
        return best;
    }

    pub fn delete(self: *CowTree, key: ondisk.DiskKey) !bool {
        const res = try self.deleteRec(self.root, key);
        if (!res.deleted) return false;

        var root_node = res.node;
        while (root_node.header.level > 0 and root_node.key_ptrs.items.len == 1) {
            const child_bytenr = root_node.key_ptrs.items[0].blockptr;
            const child_node = try self.readNode(child_bytenr);
            try self.freeNode(root_node);
            root_node = child_node;
        }
        self.root = root_node.header.bytenr;
        self.level = root_node.header.level;
        return true;
    }

    const DeleteResult = struct {
        node: *btree.TreeNode,
        deleted: bool,
    };

    fn deleteRec(self: *CowTree, bytenr: u64, key: ondisk.DiskKey) anyerror!DeleteResult {
        const orig = try self.readNode(bytenr);
        if (orig.header.level == 0) {
            const idx = btree.lowerBoundItems(orig.items.items, key);
            if (idx >= orig.items.items.len or !orig.items.items[idx].key.eql(key)) {
                return .{ .node = orig, .deleted = false };
            }
            const node = try self.cowNode(bytenr);
            var removed = node.items.orderedRemove(idx);
            removed.deinit(self.tx.allocator);
            return .{ .node = node, .deleted = true };
        }

        if (orig.key_ptrs.items.len == 0) return .{ .node = orig, .deleted = false };
        const ub = btree.upperBoundKeyPtrs(orig.key_ptrs.items, key);
        if (ub == 0) return .{ .node = orig, .deleted = false };
        const idx = ub - 1;

        const child_res = try self.deleteRec(orig.key_ptrs.items[idx].blockptr, key);
        if (!child_res.deleted) return .{ .node = orig, .deleted = false };

        const node = try self.cowNode(bytenr);
        const child = child_res.node;
        const child_empty = (child.header.level == 0 and child.items.items.len == 0) or
            (child.header.level > 0 and child.key_ptrs.items.len == 0);
        if (child_empty) {
            try self.freeNode(child);
            _ = node.key_ptrs.orderedRemove(idx);
            return .{ .node = node, .deleted = true };
        }

        node.key_ptrs.items[idx] = .{
            .key = child.firstKey(),
            .blockptr = child.header.bytenr,
            .generation = child.header.generation,
        };
        try self.tryMergeSiblings(node, idx);
        return .{ .node = node, .deleted = true };
    }

    fn tryMergeSiblings(self: *CowTree, parent: *btree.TreeNode, idx: usize) !void {
        if (parent.key_ptrs.items.len < 2) return;
        const child = try self.readNode(parent.key_ptrs.items[idx].blockptr);

        if (child.header.level == 0) {
            const max_b = self.maxLeafPayload();
            const child_b = leafBytes(child.items.items);
            if (child_b > max_b / 4) return;

            if (idx > 0) {
                const left_sib = try self.readNode(parent.key_ptrs.items[idx - 1].blockptr);
                if (leafBytes(left_sib.items.items) + child_b <= (max_b * 3) / 4) {
                    const left_w = try self.cowNode(left_sib.header.bytenr);
                    for (child.items.items) |it| {
                        try left_w.items.append(self.tx.allocator, try it.clone(self.tx.allocator));
                    }
                    try self.freeNode(child);
                    parent.key_ptrs.items[idx - 1] = .{
                        .key = left_w.firstKey(),
                        .blockptr = left_w.header.bytenr,
                        .generation = left_w.header.generation,
                    };
                    _ = parent.key_ptrs.orderedRemove(idx);
                    return;
                }
            }
            if (idx + 1 < parent.key_ptrs.items.len) {
                const right_sib = try self.readNode(parent.key_ptrs.items[idx + 1].blockptr);
                if (child_b + leafBytes(right_sib.items.items) <= (max_b * 3) / 4) {
                    const child_w = try self.cowNode(child.header.bytenr);
                    for (right_sib.items.items) |it| {
                        try child_w.items.append(self.tx.allocator, try it.clone(self.tx.allocator));
                    }
                    try self.freeNode(right_sib);
                    parent.key_ptrs.items[idx] = .{
                        .key = child_w.firstKey(),
                        .blockptr = child_w.header.bytenr,
                        .generation = child_w.header.generation,
                    };
                    _ = parent.key_ptrs.orderedRemove(idx + 1);
                    return;
                }
            }
            return;
        }

        const max_p = self.maxKeyPtrs();
        if (child.key_ptrs.items.len > max_p / 4) return;
        if (idx > 0) {
            const left_sib = try self.readNode(parent.key_ptrs.items[idx - 1].blockptr);
            if (left_sib.key_ptrs.items.len + child.key_ptrs.items.len <= (max_p * 3) / 4) {
                const left_w = try self.cowNode(left_sib.header.bytenr);
                try left_w.key_ptrs.appendSlice(self.tx.allocator, child.key_ptrs.items);
                try self.freeNode(child);
                parent.key_ptrs.items[idx - 1] = .{
                    .key = left_w.firstKey(),
                    .blockptr = left_w.header.bytenr,
                    .generation = left_w.header.generation,
                };
                _ = parent.key_ptrs.orderedRemove(idx);
            }
        }
    }
};
