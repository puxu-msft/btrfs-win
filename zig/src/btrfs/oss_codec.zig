const std = @import("std");
const compress = @import("compress.zig");
const Allocator = std.mem.Allocator;
const CompressError = compress.CompressError;
const DecompressError = compress.DecompressError;

const ZSTD_CCtx = opaque {};
extern fn ZSTD_createCCtx() ?*ZSTD_CCtx;
extern fn ZSTD_freeCCtx(*ZSTD_CCtx) usize;
extern fn ZSTD_compressCCtx(*ZSTD_CCtx, [*]u8, usize, [*]const u8, usize, c_int) usize;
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

/// Reusable per-thread ZSTD_CCtx wrapper (avoids per-extent malloc/free of Zstd hash tables).
pub const ZstdThreadCtx = struct {
    cctx: ?*ZSTD_CCtx = null,

    pub fn init() ZstdThreadCtx {
        return .{ .cctx = ZSTD_createCCtx() };
    }

    pub fn deinit(self: *ZstdThreadCtx) void {
        if (self.cctx) |ctx| {
            _ = ZSTD_freeCCtx(ctx);
            self.cctx = null;
        }
    }
};

/// Zero-allocation Zstd compression directly into `dest` using reusable `ZSTD_CCtx` when provided.
/// Returns compressed length if it fits inside `dest`, or null if incompressible / exceeds `dest.len`.
pub fn tryCompressZstdInto(ctx_opt: ?*ZstdThreadCtx, src: []const u8, dest: []u8) ?usize {
    if (dest.len == 0) return null;
    const n = if (ctx_opt) |ctx| blk: {
        if (ctx.cctx == null) ctx.cctx = ZSTD_createCCtx();
        if (ctx.cctx) |cctx| {
            break :blk ZSTD_compressCCtx(cctx, dest.ptr, dest.len, src.ptr, src.len, 3);
        }
        break :blk ZSTD_compress(dest.ptr, dest.len, src.ptr, src.len, 3);
    } else ZSTD_compress(dest.ptr, dest.len, src.ptr, src.len, 3);
    if (ZSTD_isError(n) != 0 or n == 0 or n > dest.len) return null;
    return n;
}

/// Zero-allocation zlib-ng compression directly into `dest`.
pub fn tryCompressZlibInto(src: []const u8, dest: []u8) ?usize {
    const src_len = std.math.cast(c_ulong, src.len) orelse return null;
    var dst_len = std.math.cast(c_ulong, dest.len) orelse return null;
    if (compress2(dest.ptr, &dst_len, src.ptr, src_len, -1) != 0) return null;
    if (dst_len == 0 or dst_len > dest.len) return null;
    return @intCast(dst_len);
}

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
