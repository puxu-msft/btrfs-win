const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");

pub const ExtentParseError = error{
    TooShort,
    UnknownRefType,
    OutOfMemory,
};

pub const ExtentInlineRef = struct {
    ref_type: u8 = 0,
    offset: u64 = 0, // For TREE_BLOCK_REF / SHARED_BLOCK_REF / SHARED_DATA_REF
    data_root: u64 = 0,
    data_objectid: u64 = 0,
    data_offset: u64 = 0,
    data_count: u32 = 0,
    shared_count: u32 = 0,

    pub fn sortOffset(self: ExtentInlineRef) u64 {
        if (self.ref_type == c.extent_data_ref_key) {
            return csum.extentDataRefHash(self.data_root, self.data_objectid, self.data_offset);
        }
        return self.offset;
    }

    /// Btrfs inline extent refs MUST be sorted by ref_type ASCENDING, and within the same ref_type by sortOffset() DESCENDING!
    pub fn lessThan(_: void, a: ExtentInlineRef, b: ExtentInlineRef) bool {
        if (a.ref_type != b.ref_type) return a.ref_type < b.ref_type;
        return a.sortOffset() > b.sortOffset();
    }
};

pub const ExtentItem = struct {
    bytenr: u64 = 0,
    length: u64 = 0,
    is_skinny: bool = false,
    refs: u64 = 0,
    generation: u64 = 0,
    flags: u64 = 0,

    has_tree_block_info: bool = false,
    first_key: ondisk.DiskKey = .{},
    tree_level: u8 = 0,

    inline_refs: std.ArrayList(ExtentInlineRef) = .empty,

    pub fn deinit(self: *ExtentItem, allocator: std.mem.Allocator) void {
        self.inline_refs.deinit(allocator);
    }

    pub fn parse(allocator: std.mem.Allocator, key: ondisk.DiskKey, b: []const u8, node_size: u64) ExtentParseError!ExtentItem {
        if (b.len < c.extent_item_size) return ExtentParseError.TooShort;
        var ei: ExtentItem = .{
            .bytenr = key.objectid,
            .is_skinny = key.key_type == c.metadata_item_key,
            .refs = std.mem.readInt(u64, b[0..8], .little),
            .generation = std.mem.readInt(u64, b[8..16], .little),
            .flags = std.mem.readInt(u64, b[16..24], .little),
        };
        errdefer ei.deinit(allocator);

        var pos: usize = c.extent_item_size;
        if (ei.is_skinny) {
            ei.length = node_size;
            ei.tree_level = @truncate(key.offset);
        } else {
            ei.length = key.offset;
            if ((ei.flags & c.extent_flag_tree_block) != 0) {
                if (pos + c.tree_block_info_size > b.len) return ExtentParseError.TooShort;
                ei.has_tree_block_info = true;
                ei.first_key = ondisk.DiskKey.parse(b[pos .. pos + 17]);
                ei.tree_level = b[pos + 17];
                pos += c.tree_block_info_size;
            }
        }

        while (pos < b.len) {
            const ref_type = b[pos];
            pos += 1;
            var ref: ExtentInlineRef = .{ .ref_type = ref_type };
            switch (ref_type) {
                c.extent_owner_ref_key, c.tree_block_ref_key, c.shared_block_ref_key => {
                    if (pos + 8 > b.len) return ExtentParseError.TooShort;
                    ref.offset = std.mem.readInt(u64, b[pos..][0..8], .little);
                    pos += 8;
                },
                c.extent_data_ref_key => {
                    if (pos + c.extent_data_ref_size > b.len) return ExtentParseError.TooShort;
                    ref.data_root = std.mem.readInt(u64, b[pos..][0..8], .little);
                    ref.data_objectid = std.mem.readInt(u64, b[pos + 8 ..][0..8], .little);
                    ref.data_offset = std.mem.readInt(u64, b[pos + 16 ..][0..8], .little);
                    ref.data_count = std.mem.readInt(u32, b[pos + 24 ..][0..4], .little);
                    pos += c.extent_data_ref_size;
                },
                c.shared_data_ref_key => {
                    if (pos + 12 > b.len) return ExtentParseError.TooShort;
                    ref.offset = std.mem.readInt(u64, b[pos..][0..8], .little);
                    ref.shared_count = std.mem.readInt(u32, b[pos + 8 ..][0..4], .little);
                    pos += 12;
                },
                else => return ExtentParseError.UnknownRefType,
            }
            try ei.inline_refs.append(allocator, ref);
        }
        return ei;
    }

    pub const Marshaled = struct {
        key: ondisk.DiskKey,
        data: []u8,
    };

    pub fn marshal(self: *ExtentItem, allocator: std.mem.Allocator) std.mem.Allocator.Error!Marshaled {
        std.mem.sort(ExtentInlineRef, self.inline_refs.items, {}, ExtentInlineRef.lessThan);

        var size: usize = c.extent_item_size;
        if (!self.is_skinny and self.has_tree_block_info) size += c.tree_block_info_size;
        for (self.inline_refs.items) |r| {
            size += 1;
            switch (r.ref_type) {
                c.extent_owner_ref_key, c.tree_block_ref_key, c.shared_block_ref_key => size += 8,
                c.extent_data_ref_key => size += c.extent_data_ref_size,
                c.shared_data_ref_key => size += 12,
                else => {},
            }
        }

        const b = try allocator.alloc(u8, size);
        std.mem.writeInt(u64, b[0..8], self.refs, .little);
        std.mem.writeInt(u64, b[8..16], self.generation, .little);
        std.mem.writeInt(u64, b[16..24], self.flags, .little);
        var pos: usize = c.extent_item_size;
        if (!self.is_skinny and self.has_tree_block_info) {
            self.first_key.write(b[pos .. pos + 17]);
            b[pos + 17] = self.tree_level;
            pos += c.tree_block_info_size;
        }
        for (self.inline_refs.items) |r| {
            b[pos] = r.ref_type;
            pos += 1;
            switch (r.ref_type) {
                c.extent_owner_ref_key, c.tree_block_ref_key, c.shared_block_ref_key => {
                    std.mem.writeInt(u64, b[pos..][0..8], r.offset, .little);
                    pos += 8;
                },
                c.extent_data_ref_key => {
                    std.mem.writeInt(u64, b[pos..][0..8], r.data_root, .little);
                    std.mem.writeInt(u64, b[pos + 8 ..][0..8], r.data_objectid, .little);
                    std.mem.writeInt(u64, b[pos + 16 ..][0..8], r.data_offset, .little);
                    std.mem.writeInt(u32, b[pos + 24 ..][0..4], r.data_count, .little);
                    pos += c.extent_data_ref_size;
                },
                c.shared_data_ref_key => {
                    std.mem.writeInt(u64, b[pos..][0..8], r.offset, .little);
                    std.mem.writeInt(u32, b[pos + 8 ..][0..4], r.shared_count, .little);
                    pos += 12;
                },
                else => {},
            }
        }

        const key: ondisk.DiskKey = if (self.is_skinny)
            .{ .objectid = self.bytenr, .key_type = c.metadata_item_key, .offset = self.tree_level }
        else
            .{ .objectid = self.bytenr, .key_type = c.extent_item_key, .offset = self.length };

        return .{ .key = key, .data = b };
    }
};

pub const FreeSpaceInfo = struct {
    extent_count: u32 = 0,
    flags: u32 = 0,

    pub fn toBytes(self: FreeSpaceInfo) [c.free_space_info_size]u8 {
        var b: [c.free_space_info_size]u8 = undefined;
        std.mem.writeInt(u32, b[0..4], self.extent_count, .little);
        std.mem.writeInt(u32, b[4..8], self.flags, .little);
        return b;
    }
};

pub const DevExtent = struct {
    chunk_tree: u64 = 0,
    chunk_objectid: u64 = 0,
    chunk_offset: u64 = 0,
    length: u64 = 0,
    chunk_tree_uuid: [16]u8 = @splat(0),

    pub fn parse(b: []const u8) ExtentParseError!DevExtent {
        if (b.len < c.dev_extent_size) return ExtentParseError.TooShort;
        var de: DevExtent = .{
            .chunk_tree = std.mem.readInt(u64, b[0..8], .little),
            .chunk_objectid = std.mem.readInt(u64, b[8..16], .little),
            .chunk_offset = std.mem.readInt(u64, b[16..24], .little),
            .length = std.mem.readInt(u64, b[24..32], .little),
        };
        @memcpy(&de.chunk_tree_uuid, b[32..48]);
        return de;
    }

    pub fn toBytes(self: DevExtent) [c.dev_extent_size]u8 {
        var b: [c.dev_extent_size]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], self.chunk_tree, .little);
        std.mem.writeInt(u64, b[8..16], self.chunk_objectid, .little);
        std.mem.writeInt(u64, b[16..24], self.chunk_offset, .little);
        std.mem.writeInt(u64, b[24..32], self.length, .little);
        @memcpy(b[32..48], &self.chunk_tree_uuid);
        return b;
    }
};

pub fn marshalChunkItem(allocator: std.mem.Allocator, ch: ondisk.ChunkItem) std.mem.Allocator.Error![]u8 {
    const b = try allocator.alloc(u8, c.chunk_fixed_size + ch.stripes.len * c.stripe_size);
    std.mem.writeInt(u64, b[0x00..0x08], ch.length, .little);
    std.mem.writeInt(u64, b[0x08..0x10], ch.owner, .little);
    std.mem.writeInt(u64, b[0x10..0x18], ch.stripe_len, .little);
    std.mem.writeInt(u64, b[0x18..0x20], ch.chunk_type, .little);
    std.mem.writeInt(u32, b[0x20..0x24], ch.io_align, .little);
    std.mem.writeInt(u32, b[0x24..0x28], ch.io_width, .little);
    std.mem.writeInt(u32, b[0x28..0x2c], ch.sector_size, .little);
    std.mem.writeInt(u16, b[0x2c..0x2e], @intCast(ch.stripes.len), .little);
    std.mem.writeInt(u16, b[0x2e..0x30], ch.sub_stripes, .little);
    for (ch.stripes, 0..) |s, i| {
        const off = c.chunk_fixed_size + i * c.stripe_size;
        std.mem.writeInt(u64, b[off..][0..8], s.devid, .little);
        std.mem.writeInt(u64, b[off + 8 ..][0..8], s.offset, .little);
        @memcpy(b[off + 16 ..][0..16], &s.dev_uuid);
    }
    return b;
}

pub fn parseKeyedExtentDataRef(b: []const u8) ExtentParseError!ExtentInlineRef {
    if (b.len < c.extent_data_ref_size) return ExtentParseError.TooShort;
    return .{
        .ref_type = c.extent_data_ref_key,
        .data_root = std.mem.readInt(u64, b[0..8], .little),
        .data_objectid = std.mem.readInt(u64, b[8..16], .little),
        .data_offset = std.mem.readInt(u64, b[16..24], .little),
        .data_count = std.mem.readInt(u32, b[24..28], .little),
    };
}

pub fn marshalKeyedExtentDataRef(r: ExtentInlineRef) [c.extent_data_ref_size]u8 {
    var b: [c.extent_data_ref_size]u8 = undefined;
    std.mem.writeInt(u64, b[0..8], r.data_root, .little);
    std.mem.writeInt(u64, b[8..16], r.data_objectid, .little);
    std.mem.writeInt(u64, b[16..24], r.data_offset, .little);
    std.mem.writeInt(u32, b[24..28], r.data_count, .little);
    return b;
}
