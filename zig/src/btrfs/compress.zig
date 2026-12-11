const std = @import("std");
const c = @import("constants.zig");
const zstd_encode = @import("zstd_encode.zig");
pub const codec_backend = @import("backend_options").codec_backend;

const BuiltinCodec = struct {
    pub const ZstdThreadCtx = struct {
        pub fn init() @This() {
            return .{};
        }
        pub fn deinit(_: *@This()) void {}
    };

    const compressZlib = builtinCompressZlib;
    const decompressZlib = builtinDecompressZlib;
    const decompressZstd = builtinDecompressZstd;
    const compressLzoPage = compressLzo1xInto;
    const decompressLzoPage = decompressLzo1x;

    fn compressZstd(allocator: std.mem.Allocator, src: []const u8) CompressError![]u8 {
        return zstd_encode.compress(allocator, src);
    }

    pub fn tryCompressZstdInto(_: ?*ZstdThreadCtx, src: []const u8, dest: []u8) ?usize {
        // Fallback through page allocator only for builtin backend.
        const out = zstd_encode.compress(std.heap.page_allocator, src) catch return null;
        defer std.heap.page_allocator.free(out);
        if (out.len == 0 or out.len > dest.len) return null;
        @memcpy(dest[0..out.len], out);
        return out.len;
    }

    pub fn tryCompressZlibInto(src: []const u8, dest: []u8) ?usize {
        const out = builtinCompressZlib(std.heap.page_allocator, src) catch return null;
        defer std.heap.page_allocator.free(out);
        if (out.len == 0 or out.len > dest.len) return null;
        @memcpy(dest[0..out.len], out);
        return out.len;
    }
};

const CodecBackend = switch (codec_backend) {
    .oss => @import("oss_codec.zig"),
    .builtin => BuiltinCodec,
};

pub const max_compressed_extent_bytes: usize = 128 * 1024;
pub const ThreadCompressCtx = CodecBackend.ZstdThreadCtx;

/// Fast compressibility micro-probe (~1.5 us per 128 KiB) inspired by Linux btrfs_compress_heuristic.
/// Samples 16 evenly spaced 256-byte windows (4 KiB total) to measure byte alphabet spread and 4-byte repetition.
/// Returns false only when data exhibits near-uniform high entropy (>= 244 distinct byte values)
/// AND negligible 4-byte matches (< 16 hits out of 1024 probes), letting incompressible data skip codec overhead
/// and coalesce into large uncompressed extents up to 8 MiB.
pub fn isLikelyCompressible(src: []const u8) bool {
    const len = src.len;
    if (len < 8192) return true;

    const num_samples: usize = 16;
    const sample_len: usize = 256;
    const stride = (len - sample_len) / (num_samples - 1);

    var seen: [256]u8 = @splat(0);
    var hash_table: [256]u32 = @splat(0);
    var unique_bytes: usize = 0;
    var match_hits: usize = 0;

    for (0..num_samples) |s| {
        const win = src[s * stride .. s * stride + sample_len];
        for (win) |b| {
            if (seen[b] == 0) {
                seen[b] = 1;
                unique_bytes += 1;
            }
        }
        var i: usize = 0;
        while (i + 4 <= sample_len) : (i += 4) {
            const v = std.mem.readInt(u32, win[i..][0..4], .little);
            if (v == 0) {
                match_hits += 1;
            } else {
                const h: usize = @intCast(((v *% 2654435761) >> 24) & 0xFF);
                if (hash_table[h] == v) {
                    match_hits += 1;
                } else {
                    hash_table[h] = v;
                }
            }
        }
    }

    return unique_bytes < 244 or match_hits >= 16;
}

/// Attempts to compress `src` (<= 128 KiB) into `dest`, succeeding ONLY when sector-aligned output
/// strictly saves at least one full sector. Trailing padding up to the returned disk length is zero-filled.
pub fn tryCompressExtentInto(
    ctx_opt: ?*ThreadCompressCtx,
    allocator: std.mem.Allocator,
    algo: u8,
    src: []const u8,
    sector_size: usize,
    dest: []u8,
) ?usize {
    if (algo == c.compress_none or src.len <= sector_size or src.len > max_compressed_extent_bytes) return null;
    const uncomp_aligned = ((src.len + sector_size - 1) / sector_size) * sector_size;
    if (uncomp_aligned <= sector_size) return null;
    const max_allowed = uncomp_aligned - sector_size;
    if (dest.len < max_allowed) return null;

    const comp_len: usize = switch (algo) {
        c.compress_zstd => CodecBackend.tryCompressZstdInto(ctx_opt, src, dest[0..max_allowed]) orelse return null,
        c.compress_zlib => CodecBackend.tryCompressZlibInto(src, dest[0..max_allowed]) orelse return null,
        c.compress_lzo => blk: {
            const lzo_out = compressBtrfsLzo(CodecBackend, allocator, src, sector_size) catch return null;
            defer allocator.free(lzo_out);
            if (lzo_out.len == 0 or lzo_out.len > max_allowed) return null;
            @memcpy(dest[0..lzo_out.len], lzo_out);
            break :blk lzo_out.len;
        },
        else => return null,
    };

    if (comp_len == 0 or comp_len > max_allowed) return null;
    const aligned = ((comp_len + sector_size - 1) / sector_size) * sector_size;
    if (aligned >= uncomp_aligned or aligned > dest.len) return null;
    if (aligned > comp_len) @memset(dest[comp_len..aligned], 0);
    return aligned;
}

/// Attempts to compress a small single-sector inline file payload (`src.len <= sector_size`).
/// Returns an owned compressed slice allocated from `allocator` ONLY when the compressed length
/// is strictly smaller than `src.len` AND fits within `max_inline`.
pub fn tryCompressInline(
    allocator: std.mem.Allocator,
    algo: u8,
    src: []const u8,
    sector_size_in: usize,
    max_inline: usize,
) !?[]u8 {
    if (algo == c.compress_none or src.len <= 1 or max_inline == 0) return null;
    const sector_size = if (sector_size_in == 0) 4096 else sector_size_in;
    if (src.len > sector_size) return null;

    const max_allowed = @min(src.len - 1, max_inline);
    if (max_allowed == 0) return null;

    if (algo == c.compress_lzo) {
        const lzo_out = compressBtrfsLzo(CodecBackend, allocator, src, sector_size) catch |err| switch (err) {
            CompressError.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (lzo_out.len == 0 or lzo_out.len > max_allowed) {
            allocator.free(lzo_out);
            return null;
        }
        return lzo_out;
    }

    var stack_buf: [2048]u8 = undefined;
    const heap_buf: ?[]u8 = if (max_allowed > stack_buf.len) try allocator.alloc(u8, max_allowed) else null;
    defer if (heap_buf) |hb| allocator.free(hb);
    const dest = if (heap_buf) |hb| hb else stack_buf[0..max_allowed];

    const comp_len_opt: ?usize = switch (algo) {
        c.compress_zstd => CodecBackend.tryCompressZstdInto(null, src, dest),
        c.compress_zlib => CodecBackend.tryCompressZlibInto(src, dest),
        else => return null,
    };
    const comp_len = comp_len_opt orelse return null;
    if (comp_len == 0 or comp_len > max_allowed) return null;
    return try allocator.dupe(u8, dest[0..comp_len]);
}

pub const DecompressError = error{
    UnsupportedCompression,
    CorruptCompressedData,
    OutOfMemory,
};

pub const CompressError = error{
    UnsupportedCompression,
    CompressFailed,
    OutOfMemory,
};

pub fn parseCompressAlgo(name: []const u8) ?u8 {
    if (std.ascii.eqlIgnoreCase(name, "none") or name.len == 0) return c.compress_none;
    if (std.ascii.eqlIgnoreCase(name, "zlib")) return c.compress_zlib;
    if (std.ascii.eqlIgnoreCase(name, "lzo")) return c.compress_lzo;
    if (std.ascii.eqlIgnoreCase(name, "zstd")) return c.compress_zstd;
    return null;
}

pub fn compressAlgoName(algo: u8) []const u8 {
    return switch (algo) {
        c.compress_none => "none",
        c.compress_zlib => "zlib",
        c.compress_lzo => "lzo",
        c.compress_zstd => "zstd",
        else => "unknown",
    };
}

/// Compresses a Btrfs extent payload (up to 128 KiB) using the selected backend.
pub fn compressExtent(
    allocator: std.mem.Allocator,
    algo: u8,
    src: []const u8,
    sector_size: usize,
) CompressError![]u8 {
    return compressExtentWith(CodecBackend, allocator, algo, src, sector_size);
}

fn compressExtentWith(comptime Backend: type, allocator: std.mem.Allocator, algo: u8, src: []const u8, sector_size: usize) CompressError![]u8 {
    return switch (algo) {
        c.compress_none => allocator.dupe(u8, src) catch return CompressError.OutOfMemory,
        c.compress_zlib => Backend.compressZlib(allocator, src),
        c.compress_lzo => compressBtrfsLzo(Backend, allocator, src, sector_size),
        c.compress_zstd => Backend.compressZstd(allocator, src),
        else => CompressError.UnsupportedCompression,
    };
}

fn builtinCompressZlib(allocator: std.mem.Allocator, src: []const u8) CompressError![]u8 {
    var out = std.Io.Writer.Allocating.initCapacity(allocator, @max(@as(usize, 64), src.len / 2 + 64)) catch return CompressError.OutOfMemory;
    errdefer out.deinit();

    const win_buf = allocator.alloc(u8, std.compress.flate.max_window_len) catch return CompressError.OutOfMemory;
    defer allocator.free(win_buf);

    // std.compress.flate.Compress is ~224 KiB; allocate on heap to avoid stack pressure.
    const comp = allocator.create(std.compress.flate.Compress) catch return CompressError.OutOfMemory;
    defer allocator.destroy(comp);

    comp.* = std.compress.flate.Compress.init(&out.writer, win_buf, .zlib, .default) catch return CompressError.CompressFailed;
    comp.writer.writeAll(src) catch return CompressError.CompressFailed;
    comp.finish() catch return CompressError.CompressFailed;
    return out.toOwnedSlice() catch return CompressError.OutOfMemory;
}

/// Encodes `src` into Btrfs's paged LZO1X-1 format:
///   [0..4): total_len (u32 LE, including this 4-byte header)
///   For each `sector_size` (4 KiB) input page:
///     If remaining bytes before the next `sector_size` boundary in the output stream are < 4,
///     pad zeroes up to that boundary (Linux fs/btrfs/lzo.c rule).
///     Write [seg_len u32 LE][LZO1X-1 compressed bytes].
fn compressBtrfsLzo(comptime Backend: type, allocator: std.mem.Allocator, src: []const u8, sector_size_in: usize) CompressError![]u8 {
    const sector_size = if (sector_size_in == 0) 4096 else sector_size_in;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, src.len / 2 + 64);

    // Reserve 4-byte total_len header
    try out.appendSlice(allocator, &.{ 0, 0, 0, 0 });

    var seg_buf: std.ArrayList(u8) = .empty;
    defer seg_buf.deinit(allocator);

    var off: usize = 0;
    while (off < src.len) {
        const rem_in_page = sector_size - (out.items.len % sector_size);
        if (rem_in_page < 4) {
            try out.appendNTimes(allocator, 0, rem_in_page);
        }

        const page_end = @min(off + sector_size, src.len);
        seg_buf.clearRetainingCapacity();
        try Backend.compressLzoPage(allocator, src[off..page_end], &seg_buf);

        var len_le: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_le, @intCast(seg_buf.items.len), .little);
        try out.appendSlice(allocator, &len_le);
        try out.appendSlice(allocator, seg_buf.items);
        off = page_end;
    }

    std.mem.writeInt(u32, out.items[0..4], @intCast(out.items.len), .little);
    return out.toOwnedSlice(allocator);
}

fn appendLzoExtLen(alloc: std.mem.Allocator, out: *std.ArrayList(u8), rem_in: usize) std.mem.Allocator.Error!void {
    var rem = rem_in;
    while (rem > 255) {
        try out.append(alloc, 0);
        rem -= 255;
    }
    try out.append(alloc, @intCast(rem));
}

/// Pure-Zig LZO1X-1 compressor producing bitstreams 100% compatible with Linux kernel `lzo1x_decompress_safe`.
pub fn compressLzo1xInto(allocator: std.mem.Allocator, src: []const u8, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    const m2_max_offset: usize = 0x0800;
    const m3_max_offset: usize = 0x4000;
    const m4_max_offset: usize = 0xbfff;

    if (src.len == 0) {
        try out.appendSlice(allocator, &.{ 17, 0, 0 });
        return;
    }

    var dict: [4096]u32 = @splat(0);
    var have_dict: [4096]bool = @splat(false);

    var anchor: usize = 0;
    var ip: usize = 0;
    var prev_match_state_pos: ?usize = null; // byte index in `out` whose low 2 bits hold trailing literal state (0..3)
    var first_token = true;

    const emitLiterals = struct {
        fn call(
            alloc: std.mem.Allocator,
            dst: *std.ArrayList(u8),
            lits: []const u8,
            state_pos: *?usize,
            is_first: *bool,
        ) std.mem.Allocator.Error!void {
            if (lits.len == 0) {
                state_pos.* = null;
                return;
            }
            if (lits.len <= 3) {
                if (state_pos.*) |sp| {
                    // Encode 1..3 trailing literals directly into previous match's state bits!
                    dst.items[sp] |= @as(u8, @intCast(lits.len));
                    try dst.appendSlice(alloc, lits);
                    state_pos.* = null;
                    is_first.* = false;
                    return;
                }
                // Very start of stream with 1..3 literals: emit 17 + lit_len
                std.debug.assert(is_first.*);
                try dst.append(alloc, @intCast(17 + lits.len));
                try dst.appendSlice(alloc, lits);
                state_pos.* = null;
                is_first.* = false;
                return;
            }

            // >= 4 literals
            state_pos.* = null;
            if (is_first.* and lits.len <= 238) {
                try dst.append(alloc, @intCast(17 + lits.len));
            } else if (lits.len <= 18) {
                try dst.append(alloc, @intCast(lits.len - 3));
            } else {
                try dst.append(alloc, 0);
                try appendLzoExtLen(alloc, dst, lits.len - 18);
            }
            try dst.appendSlice(alloc, lits);
            is_first.* = false;
        }
    }.call;

    const limit = if (src.len >= 4) src.len - 4 else 0;
    while (src.len >= 4 and ip <= limit) {
        const v = std.mem.readInt(u32, src[ip..][0..4], .little);
        const h: usize = @intCast((v *% 0x1824429D) >> 20);
        const has_prev = have_dict[h];
        const cand: usize = dict[h];
        dict[h] = @intCast(ip);
        have_dict[h] = true;

        if (has_prev and ip > cand) {
            const dist = ip - cand;
            if (dist <= m4_max_offset and
                src[cand] == src[ip] and
                src[cand + 1] == src[ip + 1] and
                src[cand + 2] == src[ip + 2])
            {
                var ml: usize = 3;
                while (ip + ml < src.len and src[cand + ml] == src[ip + ml]) : (ml += 1) {}

                // M2 requires dist <= 0x0800 and ml <= 8; M3/M4 require ml >= 3 (dist <= 0x4000 / 0xbfff).
                // Note: if lit_len is 1..3 and we have no prev match and not first_token, we can't emit 1..3 raw literals;
                // however after any match prev_match_state_pos IS set, and at start first_token IS true!
                const lits = src[anchor..ip];
                try emitLiterals(allocator, out, lits, &prev_match_state_pos, &first_token);

                if (ml <= 8 and dist <= m2_max_offset) {
                    // M2: [((ml-1)<<5) | ((d&7)<<2), d>>3], state in low 2 bits of first byte (ip-2)!
                    const d = dist - 1;
                    const state_idx = out.items.len;
                    try out.append(allocator, @intCast(((ml - 1) << 5) | ((d & 7) << 2)));
                    try out.append(allocator, @intCast(d >> 3));
                    prev_match_state_pos = state_idx;
                } else if (dist <= m3_max_offset) {
                    // M3: [32 | (ml-2 or 0+ext)], le16((d<<2) | state); state in low byte of u16 (ip-2)!
                    const m_len = ml - 2;
                    if (m_len <= 31) {
                        try out.append(allocator, @intCast(32 | m_len));
                    } else {
                        try out.append(allocator, 32);
                        try appendLzoExtLen(allocator, out, m_len - 31);
                    }
                    const d: u16 = @intCast((dist - 1) << 2);
                    const state_idx = out.items.len;
                    try out.append(allocator, @truncate(d));
                    try out.append(allocator, @truncate(d >> 8));
                    prev_match_state_pos = state_idx;
                } else {
                    // M4: dist in [0x4001..0xbfff]
                    const d_adj = dist - 0x4000;
                    const m_len = ml - 2;
                    const hi_bit: u8 = @intCast((d_adj & 0x4000) >> 11);
                    if (m_len <= 7) {
                        try out.append(allocator, @intCast(16 | hi_bit | m_len));
                    } else {
                        try out.append(allocator, @intCast(16 | hi_bit));
                        try appendLzoExtLen(allocator, out, m_len - 7);
                    }
                    const d: u16 = @intCast((d_adj & 0x3fff) << 2);
                    const state_idx = out.items.len;
                    try out.append(allocator, @truncate(d));
                    try out.append(allocator, @truncate(d >> 8));
                    prev_match_state_pos = state_idx;
                }

                first_token = false;
                ip += ml;
                anchor = ip;
                continue;
            }
        }
        ip += 1;
    }

    // Flush trailing literals
    const rem_lits = src[anchor..];
    try emitLiterals(allocator, out, rem_lits, &prev_match_state_pos, &first_token);

    // Emit M4 EOF marker: 0x11, 0x00, 0x00
    try out.appendSlice(allocator, &.{ 17, 0, 0 });
}

/// Decompresses a Btrfs extent (none, zlib, zstd, or lzo) into a newly allocated buffer of up to expected_len bytes.
pub fn decompressExtent(
    allocator: std.mem.Allocator,
    algo: u8,
    src: []const u8,
    expected_len: usize,
    sector_size: usize,
) DecompressError![]u8 {
    return decompressExtentWith(CodecBackend, allocator, algo, src, expected_len, sector_size);
}

fn decompressExtentWith(comptime Backend: type, allocator: std.mem.Allocator, algo: u8, src: []const u8, expected_len: usize, sector_size: usize) DecompressError![]u8 {
    return switch (algo) {
        c.compress_none => {
            const out = try allocator.alloc(u8, expected_len);
            @memset(out, 0);
            const copy_len = @min(out.len, src.len);
            @memcpy(out[0..copy_len], src[0..copy_len]);
            return out;
        },
        c.compress_zlib => Backend.decompressZlib(allocator, src, expected_len),
        c.compress_zstd => Backend.decompressZstd(allocator, src, expected_len),
        c.compress_lzo => decompressBtrfsLzo(Backend, allocator, src, expected_len, sector_size),
        else => DecompressError.UnsupportedCompression,
    };
}

fn builtinDecompressZlib(allocator: std.mem.Allocator, src: []const u8, expected_len: usize) DecompressError![]u8 {
    var out = std.Io.Writer.Allocating.initCapacity(allocator, @max(expected_len, 4096)) catch return DecompressError.OutOfMemory;
    errdefer out.deinit();

    var in: std.Io.Reader = .fixed(src);
    var flate_stream: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
    while (true) {
        const cap_left = (expected_len + 1) -| out.written().len;
        if (cap_left == 0) return DecompressError.CorruptCompressedData;
        const n = flate_stream.reader.stream(&out.writer, .limited(cap_left)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.WriteFailed => return DecompressError.OutOfMemory,
            error.ReadFailed => return DecompressError.CorruptCompressedData,
        };
        if (out.written().len > expected_len) return DecompressError.CorruptCompressedData;
        if (n == 0) break;
    }

    if (out.written().len != expected_len) return DecompressError.CorruptCompressedData;
    return out.toOwnedSlice() catch return DecompressError.OutOfMemory;
}

fn builtinDecompressZstd(allocator: std.mem.Allocator, src: []const u8, expected_len: usize) DecompressError![]u8 {
    // Btrfs zstd extents use max window 128 KiB (ZSTD_BTRFS_MAX_WINDOWLOG=17); fall back to 8 MiB only if
    // the 128 KiB window cannot fit the frame header's window size.
    return decompressZstdWithWindow(allocator, src, expected_len, 128 * 1024) catch |err| {
        if (err == DecompressError.CorruptCompressedData) {
            return decompressZstdWithWindow(allocator, src, expected_len, std.compress.zstd.default_window_len);
        }
        return err;
    };
}

fn decompressZstdWithWindow(allocator: std.mem.Allocator, src: []const u8, expected_len: usize, window_len: u32) DecompressError![]u8 {
    const cap = @max(expected_len + 1, @as(usize, window_len) + std.compress.zstd.block_size_max);
    var out = std.Io.Writer.Allocating.initCapacity(allocator, cap) catch return DecompressError.OutOfMemory;
    errdefer out.deinit();

    var in: std.Io.Reader = .fixed(src);
    var zstd_stream: std.compress.zstd.Decompress = .init(&in, &.{}, .{
        .window_len = window_len,
    });

    // ZIG-CODEC-EXACT-OUTPUT: Stream strictly up to expected_len + 1 so over-long streams and trailing
    // frame corruption are never silently truncated. After hitting expected_len, keep streaming until
    // EndOfStream or BadMagic on all-zero Btrfs sector padding.
    while (true) {
        const cap_left = (expected_len + 1) -| out.written().len;
        if (cap_left == 0) return DecompressError.CorruptCompressedData;
        const n = zstd_stream.reader.stream(&out.writer, .limited(cap_left)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.WriteFailed => return DecompressError.OutOfMemory,
            error.ReadFailed => {
                if (zstd_stream.err) |zerr| {
                    if (zerr == error.BadMagic and out.written().len == expected_len) {
                        // Verify the remaining unconsumed bytes (including the 4-byte magic just read) are all zero sector padding.
                        const pad_start = in.seek -| 4;
                        if (std.mem.allEqual(u8, src[pad_start..], 0)) break;
                    }
                }
                return DecompressError.CorruptCompressedData;
            },
        };
        if (out.written().len > expected_len) return DecompressError.CorruptCompressedData;
        if (n == 0 and out.written().len == expected_len) {
            // Probe for frame end / checksum / unexpected extra output.
            var probe: [1]u8 = undefined;
            const pn = zstd_stream.reader.readSliceShort(&probe) catch |err| switch (err) {
                error.ReadFailed => {
                    if (zstd_stream.err) |zerr| {
                        if (zerr == error.BadMagic) {
                            const pad_start = in.seek -| 4;
                            if (std.mem.allEqual(u8, src[pad_start..], 0)) break;
                        }
                    }
                    return DecompressError.CorruptCompressedData;
                },
            };
            if (pn != 0) return DecompressError.CorruptCompressedData;
            break;
        }
    }

    if (out.written().len != expected_len) return DecompressError.CorruptCompressedData;
    return out.toOwnedSlice() catch return DecompressError.OutOfMemory;
}

/// Decodes Btrfs-framed LZO1X-1 streams:
///   [0..4): total_len (u32 LE, including this 4-byte header)
///   Followed by segments: [seg_len u32 LE][LZO1X-1 payload of seg_len bytes].
///   If remaining bytes before the next sector/page boundary are < 4, padding skips to the next boundary.
fn decompressBtrfsLzo(
    comptime Backend: type,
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
            if (pos + rem_in_page >= total_len) {
                // Only trailing < 4-byte alignment padding at end of frame is allowed.
                if (!std.mem.allEqual(u8, src[pos..total_len], 0)) return DecompressError.CorruptCompressedData;
                pos = total_len;
                break;
            }
            pos += rem_in_page;
        }
        if (pos + 4 > total_len) return DecompressError.CorruptCompressedData;
        const seg_len: usize = std.mem.readInt(u32, src[pos..][0..4], .little);
        pos += 4;
        if (seg_len == 0 or pos + seg_len > total_len) return DecompressError.CorruptCompressedData;

        const seg_out = try Backend.decompressLzoPage(allocator, src[pos .. pos + seg_len], sector_size);
        defer allocator.free(seg_out);
        if (out.items.len + seg_out.len > expected_len) return DecompressError.CorruptCompressedData;
        try out.appendSlice(allocator, seg_out);
        pos += seg_len;
    }

    // ZIG-CODEC-EXACT-OUTPUT: Require exact expected_len after validating every segment in total_len.
    if (out.items.len != expected_len) return DecompressError.CorruptCompressedData;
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
                    if (ip != in_len) return DecompressError.CorruptCompressedData;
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

test "OSS and builtin codecs read each other's sector-padded extents" {
    if (codec_backend != .oss) return;
    const allocator = std.testing.allocator;
    var input: [8193]u8 = undefined;
    for (&input, 0..) |*byte, i| byte.* = @truncate(i % 251);
    for ([_]u8{ c.compress_zlib, c.compress_lzo, c.compress_zstd }) |algo| {
        for ([_]bool{ false, true }) |encode_oss| {
            const encoded = if (encode_oss)
                try compressExtent(allocator, algo, &input, 4096)
            else
                try compressExtentWith(BuiltinCodec, allocator, algo, &input, 4096);
            defer allocator.free(encoded);
            const padded = try allocator.alloc(u8, std.mem.alignForward(usize, encoded.len, 4096));
            defer allocator.free(padded);
            @memcpy(padded[0..encoded.len], encoded);
            @memset(padded[encoded.len..], 0);
            const decoded = if (encode_oss)
                try decompressExtentWith(BuiltinCodec, allocator, algo, padded, input.len, 4096)
            else
                try decompressExtent(allocator, algo, padded, input.len, 4096);
            defer allocator.free(decoded);
            try std.testing.expectEqualSlices(u8, &input, decoded);
        }
    }
}

test "ZIG-CODEC-EXACT-OUTPUT: both OSS and builtin decoders enforce exact output length and reject corruption" {
    const allocator = std.testing.allocator;
    var plain: [8192]u8 = undefined;
    for (&plain, 0..) |*b, i| b.* = @truncate((i *% 31) +% 7);

    for ([_]u8{ c.compress_zlib, c.compress_lzo, c.compress_zstd }) |algo| {
        const encoded = try compressExtent(allocator, algo, &plain, 4096);
        defer allocator.free(encoded);

        // Sector-aligned zero padding MUST succeed on active backend AND BuiltinCodec!
        const padded = try allocator.alloc(u8, std.mem.alignForward(usize, encoded.len, 4096));
        defer allocator.free(padded);
        @memcpy(padded[0..encoded.len], encoded);
        @memset(padded[encoded.len..], 0);

        const ok_active = try decompressExtent(allocator, algo, padded, plain.len, 4096);
        defer allocator.free(ok_active);
        try std.testing.expectEqualSlices(u8, &plain, ok_active);

        const ok_builtin = try decompressExtentWith(BuiltinCodec, allocator, algo, padded, plain.len, 4096);
        defer allocator.free(ok_builtin);
        try std.testing.expectEqualSlices(u8, &plain, ok_builtin);

        // 1. Truncated stream MUST fail on BOTH backends!
        try std.testing.expectError(error.CorruptCompressedData, decompressExtent(allocator, algo, encoded[0 .. encoded.len - 1], plain.len, 4096));
        try std.testing.expectError(error.CorruptCompressedData, decompressExtentWith(BuiltinCodec, allocator, algo, encoded[0 .. encoded.len - 1], plain.len, 4096));

        // 2. Output LONGER than expected_len (undersized expected_len) MUST fail (no silent truncation)!
        try std.testing.expectError(error.CorruptCompressedData, decompressExtent(allocator, algo, padded, plain.len - 1, 4096));
        try std.testing.expectError(error.CorruptCompressedData, decompressExtentWith(BuiltinCodec, allocator, algo, padded, plain.len - 1, 4096));

        // 3. Output SHORTER than expected_len (oversized expected_len) MUST fail (no silent zero-fill)!
        try std.testing.expectError(error.CorruptCompressedData, decompressExtent(allocator, algo, padded, plain.len + 1, 4096));
        try std.testing.expectError(error.CorruptCompressedData, decompressExtentWith(BuiltinCodec, allocator, algo, padded, plain.len + 1, 4096));

        // 4. Non-zero trailing garbage after Zstd frame MUST fail on both backends!
        if (algo == c.compress_zstd and padded.len > encoded.len) {
            var dirty = try allocator.dupe(u8, padded);
            defer allocator.free(dirty);
            dirty[encoded.len] = 0xAA;
            try std.testing.expectError(error.CorruptCompressedData, decompressExtent(allocator, algo, dirty, plain.len, 4096));
            try std.testing.expectError(error.CorruptCompressedData, decompressExtentWith(BuiltinCodec, allocator, algo, dirty, plain.len, 4096));
        }

        // 5. LZO trailing corrupted segment past expected_len MUST fail instead of breaking early!
        if (algo == c.compress_lzo) {
            const extra = try allocator.alloc(u8, encoded.len + 8);
            defer allocator.free(extra);
            @memcpy(extra[0..encoded.len], encoded);
            const new_total: u32 = @intCast(encoded.len + 8);
            std.mem.writeInt(u32, extra[0..4], new_total, .little);
            std.mem.writeInt(u32, extra[encoded.len..][0..4], 4, .little);
            @memcpy(extra[encoded.len + 4 ..][0..4], &[_]u8{ 0xFF, 0xFE, 0xFD, 0xFC });
            try std.testing.expectError(error.CorruptCompressedData, decompressExtent(allocator, algo, extra, plain.len, 4096));
            try std.testing.expectError(error.CorruptCompressedData, decompressExtentWith(BuiltinCodec, allocator, algo, extra, plain.len, 4096));
        }
    }
}

test "OSS decoders reject truncated or undersized extent buffers" {
    if (codec_backend != .oss) return;
    const allocator = std.testing.allocator;
    const plain = "payload payload payload payload";
    for ([_]u8{ c.compress_zlib, c.compress_lzo, c.compress_zstd }) |algo| {
        const encoded = try compressExtent(allocator, algo, plain, 4096);
        defer allocator.free(encoded);
        try std.testing.expectError(error.CorruptCompressedData, decompressExtent(allocator, algo, encoded[0 .. encoded.len - 1], plain.len, 4096));
        if (algo != c.compress_lzo) {
            try std.testing.expectError(error.CorruptCompressedData, decompressExtent(allocator, algo, encoded, plain.len - 1, 4096));
        }
    }
}

test "compressExtent round-trip for zlib, lzo, and zstd across edge sizes and patterns" {
    const alloc = std.testing.allocator;
    const algos = [_]u8{ c.compress_zlib, c.compress_lzo, c.compress_zstd };

    // Edge sizes covering LZO literal thresholds (1, 3, 4, 18, 238, 239, 273, 274, 4096, 8192, 65536, 131072)
    const sizes = [_]usize{ 1, 3, 4, 18, 19, 238, 239, 273, 274, 4096, 8192, 65536, 131072 };
    for (sizes) |sz| {
        const plain = try alloc.alloc(u8, sz);
        defer alloc.free(plain);
        const pat = "Btrfs transparent compression pure Zig test payload 0123456789! ";
        var pos: usize = 0;
        while (pos < sz) {
            const take = @min(pat.len, sz - pos);
            @memcpy(plain[pos .. pos + take], pat[0..take]);
            pos += take;
        }

        for (algos) |algo| {
            const comp = try compressExtent(alloc, algo, plain, 4096);
            defer alloc.free(comp);
            if (sz >= 8192) {
                // Must achieve strong compression on repetitive text (saving multiple 4 KiB sectors!)
                try std.testing.expect(comp.len + 4096 <= plain.len);
            }
            const dec = try decompressExtent(alloc, algo, comp, sz, 4096);
            defer alloc.free(dec);
            try std.testing.expectEqualSlices(u8, plain, dec);
        }
    }

    // Incompressible random data (must still round-trip losslessly for all 3 codecs)
    const rnd_buf = try alloc.alloc(u8, 16384);
    defer alloc.free(rnd_buf);
    var prng = std.Random.DefaultPrng.init(0xdeadbeef);
    prng.random().bytes(rnd_buf);
    for (algos) |algo| {
        const comp = try compressExtent(alloc, algo, rnd_buf, 4096);
        defer alloc.free(comp);
        const dec = try decompressExtent(alloc, algo, comp, rnd_buf.len, 4096);
        defer alloc.free(dec);
        try std.testing.expectEqualSlices(u8, rnd_buf, dec);
    }

    // Uniform zero block (exercises Zstd RLE_Block + LZO long M2/M3 run + Zlib)
    const zeros = try alloc.alloc(u8, 65536);
    defer alloc.free(zeros);
    @memset(zeros, 0x5A);
    for (algos) |algo| {
        const comp = try compressExtent(alloc, algo, zeros, 4096);
        defer alloc.free(comp);
        try std.testing.expect(comp.len < 4096);
        const dec = try decompressExtent(alloc, algo, comp, zeros.len, 4096);
        defer alloc.free(dec);
        try std.testing.expectEqualSlices(u8, zeros, dec);
    }
}
