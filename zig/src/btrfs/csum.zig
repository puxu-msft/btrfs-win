const std = @import("std");
const builtin = @import("builtin");
const c = @import("constants.zig");
const cpu_features = @import("cpu_features.zig");
const worker_pool = @import("worker_pool.zig");
pub const hash_backend = @import("backend_options").hash_backend;

extern fn XXH64([*]const u8, usize, u64) u64;
extern fn btrfs_sha256_pages_avx2(*const [8][4096]u8, *[8][32]u8) void;
extern fn btrfs_blake2b_pages_avx2(*const [4][4096]u8, *[4][32]u8) void;

const HashBackend = switch (hash_backend) {
    .builtin => std.hash.XxHash64,
    .oss => struct {
        fn hash(seed: u64, bytes: []const u8) u64 {
            return XXH64(bytes.ptr, bytes.len, seed);
        }
    },
};

pub fn xxhash64(bytes: []const u8) u64 {
    return HashBackend.hash(0, bytes);
}

pub fn sha256Pages(pages: []const [4096]u8, output: [][32]u8) void {
    std.debug.assert(pages.len == output.len);
    var i: usize = 0;
    if (comptime builtin.cpu.arch == .x86_64) {
        if (pages.len >= 8 and cpu_features.get().avx2) {
            while (i + 8 <= pages.len) : (i += 8) {
                btrfs_sha256_pages_avx2(pages[i..][0..8], output[i..][0..8]);
            }
        }
    }
    sha256PagesScalar(pages[i..], output[i..]);
}

pub fn sha256PagesScalar(pages: []const [4096]u8, output: [][32]u8) void {
    for (pages, output) |*page, *digest| std.crypto.hash.sha2.Sha256.hash(page, digest, .{});
}

const blake2b_iv = [8]u64{
    0x6a09e667f3bcc908,
    0xbb67ae8584caa73b,
    0x3c6ef372fe94f82b,
    0xa54ff53a5f1d36f1,
    0x510e527fade682d1,
    0x9b05688c2b3e6c1f,
    0x1f83d9abfb41bd6b,
    0x5be0cd19137e2179,
};

const blake2b_sigma = [12][16]u8{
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

/// 2-lane portable SIMD BLAKE2b-256 (native 128-bit NEON on aarch64, SSE2 fallback on x86_64).
fn blake2bPagesSimd2(pages: *const [2][4096]u8, output: *[2][32]u8) void {
    const V2 = @Vector(2, u64);
    const W2 = @Vector(2, u6);
    const Ops = struct {
        inline fn rotr(v: V2, comptime bits: u6) V2 {
            return (v >> @as(W2, @splat(bits))) | (v << @as(W2, @splat(0 -% bits)));
        }
        inline fn gMix(v: *[16]V2, comptime a: usize, comptime b: usize, comptime cc: usize, comptime d: usize, x: V2, y: V2) void {
            v[a] = v[a] +% v[b] +% x;
            v[d] = rotr(v[d] ^ v[a], 32);
            v[cc] = v[cc] +% v[d];
            v[b] = rotr(v[b] ^ v[cc], 24);
            v[a] = v[a] +% v[b] +% y;
            v[d] = rotr(v[d] ^ v[a], 16);
            v[cc] = v[cc] +% v[d];
            v[b] = rotr(v[b] ^ v[cc], 63);
        }
    };

    var h: [8]V2 = undefined;
    h[0] = @splat(blake2b_iv[0] ^ 0x01010020);
    inline for (1..8) |i| h[i] = @splat(blake2b_iv[i]);

    var m: [16]V2 = undefined;
    for (0..32) |blk_idx| {
        const base = blk_idx * 128;
        inline for (0..16) |w| {
            const off = base + w * 8;
            m[w] = .{
                std.mem.readInt(u64, pages[0][off..][0..8], .little),
                std.mem.readInt(u64, pages[1][off..][0..8], .little),
            };
        }
        var v: [16]V2 = undefined;
        inline for (0..8) |i| v[i] = h[i];
        inline for (0..8) |i| v[8 + i] = @splat(blake2b_iv[i]);
        v[12] ^= @as(V2, @splat(@as(u64, blk_idx + 1) * 128));
        if (blk_idx == 31) v[14] = ~v[14];

        inline for (0..12) |r| {
            const s = blake2b_sigma[r];
            Ops.gMix(&v, 0, 4, 8, 12, m[s[0]], m[s[1]]);
            Ops.gMix(&v, 1, 5, 9, 13, m[s[2]], m[s[3]]);
            Ops.gMix(&v, 2, 6, 10, 14, m[s[4]], m[s[5]]);
            Ops.gMix(&v, 3, 7, 11, 15, m[s[6]], m[s[7]]);

            Ops.gMix(&v, 0, 5, 10, 15, m[s[8]], m[s[9]]);
            Ops.gMix(&v, 1, 6, 11, 12, m[s[10]], m[s[11]]);
            Ops.gMix(&v, 2, 7, 8, 13, m[s[12]], m[s[13]]);
            Ops.gMix(&v, 3, 4, 9, 14, m[s[14]], m[s[15]]);
        }

        inline for (0..8) |i| h[i] ^= v[i] ^ v[i + 8];
    }

    inline for (0..2) |lane| {
        const digest = &output[lane];
        inline for (0..4) |w| {
            std.mem.writeInt(u64, digest[w * 8 ..][0..8], h[w][lane], .little);
        }
    }
}

/// Multi-sector SIMD BLAKE2b-256: 4-lane AVX2 on x86_64, 2-lane NEON/SSE2 on aarch64 & non-AVX2, scalar tail.
pub fn blake2bPages(pages: []const [4096]u8, output: [][32]u8) void {
    std.debug.assert(pages.len == output.len);
    var i: usize = 0;
    if (comptime builtin.cpu.arch == .x86_64) {
        if (pages.len >= 4 and cpu_features.get().avx2) {
            while (i + 4 <= pages.len) : (i += 4) {
                btrfs_blake2b_pages_avx2(pages[i..][0..4], output[i..][0..4]);
            }
        }
    }
    while (i + 2 <= pages.len) : (i += 2) {
        blake2bPagesSimd2(pages[i..][0..2], output[i..][0..2]);
    }
    blake2bPagesScalar(pages[i..], output[i..]);
}

pub fn blake2bPagesScalar(pages: []const [4096]u8, output: [][32]u8) void {
    for (pages, output) |*page, *digest| std.crypto.hash.blake2.Blake2b256.hash(page, digest, .{});
}

const SwCrc32c = std.hash.crc.@"CRC-32/ISCSI";
// Btrfs name / extent-data-ref hash uses raw CRC32C with reflected register initialized to ~1 (0xfffffffe) and no final inversion.
// std.hash.crc.Generic bit-reverses `initial` when `reflect_input` is true, so we pass `@bitReverse(0xfffffffe)`.
const SwBtrfsRawCrc32c = std.hash.crc.Generic(u32, .{
    .polynomial = 0x1edc6f41,
    .initial = @bitReverse(@as(u32, 0xfffffffe)),
    .reflect_input = true,
    .reflect_output = true,
    .xor_output = 0x00000000,
});

// --- Runtime-dispatched 3-way parallel hardware SSE4.2 CRC32C (x86_64) ---

const crc32c_poly: u32 = 0x82f63b78;
const stride_long: usize = 1024; // 3 * 1024 = 3072 B (optimal for 4 KiB sectors and 16 KiB tree nodes)
const stride_short: usize = 256; // 3 * 256 = 768 B
const long_shift_table = genShiftTable(stride_long);
const short_shift_table = genShiftTable(stride_short);

fn foldFactor(comptime bytes: usize) u64 {
    var crc: u32 = 1;
    for (0..(bytes - 8) * 8) |_| crc = (crc >> 1) ^ (if (crc & 1 != 0) crc32c_poly else 0);
    return crc;
}

inline fn foldCrc(comptime stride: usize, crc0: u64, crc1: u64, crc2: u64) u64 {
    @setEvalBranchQuota(100000);
    const V = @Vector(2, u64);
    var a: V = .{ crc0, 0 };
    var b: V = .{ crc1, 0 };
    asm ("pclmulqdq $0, %[factor], %[product]"
        : [product] "+x" (a),
        : [factor] "x" (@as(V, .{ comptime foldFactor(2 * stride), 0 })),
    );
    asm ("pclmulqdq $0, %[factor], %[product]"
        : [product] "+x" (b),
        : [factor] "x" (@as(V, .{ comptime foldFactor(stride), 0 })),
    );
    // CRC32Q reduces the combined product and supplies its last eight zero bytes.
    var reduced: u64 = 0;
    asm ("crc32q %[d], %[c]"
        : [c] "+r" (reduced),
        : [d] "r" ((a ^ b)[0]),
    );
    return reduced ^ crc2;
}

fn gf2Times(mat: *const [32]u32, vec: u32) u32 {
    var sum: u32 = 0;
    var v = vec;
    var i: u32 = 0;
    while (v != 0) : (i += 1) {
        if ((v & 1) != 0) sum ^= mat[i];
        v >>= 1;
    }
    return sum;
}

fn gf2Square(dst: *[32]u32, src: *const [32]u32) void {
    for (dst, src) |*d, s| d.* = gf2Times(src, s);
}

fn genShiftTable(comptime length: usize) [4][256]u32 {
    @setEvalBranchQuota(250000);
    var even: [32]u32 = undefined;
    zeroes: {
        var odd: [32]u32 = undefined;
        odd[0] = crc32c_poly;
        var row: u32 = 1;
        for (1..32) |n| {
            odd[n] = row;
            row <<= 1;
        }
        gf2Square(&even, &odd);
        gf2Square(&odd, &even);

        var len = length;
        while (true) {
            gf2Square(&even, &odd);
            len >>= 1;
            if (len == 0) break :zeroes;
            gf2Square(&odd, &even);
            len >>= 1;
            if (len == 0) break;
        }
        @memcpy(&even, &odd);
    }

    var table: [4][256]u32 = undefined;
    for (0..256) |n| {
        table[0][n] = gf2Times(&even, @intCast(n));
        table[1][n] = gf2Times(&even, @intCast(n << 8));
        table[2][n] = gf2Times(&even, @intCast(n << 16));
        table[3][n] = gf2Times(&even, @intCast(n << 24));
    }
    return table;
}

inline fn shiftCrc(table: *const [4][256]u32, crc: u32) u32 {
    return table[0][crc & 0xFF] ^
        table[1][(crc >> 8) & 0xFF] ^
        table[2][(crc >> 16) & 0xFF] ^
        table[3][(crc >> 24) & 0xFF];
}

pub fn hasHardwareCrc32c() bool {
    return builtin.cpu.arch == .x86_64 and cpu_features.get().sse4_2;
}

/// Computes raw reflected CRC-32C starting from register value `init_raw` using 3-way parallel SSE4.2 crc32q.
fn crc32cRawHw(init_raw: u32, input: []const u8, comptime fold: bool) u32 {
    if (comptime builtin.cpu.arch != .x86_64) unreachable;
    var crc0: u64 = init_raw;
    var next = input;

    while (next.len > 0 and (@intFromPtr(next.ptr) & 7) != 0) {
        asm volatile ("crc32b %[b], %[c]"
            : [c] "+r" (crc0),
            : [b] "rm" (next[0]),
        );
        next = next[1..];
    }

    while (next.len >= stride_long * 3) {
        var crc1: u64 = 0;
        var crc2: u64 = 0;
        var ptr: [*]const u64 = @ptrCast(@alignCast(next.ptr));
        var i: usize = 0;
        while (i < stride_long / 8) : (i += 1) {
            asm volatile (
                \\crc32q %[d0], %[c0]
                \\crc32q %[d1], %[c1]
                \\crc32q %[d2], %[c2]
                : [c0] "+r" (crc0),
                  [c1] "+r" (crc1),
                  [c2] "+r" (crc2),
                : [d0] "rm" (ptr[0]),
                  [d1] "rm" (ptr[stride_long / 8]),
                  [d2] "rm" (ptr[2 * (stride_long / 8)]),
            );
            ptr += 1;
        }
        crc0 = if (fold) foldCrc(stride_long, crc0, crc1, crc2) else shiftCrc(&long_shift_table, @truncate(shiftCrc(&long_shift_table, @truncate(crc0)) ^ crc1)) ^ crc2;
        next = next[stride_long * 3 ..];
    }

    while (next.len >= stride_short * 3) {
        var crc1: u64 = 0;
        var crc2: u64 = 0;
        var ptr: [*]const u64 = @ptrCast(@alignCast(next.ptr));
        var i: usize = 0;
        while (i < stride_short / 8) : (i += 1) {
            asm volatile (
                \\crc32q %[d0], %[c0]
                \\crc32q %[d1], %[c1]
                \\crc32q %[d2], %[c2]
                : [c0] "+r" (crc0),
                  [c1] "+r" (crc1),
                  [c2] "+r" (crc2),
                : [d0] "rm" (ptr[0]),
                  [d1] "rm" (ptr[stride_short / 8]),
                  [d2] "rm" (ptr[2 * (stride_short / 8)]),
            );
            ptr += 1;
        }
        crc0 = if (fold) foldCrc(stride_short, crc0, crc1, crc2) else shiftCrc(&short_shift_table, @truncate(shiftCrc(&short_shift_table, @truncate(crc0)) ^ crc1)) ^ crc2;
        next = next[stride_short * 3 ..];
    }

    while (next.len >= 8) {
        const ptr: [*]const u64 = @ptrCast(@alignCast(next.ptr));
        asm volatile ("crc32q %[d], %[c]"
            : [c] "+r" (crc0),
            : [d] "rm" (ptr[0]),
        );
        next = next[8..];
    }

    while (next.len > 0) {
        asm volatile ("crc32b %[b], %[c]"
            : [c] "+r" (crc0),
            : [b] "rm" (next[0]),
        );
        next = next[1..];
    }

    return @truncate(crc0);
}

pub inline fn crc32c(data: []const u8) u32 {
    if (comptime builtin.cpu.arch == .x86_64) {
        const features = cpu_features.get();
        if (features.sse4_2) {
            return if (data.len >= stride_short * 3 and features.pclmulqdq)
                ~crc32cRawHw(0xffffffff, data, true)
            else
                ~crc32cRawHw(0xffffffff, data, false);
        }
    }
    return SwCrc32c.hash(data);
}

pub fn crc32cTableCombine(data: []const u8) u32 {
    if (comptime builtin.cpu.arch == .x86_64) {
        if (hasHardwareCrc32c()) return ~crc32cRawHw(0xffffffff, data, false);
    }
    return SwCrc32c.hash(data);
}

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
            const sum = crc32c(data);
            std.mem.writeInt(u32, out[0..4], sum, .little);
            return .{ .bytes = out, .len = 4 };
        },
        c.csum_type_xxhash => {
            const sum = xxhash64(data);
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
    if (csum_type == c.csum_type_crc32c) {
        if (expected.len < 4) return CsumError.ChecksumMismatch;
        const got = crc32c(data);
        const want = std.mem.readInt(u32, expected[0..4], .little);
        if (got != want) return CsumError.ChecksumMismatch;
        return;
    }
    const got = try computeCsum(csum_type, data);
    if (expected.len < got.len) return CsumError.ChecksumMismatch;
    if (!std.mem.eql(u8, got.bytes[0..got.len], expected[0..got.len])) {
        return CsumError.ChecksumMismatch;
    }
}

/// Computes raw reflected CRC-32C starting from arbitrary register `init_raw` with no final inversion (software fallback).
fn crc32cRawSw(init_raw: u32, data: []const u8) u32 {
    var crc: u32 = init_raw;
    for (data) |b| {
        crc ^= b;
        inline for (0..8) |_| {
            crc = if ((crc & 1) != 0) (crc >> 1) ^ crc32c_poly else (crc >> 1);
        }
    }
    return crc;
}

/// Computes raw reflected CRC-32C starting from `init_raw` with no final inversion.
/// Used by Linux `btrfs-stream` command framing (`init_raw = 0`) and Btrfs hashes.
pub fn crc32cRaw(init_raw: u32, data: []const u8) u32 {
    if (comptime builtin.cpu.arch == .x86_64) {
        const features = cpu_features.get();
        if (features.sse4_2) {
            return if (data.len >= stride_short * 3 and features.pclmulqdq)
                crc32cRawHw(init_raw, data, true)
            else
                crc32cRawHw(init_raw, data, false);
        }
    }
    return crc32cRawSw(init_raw, data);
}

/// Computes the Btrfs DIR_ITEM / XATTR name hash: raw crc32c(~1, name) without final invert.
pub fn nameHash(name: []const u8) u64 {
    if (comptime builtin.cpu.arch == .x86_64) {
        if (hasHardwareCrc32c()) {
            return crc32cRawHw(0xfffffffe, name, false);
        }
    }
    return SwBtrfsRawCrc32c.hash(name);
}

/// Computes the Btrfs INODE_EXTREF offset hash: raw crc32c((u32)parent_ino, name) without final invert.
/// Matches Linux kernel `btrfs_extref_hash(parent_objectid, name, len)`.
pub fn extrefHash(parent_ino: u64, name: []const u8) u64 {
    const seed: u32 = @truncate(parent_ino);
    if (comptime builtin.cpu.arch == .x86_64) {
        if (hasHardwareCrc32c()) {
            return crc32cRawHw(seed, name, false);
        }
    }
    return crc32cRawSw(seed, name);
}

/// Computes the Btrfs keyed/inline EXTENT_DATA_REF hash matching Linux `hash_extent_data_ref`:
/// `((u64)crc32c(~0, le64(root)) << 31) ^ (u64)crc32c(~0, le64(objectid) || le64(offset))`.
pub fn extentDataRefHash(root: u64, objectid: u64, offset: u64) u64 {
    var root_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &root_buf, root, .little);
    var tail_buf: [16]u8 = undefined;
    std.mem.writeInt(u64, tail_buf[0..8], objectid, .little);
    std.mem.writeInt(u64, tail_buf[8..16], offset, .little);

    const hi: u32 = if (comptime builtin.cpu.arch == .x86_64)
        (if (hasHardwareCrc32c()) crc32cRawHw(0xffffffff, &root_buf, false) else crc32cRawSw(0xffffffff, &root_buf))
    else
        crc32cRawSw(0xffffffff, &root_buf);

    const lo: u32 = if (comptime builtin.cpu.arch == .x86_64)
        (if (hasHardwareCrc32c()) crc32cRawHw(0xffffffff, &tail_buf, false) else crc32cRawSw(0xffffffff, &tail_buf))
    else
        crc32cRawSw(0xffffffff, &tail_buf);

    return (@as(u64, hi) << 31) ^ @as(u64, lo);
}

/// Computes sector checksums for a sector-aligned buffer into `out` (single-threaded fast path).
pub fn computeSectorCsums(csum_type: u16, aligned_data: []const u8, sector_size: usize, out: []u8) CsumError!void {
    const csum_sz = try csumSize(csum_type);
    const num_sectors = aligned_data.len / sector_size;
    std.debug.assert(out.len >= num_sectors * csum_sz);
    switch (csum_type) {
        c.csum_type_crc32c => {
            for (0..num_sectors) |i| {
                const sum = crc32c(aligned_data[i * sector_size .. (i + 1) * sector_size]);
                std.mem.writeInt(u32, out[i * 4 ..][0..4], sum, .little);
            }
        },
        c.csum_type_xxhash => {
            for (0..num_sectors) |i| {
                const sum = xxhash64(aligned_data[i * sector_size .. (i + 1) * sector_size]);
                std.mem.writeInt(u64, out[i * 8 ..][0..8], sum, .little);
            }
        },
        c.csum_type_sha256 => {
            if (sector_size == 4096) {
                const pages: [*]const [4096]u8 = @ptrCast(aligned_data.ptr);
                const hashes: [*][32]u8 = @ptrCast(out.ptr);
                sha256Pages(pages[0..num_sectors], hashes[0..num_sectors]);
            } else {
                for (0..num_sectors) |i| {
                    std.crypto.hash.sha2.Sha256.hash(aligned_data[i * sector_size .. (i + 1) * sector_size], out[i * 32 ..][0..32], .{});
                }
            }
        },
        c.csum_type_blake2 => {
            if (sector_size == 4096) {
                const pages: [*]const [4096]u8 = @ptrCast(aligned_data.ptr);
                const hashes: [*][32]u8 = @ptrCast(out.ptr);
                blake2bPages(pages[0..num_sectors], hashes[0..num_sectors]);
            } else {
                for (0..num_sectors) |i| {
                    std.crypto.hash.blake2.Blake2b256.hash(aligned_data[i * sector_size .. (i + 1) * sector_size], out[i * 32 ..][0..32], .{});
                }
            }
        },
        else => return CsumError.UnsupportedCsumType,
    }
}

/// Multi-core parallel sector checksum computation backed by the resident worker pool (zero thread spawn overhead).
pub fn computeSectorCsumsParallel(csum_type: u16, aligned_data: []const u8, sector_size: usize, out: []u8) CsumError!void {
    const csum_sz = try csumSize(csum_type);
    const num_sectors = aligned_data.len / sector_size;
    if (num_sectors == 0) return;

    const min_parallel_bytes: usize = switch (csum_type) {
        c.csum_type_blake2, c.csum_type_sha256 => 128 * 1024,
        else => 8 * 1024 * 1024,
    };
    if (aligned_data.len < min_parallel_bytes or num_sectors < 32) {
        return computeSectorCsums(csum_type, aligned_data, sector_size, out);
    }

    const WorkerCtx = struct {
        csum_type: u16,
        data: []const u8,
        out: []u8,
        sector_size: usize,
        csum_sz: usize,
        fn run(ctx: @This(), _: usize, s_start: usize, s_end: usize) void {
            computeSectorCsums(
                ctx.csum_type,
                ctx.data[s_start * ctx.sector_size .. s_end * ctx.sector_size],
                ctx.sector_size,
                ctx.out[s_start * ctx.csum_sz .. s_end * ctx.csum_sz],
            ) catch {};
        }
    };
    const min_per_worker: usize = if (csum_type == c.csum_type_blake2 or csum_type == c.csum_type_sha256) 16 else 256;
    worker_pool.parallelFor(num_sectors, min_per_worker, WorkerCtx{
        .csum_type = csum_type,
        .data = aligned_data,
        .out = out,
        .sector_size = sector_size,
        .csum_sz = csum_sz,
    }, WorkerCtx.run);
}

/// Zero-allocation single-thread vectorized sector checksum verification.
pub fn verifySectorCsums(csum_type: u16, aligned_data: []const u8, sector_size: usize, expected: []const u8) CsumError!void {
    const csum_sz = try csumSize(csum_type);
    if (sector_size == 0 or (aligned_data.len % sector_size) != 0) return CsumError.ChecksumMismatch;
    const num_sectors = aligned_data.len / sector_size;
    if (expected.len < num_sectors * csum_sz) return CsumError.ChecksumMismatch;
    if (num_sectors == 0) return;

    if (sector_size == 4096) {
        if (csum_type == c.csum_type_blake2) {
            const pages: [*]const [4096]u8 = @ptrCast(aligned_data.ptr);
            var hashes: [16][32]u8 = undefined;
            var i: usize = 0;
            while (i < num_sectors) {
                const batch: usize = @min(num_sectors - i, 16);
                blake2bPages(pages[i..][0..batch], hashes[0..batch]);
                if (!std.mem.eql(u8, std.mem.sliceAsBytes(hashes[0..batch]), expected[i * 32 ..][0 .. batch * 32])) {
                    return CsumError.ChecksumMismatch;
                }
                i += batch;
            }
            return;
        }
        if (csum_type == c.csum_type_sha256) {
            const pages: [*]const [4096]u8 = @ptrCast(aligned_data.ptr);
            var hashes: [16][32]u8 = undefined;
            var i: usize = 0;
            while (i < num_sectors) {
                const batch: usize = @min(num_sectors - i, 16);
                sha256Pages(pages[i..][0..batch], hashes[0..batch]);
                if (!std.mem.eql(u8, std.mem.sliceAsBytes(hashes[0..batch]), expected[i * 32 ..][0 .. batch * 32])) {
                    return CsumError.ChecksumMismatch;
                }
                i += batch;
            }
            return;
        }
    }

    for (0..num_sectors) |i| {
        try verifyCsum(
            csum_type,
            aligned_data[i * sector_size .. (i + 1) * sector_size],
            expected[i * csum_sz .. (i + 1) * csum_sz],
        );
    }
}

/// Multi-core parallel sector checksum verification (zero heap allocation, early-aborts on first mismatch).
pub fn verifySectorCsumsParallel(csum_type: u16, aligned_data: []const u8, sector_size: usize, expected: []const u8) CsumError!void {
    const csum_sz = try csumSize(csum_type);
    if (sector_size == 0 or (aligned_data.len % sector_size) != 0) return CsumError.ChecksumMismatch;
    const num_sectors = aligned_data.len / sector_size;
    if (expected.len < num_sectors * csum_sz) return CsumError.ChecksumMismatch;
    if (num_sectors == 0) return;

    const min_parallel_sectors: usize = switch (csum_type) {
        c.csum_type_blake2, c.csum_type_sha256 => 64,
        else => 512,
    };
    if (num_sectors < min_parallel_sectors) {
        return verifySectorCsums(csum_type, aligned_data, sector_size, expected);
    }

    var mismatch: std.atomic.Value(bool) = .init(false);
    const ValWorker = struct {
        csum_type: u16,
        data: []const u8,
        expected: []const u8,
        sector_size: usize,
        csum_sz: usize,
        mismatch: *std.atomic.Value(bool),

        fn run(ctx: @This(), _: usize, s_start: usize, s_end: usize) void {
            if (ctx.mismatch.load(.acquire)) return;
            verifySectorCsums(
                ctx.csum_type,
                ctx.data[s_start * ctx.sector_size .. s_end * ctx.sector_size],
                ctx.sector_size,
                ctx.expected[s_start * ctx.csum_sz .. s_end * ctx.csum_sz],
            ) catch {
                ctx.mismatch.store(true, .release);
            };
        }
    };
    const min_per_worker: usize = if (csum_type == c.csum_type_blake2 or csum_type == c.csum_type_sha256) 16 else 128;
    worker_pool.parallelFor(num_sectors, min_per_worker, ValWorker{
        .csum_type = csum_type,
        .data = aligned_data,
        .expected = expected,
        .sector_size = sector_size,
        .csum_sz = csum_sz,
        .mismatch = &mismatch,
    }, ValWorker.run);

    if (mismatch.load(.acquire)) return CsumError.ChecksumMismatch;
}

test "csum algorithms, hardware SSE4.2 vs software parity, and nameHash" {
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

    try std.testing.expectEqual(@as(u64, 0x8dbfc2d2), nameHash("default"));
    // Verified against Linux kernel 6.x btrfs_extref_hash & hash_extent_data_ref
    try std.testing.expectEqual(@as(u64, 55483543), extrefHash(256, "long_hardlink_name_0078_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"));
    try std.testing.expectEqual(@as(u64, crc32cRawSw(256, "long_hardlink_name_0078_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx")), extrefHash(256, "long_hardlink_name_0078_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"));
    try std.testing.expectEqual(@as(u64, 0x0dfb591fbbf5f519), extentDataRefHash(5, 258, 0));
    try std.testing.expectEqual(@as(u64, 0x0dfb591fa80d95ea), extentDataRefHash(5, 257, 0));
    try std.testing.expectEqual(@as(u64, 0x0dea30debbf5f519), extentDataRefHash(256, 258, 0));

    // Exhaustive parity check between 3-way hardware SSE4.2 CRC32C and software table across lengths & unaligned offsets
    var buf: [16384]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate((i *% 131) +% 17);
    const lengths = [_]usize{ 0, 1, 3, 7, 8, 9, 15, 31, 64, 255, 767, 768, 769, 1024, 3071, 3072, 3073, 4096, 8192, 16352 };
    for (lengths) |len| {
        try std.testing.expectEqual(std.hash.XxHash64.hash(0, buf[0..len]), xxhash64(buf[0..len]));
        for ([_]usize{ 0, 1, 3, 5, 7 }) |skew| {
            if (skew + len > buf.len) continue;
            const s = buf[skew .. skew + len];
            try std.testing.expectEqual(SwCrc32c.hash(s), crc32c(s));
            try std.testing.expectEqual(SwCrc32c.hash(s), crc32cTableCombine(s));
            try std.testing.expectEqual(@as(u64, SwBtrfsRawCrc32c.hash(s)), nameHash(s));
        }
    }
}

test "4 KiB SHA-256 batch matches independent hashes, including the partial batch" {
    var pages: [11][4096]u8 = undefined;
    for (&pages, 0..) |*page, i| {
        var random = std.Random.DefaultPrng.init(i);
        random.random().bytes(page);
    }
    var got: [pages.len][32]u8 = undefined;
    sha256Pages(&pages, &got);
    for (&pages, got) |*page, digest| {
        var want: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(page, &want, .{});
        try std.testing.expectEqual(want, digest);
    }
}

test "4 KiB BLAKE2b-256 SIMD batch (AVX2 4-lane + portable 2-lane) & parallel verification" {
    const alloc = std.testing.allocator;
    const num_pages: usize = 79;
    const raw = try alloc.alloc(u8, num_pages * 4096);
    defer alloc.free(raw);
    const pages: [*][4096]u8 = @ptrCast(raw.ptr);
    @memset(&pages[0], 0x00);
    @memset(&pages[1], 0xFF);
    for (2..num_pages) |i| {
        var rng = std.Random.DefaultPrng.init(0xB2B2_0000 + i);
        rng.random().bytes(&pages[i]);
    }

    // 1. Exact byte-for-byte parity across every prefix length 1..19 (covers 4-lane AVX2, 2-lane SIMD, and scalar tail).
    var got_prefix: [19][32]u8 = undefined;
    var exp_prefix: [19][32]u8 = undefined;
    for (0..19) |i| std.crypto.hash.blake2.Blake2b256.hash(&pages[i], &exp_prefix[i], .{});
    for (1..20) |cnt| {
        @memset(std.mem.sliceAsBytes(got_prefix[0..cnt]), 0xCC);
        blake2bPages(pages[0..cnt], got_prefix[0..cnt]);
        for (0..cnt) |k| {
            try std.testing.expectEqualSlices(u8, &exp_prefix[k], &got_prefix[k]);
        }
    }

    // 2. Parallel compute + parallel verify across 79 sectors + single-bit corruption detection.
    const csums = try alloc.alloc(u8, num_pages * 32);
    defer alloc.free(csums);
    try computeSectorCsumsParallel(c.csum_type_blake2, raw, 4096, csums);
    for (0..num_pages) |i| {
        var expected: [32]u8 = undefined;
        std.crypto.hash.blake2.Blake2b256.hash(&pages[i], &expected, .{});
        try std.testing.expectEqualSlices(u8, &expected, csums[i * 32 ..][0..32]);
    }
    try verifySectorCsumsParallel(c.csum_type_blake2, raw, 4096, csums);

    raw[raw.len - 17] ^= 0x01;
    try std.testing.expectError(CsumError.ChecksumMismatch, verifySectorCsumsParallel(c.csum_type_blake2, raw, 4096, csums));
    raw[raw.len - 17] ^= 0x01;
    try verifySectorCsumsParallel(c.csum_type_blake2, raw, 4096, csums);

    // 3. Reject non-sector-multiple tails, zero sector size, and truncated expected checksum slices!
    try std.testing.expectError(CsumError.ChecksumMismatch, verifySectorCsumsParallel(c.csum_type_blake2, raw[0 .. 64 * 4096 + 1], 4096, csums));
    try std.testing.expectError(CsumError.ChecksumMismatch, verifySectorCsumsParallel(c.csum_type_blake2, raw[0..1], 4096, csums));
    try std.testing.expectError(CsumError.ChecksumMismatch, verifySectorCsumsParallel(c.csum_type_blake2, raw, 0, csums));
    try std.testing.expectError(CsumError.ChecksumMismatch, verifySectorCsumsParallel(c.csum_type_blake2, raw, 4096, csums[0 .. csums.len - 1]));
}
