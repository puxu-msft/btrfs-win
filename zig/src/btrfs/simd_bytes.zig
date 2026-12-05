const std = @import("std");
const builtin = @import("builtin");

const Vec = @Vector(16, u8);
const lanes = 16;

pub fn allZero(bytes: []const u8) bool {
    var offset: usize = 0;
    if (comptime builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) {
        while (bytes.len - offset >= 4 * lanes) : (offset += 4 * lanes) {
            const a: Vec = bytes[offset..][0..lanes].*;
            const b: Vec = bytes[offset + lanes ..][0..lanes].*;
            const c: Vec = bytes[offset + 2 * lanes ..][0..lanes].*;
            const d: Vec = bytes[offset + 3 * lanes ..][0..lanes].*;
            if (@reduce(.Or, (a | b | c | d) != @as(Vec, @splat(0)))) return false;
        }
    }
    return std.mem.allEqual(u8, bytes[offset..], 0);
}

pub fn lowerAscii(src: []const u8, dst: []u8) void {
    std.debug.assert(src.len == dst.len);
    var i: usize = 0;
    if (comptime builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) {
        while (src.len - i >= lanes) : (i += lanes) {
            const v: Vec = src[i..][0..lanes].*;
            const upper = (v -% @as(Vec, @splat('A'))) <= @as(Vec, @splat('Z' - 'A'));
            dst[i..][0..lanes].* = v | @select(u8, upper, @as(Vec, @splat(0x20)), @as(Vec, @splat(0)));
        }
    }
    for (src[i..], dst[i..]) |ch, *out| out.* = std.ascii.toLower(ch);
}

/// Find the next free bit in a little-endian free-space bitmap.
pub fn nextBitmapSet(bytes: []const u8, from: usize) ?usize {
    var i = from / 8;
    if (i >= bytes.len) return null;
    const head = bytes[i] & (@as(u8, 0xff) << @as(u3, @truncate(from)));
    if (head != 0) return i * 8 + @ctz(head);
    i += 1;
    if (comptime builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) {
        while (bytes.len - i >= lanes) : (i += lanes) {
            const v: Vec = bytes[i..][0..lanes].*;
            const mask: u16 = @bitCast(v != @as(Vec, @splat(0)));
            if (mask != 0) {
                i += @ctz(mask);
                return i * 8 + @ctz(bytes[i]);
            }
        }
    }
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] != 0) return i * 8 + @ctz(bytes[i]);
    }
    return null;
}

test "ASCII folding leaves punctuation and UTF-8 bytes unchanged" {
    var src: [256]u8 = undefined;
    for (&src, 0..) |*ch, i| ch.* = @intCast(i);
    var got: [254]u8 = undefined;
    lowerAscii(src[1..255], &got);
    for (src[1..255], got) |ch, actual| try std.testing.expectEqual(std.ascii.toLower(ch), actual);
}

test "unaligned sector scan detects zeroes and nonzero tails or vector lanes" {
    var data: [4098]u8 = @splat(0);
    const sector = data[1..4097];
    data[0] = 255;
    data[4097] = 255;
    try std.testing.expect(allZero(sector));
    for ([_]usize{ 0, 17, 63, 64, 4095 }) |i| {
        sector[i] = 1;
        try std.testing.expect(!allZero(sector));
        sector[i] = 0;
    }
    try std.testing.expect(allZero(sector[0..0]));
}

test "free-space bitmap skips empty vectors and honors partial first byte" {
    var bits: [44]u8 = @splat(0);
    bits[0] = 0b00010010;
    bits[35] = 0b01000001;
    bits[43] = 0b10000000;
    try std.testing.expectEqual(@as(?usize, 1), nextBitmapSet(&bits, 0));
    try std.testing.expectEqual(@as(?usize, 4), nextBitmapSet(&bits, 2));
    try std.testing.expectEqual(@as(?usize, 280), nextBitmapSet(&bits, 5));
    try std.testing.expectEqual(@as(?usize, 286), nextBitmapSet(&bits, 281));
    try std.testing.expectEqual(@as(?usize, 351), nextBitmapSet(&bits, 287));
    try std.testing.expectEqual(@as(?usize, null), nextBitmapSet(&bits, 352));
}
