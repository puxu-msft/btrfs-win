const std = @import("std");
const compress = @import("compress.zig");
const Allocator = std.mem.Allocator;
const CompressError = compress.CompressError;
const DecompressError = compress.DecompressError;

extern fn ZSTD_compressBound(usize) usize;
extern fn ZSTD_compress([*]u8, usize, [*]const u8, usize, c_int) usize;
extern fn ZSTD_isError(usize) c_uint;
extern fn ZSTD_findFrameCompressedSize([*]const u8, usize) usize;
extern fn ZSTD_decompress([*]u8, usize, [*]const u8, usize) usize;
extern fn compressBound(c_ulong) c_ulong;
extern fn compress2([*]u8, *c_ulong, [*]const u8, c_ulong, c_int) c_int;
extern fn uncompress([*]u8, *c_ulong, [*]const u8, c_ulong) c_int;
extern fn btrfs_lzo_compress([*]const u8, usize, [*]u8, *usize) c_int;
extern fn btrfs_lzo_decompress([*]const u8, usize, [*]u8, *usize) c_int;

pub fn compressZstd(allocator: Allocator, src: []const u8) CompressError![]u8 {
    const bound = ZSTD_compressBound(src.len);
    if (ZSTD_isError(bound) != 0) return error.CompressFailed;
    var out = try std.ArrayList(u8).initCapacity(allocator, bound);
    errdefer out.deinit(allocator);
    const n = ZSTD_compress(out.allocatedSlice().ptr, bound, src.ptr, src.len, 3);
    if (ZSTD_isError(n) != 0) return error.CompressFailed;
    out.items.len = n;
    return out.toOwnedSlice(allocator);
}

pub fn decompressZstd(allocator: Allocator, src: []const u8, expected_len: usize) DecompressError![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, expected_len);
    errdefer out.deinit(allocator);
    var rest = src;
    // Btrfs sector padding is all-zero bytes following the final Zstd frame.
    while (rest.len != 0) {
        const frame_len = ZSTD_findFrameCompressedSize(rest.ptr, rest.len);
        if (ZSTD_isError(frame_len) != 0 or frame_len == 0) return error.CorruptCompressedData;
        const dest = out.unusedCapacitySlice();
        const n = ZSTD_decompress(dest.ptr, dest.len, rest.ptr, frame_len);
        if (ZSTD_isError(n) != 0) return error.CorruptCompressedData;
        out.items.len += n;
        rest = rest[frame_len..];
        if (out.items.len == expected_len) {
            if (!std.mem.allEqual(u8, rest, 0)) return error.CorruptCompressedData;
            return out.toOwnedSlice(allocator);
        }
    }
    return error.CorruptCompressedData;
}

pub fn compressZlib(allocator: Allocator, src: []const u8) CompressError![]u8 {
    const len = std.math.cast(c_ulong, src.len) orelse return error.CompressFailed;
    var size = compressBound(len);
    var out = try std.ArrayList(u8).initCapacity(allocator, size);
    errdefer out.deinit(allocator);
    switch (compress2(out.allocatedSlice().ptr, &size, src.ptr, len, -1)) {
        0 => {},
        -4 => return error.OutOfMemory,
        else => return error.CompressFailed,
    }
    out.items.len = size;
    return out.toOwnedSlice(allocator);
}

pub fn decompressZlib(allocator: Allocator, src: []const u8, expected_len: usize) DecompressError![]u8 {
    const len = std.math.cast(c_ulong, src.len) orelse return error.CorruptCompressedData;
    var size = std.math.cast(c_ulong, expected_len) orelse return error.CorruptCompressedData;
    var out = try std.ArrayList(u8).initCapacity(allocator, expected_len);
    errdefer out.deinit(allocator);
    switch (uncompress(out.allocatedSlice().ptr, &size, src.ptr, len)) {
        0 => {},
        -4 => return error.OutOfMemory,
        else => return error.CorruptCompressedData,
    }
    if (size != expected_len) return error.CorruptCompressedData;
    out.items.len = size;
    return out.toOwnedSlice(allocator);
}

pub fn compressLzoPage(allocator: Allocator, src: []const u8, out: *std.ArrayList(u8)) CompressError!void {
    var size = src.len + src.len / 16 + 64 + 3;
    try out.ensureUnusedCapacity(allocator, size);
    if (btrfs_lzo_compress(src.ptr, src.len, out.unusedCapacitySlice().ptr, &size) != 0) return error.CompressFailed;
    out.items.len += size;
}

pub fn decompressLzoPage(allocator: Allocator, src: []const u8, max_out: usize) DecompressError![]u8 {
    var size = max_out;
    var out = try std.ArrayList(u8).initCapacity(allocator, size);
    errdefer out.deinit(allocator);
    if (btrfs_lzo_decompress(src.ptr, src.len, out.allocatedSlice().ptr, &size) != 0) return error.CorruptCompressedData;
    out.items.len = size;
    return out.toOwnedSlice(allocator);
}
