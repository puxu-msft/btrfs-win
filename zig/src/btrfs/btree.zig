const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");

pub const TreeError = error{
    TooShort,
    BytenrMismatch,
    FsidMismatch,
    CorruptTreeBlock,
    NodeOverflow,
    UnsupportedCsumType,
    ChecksumMismatch,
    OutOfMemory,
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

pub fn parseTreeNode(
    allocator: std.mem.Allocator,
    raw: []const u8,
    csum_type: u16,
    expected_uuid: [16]u8,
    expected_bytenr: u64,
) TreeError!*TreeNode {
    if (raw.len < c.header_size) return TreeError.TooShort;
    csum.verifyCsum(csum_type, raw[0x20..], raw[0x00..0x20]) catch |err| switch (err) {
        error.UnsupportedCsumType => return TreeError.UnsupportedCsumType,
        error.ChecksumMismatch => return TreeError.ChecksumMismatch,
    };

    const hdr = ondisk.Header.parse(raw) catch return TreeError.TooShort;
    if (expected_bytenr != 0 and hdr.bytenr != expected_bytenr) return TreeError.BytenrMismatch;
    if (!std.mem.eql(u8, &hdr.fsid, &expected_uuid)) return TreeError.FsidMismatch;

    const node = try allocator.create(TreeNode);
    errdefer allocator.destroy(node);
    node.* = .{ .header = hdr };
    errdefer node.deinit(allocator);

    const node_size = raw.len;
    if (hdr.level == 0) {
        const headers_end = c.header_size + @as(usize, hdr.nritems) * c.item_size;
        if (headers_end > node_size) return TreeError.CorruptTreeBlock;
        try node.items.ensureTotalCapacity(allocator, hdr.nritems);
        for (0..hdr.nritems) |i| {
            const off = c.header_size + i * c.item_size;
            const ih = ondisk.ItemHeader.parse(raw[off .. off + c.item_size]);
            const data_start = c.header_size + @as(usize, ih.offset);
            const data_end = data_start + @as(usize, ih.size);
            if (data_start < headers_end or data_end > node_size or data_start > data_end) {
                return TreeError.CorruptTreeBlock;
            }
            const data: []u8 = if (ih.size > 0) try allocator.dupe(u8, raw[data_start..data_end]) else &.{};
            try node.items.append(allocator, .{ .key = ih.key, .data = data });
        }
    } else {
        const ptrs_end = c.header_size + @as(usize, hdr.nritems) * c.key_ptr_size;
        if (ptrs_end > node_size) return TreeError.CorruptTreeBlock;
        try node.key_ptrs.ensureTotalCapacity(allocator, hdr.nritems);
        for (0..hdr.nritems) |i| {
            const off = c.header_size + i * c.key_ptr_size;
            try node.key_ptrs.append(allocator, ondisk.KeyPtr.parse(raw[off .. off + c.key_ptr_size]));
        }
    }
    return node;
}

pub fn marshalTreeNode(
    allocator: std.mem.Allocator,
    node: *const TreeNode,
    node_size: usize,
    csum_type: u16,
) TreeError![]u8 {
    const raw = try allocator.alloc(u8, node_size);
    errdefer allocator.free(raw);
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
    return raw;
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
