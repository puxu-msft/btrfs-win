const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");

pub const TreeError = error{
    TooShort,
    BytenrMismatch,
    FsidMismatch,
    GenerationMismatch,
    CorruptTreeBlock,
    NodeOverflow,
    UnsupportedCsumType,
    ChecksumMismatch,
    OutOfMemory,
};

pub const NodeExpectation = struct {
    level: ?u8 = null,
    gen: ?u64 = null,
    first_key: ?ondisk.DiskKey = null,
};

/// Borrowed read-only leaf item view backed directly by a BlockNode's raw nodesize buffer (zero copies).
pub const ConstLeafItem = struct {
    key: ondisk.DiskKey,
    data: []const u8,
};

/// Single-allocation, zero-copy immutable B-tree block with atomic refcounting.
/// The entire `nodesize` raw block lives immediately after the BlockNode header in one allocation,
/// eliminating 100+ per-item heap allocations per leaf and maximizing CPU L1/L2 locality.
pub const BlockNode = struct {
    allocator: std.mem.Allocator,
    refcount: std.atomic.Value(u32) = .init(1),
    raw_len: usize,
    header: ondisk.Header = .{},

    const raw_offset: usize = std.mem.alignForward(usize, @sizeOf(BlockNode), 16);

    /// Allocates an unparsed BlockNode with a contiguous `node_size` byte payload buffer.
    pub fn allocRaw(allocator: std.mem.Allocator, node_size: usize) std.mem.Allocator.Error!*BlockNode {
        const mem = try allocator.alignedAlloc(u8, .@"16", raw_offset + node_size);
        const self: *BlockNode = @ptrCast(mem.ptr);
        self.* = .{
            .allocator = allocator,
            .refcount = .init(1),
            .raw_len = node_size,
        };
        return self;
    }

    pub inline fn rawBufMut(self: *BlockNode) []u8 {
        const base: [*]u8 = @ptrCast(self);
        return base[raw_offset .. raw_offset + self.raw_len];
    }

    pub inline fn rawBuf(self: *const BlockNode) []const u8 {
        const base: [*]const u8 = @ptrCast(self);
        return base[raw_offset .. raw_offset + self.raw_len];
    }

    pub inline fn acquire(self: *BlockNode) *BlockNode {
        _ = self.refcount.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *BlockNode) void {
        if (self.refcount.fetchSub(1, .acq_rel) == 1) {
            const alloc = self.allocator;
            const total = raw_offset + self.raw_len;
            const base: [*]align(16) u8 = @ptrCast(@alignCast(self));
            alloc.free(base[0..total]);
        }
    }

    /// Validates checksum, header, and all item/keyptr bounds in-place on `self.rawBuf()`.
    pub fn validateInPlace(
        self: *BlockNode,
        csum_type: u16,
        expected_uuid: [16]u8,
        expected_bytenr: u64,
    ) TreeError!void {
        const raw = self.rawBuf();
        if (raw.len < c.header_size) return TreeError.TooShort;
        csum.verifyCsum(csum_type, raw[0x20..], raw[0x00..0x20]) catch |err| switch (err) {
            error.UnsupportedCsumType => return TreeError.UnsupportedCsumType,
            error.ChecksumMismatch => return TreeError.ChecksumMismatch,
        };
        const hdr = ondisk.Header.parse(raw) catch return TreeError.TooShort;
        if (hdr.level >= c.max_level) return TreeError.CorruptTreeBlock;
        if (expected_bytenr != 0 and hdr.bytenr != expected_bytenr) return TreeError.BytenrMismatch;
        if (!std.mem.eql(u8, &hdr.fsid, &expected_uuid)) return TreeError.FsidMismatch;

        const node_size = raw.len;
        if (hdr.level == 0) {
            const headers_end = c.header_size + @as(usize, hdr.nritems) * c.item_size;
            if (headers_end > node_size) return TreeError.CorruptTreeBlock;
            for (0..hdr.nritems) |i| {
                const off = c.header_size + i * c.item_size;
                const ih = ondisk.ItemHeader.parse(raw[off .. off + c.item_size]);
                const data_start = c.header_size + @as(usize, ih.offset);
                const data_end = data_start + @as(usize, ih.size);
                if (data_start < headers_end or data_end > node_size or data_start > data_end) {
                    return TreeError.CorruptTreeBlock;
                }
            }
        } else {
            const ptrs_end = c.header_size + @as(usize, hdr.nritems) * c.key_ptr_size;
            if (ptrs_end > node_size) return TreeError.CorruptTreeBlock;
        }
        self.header = hdr;
    }

    pub fn validateExpectation(self: *const BlockNode, exp: NodeExpectation) TreeError!void {
        if (self.header.level >= c.max_level) return TreeError.CorruptTreeBlock;
        if (exp.level) |el| {
            if (self.header.level != el) return TreeError.CorruptTreeBlock;
        }
        if (exp.gen) |eg| {
            if (self.header.generation != eg) return TreeError.GenerationMismatch;
        }
        if (exp.first_key) |ek| {
            if (self.header.nritems > 0) {
                const fk = if (self.header.level == 0) self.itemKey(0) else self.keyPtr(0).key;
                if (!fk.eql(ek)) return TreeError.CorruptTreeBlock;
            }
        }
    }

    pub inline fn itemCount(self: *const BlockNode) usize {
        return self.header.nritems;
    }

    pub inline fn itemKey(self: *const BlockNode, idx: usize) ondisk.DiskKey {
        const raw = self.rawBuf();
        const off = c.header_size + idx * c.item_size;
        return ondisk.DiskKey.parse(raw[off .. off + c.disk_key_size]);
    }

    pub inline fn leafItem(self: *const BlockNode, idx: usize) ConstLeafItem {
        const raw = self.rawBuf();
        const off = c.header_size + idx * c.item_size;
        const ih = ondisk.ItemHeader.parse(raw[off .. off + c.item_size]);
        const data_start = c.header_size + @as(usize, ih.offset);
        return .{
            .key = ih.key,
            .data = raw[data_start .. data_start + ih.size],
        };
    }

    pub inline fn keyPtr(self: *const BlockNode, idx: usize) ondisk.KeyPtr {
        const raw = self.rawBuf();
        const off = c.header_size + idx * c.key_ptr_size;
        return ondisk.KeyPtr.parse(raw[off .. off + c.key_ptr_size]);
    }

    pub inline fn keyPtrKey(self: *const BlockNode, idx: usize) ondisk.DiskKey {
        const raw = self.rawBuf();
        const off = c.header_size + idx * c.key_ptr_size;
        return ondisk.DiskKey.parse(raw[off .. off + c.disk_key_size]);
    }

    /// Binary search: first leaf index i where itemKey(i) >= target.
    pub fn lowerBoundItems(self: *const BlockNode, target: ondisk.DiskKey) usize {
        var lo: usize = 0;
        var hi: usize = self.header.nritems;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.itemKey(mid).order(target) == .lt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    /// Binary search: first leaf index i where itemKey(i) > target.
    pub fn upperBoundItems(self: *const BlockNode, target: ondisk.DiskKey) usize {
        var lo: usize = 0;
        var hi: usize = self.header.nritems;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.itemKey(mid).order(target) != .gt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    /// Binary search: first internal index i where keyPtrKey(i) > target.
    pub fn upperBoundKeyPtrs(self: *const BlockNode, target: ondisk.DiskKey) usize {
        var lo: usize = 0;
        var hi: usize = self.header.nritems;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.keyPtrKey(mid).order(target) != .gt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    /// Materializes this immutable block into a mutable TreeNode inside a COW transaction arena.
    pub fn toMutable(self: *const BlockNode, allocator: std.mem.Allocator) std.mem.Allocator.Error!*TreeNode {
        const dst = try allocator.create(TreeNode);
        errdefer allocator.destroy(dst);
        dst.* = .{ .header = self.header };
        errdefer dst.deinit(allocator);

        if (self.header.level == 0) {
            const n = self.header.nritems;
            try dst.items.ensureTotalCapacity(allocator, n);
            for (0..n) |i| {
                const it = self.leafItem(i);
                const dup: []u8 = if (it.data.len > 0) try allocator.dupe(u8, it.data) else &.{};
                dst.items.appendAssumeCapacity(.{ .key = it.key, .data = dup });
            }
        } else {
            const n = self.header.nritems;
            try dst.key_ptrs.ensureTotalCapacity(allocator, n);
            for (0..n) |i| {
                dst.key_ptrs.appendAssumeCapacity(self.keyPtr(i));
            }
        }
        return dst;
    }
};

pub const LeafItem = struct {
    key: ondisk.DiskKey,
    data: []u8,

    pub fn deinit(self: *LeafItem, allocator: std.mem.Allocator) void {
        if (self.data.len > 0) allocator.free(self.data);
        self.data = &.{};
    }

    pub fn clone(self: LeafItem, allocator: std.mem.Allocator) std.mem.Allocator.Error!LeafItem {
        const dup: []u8 = if (self.data.len > 0) try allocator.dupe(u8, self.data) else &.{};
        return .{ .key = self.key, .data = dup };
    }
};

/// Mutable COW tree node used exclusively inside an active transaction (allocated in the Tx arena).
pub const TreeNode = struct {
    header: ondisk.Header = .{},
    items: std.ArrayList(LeafItem) = .empty,
    key_ptrs: std.ArrayList(ondisk.KeyPtr) = .empty,

    pub fn deinit(self: *TreeNode, allocator: std.mem.Allocator) void {
        for (self.items.items) |*it| {
            it.deinit(allocator);
        }
        self.items.deinit(allocator);
        self.key_ptrs.deinit(allocator);
    }

    pub fn clone(self: *const TreeNode, allocator: std.mem.Allocator) std.mem.Allocator.Error!*TreeNode {
        const dst = try allocator.create(TreeNode);
        errdefer allocator.destroy(dst);
        dst.* = .{ .header = self.header };
        errdefer dst.deinit(allocator);

        if (self.header.level == 0) {
            try dst.items.ensureTotalCapacity(allocator, self.items.items.len);
            for (self.items.items) |it| {
                try dst.items.append(allocator, try it.clone(allocator));
            }
        } else {
            try dst.key_ptrs.appendSlice(allocator, self.key_ptrs.items);
        }
        return dst;
    }

    pub fn firstKey(self: *const TreeNode) ondisk.DiskKey {
        if (self.header.level == 0) {
            if (self.items.items.len == 0) return .{};
            return self.items.items[0].key;
        }
        if (self.key_ptrs.items.len == 0) return .{};
        return self.key_ptrs.items[0].key;
    }
};

/// Serializes a mutable TreeNode directly into a single-allocation BlockNode ready for both disk write and cache insert!
pub fn marshalToBlockNode(
    allocator: std.mem.Allocator,
    node: *const TreeNode,
    node_size: usize,
    csum_type: u16,
) TreeError!*BlockNode {
    const blk = try BlockNode.allocRaw(allocator, node_size);
    errdefer blk.release();

    const raw = blk.rawBufMut();
    @memset(raw, 0);

    var hdr = node.header;
    if (hdr.level == 0) {
        hdr.nritems = @intCast(node.items.items.len);
        const headers_end = c.header_size + node.items.items.len * c.item_size;
        var data_cursor = node_size;
        for (node.items.items, 0..) |item, i| {
            if (item.data.len > data_cursor or data_cursor - item.data.len < headers_end) {
                return TreeError.NodeOverflow;
            }
            data_cursor -= item.data.len;
            if (item.data.len > 0) {
                @memcpy(raw[data_cursor .. data_cursor + item.data.len], item.data);
            }
            const ih: ondisk.ItemHeader = .{
                .key = item.key,
                .offset = @intCast(data_cursor - c.header_size),
                .size = @intCast(item.data.len),
            };
            ih.write(raw[c.header_size + i * c.item_size ..][0..c.item_size]);
        }
    } else {
        hdr.nritems = @intCast(node.key_ptrs.items.len);
        if (c.header_size + node.key_ptrs.items.len * c.key_ptr_size > node_size) {
            return TreeError.NodeOverflow;
        }
        for (node.key_ptrs.items, 0..) |kp, i| {
            kp.write(raw[c.header_size + i * c.key_ptr_size ..][0..c.key_ptr_size]);
        }
    }

    hdr.write(raw[0..c.header_size]);
    const computed = csum.computeCsum(csum_type, raw[0x20..]) catch return TreeError.UnsupportedCsumType;
    @memcpy(raw[0x00..0x20], &computed.bytes);
    @memcpy(&hdr.csum, &computed.bytes);
    blk.header = hdr;
    return blk;
}

/// Fast in-memory serialization of a mutable TreeNode into an immutable BlockNode for `StagedNodeMap`
/// live read visibility before disk flush (skips disk checksum & unused-gap zero-fill).
pub fn marshalToStagedBlockNode(
    allocator: std.mem.Allocator,
    node: *const TreeNode,
    node_size: usize,
) TreeError!*BlockNode {
    const blk = try BlockNode.allocRaw(allocator, node_size);
    errdefer blk.release();

    const raw = blk.rawBufMut();
    var hdr = node.header;
    if (hdr.level == 0) {
        hdr.nritems = @intCast(node.items.items.len);
        const headers_end = c.header_size + node.items.items.len * c.item_size;
        var data_cursor = node_size;
        for (node.items.items, 0..) |item, i| {
            if (item.data.len > data_cursor or data_cursor - item.data.len < headers_end) {
                return TreeError.NodeOverflow;
            }
            data_cursor -= item.data.len;
            if (item.data.len > 0) {
                @memcpy(raw[data_cursor .. data_cursor + item.data.len], item.data);
            }
            const ih: ondisk.ItemHeader = .{
                .key = item.key,
                .offset = @intCast(data_cursor - c.header_size),
                .size = @intCast(item.data.len),
            };
            ih.write(raw[c.header_size + i * c.item_size ..][0..c.item_size]);
        }
    } else {
        hdr.nritems = @intCast(node.key_ptrs.items.len);
        if (c.header_size + node.key_ptrs.items.len * c.key_ptr_size > node_size) {
            return TreeError.NodeOverflow;
        }
        for (node.key_ptrs.items, 0..) |kp, i| {
            kp.write(raw[c.header_size + i * c.key_ptr_size ..][0..c.key_ptr_size]);
        }
    }

    hdr.write(raw[0..c.header_size]);
    blk.header = hdr;
    return blk;
}

/// Binary search: first index i where items[i].key >= target.
pub fn lowerBoundItems(items: []const LeafItem, target: ondisk.DiskKey) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].key.order(target) == .lt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// Binary search: first index i where items[i].key > target.
pub fn upperBoundItems(items: []const LeafItem, target: ondisk.DiskKey) usize {
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (items[mid].key.order(target) != .gt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// Binary search: first index i where key_ptrs[i].key > target.
pub fn upperBoundKeyPtrs(ptrs: []const ondisk.KeyPtr, target: ondisk.DiskKey) usize {
    var lo: usize = 0;
    var hi: usize = ptrs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (ptrs[mid].key.order(target) != .gt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}
