const std = @import("std");
const zstd = std.compress.zstd;

const frame_magic: u32 = 0xFD2FB528;
const max_block_size: usize = zstd.block_size_max; // 128 KiB

const FseDecodeEntry = struct {
    symbol: u8,
    bits: u4,
    baseline: u16,
};

const FseEncodeEntry = struct {
    prev_state: u8,
    bits_val: u8,
    num_bits: u4,
};

fn buildPredefinedDecodeTable(
    comptime table_size: usize,
    comptime accuracy_log: u4,
    comptime dist: []const i16,
) [table_size]FseDecodeEntry {
    @setEvalBranchQuota(500000);
    var symbols: [table_size]u8 = @splat(0);
    var high_thresh: usize = table_size - 1;
    var next_state: [dist.len]u16 = @splat(0);

    // 1. Place less-than-one (-1) symbols at the top of the table.
    for (dist, 0..) |prob, sym| {
        if (prob == -1) {
            symbols[high_thresh] = @intCast(sym);
            high_thresh -|= 1;
            next_state[sym] = 1;
        } else if (prob > 0) {
            next_state[sym] = @intCast(prob);
        }
    }

    // 2. Spread positive-probability symbols across remaining slots (RFC 8878 Section 4.1.1).
    const step: usize = (table_size >> 1) + (table_size >> 3) + 3;
    const mask: usize = table_size - 1;
    var pos: usize = 0;
    for (dist, 0..) |prob, sym| {
        if (prob <= 0) continue;
        var count: usize = @intCast(prob);
        while (count > 0) : (count -= 1) {
            symbols[pos] = @intCast(sym);
            pos = (pos + step) & mask;
            while (pos > high_thresh) {
                pos = (pos + step) & mask;
            }
        }
    }
    if (pos != 0) @compileError("FSE table distribution sum != table_size");

    // 3. Build decode table entries (bits, baseline).
    var out: [table_size]FseDecodeEntry = undefined;
    for (0..table_size) |s| {
        const sym = symbols[s];
        const cur = next_state[sym];
        next_state[sym] += 1;
        const nb_bits: u4 = accuracy_log - @as(u4, @intCast(std.math.log2_int(u16, cur)));
        const baseline: u16 = (@as(u16, cur) << nb_bits) - @as(u16, @intCast(table_size));
        out[s] = .{
            .symbol = sym,
            .bits = nb_bits,
            .baseline = baseline,
        };
    }
    return out;
}

fn buildPredefinedEncodeTable(
    comptime num_symbols: usize,
    comptime table_size: usize,
    comptime accuracy_log: u4,
    comptime dist: []const i16,
) struct {
    init_state: [num_symbols]u8,
    trans: [num_symbols][table_size]FseEncodeEntry,
} {
    @setEvalBranchQuota(1000000);
    const dec = buildPredefinedDecodeTable(table_size, accuracy_log, dist);

    var init_state: [num_symbols]u8 = @splat(0);
    var seen: [num_symbols]bool = @splat(false);
    var trans: [num_symbols][table_size]FseEncodeEntry = undefined;
    var filled: [num_symbols][table_size]bool = @splat(@splat(false));

    for (dec, 0..) |entry, prev_s| {
        const sym = entry.symbol;
        if (!seen[sym]) {
            seen[sym] = true;
            init_state[sym] = @intCast(prev_s);
        }
        const span: usize = @as(usize, 1) << entry.bits;
        for (0..span) |bits_v| {
            const next_s = @as(usize, entry.baseline) + bits_v;
            if (next_s >= table_size) @compileError("FSE decode baseline overflow");
            if (filled[sym][next_s]) @compileError("FSE duplicate inverse transition");
            filled[sym][next_s] = true;
            trans[sym][next_s] = .{
                .prev_state = @intCast(prev_s),
                .bits_val = @intCast(bits_v),
                .num_bits = entry.bits,
            };
        }
    }

    for (0..num_symbols) |sym| {
        if (!seen[sym]) @compileError("FSE missing predefined symbol");
        for (0..table_size) |ns| {
            if (!filled[sym][ns]) @compileError("FSE incomplete inverse table");
        }
    }

    return .{ .init_state = init_state, .trans = trans };
}

const ll_enc = buildPredefinedEncodeTable(36, 64, 6, &zstd.literals_length_default_distribution);
const ml_enc = buildPredefinedEncodeTable(53, 64, 6, &zstd.match_lengths_default_distribution);
const of_enc = buildPredefinedEncodeTable(29, 32, 5, &zstd.offset_codes_default_distribution);

const BitWriter = struct {
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    acc: u64 = 0,
    nbits: u6 = 0,

    fn writeBits(self: *BitWriter, val: u32, count: u6) !void {
        if (count == 0) return;
        const mask: u64 = (@as(u64, 1) << count) - 1;
        self.acc |= (@as(u64, val) & mask) << self.nbits;
        self.nbits += count;
        while (self.nbits >= 8) {
            try self.out.append(self.alloc, @truncate(self.acc));
            self.acc >>= 8;
            self.nbits -= 8;
        }
    }

    fn finishWithSentinel(self: *BitWriter) !void {
        try self.writeBits(1, 1);
        if (self.nbits > 0) {
            try self.out.append(self.alloc, @truncate(self.acc));
            self.acc = 0;
            self.nbits = 0;
        }
    }
};

const Sequence = struct {
    lit_len: u32,
    offset_val: u32, // RFC 8878 Offset_Value (>= 1)
    match_len: u32, // actual match length (>= 3)
};

fn encodeLLCode(lit_len: u32) struct { code: u8, extra_val: u32, extra_bits: u6 } {
    if (lit_len <= 15) return .{ .code = @intCast(lit_len), .extra_val = 0, .extra_bits = 0 };
    // Binary/linear search over codes 16..35
    var code: usize = 16;
    while (code + 1 < zstd.literals_length_code_table.len) : (code += 1) {
        if (lit_len < zstd.literals_length_code_table[code + 1][0]) break;
    }
    const base = zstd.literals_length_code_table[code][0];
    const bits = zstd.literals_length_code_table[code][1];
    return .{ .code = @intCast(code), .extra_val = lit_len - base, .extra_bits = bits };
}

fn encodeMLCode(match_len: u32) struct { code: u8, extra_val: u32, extra_bits: u6 } {
    if (match_len <= 34) return .{ .code = @intCast(match_len - 3), .extra_val = 0, .extra_bits = 0 };
    var code: usize = 32;
    while (code + 1 < zstd.match_length_code_table.len) : (code += 1) {
        if (match_len < zstd.match_length_code_table[code + 1][0]) break;
    }
    const base = zstd.match_length_code_table[code][0];
    const bits = zstd.match_length_code_table[code][1];
    return .{ .code = @intCast(code), .extra_val = match_len - base, .extra_bits = bits };
}

fn encodeOFCode(offset_val: u32) struct { code: u8, extra_val: u32, extra_bits: u6 } {
    std.debug.assert(offset_val >= 1);
    const code: u5 = std.math.log2_int(u32, offset_val);
    const extra_val = offset_val - (@as(u32, 1) << code);
    return .{ .code = code, .extra_val = extra_val, .extra_bits = code };
}

fn hash4(data: []const u8, pos: usize) u15 {
    const v = std.mem.readInt(u32, data[pos..][0..4], .little);
    return @intCast((v *% 0x9E3779B1) >> (32 - 15));
}

fn isAllSameByte(data: []const u8) bool {
    if (data.len <= 1) return true;
    const first = data[0];
    for (data[1..]) |b| {
        if (b != first) return false;
    }
    return true;
}

fn writeBlockHeader(out: *std.ArrayList(u8), alloc: std.mem.Allocator, is_last: bool, block_type: u2, block_size: u32) !void {
    const hdr: u32 = @as(u32, @intFromBool(is_last)) | (@as(u32, block_type) << 1) | (block_size << 3);
    try out.appendSlice(alloc, &.{
        @truncate(hdr),
        @truncate(hdr >> 8),
        @truncate(hdr >> 16),
    });
}

fn writeLiteralsSection(out: *std.ArrayList(u8), alloc: std.mem.Allocator, literals: []const u8) !void {
    const len: u32 = @intCast(literals.len);
    if (len >= 4 and isAllSameByte(literals)) {
        // RLE_Literals_Block (type = 1)
        if (len < 32) {
            try out.append(alloc, @intCast((len << 3) | 0x01));
        } else if (len < 4096) {
            const h: u16 = @intCast((len << 4) | 0x05);
            try out.appendSlice(alloc, &.{ @truncate(h), @truncate(h >> 8) });
        } else {
            const h: u32 = (len << 4) | 0x0D;
            try out.appendSlice(alloc, &.{ @truncate(h), @truncate(h >> 8), @truncate(h >> 16) });
        }
        try out.append(alloc, literals[0]);
        return;
    }

    // Raw_Literals_Block (type = 0)
    if (len < 32) {
        try out.append(alloc, @intCast(len << 3));
    } else if (len < 4096) {
        const h: u16 = @intCast((len << 4) | 0x04);
        try out.appendSlice(alloc, &.{ @truncate(h), @truncate(h >> 8) });
    } else {
        const h: u32 = (len << 4) | 0x0C;
        try out.appendSlice(alloc, &.{ @truncate(h), @truncate(h >> 8), @truncate(h >> 16) });
    }
    try out.appendSlice(alloc, literals);
}

fn encodeCompressedBlock(allocator: std.mem.Allocator, src: []const u8, payload: *std.ArrayList(u8)) !bool {
    payload.clearRetainingCapacity();
    if (src.len < 8) return false;

    const hash_size: usize = 1 << 15;
    const no_pos: u32 = std.math.maxInt(u32);
    const head = try allocator.alloc(u32, hash_size);
    defer allocator.free(head);
    @memset(head, no_pos);

    var literals: std.ArrayList(u8) = .empty;
    defer literals.deinit(allocator);
    try literals.ensureTotalCapacity(allocator, src.len);

    var seqs: std.ArrayList(Sequence) = .empty;
    defer seqs.deinit(allocator);

    var rep = [3]u32{ 1, 4, 8 };
    var anchor: usize = 0;
    var ip: usize = 0;
    const limit = src.len - 4;

    while (ip <= limit) {
        const h = hash4(src, ip);
        const cand = head[h];
        head[h] = @intCast(ip);

        if (cand != no_pos and ip > cand) {
            const dist = ip - cand;
            if (dist <= max_block_size and
                src[cand] == src[ip] and
                src[cand + 1] == src[ip + 1] and
                src[cand + 2] == src[ip + 2] and
                src[cand + 3] == src[ip + 3])
            {
                // Extend match up to max single-sequence length (131072 - 1 -> safe within ML code 52 max = 131074)
                const max_ml = @min(src.len - ip, 65536);
                var ml: usize = 4;
                while (ml + 8 <= max_ml and
                    std.mem.readInt(u64, src[cand + ml ..][0..8], .little) ==
                        std.mem.readInt(u64, src[ip + ml ..][0..8], .little))
                {
                    ml += 8;
                }
                while (ml < max_ml and src[cand + ml] == src[ip + ml]) {
                    ml += 1;
                }

                // Append preceding literals
                const lit_len = ip - anchor;
                if (lit_len > 0) {
                    try literals.appendSlice(allocator, src[anchor..ip]);
                }

                // Compute RFC 8878 Offset_Value and update repeat offsets identically to decoder!
                const dist_u32: u32 = @intCast(dist);
                var offset_val: u32 = undefined;
                if (lit_len > 0) {
                    if (dist_u32 == rep[0]) {
                        offset_val = 1;
                    } else if (dist_u32 == rep[1]) {
                        offset_val = 2;
                        rep[1] = rep[0];
                        rep[0] = dist_u32;
                    } else if (dist_u32 == rep[2]) {
                        offset_val = 3;
                        rep[2] = rep[1];
                        rep[1] = rep[0];
                        rep[0] = dist_u32;
                    } else {
                        offset_val = dist_u32 + 3;
                        rep[2] = rep[1];
                        rep[1] = rep[0];
                        rep[0] = dist_u32;
                    }
                } else {
                    // When lit_len == 0, repeat codes shift by 1 (1->rep[1], 2->rep[2], 3->rep[0]-1).
                    if (dist_u32 == rep[1]) {
                        offset_val = 1;
                        rep[1] = rep[0];
                        rep[0] = dist_u32;
                    } else if (dist_u32 == rep[2]) {
                        offset_val = 2;
                        rep[2] = rep[1];
                        rep[1] = rep[0];
                        rep[0] = dist_u32;
                    } else if (rep[0] > 1 and dist_u32 == rep[0] - 1) {
                        offset_val = 3;
                        rep[2] = rep[1];
                        rep[1] = rep[0];
                        rep[0] = dist_u32;
                    } else {
                        offset_val = dist_u32 + 3;
                        rep[2] = rep[1];
                        rep[1] = rep[0];
                        rep[0] = dist_u32;
                    }
                }

                try seqs.append(allocator, .{
                    .lit_len = @intCast(lit_len),
                    .offset_val = offset_val,
                    .match_len = @intCast(ml),
                });

                // Insert a few interior positions into hash table for better chaining
                const match_end = ip + ml;
                if (ip + 1 <= limit) head[hash4(src, ip + 1)] = @intCast(ip + 1);
                if (match_end >= 2 and match_end - 2 <= limit) head[hash4(src, match_end - 2)] = @intCast(match_end - 2);
                ip = match_end;
                anchor = ip;
                continue;
            }
        }
        ip += 1;
    }

    if (seqs.items.len == 0) return false;

    // Append trailing literals
    if (anchor < src.len) {
        try literals.appendSlice(allocator, src[anchor..]);
    }

    // 1. Literals section
    try writeLiteralsSection(payload, allocator, literals.items);

    // 2. Sequences section header
    const n_seq = seqs.items.len;
    if (n_seq < 128) {
        try payload.append(allocator, @intCast(n_seq));
    } else if (n_seq < 32512) {
        try payload.append(allocator, @intCast((n_seq >> 8) + 128));
        try payload.append(allocator, @truncate(n_seq));
    } else {
        const adj = n_seq - 0x7F00;
        try payload.append(allocator, 0xFF);
        try payload.append(allocator, @truncate(adj));
        try payload.append(allocator, @truncate(adj >> 8));
    }
    // Symbol_Compression_Modes = 0x00 (all 3 tables use Predefined_Mode)
    try payload.append(allocator, 0x00);

    // 3. Sequences bitstream (encoded in reverse sequence order so decoder reads forward!)
    var bw: BitWriter = .{ .out = payload, .alloc = allocator };
    const last_seq = seqs.items[n_seq - 1];
    const last_ll = encodeLLCode(last_seq.lit_len);
    const last_ml = encodeMLCode(last_seq.match_len);
    const last_of = encodeOFCode(last_seq.offset_val);

    var ll_state: u8 = ll_enc.init_state[last_ll.code];
    var ml_state: u8 = ml_enc.init_state[last_ml.code];
    var of_state: u8 = of_enc.init_state[last_of.code];

    // Write last sequence extra bits in reverse of decoder read order (decoder reads OF, ML, LL)
    try bw.writeBits(last_ll.extra_val, last_ll.extra_bits);
    try bw.writeBits(last_ml.extra_val, last_ml.extra_bits);
    try bw.writeBits(last_of.extra_val, last_of.extra_bits);

    if (n_seq > 1) {
        var i: usize = n_seq - 1;
        while (i > 0) {
            i -= 1;
            const s = seqs.items[i];
            const ll = encodeLLCode(s.lit_len);
            const ml = encodeMLCode(s.match_len);
            const of = encodeOFCode(s.offset_val);

            // Decoder updates states in order: LL, ML, OF -> encoder writes in reverse: OF, ML, LL!
            const of_t = of_enc.trans[of.code][of_state];
            try bw.writeBits(of_t.bits_val, of_t.num_bits);
            of_state = of_t.prev_state;

            const ml_t = ml_enc.trans[ml.code][ml_state];
            try bw.writeBits(ml_t.bits_val, ml_t.num_bits);
            ml_state = ml_t.prev_state;

            const ll_t = ll_enc.trans[ll.code][ll_state];
            try bw.writeBits(ll_t.bits_val, ll_t.num_bits);
            ll_state = ll_t.prev_state;

            // Extra bits in reverse of decoder read order (LL, ML, OF)
            try bw.writeBits(ll.extra_val, ll.extra_bits);
            try bw.writeBits(ml.extra_val, ml.extra_bits);
            try bw.writeBits(of.extra_val, of.extra_bits);
        }
    }

    // Initial states in reverse of decoder read order (decoder reads LL(6), OF(5), ML(6) -> encoder writes ML, OF, LL)
    try bw.writeBits(ml_state, 6);
    try bw.writeBits(of_state, 5);
    try bw.writeBits(ll_state, 6);
    try bw.finishWithSentinel();

    return payload.items.len < src.len;
}

/// Pure-Zig RFC 8878 compliant Zstd encoder (single-segment, window <= 128 KiB, zero external dependencies).
pub fn compress(allocator: std.mem.Allocator, src: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, @max(@as(usize, 64), src.len / 2 + 32));

    // Frame Magic (4B) + Frame Header (guarantees windowSize <= 128 KiB for Linux Btrfs ZSTD_BTRFS_MAX_WINDOWLOG=17).
    var magic_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &magic_buf, frame_magic, .little);
    try out.appendSlice(allocator, &magic_buf);
    if (src.len <= max_block_size) {
        // Single_Segment=1, FCS_Flag=2 (4B LE Frame_Content_Size) -> windowSize = src.len <= 128 KiB
        var fhdr: [5]u8 = undefined;
        fhdr[0] = 0xA0;
        std.mem.writeInt(u32, fhdr[1..5], @intCast(src.len), .little);
        try out.appendSlice(allocator, &fhdr);
    } else {
        // Single_Segment=0, FCS_Flag=2 (4B LE), Window_Descriptor = 7 << 3 = 0x38 (1 << 17 = 128 KiB)
        var fhdr: [6]u8 = undefined;
        fhdr[0] = 0x80;
        fhdr[1] = 0x38;
        std.mem.writeInt(u32, fhdr[2..6], @intCast(src.len), .little);
        try out.appendSlice(allocator, &fhdr);
    }

    if (src.len == 0) {
        try writeBlockHeader(&out, allocator, true, 0, 0);
        return out.toOwnedSlice(allocator);
    }

    var comp_buf: std.ArrayList(u8) = .empty;
    defer comp_buf.deinit(allocator);

    var off: usize = 0;
    while (off < src.len) {
        const chunk_len = @min(max_block_size, src.len - off);
        const chunk = src[off .. off + chunk_len];
        const is_last = (off + chunk_len == src.len);

        if (chunk_len >= 4 and isAllSameByte(chunk)) {
            // RLE_Block (block_type = 1)
            try writeBlockHeader(&out, allocator, is_last, 1, @intCast(chunk_len));
            try out.append(allocator, chunk[0]);
        } else if (try encodeCompressedBlock(allocator, chunk, &comp_buf)) {
            // Compressed_Block (block_type = 2)
            try writeBlockHeader(&out, allocator, is_last, 2, @intCast(comp_buf.items.len));
            try out.appendSlice(allocator, comp_buf.items);
        } else {
            // Raw_Block (block_type = 0)
            try writeBlockHeader(&out, allocator, is_last, 0, @intCast(chunk_len));
            try out.appendSlice(allocator, chunk);
        }

        off += chunk_len;
    }

    return out.toOwnedSlice(allocator);
}

test "zstd_encode round-trip against std.compress.zstd.Decompress" {
    const alloc = std.testing.allocator;

    const verify = struct {
        fn check(a: std.mem.Allocator, input: []const u8, expect_smaller: bool) !void {
            const enc = try compress(a, input);
            defer a.free(enc);
            if (expect_smaller) {
                try std.testing.expect(enc.len < input.len / 2);
            }

            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            var in: std.Io.Reader = .fixed(enc);
            var dec: zstd.Decompress = .init(&in, &.{}, .{ .window_len = 128 * 1024 });
            _ = try dec.reader.streamRemaining(&out.writer);
            try std.testing.expectEqualSlices(u8, input, out.written());
        }
    }.check;

    // 1. Empty & tiny inputs
    try verify(alloc, "", false);
    try verify(alloc, "a", false);
    try verify(alloc, "hello", false);
    const aaa: [64]u8 = @splat('a');
    try verify(alloc, &aaa, true);

    // 2. 64 KiB repetitive text (exercises LZ77 + repeat offsets + Predefined FSE)
    const text = try alloc.alloc(u8, 65536);
    defer alloc.free(text);
    const pat = "btrfs-win pure Zig 0.17.1 RFC 8878 Zstd compression test line with structured fields 0123456789!\n";
    var pos: usize = 0;
    while (pos < text.len) {
        const take = @min(pat.len, text.len - pos);
        @memcpy(text[pos .. pos + take], pat[0..take]);
        pos += take;
    }
    try verify(alloc, text, true);

    // 3. 128 KiB mixed semi-compressible data (multiple sequences, literals + matches)
    const mixed = try alloc.alloc(u8, 128 * 1024);
    defer alloc.free(mixed);
    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    const rnd = prng.random();
    var p: usize = 0;
    while (p < mixed.len) {
        if ((p / 256) % 3 == 0) {
            const end = @min(mixed.len, p + 256);
            @memset(mixed[p..end], @truncate((p / 256) & 0xFF));
            p = end;
        } else if ((p / 256) % 3 == 1 and p >= 512) {
            const end = @min(mixed.len, p + 256);
            const n = end - p;
            @memcpy(mixed[p..end], mixed[p - 512 .. p - 512 + n]);
            p = end;
        } else {
            const end = @min(mixed.len, p + 256);
            rnd.bytes(mixed[p..end]);
            p = end;
        }
    }
    try verify(alloc, mixed, false);

    // 4. Incompressible random data (exercises Raw_Block fallback)
    const rand_buf = try alloc.alloc(u8, 16384);
    defer alloc.free(rand_buf);
    rnd.bytes(rand_buf);
    try verify(alloc, rand_buf, false);

    // 5. > 128 KiB multi-block frame
    const multi = try alloc.alloc(u8, 200 * 1024);
    defer alloc.free(multi);
    for (multi, 0..) |*b, idx| b.* = @truncate((idx % 37) + 'A');
    try verify(alloc, multi, true);
}
