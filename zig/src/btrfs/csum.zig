const std = @import("std");
const c = @import("constants.zig");

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
// Btrfs name / extent-data-ref hash uses raw CRC32C with reflected register initialized to ~1 (0xfffffffe) and no final inversion.
// std.hash.crc.Generic bit-reverses `initial` when `reflect_input` is true, so we pass `@bitReverse(0xfffffffe)`.
const BtrfsRawCrc32c = std.hash.crc.Generic(u32, .{
    .polynomial = 0x1edc6f41,
    .initial = @bitReverse(@as(u32, 0xfffffffe)),
    .reflect_input = true,
    .reflect_output = true,
    .xor_output = 0x00000000,
});

pub const CsumError = error{
    UnsupportedCsumType,
    ChecksumMismatch,
};

pub fn csumSize(csum_type: u16) CsumError!usize {
    return switch (csum_type) {
        c.csum_type_crc32c => 4,
        c.csum_type_xxhash => 8,
        c.csum_type_sha256 => 32,
        c.csum_type_blake2 => 32,
        else => CsumError.UnsupportedCsumType,
    };
}

pub fn csumTypeName(csum_type: u16) []const u8 {
    return switch (csum_type) {
        c.csum_type_crc32c => "crc32c",
        c.csum_type_xxhash => "xxhash64",
        c.csum_type_sha256 => "sha256",
        c.csum_type_blake2 => "blake2b",
        else => "unknown",
    };
}

pub const ComputedCsum = struct {
    bytes: [32]u8,
    len: usize,

    pub fn slice(self: *const ComputedCsum) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub fn computeCsum(csum_type: u16, data: []const u8) CsumError!ComputedCsum {
    var out: [32]u8 = @splat(0);
    switch (csum_type) {
        c.csum_type_crc32c => {
            const sum = Crc32c.hash(data);
            std.mem.writeInt(u32, out[0..4], sum, .little);
            return .{ .bytes = out, .len = 4 };
        },
        c.csum_type_xxhash => {
            const sum = std.hash.XxHash64.hash(0, data);
            std.mem.writeInt(u64, out[0..8], sum, .little);
            return .{ .bytes = out, .len = 8 };
        },
        c.csum_type_sha256 => {
            std.crypto.hash.sha2.Sha256.hash(data, &out, .{});
            return .{ .bytes = out, .len = 32 };
        },
        c.csum_type_blake2 => {
            std.crypto.hash.blake2.Blake2b256.hash(data, &out, .{});
            return .{ .bytes = out, .len = 32 };
        },
        else => return CsumError.UnsupportedCsumType,
    }
}

pub fn verifyCsum(csum_type: u16, data: []const u8, expected: []const u8) CsumError!void {
    const got = try computeCsum(csum_type, data);
    if (expected.len < got.len) return CsumError.ChecksumMismatch;
    if (!std.mem.eql(u8, got.bytes[0..got.len], expected[0..got.len])) {
        return CsumError.ChecksumMismatch;
    }
}

/// Computes the Btrfs DIR_ITEM / XATTR / INODE_EXTREF name hash: raw crc32c(~1, name) without final invert.
pub fn nameHash(name: []const u8) u64 {
    return BtrfsRawCrc32c.hash(name);
}

/// Computes the keyed EXTENT_DATA_REF_KEY offset hash: raw crc32c(~1, root || objectid || offset).
pub fn extentDataRefHash(root: u64, objectid: u64, offset: u64) u64 {
    var buf: [24]u8 = undefined;
    std.mem.writeInt(u64, buf[0..8], root, .little);
    std.mem.writeInt(u64, buf[8..16], objectid, .little);
    std.mem.writeInt(u64, buf[16..24], offset, .little);
    return BtrfsRawCrc32c.hash(&buf);
}

test "csum algorithms and nameHash" {
    const crc = try computeCsum(c.csum_type_crc32c, "123456789");
    try std.testing.expectEqual(@as(u32, 0xe3069283), std.mem.readInt(u32, crc.bytes[0..4], .little));

    const xx = try computeCsum(c.csum_type_xxhash, "");
    try std.testing.expectEqual(@as(u64, 0xef46db3751d8e999), std.mem.readInt(u64, xx.bytes[0..8], .little));

    const sha = try computeCsum(c.csum_type_sha256, "abc");
    try std.testing.expectEqual(@as(u8, 0xba), sha.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x78), sha.bytes[1]);

    const b2 = try computeCsum(c.csum_type_blake2, "");
    try std.testing.expectEqual(@as(u8, 0x0e), b2.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x57), b2.bytes[1]);

    // Verify Btrfs nameHash("default") = raw_crc32c(~1, "default") = 0x8dbfc2d2
    try std.testing.expectEqual(@as(u64, 0x8dbfc2d2), nameHash("default"));
}
