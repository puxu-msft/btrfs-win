const std = @import("std");

const V = @Vector(8, u32);
const W = @Vector(8, u5);

const iv = [8]u32{ 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
const k = [64]u32{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

inline fn ror(v: V, comptime bits: u5) V {
    return (v >> @as(W, @splat(bits))) | (v << @as(W, @splat(0 -% bits)));
}

fn block(state: *[8]V, words: *[16]V) void {
    var a, var b, var c, var d, var e, var f, var g, var h = state.*;
    inline for (k, 0..) |constant, i| {
        if (i >= 16) {
            const x = words[(i - 15) % 16];
            const y = words[(i - 2) % 16];
            const s0 = ror(x, 7) ^ ror(x, 18) ^ (x >> @as(W, @splat(3)));
            const s1 = ror(y, 17) ^ ror(y, 19) ^ (y >> @as(W, @splat(10)));
            words[i % 16] +%= s0 +% s1 +% words[(i - 7) % 16];
        }
        const choose = (e & f) ^ (~e & g);
        const majority = (a & b) ^ ((a ^ b) & c);
        const t1 = h +% (ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)) +% choose +%
            @as(V, @splat(constant)) +% words[i % 16];
        const t2 = (ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)) +% majority;
        h = g;
        g = f;
        f = e;
        e = d +% t1;
        d = c;
        c = b;
        b = a;
        a = t1 +% t2;
    }
    for (state, [_]V{ a, b, c, d, e, f, g, h }) |*dst, v| dst.* +%= v;
}

// Each YMM register holds the same SHA word from eight independent 4 KiB pages.
export fn btrfs_sha256_pages_avx2(pages: *const [8][4096]u8, output: *[8][32]u8) void {
    var state: [8]V = undefined;
    for (&state, iv) |*s, v| s.* = @splat(v);
    var words: [16]V = undefined;
    for (0..64) |n| {
        for (&words, 0..) |*word, i| {
            var lanes: V = undefined;
            inline for (0..8) |lane| {
                lanes[lane] = std.mem.readInt(u32, pages[lane][n * 64 + i * 4 ..][0..4], .big);
            }
            word.* = lanes;
        }
        block(&state, &words);
    }
    words = @splat(@splat(0));
    words[0] = @splat(0x80000000);
    words[15] = @splat(4096 * 8);
    block(&state, &words);
    inline for (0..8) |lane| {
        const digest = &output[lane];
        for (state, 0..) |v, i| std.mem.writeInt(u32, digest[i * 4 ..][0..4], v[lane], .big);
    }
}
