const std = @import("std");
const c = @import("constants.zig");

pub const DecompressError = error{
    UnsupportedCompression,
    CorruptCompressedData,
    OutOfMemory,
};

/// Decompresses a Btrfs extent (none, zlib, zstd, or lzo) into a newly allocated buffer of up to expected_len bytes.
pub fn decompressExtent(
    allocator: std.mem.Allocator,
    algo: u8,
    src: []const u8,
    expected_len: usize,
    sector_size: usize,
) DecompressError![]u8 {
    return switch (algo) {
        c.compress_none => {
            const out = try allocator.alloc(u8, expected_len);
            @memset(out, 0);
            const copy_len = @min(out.len, src.len);
            @memcpy(out[0..copy_len], src[0..copy_len]);
            return out;
        },
        c.compress_zlib => decompressZlib(allocator, src, expected_len),
        c.compress_zstd => decompressZstd(allocator, src, expected_len),
        c.compress_lzo => decompressBtrfsLzo(allocator, src, expected_len, sector_size),
        else => DecompressError.UnsupportedCompression,
    };
}

fn decompressZlib(allocator: std.mem.Allocator, src: []const u8, expected_len: usize) DecompressError![]u8 {
    var out = std.Io.Writer.Allocating.initCapacity(allocator, @max(expected_len, 4096)) catch return DecompressError.OutOfMemory;
    errdefer out.deinit();

    var in: std.Io.Reader = .fixed(src);
    var flate_stream: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
    _ = flate_stream.reader.streamRemaining(&out.writer) catch |err| switch (err) {
        error.WriteFailed => return DecompressError.OutOfMemory,
        error.ReadFailed => {
            if (out.written().len == 0) return DecompressError.CorruptCompressedData;
        },
    };

    const full = out.toOwnedSlice() catch return DecompressError.OutOfMemory;
    if (full.len > expected_len) {
        const trimmed = allocator.realloc(full, expected_len) catch full[0..expected_len];
        return trimmed;
    }
    return full;
}

fn decompressZstd(allocator: std.mem.Allocator, src: []const u8, expected_len: usize) DecompressError![]u8 {
    // Btrfs zstd extents use max window 128 KiB (ZSTD_BTRFS_MAX_WINDOWLOG=17); fall back to 8 MiB if needed.
    return decompressZstdWithWindow(allocator, src, expected_len, 128 * 1024) catch |err| {
        if (err == DecompressError.CorruptCompressedData) {
            return decompressZstdWithWindow(allocator, src, expected_len, std.compress.zstd.default_window_len);
        }
        return err;
    };
}

fn decompressZstdWithWindow(allocator: std.mem.Allocator, src: []const u8, expected_len: usize, window_len: u32) DecompressError![]u8 {
    const cap = @max(expected_len, @as(usize, window_len) + std.compress.zstd.block_size_max);
    var out = std.Io.Writer.Allocating.initCapacity(allocator, cap) catch return DecompressError.OutOfMemory;
    errdefer out.deinit();

    var in: std.Io.Reader = .fixed(src);
    var zstd_stream: std.compress.zstd.Decompress = .init(&in, &.{}, .{
        .window_len = window_len,
    });

    // Btrfs pads compressed extents with trailing zeroes to sector alignment.
    // Decode frames until EndOfStream, expected_len reached, or trailing zero padding after a complete frame.
    while (out.written().len < expected_len) {
        const n = zstd_stream.reader.stream(&out.writer, .unlimited) catch |err| switch (err) {
            error.EndOfStream => break,
            error.WriteFailed => return DecompressError.OutOfMemory,
            error.ReadFailed => {
                if (zstd_stream.err) |zerr| {
                    if (zerr == error.BadMagic and out.written().len > 0) {
                        break;
                    }
                }
                return DecompressError.CorruptCompressedData;
            },
        };
        if (n == 0 and out.written().len >= expected_len) break;
    }

    const full = out.toOwnedSlice() catch return DecompressError.OutOfMemory;
    if (full.len > expected_len) {
        const trimmed = allocator.realloc(full, expected_len) catch full[0..expected_len];
        return trimmed;
    }
    return full;
}

/// Decodes Btrfs-framed LZO1X-1 streams:
///   [0..4): total_len (u32 LE, including this 4-byte header)
///   Followed by segments: [seg_len u32 LE][LZO1X-1 payload of seg_len bytes].
///   If remaining bytes before the next sector/page boundary are < 4, padding skips to the next boundary.
fn decompressBtrfsLzo(
    allocator: std.mem.Allocator,
    src: []const u8,
    expected_len: usize,
    sector_size_in: usize,
) DecompressError![]u8 {
    if (src.len < 4) return DecompressError.CorruptCompressedData;
    const sector_size = if (sector_size_in == 0) 4096 else sector_size_in;
    const total_len: usize = std.mem.readInt(u32, src[0..4], .little);
    if (total_len < 4 or total_len > src.len) return DecompressError.CorruptCompressedData;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, expected_len);

    var pos: usize = 4;
    while (pos < total_len) {
        const rem_in_page = sector_size - (pos % sector_size);
        if (rem_in_page < 4) {
            pos += rem_in_page;
        }
        if (pos >= total_len) break;
        if (pos + 4 > total_len) return DecompressError.CorruptCompressedData;
        const seg_len: usize = std.mem.readInt(u32, src[pos..][0..4], .little);
        pos += 4;
        if (seg_len == 0 or pos + seg_len > total_len) return DecompressError.CorruptCompressedData;

        const seg_out = try decompressLzo1x(allocator, src[pos .. pos + seg_len], sector_size);
        defer allocator.free(seg_out);
        try out.appendSlice(allocator, seg_out);
        pos += seg_len;
        if (out.items.len >= expected_len) break;
    }

    if (out.items.len > expected_len) {
        out.shrinkRetainingCapacity(expected_len);
    }
    return out.toOwnedSlice(allocator);
}

/// Safe pure-Zig LZO1X-1 decompressor matching the Linux kernel bitstream format.
pub fn decompressLzo1x(allocator: std.mem.Allocator, src: []const u8, max_out: usize) DecompressError![]u8 {
    if (src.len == 0) return DecompressError.CorruptCompressedData;
    const m2_max_offset: usize = 0x0800;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, max_out);

    var ip: usize = 0;
    const in_len = src.len;

    const Helpers = struct {
        fn readExtLen(buf: []const u8, p: *usize, base: usize) DecompressError!usize {
            var n: usize = 0;
            while (p.* < buf.len and buf[p.*] == 0) {
                n += 255;
                p.* += 1;
            }
            if (p.* >= buf.len) return DecompressError.CorruptCompressedData;
            n += base + buf[p.*];
            p.* += 1;
            return n;
        }

        fn copyLiterals(alloc: std.mem.Allocator, dst: *std.ArrayList(u8), buf: []const u8, p: *usize, n: usize, limit: usize) DecompressError!void {
            if (p.* + n > buf.len) return DecompressError.CorruptCompressedData;
            if (dst.items.len + n > limit) return DecompressError.CorruptCompressedData;
            try dst.appendSlice(alloc, buf[p.* .. p.* + n]);
            p.* += n;
        }

        fn copyMatch(alloc: std.mem.Allocator, dst: *std.ArrayList(u8), dist: usize, length: usize, limit: usize) DecompressError!void {
            if (dist == 0 or dist > dst.items.len) return DecompressError.CorruptCompressedData;
            if (dst.items.len + length > limit) return DecompressError.CorruptCompressedData;
            var i: usize = 0;
            while (i < length) : (i += 1) {
                const b = dst.items[dst.items.len - dist];
                try dst.append(alloc, b);
            }
        }
    };

    var t: usize = 0;
    var skip_to_match = false;
    var skip_to_first_literal = false;

    if (src[ip] > 17) {
        t = src[ip] - 17;
        ip += 1;
        if (t < 4) {
            try Helpers.copyLiterals(allocator, &out, src, &ip, t, max_out);
            if (ip >= in_len) return DecompressError.CorruptCompressedData;
            t = src[ip];
            ip += 1;
            skip_to_match = true;
        } else {
            try Helpers.copyLiterals(allocator, &out, src, &ip, t, max_out);
            skip_to_first_literal = true;
        }
    }

    while (true) {
        if (!skip_to_match and !skip_to_first_literal) {
            if (ip >= in_len) return DecompressError.CorruptCompressedData;
            t = src[ip];
            ip += 1;
            if (t >= 16) {
                skip_to_match = true;
            } else {
                if (t == 0) {
                    t = try Helpers.readExtLen(src, &ip, 15);
                }
                try Helpers.copyLiterals(allocator, &out, src, &ip, t + 3, max_out);
                skip_to_first_literal = true;
            }
        }

        if (skip_to_first_literal) {
            skip_to_first_literal = false;
            if (ip >= in_len) return DecompressError.CorruptCompressedData;
            t = src[ip];
            ip += 1;
            if (t >= 16) {
                skip_to_match = true;
            } else {
                if (ip >= in_len) return DecompressError.CorruptCompressedData;
                const dist = 1 + m2_max_offset + (t >> 2) + (@as(usize, src[ip]) << 2);
                ip += 1;
                try Helpers.copyMatch(allocator, &out, dist, 3, max_out);
                const state = src[ip - 2] & 3;
                if (state == 0) continue;
                try Helpers.copyLiterals(allocator, &out, src, &ip, state, max_out);
                if (ip >= in_len) return DecompressError.CorruptCompressedData;
                t = src[ip];
                ip += 1;
                skip_to_match = true;
            }
        }

        while (skip_to_match) {
            skip_to_match = false;
            var dist: usize = 0;
            var length: usize = 0;

            if (t >= 64) {
                if (ip >= in_len) return DecompressError.CorruptCompressedData;
                dist = 1 + ((t >> 2) & 7) + (@as(usize, src[ip]) << 3);
                ip += 1;
                length = (t >> 5) - 1 + 2;
            } else if (t >= 32) {
                length = t & 31;
                if (length == 0) {
                    length = try Helpers.readExtLen(src, &ip, 31);
                }
                length += 2;
                if (ip + 2 > in_len) return DecompressError.CorruptCompressedData;
                const next2: usize = std.mem.readInt(u16, src[ip..][0..2], .little);
                ip += 2;
                dist = 1 + (next2 >> 2);
            } else if (t >= 16) {
                dist = (t & 8) << 11;
                length = t & 7;
                if (length == 0) {
                    length = try Helpers.readExtLen(src, &ip, 7);
                }
                length += 2;
                if (ip + 2 > in_len) return DecompressError.CorruptCompressedData;
                const next2: usize = std.mem.readInt(u16, src[ip..][0..2], .little);
                ip += 2;
                dist += next2 >> 2;
                if (dist == 0) {
                    return out.toOwnedSlice(allocator);
                }
                dist += 0x4000;
            } else {
                if (ip >= in_len) return DecompressError.CorruptCompressedData;
                dist = 1 + (t >> 2) + (@as(usize, src[ip]) << 2);
                ip += 1;
                length = 2;
            }

            try Helpers.copyMatch(allocator, &out, dist, length, max_out);

            const state = src[ip - 2] & 3;
            if (state == 0) break;
            try Helpers.copyLiterals(allocator, &out, src, &ip, state, max_out);
            if (ip >= in_len) return DecompressError.CorruptCompressedData;
            t = src[ip];
            ip += 1;
            skip_to_match = true;
        }
    }
}
