const std = @import("std");

const V = @Vector(4, u64);
const W = @Vector(4, u6);

const iv = [8]u64{
    0x6a09e667f3bcc908,
    0xbb67ae8584caa73b,
    0x3c6ef372fe94f82b,
    0xa54ff53a5f1d36f1,
    0x510e527fade682d1,
    0x9b05688c2b3e6c1f,
    0x1f83d9abfb41bd6b,
    0x5be0cd19137e2179,
};

const sigma = [12][16]u8{
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
    .{ 14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3 },
    .{ 11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4 },
    .{ 7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8 },
    .{ 9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13 },
    .{ 2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9 },
    .{ 12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11 },
    .{ 13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10 },
    .{ 6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5 },
    .{ 10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0 },
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
    .{ 14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3 },
};

inline fn rotr(v: V, comptime bits: u6) V {
    return (v >> @as(W, @splat(bits))) | (v << @as(W, @splat(0 -% bits)));
}

inline fn gMix(v: *[16]V, comptime a: usize, comptime b: usize, comptime c: usize, comptime d: usize, x: V, y: V) void {
    v[a] = v[a] +% v[b] +% x;
    v[d] = rotr(v[d] ^ v[a], 32);
    v[c] = v[c] +% v[d];
    v[b] = rotr(v[b] ^ v[c], 24);
    v[a] = v[a] +% v[b] +% y;
    v[d] = rotr(v[d] ^ v[a], 16);
    v[c] = v[c] +% v[d];
    v[b] = rotr(v[b] ^ v[c], 63);
}

inline fn compressBlock(h: *[8]V, m: *const [16]V, t0: u64, is_last: bool) void {
    var v: [16]V = undefined;
    inline for (0..8) |i| v[i] = h[i];
    inline for (0..8) |i| v[8 + i] = @splat(iv[i]);
    v[12] ^= @as(V, @splat(t0));
    if (is_last) v[14] = ~v[14];

    inline for (0..12) |r| {
        const s = sigma[r];
        gMix(&v, 0, 4, 8, 12, m[s[0]], m[s[1]]);
        gMix(&v, 1, 5, 9, 13, m[s[2]], m[s[3]]);
        gMix(&v, 2, 6, 10, 14, m[s[4]], m[s[5]]);
        gMix(&v, 3, 7, 11, 15, m[s[6]], m[s[7]]);

        gMix(&v, 0, 5, 10, 15, m[s[8]], m[s[9]]);
        gMix(&v, 1, 6, 11, 12, m[s[10]], m[s[11]]);
        gMix(&v, 2, 7, 8, 13, m[s[12]], m[s[13]]);
        gMix(&v, 3, 4, 9, 14, m[s[14]], m[s[15]]);
    }

    inline for (0..8) |i| {
        h[i] ^= v[i] ^ v[i + 8];
    }
}

/// 4-lane AVX2 BLAKE2b-256: hashes four independent 4 KiB sectors in parallel using 256-bit YMM registers.
/// 4096 bytes = 32 exact 128-byte blocks (zero padding required).
export fn btrfs_blake2b_pages_avx2(pages: *const [4][4096]u8, output: *[4][32]u8) void {
    var h: [8]V = undefined;
    h[0] = @splat(iv[0] ^ 0x01010020);
    inline for (1..8) |i| h[i] = @splat(iv[i]);

    var m: [16]V = undefined;
    for (0..32) |blk_idx| {
        const base = blk_idx * 128;
        inline for (0..16) |w| {
            const off = base + w * 8;
            m[w] = .{
                std.mem.readInt(u64, pages[0][off..][0..8], .little),
                std.mem.readInt(u64, pages[1][off..][0..8], .little),
                std.mem.readInt(u64, pages[2][off..][0..8], .little),
                std.mem.readInt(u64, pages[3][off..][0..8], .little),
            };
        }
        compressBlock(&h, &m, @as(u64, blk_idx + 1) * 128, blk_idx == 31);
    }

    inline for (0..4) |lane| {
        const digest = &output[lane];
        inline for (0..4) |w| {
            std.mem.writeInt(u64, digest[w * 8 ..][0..8], h[w][lane], .little);
        }
    }
}
