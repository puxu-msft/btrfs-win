const std = @import("std");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const tx_mod = @import("tx.zig");

/// Zero-copy read hit from a CowTree (may borrow from an in-tx dirty TreeNode or a refcounted cached BlockNode).
pub const CowHit = struct {
    key: ondisk.DiskKey,
    data: []const u8,
    blk: ?*btree.BlockNode = null,

    pub fn deinit(self: CowHit) void {
        if (self.blk) |b| b.release();
    }
};

/// Copy-on-Write B-tree mutation handle scoped to a single transaction.
/// Unmodified blocks are read zero-copy straight from cached BlockNodes; modified blocks are
/// materialized in the transaction's ArenaAllocator for O(1) bulk cleanup.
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

    const NodeView = union(enum) {
        mutable: *btree.TreeNode,
        immutable: *btree.BlockNode,

        fn release(self: NodeView) void {
            switch (self) {
                .mutable => {},
                .immutable => |b| b.release(),
            }
        }

        fn level(self: NodeView) u8 {
            return switch (self) {
                .mutable => |n| n.header.level,
                .immutable => |b| b.header.level,
            };
        }

        fn generation(self: NodeView) u64 {
            return switch (self) {
                .mutable => |n| n.header.generation,
                .immutable => |b| b.header.generation,
            };
        }

        fn bytenr(self: NodeView) u64 {
            return switch (self) {
                .mutable => |n| n.header.bytenr,
                .immutable => |b| b.header.bytenr,
            };
        }

        fn itemCount(self: NodeView) usize {
            return switch (self) {
                .mutable => |n| if (n.header.level == 0) n.items.items.len else n.key_ptrs.items.len,
                .immutable => |b| b.header.nritems,
            };
        }

        fn leafBytesTotal(self: NodeView) usize {
            return switch (self) {
                .mutable => |n| leafBytes(n.items.items),
                .immutable => |b| blk: {
                    var total: usize = 0;
                    for (0..b.header.nritems) |i| {
                        total += c.item_size + b.leafItem(i).data.len;
                    }
                    break :blk total;
                },
            };
        }
    };

    fn readNodeView(self: *CowTree, bytenr: u64) !NodeView {
        return self.readNodeViewExpected(bytenr, .{});
    }

    fn readNodeViewExpected(self: *CowTree, bytenr: u64, exp: btree.NodeExpectation) !NodeView {
        if (self.tx.dirty_nodes.get(bytenr)) |n| {
            if (n.header.level >= c.max_level) return btree.TreeError.CorruptTreeBlock;
            if (exp.level) |el| {
                if (n.header.level != el) return btree.TreeError.CorruptTreeBlock;
            }
            return .{ .mutable = n };
        }
        const blk = try self.tx.fs.readNodeExpected(bytenr, exp);
        return .{ .immutable = blk };
    }

    fn isSubvolTree(owner: u64) bool {
        return owner == c.fs_tree_objectid or (owner >= c.first_free_objectid and owner <= c.last_free_objectid);
    }

    /// Returns true iff every B-tree block along the path from `self.root` down to the leaf containing `key`
    /// is owned by `self.owner` and has `EXTENT_TREE` refcount == 1 (so no parent/child/sibling snapshot
    /// shares any ancestor node or leaf containing the extent).
    pub fn isKeyPathUnshared(self: *CowTree, key: ondisk.DiskKey) !bool {
        if (self.root == 0) return false;
        var cur = self.root;
        var exp: btree.NodeExpectation = .{ .level = self.level };
        var depth: u8 = 0;
        while (depth < c.max_level) : (depth += 1) {
            const view = try self.readNodeViewExpected(cur, exp);
            defer view.release();
            switch (view) {
                .mutable => |n| {
                    if (n.header.owner != self.owner) return false;
                    if (n.header.level == 0) return true;
                    if (n.key_ptrs.items.len == 0) return false;
                    var idx: usize = 0;
                    for (n.key_ptrs.items, 0..) |kp, i| {
                        if (kp.key.order(key) != .gt) idx = i else break;
                    }
                    const kp = n.key_ptrs.items[idx];
                    cur = kp.blockptr;
                    exp = .{ .level = n.header.level - 1, .gen = kp.generation, .first_key = kp.key };
                },
                .immutable => |blk| {
                    if (blk.header.owner != self.owner) return false;
                    const ref_info = try self.tx.queryBlockRefInfo(blk.header.bytenr);
                    if (ref_info.refs != 1 or ref_info.full_backref) return false;
                    if (blk.header.level == 0) return true;
                    if (blk.header.nritems == 0) return false;
                    const ub = blk.upperBoundKeyPtrs(key);
                    const idx: usize = if (ub > 0) ub - 1 else 0;
                    const kp = blk.keyPtr(idx);
                    cur = kp.blockptr;
                    exp = .{ .level = blk.header.level - 1, .gen = kp.generation, .first_key = kp.key };
                },
            }
        }
        return false;
    }

    /// Updates child tree-block or leaf data-extent backrefs when COWing a shared/foreign/full-backref node
    /// (exact Linux `fs/btrfs/ctree.c:update_ref_for_cow` 4-subcase invariant).
    fn updateRefsForSharedCow(self: *CowTree, blk: *const btree.BlockNode, ref_info: tx_mod.BlockRefInfo) !void {
        const old_bytenr = blk.header.bytenr;
        const old_owner = blk.header.owner;
        const level = blk.header.level;
        const refs = ref_info.refs;
        const full_br = ref_info.full_backref;

        if (refs <= 1 and !full_br and old_owner == self.owner) {
            // Subcase A: exclusive unshared block already owned by self.owner -> no child/extent ref updates needed.
            return;
        }

        if (refs > 1 and !full_br and old_owner == self.owner) {
            // Subcase B: shared block originally owned by self.owner -> convert old block to FULL_BACKREF so
            // `cloned` inherits existing TREE_BLOCK_REF/EXTENT_DATA_REF(self.owner) while old block holds SHARED refs.
            try self.tx.queueTreeSetFullBackref(old_bytenr);
            if (level > 0) {
                for (0..blk.header.nritems) |i| {
                    const kp = blk.keyPtr(i);
                    try self.tx.queueSharedBlockRefAdd(kp.blockptr, old_bytenr, level - 1);
                }
            } else {
                for (0..blk.header.nritems) |i| {
                    const it = blk.leafItem(i);
                    if (it.key.key_type != c.extent_data_key) continue;
                    const fe = try ondisk.FileExtent.parse(it.key.offset, it.data);
                    if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                        try self.tx.queueSharedDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, old_bytenr);
                    }
                }
            }
            return;
        }

        if (refs > 1) {
            // Subcase C: shared block with full_backref or foreign owner -> add self.owner refs to all children/extents;
            // old block remains alive so its own refs stay intact.
            if (level > 0) {
                for (0..blk.header.nritems) |i| {
                    const kp = blk.keyPtr(i);
                    try self.tx.queueTreeRefAdd(kp.blockptr, self.owner, level - 1);
                }
            } else {
                for (0..blk.header.nritems) |i| {
                    const it = blk.leafItem(i);
                    if (it.key.key_type != c.extent_data_key) continue;
                    const fe = try ondisk.FileExtent.parse(it.key.offset, it.data);
                    if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                        try self.tx.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, self.owner, it.key.objectid, fe.file_offset -% fe.offset);
                    }
                }
            }
            return;
        }

        // Subcase D: unshared block (refs == 1) with full_backref or foreign owner -> transfer child/extent refs
        // from old block (SHARED or old_owner) to self.owner BEFORE old block is freed!
        if (level > 0) {
            for (0..blk.header.nritems) |i| {
                const kp = blk.keyPtr(i);
                try self.tx.queueTreeRefAdd(kp.blockptr, self.owner, level - 1);
                if (full_br) {
                    try self.tx.queueSharedBlockRefFree(kp.blockptr, old_bytenr, level - 1, kp.generation);
                } else {
                    try self.tx.queueTreeFree(kp.blockptr, old_owner, level - 1, kp.generation);
                }
            }
        } else {
            for (0..blk.header.nritems) |i| {
                const it = blk.leafItem(i);
                if (it.key.key_type != c.extent_data_key) continue;
                const fe = try ondisk.FileExtent.parse(it.key.offset, it.data);
                if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                    const orig_off = fe.file_offset -% fe.offset;
                    try self.tx.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, self.owner, it.key.objectid, orig_off);
                    if (full_br) {
                        try self.tx.queueSharedDataRefFree(fe.disk_bytenr, fe.disk_num_bytes, old_bytenr);
                    } else {
                        try self.tx.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, old_owner, it.key.objectid, orig_off);
                    }
                }
            }
        }
    }

    /// Forces the root block of this tree to be COWed at `tx.gen` even if no leaf items changed.
    pub fn touchRoot(self: *CowTree) !void {
        const n = try self.cowNode(self.root);
        self.root = n.header.bytenr;
        self.level = n.header.level;
    }

    /// Relocates every tree block in this B-tree whose logical address falls within `[bg_start, bg_end)`
    /// by COWing the path to new blocks outside the relocating block group.
    pub fn relocateBlocksInRange(self: *CowTree, bg_start: u64, bg_end: u64) !usize {
        const res = try self.relocateRec(self.root, bg_start, bg_end);
        if (res.changed) {
            self.root = res.new_bytenr;
            self.dirty = true;
        }
        return res.moved_count;
    }

    const RelocRes = struct {
        changed: bool = false,
        new_bytenr: u64 = 0,
        new_gen: u64 = 0,
        moved_count: usize = 0,
    };

    fn relocateRec(self: *CowTree, bytenr: u64, bg_start: u64, bg_end: u64) anyerror!RelocRes {
        const self_in_bg = (bytenr >= bg_start and bytenr < bg_end);
        var cur_bytenr = bytenr;
        var cur_gen: u64 = 0;
        var changed = false;
        var moved: usize = 0;

        const view = try self.readNodeView(bytenr);
        const lvl = view.level();
        cur_gen = view.generation();

        if (lvl == 0) {
            view.release();
            if (!self_in_bg) return .{ .changed = false, .new_bytenr = bytenr, .new_gen = cur_gen, .moved_count = 0 };
            const n = try self.cowNode(bytenr);
            return .{ .changed = true, .new_bytenr = n.header.bytenr, .new_gen = n.header.generation, .moved_count = 1 };
        }

        // Snapshot child block pointers before releasing immutable view.
        var child_ptrs: std.ArrayList(u64) = .empty;
        switch (view) {
            .mutable => |m| {
                try child_ptrs.ensureTotalCapacity(self.tx.allocator, m.key_ptrs.items.len);
                for (m.key_ptrs.items) |kp| child_ptrs.appendAssumeCapacity(kp.blockptr);
            },
            .immutable => |b| {
                try child_ptrs.ensureTotalCapacity(self.tx.allocator, b.header.nritems);
                for (0..b.header.nritems) |i| child_ptrs.appendAssumeCapacity(b.keyPtr(i).blockptr);
            },
        }
        view.release();

        // First recursively relocate any children inside [bg_start, bg_end).
        var any_child_changed = false;
        const ChildUpdate = struct { idx: usize, new_bytenr: u64, new_gen: u64 };
        var updates: std.ArrayList(ChildUpdate) = .empty;

        for (child_ptrs.items, 0..) |cptr, idx| {
            const cres = try self.relocateRec(cptr, bg_start, bg_end);
            moved += cres.moved_count;
            if (cres.changed) {
                any_child_changed = true;
                try updates.append(self.tx.allocator, .{
                    .idx = idx,
                    .new_bytenr = cres.new_bytenr,
                    .new_gen = cres.new_gen,
                });
            }
        }

        if (self_in_bg or any_child_changed) {
            const node = try self.cowNode(bytenr);
            for (updates.items) |u| {
                node.key_ptrs.items[u.idx].blockptr = u.new_bytenr;
                node.key_ptrs.items[u.idx].generation = u.new_gen;
            }
            cur_bytenr = node.header.bytenr;
            cur_gen = node.header.generation;
            changed = true;
            if (self_in_bg) moved += 1;
        }

        return .{
            .changed = changed,
            .new_bytenr = cur_bytenr,
            .new_gen = cur_gen,
            .moved_count = moved,
        };
    }

    pub fn cowNode(self: *CowTree, bytenr: u64) !*btree.TreeNode {
        if (self.tx.dirty_nodes.get(bytenr)) |existing| {
            try self.tx.recordOpModifyDirtyNode(bytenr, existing);
            self.dirty = true;
            return existing;
        }

        const blk = try self.tx.fs.readNode(bytenr);
        defer blk.release();

        // Check snapshot sharing / full-backref status for subvolume trees before COWing.
        if (isSubvolTree(self.owner)) {
            const ref_info = try self.tx.queryBlockRefInfo(bytenr);
            try self.updateRefsForSharedCow(blk, ref_info);
        }

        const new_bytenr = try self.tx.allocTreeBlock(self.owner);
        const cloned = try blk.toMutable(self.tx.allocator);
        cloned.header.bytenr = new_bytenr;
        cloned.header.generation = self.tx.gen;
        cloned.header.owner = self.owner;
        cloned.header.flags = c.header_flag_written | c.header_backref_rev1;
        cloned.header.fsid = self.tx.fs.sb.effectiveMetadataUuid();
        cloned.header.chunk_tree_uuid = self.tx.fs.chunk_tree_uuid;

        try self.tx.dirty_nodes.put(self.tx.allocator, new_bytenr, cloned);
        try self.tx.recordOpAddDirtyNode(new_bytenr);
        try self.tx.queueTreeAlloc(new_bytenr, self.owner, cloned.header.level, cloned.firstKey());
        try self.tx.queueTreeFree(bytenr, self.owner, blk.header.level, blk.header.generation);
        self.dirty = true;
        return cloned;
    }

    fn allocNewNode(self: *CowTree, level: u8) !*btree.TreeNode {
        const bytenr = try self.tx.allocTreeBlock(self.owner);
        const node = try self.tx.allocator.create(btree.TreeNode);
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
        try self.tx.recordOpAddDirtyNode(bytenr);
        self.bytes_used += self.tx.fs.sb.nodesize;
        self.dirty = true;
        return node;
    }

    fn freeNodeView(self: *CowTree, view: NodeView) !void {
        const bytenr = view.bytenr();
        const level = view.level();
        const orig_gen = view.generation();
        if (self.tx.dirty_nodes.fetchRemove(bytenr)) |kv| {
            try self.tx.recordOpRemoveDirtyNode(bytenr, kv.value);
        }
        try self.tx.queueTreeFree(bytenr, self.owner, level, orig_gen);
        const node_size: u64 = self.tx.fs.sb.nodesize;
        if (self.bytes_used >= node_size) self.bytes_used -= node_size;
        self.dirty = true;
    }

    pub fn get(self: *CowTree, target: ondisk.DiskKey) !?CowHit {
        var cur = self.root;
        while (true) {
            const view = try self.readNodeView(cur);
            switch (view) {
                .mutable => |node| {
                    if (node.header.level == 0) {
                        const idx = btree.lowerBoundItems(node.items.items, target);
                        if (idx < node.items.items.len and node.items.items[idx].key.eql(target)) {
                            return .{ .key = node.items.items[idx].key, .data = node.items.items[idx].data, .blk = null };
                        }
                        return null;
                    }
                    if (node.key_ptrs.items.len == 0) return null;
                    const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, target);
                    if (ub == 0) return null;
                    cur = node.key_ptrs.items[ub - 1].blockptr;
                },
                .immutable => |blk| {
                    if (blk.header.level == 0) {
                        const idx = blk.lowerBoundItems(target);
                        if (idx < blk.header.nritems) {
                            const it = blk.leafItem(idx);
                            if (it.key.eql(target)) {
                                // Transfer blk ownership into CowHit
                                return .{ .key = it.key, .data = it.data, .blk = blk };
                            }
                        }
                        blk.release();
                        return null;
                    }
                    defer blk.release();
                    if (blk.header.nritems == 0) return null;
                    const ub = blk.upperBoundKeyPtrs(target);
                    if (ub == 0) return null;
                    cur = blk.keyPtr(ub - 1).blockptr;
                },
            }
        }
    }

    pub fn searchLower(self: *CowTree, target: ondisk.DiskKey) !?CowHit {
        return self.searchLowerNode(self.root, target);
    }

    fn searchLowerNode(self: *CowTree, bytenr: u64, target: ondisk.DiskKey) anyerror!?CowHit {
        const view = try self.readNodeView(bytenr);
        switch (view) {
            .mutable => |node| {
                if (node.header.level == 0) {
                    const ub = btree.upperBoundItems(node.items.items, target);
                    if (ub == 0) return null;
                    const it = node.items.items[ub - 1];
                    return .{ .key = it.key, .data = it.data, .blk = null };
                }
                if (node.key_ptrs.items.len == 0) return null;
                const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, target);
                if (ub == 0) return null;
                var i: usize = ub;
                while (i > 0) {
                    i -= 1;
                    if (try self.searchLowerNode(node.key_ptrs.items[i].blockptr, target)) |hit| return hit;
                }
                return null;
            },
            .immutable => |blk| {
                if (blk.header.level == 0) {
                    const ub = blk.upperBoundItems(target);
                    if (ub == 0) {
                        blk.release();
                        return null;
                    }
                    const it = blk.leafItem(ub - 1);
                    return .{ .key = it.key, .data = it.data, .blk = blk };
                }
                defer blk.release();
                if (blk.header.nritems == 0) return null;
                const ub = blk.upperBoundKeyPtrs(target);
                if (ub == 0) return null;
                var i: usize = ub;
                while (i > 0) {
                    i -= 1;
                    if (try self.searchLowerNode(blk.keyPtr(i).blockptr, target)) |hit| return hit;
                }
                return null;
            },
        }
    }

    pub fn scanRange(
        self: *CowTree,
        min_key: ondisk.DiskKey,
        max_key: ondisk.DiskKey,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), btree.ConstLeafItem) anyerror!void,
    ) anyerror!void {
        self.scanRangeNode(self.root, .{ .level = self.level }, 0, min_key, max_key, ctx, callback) catch |err| {
            if (err == fs_mod.ScanError.StopScan) return;
            return err;
        };
    }

    fn scanRangeNode(
        self: *CowTree,
        bytenr: u64,
        exp: btree.NodeExpectation,
        depth: u8,
        min_key: ondisk.DiskKey,
        max_key: ondisk.DiskKey,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), btree.ConstLeafItem) anyerror!void,
    ) anyerror!void {
        if (depth >= c.max_level) return btree.TreeError.CorruptTreeBlock;
        const view = try self.readNodeViewExpected(bytenr, exp);
        defer view.release();
        switch (view) {
            .mutable => |node| {
                if (node.header.level == 0) {
                    const start = btree.lowerBoundItems(node.items.items, min_key);
                    for (node.items.items[start..]) |item| {
                        if (item.key.order(max_key) == .gt) return fs_mod.ScanError.StopScan;
                        try callback(ctx, .{ .key = item.key, .data = item.data });
                    }
                    return;
                }
                if (node.key_ptrs.items.len == 0) return;
                const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, min_key);
                const start: usize = if (ub > 0) ub - 1 else 0;
                for (node.key_ptrs.items[start..]) |kp| {
                    if (kp.key.order(max_key) == .gt) return fs_mod.ScanError.StopScan;
                    try self.scanRangeNode(kp.blockptr, .{
                        .level = node.header.level - 1,
                        .gen = kp.generation,
                        .first_key = kp.key,
                    }, depth + 1, min_key, max_key, ctx, callback);
                }
            },
            .immutable => |blk| {
                if (blk.header.level == 0) {
                    const start = blk.lowerBoundItems(min_key);
                    for (start..blk.header.nritems) |i| {
                        const it = blk.leafItem(i);
                        if (it.key.order(max_key) == .gt) return fs_mod.ScanError.StopScan;
                        try callback(ctx, it);
                    }
                    return;
                }
                if (blk.header.nritems == 0) return;
                const ub = blk.upperBoundKeyPtrs(min_key);
                const start: usize = if (ub > 0) ub - 1 else 0;
                for (start..blk.header.nritems) |i| {
                    const kp = blk.keyPtr(i);
                    if (kp.key.order(max_key) == .gt) return fs_mod.ScanError.StopScan;
                    try self.scanRangeNode(kp.blockptr, .{
                        .level = blk.header.level - 1,
                        .gen = kp.generation,
                        .first_key = kp.key,
                    }, depth + 1, min_key, max_key, ctx, callback);
                }
            },
        }
    }

    pub fn put(self: *CowTree, key: ondisk.DiskKey, data: []const u8) !void {
        if (c.item_size + data.len > self.maxLeafPayload()) return btree.TreeError.NodeOverflow;
        if (self.tx.fs.is_zoned and (self.owner == c.dev_tree_objectid or self.owner == c.chunk_tree_objectid)) {
            try self.tx.ensureZonedTreeHeadroom(self.owner);
        }

        const res = try self.putRec(self.root, self.level, 0, key, data);
        if (res.right_count > 0) {
            if (res.left.header.level + 1 >= c.max_level) return btree.TreeError.CorruptTreeBlock;
            const new_root = try self.allocNewNode(res.left.header.level + 1);
            try new_root.key_ptrs.append(self.tx.allocator, .{
                .key = res.left.firstKey(),
                .blockptr = res.left.header.bytenr,
                .generation = res.left.header.generation,
            });
            for (res.rights[0..res.right_count]) |right_sib| {
                try new_root.key_ptrs.append(self.tx.allocator, .{
                    .key = right_sib.firstKey(),
                    .blockptr = right_sib.header.bytenr,
                    .generation = right_sib.header.generation,
                });
            }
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
        rights: [2]*btree.TreeNode = undefined,
        right_count: usize = 0,
    };

    fn putRec(self: *CowTree, bytenr: u64, expected_level: u8, depth: u8, key: ondisk.DiskKey, data: []const u8) anyerror!PutResult {
        if (depth >= c.max_level) return btree.TreeError.CorruptTreeBlock;
        const node = try self.cowNode(bytenr);
        if (node.header.level != expected_level) return btree.TreeError.CorruptTreeBlock;
        if (node.header.level == 0) {
            const owned_data: []u8 = if (data.len > 0) try self.tx.allocator.dupe(u8, data) else &.{};
            const idx = btree.lowerBoundItems(node.items.items, key);
            if (idx < node.items.items.len and node.items.items[idx].key.eql(key)) {
                node.items.items[idx].data = owned_data;
            } else {
                try node.items.insert(self.tx.allocator, idx, .{ .key = key, .data = owned_data });
            }

            const max_b = self.maxLeafPayload();
            if (leafBytes(node.items.items) <= max_b) {
                return .{ .left = node };
            }

            if (chooseLeafSplit(node.items.items, max_b)) |split_idx| {
                const sib = try self.allocNewNode(0);
                try sib.items.appendSlice(self.tx.allocator, node.items.items[split_idx..]);
                node.items.shrinkRetainingCapacity(split_idx);
                try self.tx.queueTreeAlloc(sib.header.bytenr, self.owner, 0, sib.firstKey());
                var out: PutResult = .{ .left = node, .right_count = 1 };
                out.rights[0] = sib;
                return out;
            }

            // 3-way split fallback when a large (> half-leaf) item is inserted into the middle of a 4 KiB leaf.
            var split1: usize = 0;
            var acc: usize = 0;
            while (split1 < node.items.items.len) : (split1 += 1) {
                const sz = c.item_size + node.items.items[split1].data.len;
                if (split1 > 0 and acc + sz > max_b) break;
                acc += sz;
            }
            var split2: usize = split1;
            acc = 0;
            while (split2 < node.items.items.len) : (split2 += 1) {
                const sz = c.item_size + node.items.items[split2].data.len;
                if (split2 > split1 and acc + sz > max_b) break;
                acc += sz;
            }
            const sib1 = try self.allocNewNode(0);
            try sib1.items.appendSlice(self.tx.allocator, node.items.items[split1..split2]);
            var out: PutResult = .{ .left = node, .right_count = 1 };
            out.rights[0] = sib1;
            if (split2 < node.items.items.len) {
                const sib2 = try self.allocNewNode(0);
                try sib2.items.appendSlice(self.tx.allocator, node.items.items[split2..]);
                try self.tx.queueTreeAlloc(sib2.header.bytenr, self.owner, 0, sib2.firstKey());
                out.rights[1] = sib2;
                out.right_count = 2;
            }
            node.items.shrinkRetainingCapacity(split1);
            try self.tx.queueTreeAlloc(sib1.header.bytenr, self.owner, 0, sib1.firstKey());
            return out;
        }

        const ub = btree.upperBoundKeyPtrs(node.key_ptrs.items, key);
        const idx: usize = if (ub > 0) ub - 1 else 0;

        const child_res = try self.putRec(node.key_ptrs.items[idx].blockptr, node.header.level - 1, depth + 1, key, data);
        node.key_ptrs.items[idx] = .{
            .key = child_res.left.firstKey(),
            .blockptr = child_res.left.header.bytenr,
            .generation = child_res.left.header.generation,
        };

        if (child_res.right_count > 0) {
            for (child_res.rights[0..child_res.right_count], 0..) |child_right, r_i| {
                const kp: ondisk.KeyPtr = .{
                    .key = child_right.firstKey(),
                    .blockptr = child_right.header.bytenr,
                    .generation = child_right.header.generation,
                };
                try node.key_ptrs.insert(self.tx.allocator, idx + 1 + r_i, kp);
            }
            if (node.key_ptrs.items.len > self.maxKeyPtrs()) {
                const mid = node.key_ptrs.items.len / 2;
                const sib = try self.allocNewNode(node.header.level);
                try sib.key_ptrs.appendSlice(self.tx.allocator, node.key_ptrs.items[mid..]);
                node.key_ptrs.shrinkRetainingCapacity(mid);
                try self.tx.queueTreeAlloc(sib.header.bytenr, self.owner, sib.header.level, sib.firstKey());
                var out: PutResult = .{ .left = node, .right_count = 1 };
                out.rights[0] = sib;
                return out;
            }
        }
        return .{ .left = node };
    }

    fn chooseLeafSplit(items: []const btree.LeafItem, max_bytes: usize) ?usize {
        const total = leafBytes(items);
        const target = total / 2;
        var left_bytes: usize = 0;
        var best: ?usize = null;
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
        if (self.tx.fs.is_zoned and (self.owner == c.dev_tree_objectid or self.owner == c.chunk_tree_objectid)) {
            try self.tx.ensureZonedTreeHeadroom(self.owner);
        }
        const res = try self.deleteRec(self.root, .{ .level = self.level }, 0, key);
        if (!res.deleted) return false;

        var root_node = res.node.?;
        while (root_node.header.level > 0 and root_node.key_ptrs.items.len == 1) {
            const kp = root_node.key_ptrs.items[0];
            const child_bytenr = kp.blockptr;
            const expected_child_level = root_node.header.level - 1;
            try self.freeNodeView(.{ .mutable = root_node });
            // ZIG-ROOT-TRANSID: If the promoted sole child is an immutable older-generation block,
            // COW it into the current transaction generation (`self.tx.gen`) so the new root block's
            // `header.generation` ALWAYS matches `ROOT_ITEM.generation` / `generation_v2` (Linux 6.18 transid check)!
            if (self.tx.dirty_nodes.get(child_bytenr)) |cn| {
                if (cn.header.level != expected_child_level) return btree.TreeError.CorruptTreeBlock;
                root_node = cn;
            } else {
                const verify_blk = try self.tx.fs.readNodeExpected(child_bytenr, .{
                    .level = expected_child_level,
                    .gen = kp.generation,
                    .first_key = kp.key,
                });
                verify_blk.release();
                root_node = try self.cowNode(child_bytenr);
            }
        }
        self.root = root_node.header.bytenr;
        self.level = root_node.header.level;
        return true;
    }

    const DeleteResult = struct {
        node: ?*btree.TreeNode,
        deleted: bool,
    };

    fn deleteRec(self: *CowTree, bytenr: u64, exp: btree.NodeExpectation, depth: u8, key: ondisk.DiskKey) anyerror!DeleteResult {
        if (depth >= c.max_level) return btree.TreeError.CorruptTreeBlock;
        // Quick read-only check before COWing the path.
        var child_ptr: u64 = 0;
        var child_exp: btree.NodeExpectation = .{};
        var child_idx: usize = 0;
        var is_leaf = false;
        {
            const view = try self.readNodeViewExpected(bytenr, exp);
            defer view.release();
            switch (view) {
                .mutable => |orig| {
                    if (orig.header.level == 0) {
                        const idx = btree.lowerBoundItems(orig.items.items, key);
                        if (idx >= orig.items.items.len or !orig.items.items[idx].key.eql(key)) {
                            return .{ .node = null, .deleted = false };
                        }
                        is_leaf = true;
                        child_idx = idx;
                    } else {
                        if (orig.key_ptrs.items.len == 0) return .{ .node = null, .deleted = false };
                        const ub = btree.upperBoundKeyPtrs(orig.key_ptrs.items, key);
                        if (ub == 0) return .{ .node = null, .deleted = false };
                        child_idx = ub - 1;
                        const kp = orig.key_ptrs.items[child_idx];
                        child_ptr = kp.blockptr;
                        child_exp = .{ .level = orig.header.level - 1, .gen = kp.generation, .first_key = kp.key };
                    }
                },
                .immutable => |blk| {
                    if (blk.header.level == 0) {
                        const idx = blk.lowerBoundItems(key);
                        if (idx >= blk.header.nritems or !blk.itemKey(idx).eql(key)) {
                            return .{ .node = null, .deleted = false };
                        }
                        is_leaf = true;
                        child_idx = idx;
                    } else {
                        if (blk.header.nritems == 0) return .{ .node = null, .deleted = false };
                        const ub = blk.upperBoundKeyPtrs(key);
                        if (ub == 0) return .{ .node = null, .deleted = false };
                        child_idx = ub - 1;
                        const kp = blk.keyPtr(child_idx);
                        child_ptr = kp.blockptr;
                        child_exp = .{ .level = blk.header.level - 1, .gen = kp.generation, .first_key = kp.key };
                    }
                },
            }
        }

        if (is_leaf) {
            const node = try self.cowNode(bytenr);
            _ = node.items.orderedRemove(child_idx);
            return .{ .node = node, .deleted = true };
        }

        const child_res = try self.deleteRec(child_ptr, child_exp, depth + 1, key);
        if (!child_res.deleted) return .{ .node = null, .deleted = false };

        const node = try self.cowNode(bytenr);
        const child = child_res.node.?;
        const child_empty = (child.header.level == 0 and child.items.items.len == 0) or
            (child.header.level > 0 and child.key_ptrs.items.len == 0);
        if (child_empty) {
            try self.freeNodeView(.{ .mutable = child });
            _ = node.key_ptrs.orderedRemove(child_idx);
            return .{ .node = node, .deleted = true };
        }

        node.key_ptrs.items[child_idx] = .{
            .key = child.firstKey(),
            .blockptr = child.header.bytenr,
            .generation = child.header.generation,
        };
        if (!self.tx.suppress_non_empty_leaf_merge) {
            try self.tryMergeSiblings(node, child_idx);
        }
        return .{ .node = node, .deleted = true };
    }

    fn appendItemsFromView(self: *CowTree, dst: *btree.TreeNode, src: NodeView) !void {
        switch (src) {
            .mutable => |m| try dst.items.appendSlice(self.tx.allocator, m.items.items),
            .immutable => |b| {
                for (0..b.header.nritems) |i| {
                    const it = b.leafItem(i);
                    const dup: []u8 = if (it.data.len > 0) try self.tx.allocator.dupe(u8, it.data) else &.{};
                    try dst.items.append(self.tx.allocator, .{ .key = it.key, .data = dup });
                }
            },
        }
    }

    fn appendKeyPtrsFromView(self: *CowTree, dst: *btree.TreeNode, src: NodeView) !void {
        switch (src) {
            .mutable => |m| try dst.key_ptrs.appendSlice(self.tx.allocator, m.key_ptrs.items),
            .immutable => |b| {
                for (0..b.header.nritems) |i| {
                    try dst.key_ptrs.append(self.tx.allocator, b.keyPtr(i));
                }
            },
        }
    }

    fn tryMergeSiblings(self: *CowTree, parent: *btree.TreeNode, idx: usize) !void {
        if (parent.key_ptrs.items.len < 2) return;
        const child = try self.readNodeView(parent.key_ptrs.items[idx].blockptr);
        defer child.release();

        if (child.level() == 0) {
            const max_b = self.maxLeafPayload();
            const child_b = child.leafBytesTotal();
            if (child_b > max_b / 4) return;

            if (idx > 0) {
                const left_sib = try self.readNodeView(parent.key_ptrs.items[idx - 1].blockptr);
                defer left_sib.release();
                if (left_sib.leafBytesTotal() + child_b <= (max_b * 3) / 4) {
                    const left_w = try self.cowNode(left_sib.bytenr());
                    try self.appendItemsFromView(left_w, child);
                    try self.freeNodeView(child);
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
                const right_sib = try self.readNodeView(parent.key_ptrs.items[idx + 1].blockptr);
                defer right_sib.release();
                if (child_b + right_sib.leafBytesTotal() <= (max_b * 3) / 4) {
                    const child_w = try self.cowNode(child.bytenr());
                    // COW right_sib first if immutable so shared snapshot child/data refs transfer cleanly!
                    const right_w = try self.cowNode(right_sib.bytenr());
                    try self.appendItemsFromView(child_w, .{ .mutable = right_w });
                    try self.freeNodeView(.{ .mutable = right_w });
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
        if (child.itemCount() > max_p / 4) return;
        if (idx > 0) {
            const left_sib = try self.readNodeView(parent.key_ptrs.items[idx - 1].blockptr);
            defer left_sib.release();
            if (left_sib.itemCount() + child.itemCount() <= (max_p * 3) / 4) {
                const left_w = try self.cowNode(left_sib.bytenr());
                try self.appendKeyPtrsFromView(left_w, child);
                try self.freeNodeView(child);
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
