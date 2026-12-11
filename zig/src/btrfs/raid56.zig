const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const chunk = @import("chunk.zig");
const metrics_mod = @import("metrics.zig");

// ============================================================================
// Layer 1: Independent RAID5 / RAID6 Math, Erasure Coding, and Stripe Geometry
//
// Verified byte-for-byte against WSL2 Linux 6.18 (btrfs.ko + lib/raid6):
//   - Galois Field GF(2^8) primitive polynomial: x^8 + x^4 + x^3 + x^2 + 1 (0x11D), g = 0x02.
//   - Full-stripe rotation: rot = stripe_nr % N
//       Data slot j (0..nr_data-1) -> chunk.stripes[(rot + j) % N]
//       P slot                     -> chunk.stripes[(rot + nr_data) % N]
//       Q slot (RAID6)             -> chunk.stripes[(rot + nr_data + 1) % N]
//       Physical offset            -> stripe.offset + stripe_nr * stripe_len
//   - Parity equations (ordered by logical data slot j = 0..nr_data-1):
//       P = D_0 ^ D_1 ^ ... ^ D_{nr_data-1}
//       Q = D_0*g^0 ^ D_1*g^1 ^ ... ^ D_{nr_data-1}*g^{nr_data-1}
// ============================================================================

pub const gf_poly: u16 = 0x11d;
pub const gf_reduce_byte: u64 = 0x1d;
pub const raid6_max_data: usize = 255;
pub const default_stripe_len: u64 = 65536;

pub const Raid56Error = error{
    InvalidParameters,
    UnsupportedProfile,
    UnmappedLogical,
    MissingDevice,
    RecoveryFailed,
    OutOfMemory,
};

const GfTables = struct {
    exp: [512]u8,
    log: [256]u8,
    inv: [256]u8,
};

const gf_tables: GfTables = blk: {
    @setEvalBranchQuota(100_000);
    var t: GfTables = .{
        .exp = @splat(0),
        .log = @splat(0),
        .inv = @splat(0),
    };
    var x: u16 = 1;
    for (0..255) |i| {
        t.exp[i] = @intCast(x);
        t.exp[i + 255] = @intCast(x);
        t.log[x] = @intCast(i);
        x <<= 1;
        if ((x & 0x100) != 0) x ^= gf_poly;
    }
    t.exp[510] = t.exp[0];
    t.exp[511] = t.exp[1];
    t.inv[0] = 0;
    for (1..256) |a| {
        t.inv[a] = t.exp[255 - t.log[a]];
    }
    break :blk t;
};

const gf_mul_table: [256][256]u8 = blk: {
    @setEvalBranchQuota(500_000);
    var tbl: [256][256]u8 = undefined;
    for (0..256) |a| {
        for (0..256) |b| {
            tbl[a][b] = if (a == 0 or b == 0) 0 else gf_tables.exp[@as(usize, gf_tables.log[a]) + @as(usize, gf_tables.log[b])];
        }
    }
    break :blk tbl;
};

pub inline fn gfMul(a: u8, b: u8) u8 {
    return gf_mul_table[a][b];
}

pub inline fn gfInv(a: u8) u8 {
    return gf_tables.inv[a];
}

pub inline fn gfExp(p: i32) u8 {
    var m = @rem(p, 255);
    if (m < 0) m += 255;
    return gf_tables.exp[@intCast(m)];
}

inline fn swarMul2(w: u64) u64 {
    const hi = w & 0x8080808080808080;
    const lo = (w & 0x7f7f7f7f7f7f7f7f) << 1;
    return lo ^ ((hi >> 7) *% gf_reduce_byte);
}

pub fn xorBytes(dst: []u8, src: []const u8) void {
    const n = @min(dst.len, src.len);
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        const a = std.mem.readInt(u64, dst[i..][0..8], .little);
        const b = std.mem.readInt(u64, src[i..][0..8], .little);
        std.mem.writeInt(u64, dst[i..][0..8], a ^ b, .little);
    }
    while (i < n) : (i += 1) {
        dst[i] ^= src[i];
    }
}

pub fn genRaid5Parity(data: []const []const u8, p: []u8) Raid56Error!void {
    if (data.len < 1) return Raid56Error.InvalidParameters;
    for (data) |d| {
        if (d.len != p.len) return Raid56Error.InvalidParameters;
    }
    @memcpy(p, data[0]);
    for (data[1..]) |d| {
        xorBytes(p, d);
    }
}

pub fn genRaid6Parity(data: []const []const u8, p: []u8, q: []u8) Raid56Error!void {
    const nr_data = data.len;
    if (nr_data < 1 or nr_data > raid6_max_data or p.len != q.len) return Raid56Error.InvalidParameters;
    const n = p.len;
    for (data) |d| {
        if (d.len != n) return Raid56Error.InvalidParameters;
    }
    if (n == 0) return;
    if (nr_data == 1) {
        @memcpy(p, data[0]);
        @memcpy(q, data[0]);
        return;
    }

    const last = data[nr_data - 1];
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        var wp = std.mem.readInt(u64, last[i..][0..8], .little);
        var wq = wp;
        var j: usize = nr_data - 1;
        while (j > 0) {
            j -= 1;
            const d = std.mem.readInt(u64, data[j][i..][0..8], .little);
            wp ^= d;
            wq = swarMul2(wq) ^ d;
        }
        std.mem.writeInt(u64, p[i..][0..8], wp, .little);
        std.mem.writeInt(u64, q[i..][0..8], wq, .little);
    }
    while (i < n) : (i += 1) {
        var bp = last[i];
        var bq = bp;
        var j: usize = nr_data - 1;
        while (j > 0) {
            j -= 1;
            const d = data[j][i];
            bp ^= d;
            bq = gf_mul_table[2][bq] ^ d;
        }
        p[i] = bp;
        q[i] = bq;
    }
}

fn genRaid6PartialSyndrome(data: []const ?[]const u8, skip_a: usize, skip_b: ?usize, pxy: []u8, qxy: []u8) void {
    const nr_data = data.len;
    const n = pxy.len;
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        var wp: u64 = 0;
        var wq: u64 = 0;
        var j: usize = nr_data;
        while (j > 0) {
            j -= 1;
            wq = swarMul2(wq);
            if (j == skip_a or (skip_b != null and j == skip_b.?)) continue;
            const d = std.mem.readInt(u64, data[j].?[i..][0..8], .little);
            wp ^= d;
            wq ^= d;
        }
        std.mem.writeInt(u64, pxy[i..][0..8], wp, .little);
        std.mem.writeInt(u64, qxy[i..][0..8], wq, .little);
    }
    while (i < n) : (i += 1) {
        var bp: u8 = 0;
        var bq: u8 = 0;
        var j: usize = nr_data;
        while (j > 0) {
            j -= 1;
            bq = gf_mul_table[2][bq];
            if (j == skip_a or (skip_b != null and j == skip_b.?)) continue;
            const d = data[j].?[i];
            bp ^= d;
            bq ^= d;
        }
        pxy[i] = bp;
        qxy[i] = bq;
    }
}

pub fn recoverRaid5Single(data: []const ?[]const u8, p: []const u8, fail_slot: usize, out: []u8) Raid56Error!void {
    const nr_data = data.len;
    if (nr_data < 1 or fail_slot > nr_data) return Raid56Error.InvalidParameters;
    const n = out.len;
    if (fail_slot == nr_data) {
        for (data, 0..) |opt_d, j| {
            const d = opt_d orelse return Raid56Error.InvalidParameters;
            if (d.len != n) return Raid56Error.InvalidParameters;
            if (j == 0) @memcpy(out, d) else xorBytes(out, d);
        }
        return;
    }
    if (p.len != n) return Raid56Error.InvalidParameters;
    @memcpy(out, p);
    for (data, 0..) |opt_d, j| {
        if (j == fail_slot) continue;
        const d = opt_d orelse return Raid56Error.InvalidParameters;
        if (d.len != n) return Raid56Error.InvalidParameters;
        xorBytes(out, d);
    }
}

pub fn recoverRaid6DataFromQ(data: []const ?[]const u8, q: []const u8, fail_slot: usize, out: []u8) Raid56Error!void {
    const nr_data = data.len;
    if (nr_data < 1 or nr_data > raid6_max_data or fail_slot >= nr_data) return Raid56Error.InvalidParameters;
    const n = out.len;
    if (q.len != n) return Raid56Error.InvalidParameters;
    for (data, 0..) |opt_d, j| {
        if (j == fail_slot) continue;
        const d = opt_d orelse return Raid56Error.InvalidParameters;
        if (d.len != n) return Raid56Error.InvalidParameters;
    }
    const tbl = &gf_mul_table[gfExp(-@as(i32, @intCast(fail_slot)))];
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        var wq: u64 = 0;
        var j: usize = nr_data;
        while (j > 0) {
            j -= 1;
            wq = swarMul2(wq);
            if (j == fail_slot) continue;
            wq ^= std.mem.readInt(u64, data[j].?[i..][0..8], .little);
        }
        const diff = wq ^ std.mem.readInt(u64, q[i..][0..8], .little);
        out[i + 0] = tbl[@as(u8, @truncate(diff >> 0))];
        out[i + 1] = tbl[@as(u8, @truncate(diff >> 8))];
        out[i + 2] = tbl[@as(u8, @truncate(diff >> 16))];
        out[i + 3] = tbl[@as(u8, @truncate(diff >> 24))];
        out[i + 4] = tbl[@as(u8, @truncate(diff >> 32))];
        out[i + 5] = tbl[@as(u8, @truncate(diff >> 40))];
        out[i + 6] = tbl[@as(u8, @truncate(diff >> 48))];
        out[i + 7] = tbl[@as(u8, @truncate(diff >> 56))];
    }
    while (i < n) : (i += 1) {
        var bq: u8 = 0;
        var j: usize = nr_data;
        while (j > 0) {
            j -= 1;
            bq = gf_mul_table[2][bq];
            if (j == fail_slot) continue;
            bq ^= data[j].?[i];
        }
        out[i] = tbl[bq ^ q[i]];
    }
}

pub fn recoverRaid6Single(
    allocator: std.mem.Allocator,
    data: []const ?[]const u8,
    p: ?[]const u8,
    q: ?[]const u8,
    fail_slot: usize,
    out: []u8,
) Raid56Error!void {
    const nr_data = data.len;
    if (nr_data < 1 or nr_data > raid6_max_data or fail_slot > nr_data + 1) return Raid56Error.InvalidParameters;
    if (fail_slot == nr_data) {
        return recoverRaid5Single(data, &.{}, nr_data, out);
    }
    if (fail_slot == nr_data + 1) {
        const non_null = try allocator.alloc([]const u8, nr_data);
        defer allocator.free(non_null);
        for (data, 0..) |opt_d, j| non_null[j] = opt_d orelse return Raid56Error.InvalidParameters;
        const tmp_p = try allocator.alloc(u8, out.len);
        defer allocator.free(tmp_p);
        return genRaid6Parity(non_null, tmp_p, out);
    }
    if (p) |pb| {
        return recoverRaid5Single(data, pb, fail_slot, out);
    }
    const qb = q orelse return Raid56Error.InvalidParameters;
    return recoverRaid6DataFromQ(data, qb, fail_slot, out);
}

pub fn recoverRaid6Dual(
    allocator: std.mem.Allocator,
    data: []const ?[]const u8,
    p: ?[]const u8,
    q: ?[]const u8,
    fail_a_in: usize,
    fail_b_in: usize,
    out_a_in: []u8,
    out_b_in: []u8,
) Raid56Error!void {
    const nr_data = data.len;
    const slot_p = nr_data;
    const slot_q = nr_data + 1;
    if (nr_data < 1 or nr_data > raid6_max_data or fail_a_in > slot_q or fail_b_in > slot_q or fail_a_in == fail_b_in) {
        return Raid56Error.InvalidParameters;
    }
    if (out_a_in.len != out_b_in.len) return Raid56Error.InvalidParameters;

    var fail_a = fail_a_in;
    var fail_b = fail_b_in;
    var out_a = out_a_in;
    var out_b = out_b_in;
    if (fail_a > fail_b) {
        std.mem.swap(usize, &fail_a, &fail_b);
        std.mem.swap([]u8, &out_a, &out_b);
    }
    const n = out_a.len;

    // Case 1: P + Q failed.
    if (fail_a == slot_p and fail_b == slot_q) {
        const non_null = try allocator.alloc([]const u8, nr_data);
        defer allocator.free(non_null);
        for (data, 0..) |opt_d, j| non_null[j] = opt_d orelse return Raid56Error.InvalidParameters;
        return genRaid6Parity(non_null, out_a, out_b);
    }

    // Case 2: Data(x) + Q failed.
    if (fail_a < nr_data and fail_b == slot_q) {
        const pb = p orelse return Raid56Error.InvalidParameters;
        try recoverRaid5Single(data, pb, fail_a, out_a);
        const merged = try allocator.alloc([]const u8, nr_data);
        defer allocator.free(merged);
        for (data, 0..) |opt_d, j| {
            merged[j] = if (j == fail_a) out_a else (opt_d orelse return Raid56Error.InvalidParameters);
        }
        const tmp_p = try allocator.alloc(u8, n);
        defer allocator.free(tmp_p);
        return genRaid6Parity(merged, tmp_p, out_b);
    }

    // Case 3: Data(x) + P failed.
    if (fail_a < nr_data and fail_b == slot_p) {
        const qb = q orelse return Raid56Error.InvalidParameters;
        try recoverRaid6DataFromQ(data, qb, fail_a, out_a);
        const merged = try allocator.alloc([]const u8, nr_data);
        defer allocator.free(merged);
        for (data, 0..) |opt_d, j| {
            merged[j] = if (j == fail_a) out_a else (opt_d orelse return Raid56Error.InvalidParameters);
        }
        return genRaid5Parity(merged, out_b);
    }

    // Case 4: Data(x) + Data(y) failed (0 <= x < y < nr_data).
    const pb = p orelse return Raid56Error.InvalidParameters;
    const qb = q orelse return Raid56Error.InvalidParameters;
    if (pb.len != n or qb.len != n) return Raid56Error.InvalidParameters;
    for (data, 0..) |opt_d, j| {
        if (j == fail_a or j == fail_b) continue;
        const d = opt_d orelse return Raid56Error.InvalidParameters;
        if (d.len != n) return Raid56Error.InvalidParameters;
    }

    const pxy = try allocator.alloc(u8, n);
    defer allocator.free(pxy);
    const qxy = try allocator.alloc(u8, n);
    defer allocator.free(qxy);
    genRaid6PartialSyndrome(data, fail_a, fail_b, pxy, qxy);

    const gx = gf_tables.exp[fail_a];
    const gy = gf_tables.exp[fail_b];
    const inv = gf_tables.inv[gx ^ gy];
    const tbl_a = &gf_mul_table[gf_mul_table[inv][gx]];
    const tbl_b = &gf_mul_table[inv];

    for (0..n) |i| {
        const dp = pb[i] ^ pxy[i];
        const dq = qb[i] ^ qxy[i];
        const dy = tbl_a[dp] ^ tbl_b[dq];
        out_b[i] = dy;
        out_a[i] = dp ^ dy;
    }
}

// ============================================================================
// Full-Stripe Geometry & Rotation Mapping
// ============================================================================

pub inline fn isRaid56Profile(chunk_type: u64) bool {
    const p = chunk_type & c.block_group_profile_mask;
    return p == c.block_group_raid5 or p == c.block_group_raid6;
}

pub inline fn parityCount(chunk_type: u64) usize {
    return switch (chunk_type & c.block_group_profile_mask) {
        c.block_group_raid5 => 1,
        c.block_group_raid6 => 2,
        else => 0,
    };
}

pub fn dataStripes(ch: *const ondisk.ChunkItem) Raid56Error!usize {
    const nr_parity = parityCount(ch.chunk_type);
    if (nr_parity == 0) return Raid56Error.UnsupportedProfile;
    if (ch.stripes.len < nr_parity + 1) return Raid56Error.InvalidParameters;
    const nr_data = ch.stripes.len - nr_parity;
    if (nr_parity == 2 and nr_data > raid6_max_data) return Raid56Error.UnsupportedProfile;
    return nr_data;
}

pub const StripeLoc = struct {
    slot: usize = 0,
    stripe_idx: usize = 0,
    devid: u64 = 0,
    phys_off: u64 = 0,
};

pub const FullStripe = struct {
    stripe_nr: u64,
    logical_base: u64,
    stripe_len: u64,
    nr_data: usize,
    nr_parity: usize,
    full_len: u64,
    data: []StripeLoc,
    p: StripeLoc,
    q: StripeLoc = .{},

    pub fn deinit(self: *FullStripe, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }

    pub fn slotLoc(self: *const FullStripe, slot: usize) StripeLoc {
        if (slot < self.nr_data) return self.data[slot];
        if (slot == self.nr_data) return self.p;
        return self.q;
    }
};

pub const Slice = struct {
    stripe_nr: u64,
    data_slot: usize,
    in_stripe_off: u64,
    logical: u64,
    buf_off: usize,
    length: usize,
    devid: u64,
    phys_off: u64,
};

pub fn mapFullStripe(allocator: std.mem.Allocator, ch: *const ondisk.ChunkItem, stripe_nr: u64) Raid56Error!FullStripe {
    const nr_data = try dataStripes(ch);
    const nr_parity = parityCount(ch.chunk_type);
    const n: u64 = ch.stripes.len;
    const sl: u64 = if (ch.stripe_len > 0) ch.stripe_len else default_stripe_len;
    const full_len = @as(u64, nr_data) * sl;
    const rot = stripe_nr % n;

    const data_locs = try allocator.alloc(StripeLoc, nr_data);
    for (0..nr_data) |j| {
        const s_idx: usize = @intCast((rot + @as(u64, j)) % n);
        const st = ch.stripes[s_idx];
        data_locs[j] = .{
            .slot = j,
            .stripe_idx = s_idx,
            .devid = st.devid,
            .phys_off = st.offset + stripe_nr * sl,
        };
    }
    const p_idx: usize = @intCast((rot + @as(u64, nr_data)) % n);
    const p_st = ch.stripes[p_idx];
    const p_loc: StripeLoc = .{
        .slot = nr_data,
        .stripe_idx = p_idx,
        .devid = p_st.devid,
        .phys_off = p_st.offset + stripe_nr * sl,
    };
    var q_loc: StripeLoc = .{};
    if (nr_parity == 2) {
        const q_idx: usize = @intCast((rot + @as(u64, nr_data) + 1) % n);
        const q_st = ch.stripes[q_idx];
        q_loc = .{
            .slot = nr_data + 1,
            .stripe_idx = q_idx,
            .devid = q_st.devid,
            .phys_off = q_st.offset + stripe_nr * sl,
        };
    }

    return .{
        .stripe_nr = stripe_nr,
        .logical_base = ch.logical + stripe_nr * full_len,
        .stripe_len = sl,
        .nr_data = nr_data,
        .nr_parity = nr_parity,
        .full_len = full_len,
        .data = data_locs,
        .p = p_loc,
        .q = q_loc,
    };
}

pub fn splitSlices(allocator: std.mem.Allocator, ch: *const ondisk.ChunkItem, logical: u64, length: u64) Raid56Error![]Slice {
    if (length == 0) return try allocator.alloc(Slice, 0);
    if (logical < ch.logical or length > ch.length or logical - ch.logical > ch.length - length) {
        return Raid56Error.UnmappedLogical;
    }
    const nr_data = try dataStripes(ch);
    const n: u64 = ch.stripes.len;
    const sl: u64 = if (ch.stripe_len > 0) ch.stripe_len else default_stripe_len;
    const full_len = @as(u64, nr_data) * sl;

    var out: std.ArrayList(Slice) = .empty;
    errdefer out.deinit(allocator);
    var rel = logical - ch.logical;
    var buf_off: usize = 0;
    var rem = length;
    while (rem > 0) {
        const stripe_nr = rel / full_len;
        const in_full = rel % full_len;
        const data_slot: usize = @intCast(in_full / sl);
        const in_stripe_off = in_full % sl;
        const seg_len = @min(rem, sl - in_stripe_off);
        const rot = stripe_nr % n;
        const s_idx: usize = @intCast((rot + @as(u64, data_slot)) % n);
        const st = ch.stripes[s_idx];

        try out.append(allocator, .{
            .stripe_nr = stripe_nr,
            .data_slot = data_slot,
            .in_stripe_off = in_stripe_off,
            .logical = ch.logical + rel,
            .buf_off = buf_off,
            .length = @intCast(seg_len),
            .devid = st.devid,
            .phys_off = st.offset + stripe_nr * sl + in_stripe_off,
        });
        rel += seg_len;
        buf_off += @intCast(seg_len);
        rem -= seg_len;
    }
    return out.toOwnedSlice(allocator);
}

pub fn fullStripeOverlapsSuperblock(ch: *const ondisk.ChunkItem, logical: u64, length: u64) bool {
    if (length == 0) return false;
    if (logical < ch.logical or length > ch.length or logical - ch.logical > ch.length - length) return true;
    const nr_data = dataStripes(ch) catch return true;
    const sl: u64 = if (ch.stripe_len > 0) ch.stripe_len else default_stripe_len;
    const full_len = @as(u64, nr_data) * sl;
    const first_fs = (logical - ch.logical) / full_len;
    const last_fs = (logical + length - 1 - ch.logical) / full_len;
    var sn = first_fs;
    while (sn <= last_fs) : (sn += 1) {
        for (ch.stripes) |st| {
            const p_start = st.offset + sn * sl;
            const p_end = p_start + sl;
            for (c.superblock_offsets) |sb_off| {
                const sb_end = sb_off + c.superblock_size;
                if (p_start < sb_end and p_end > sb_off) return true;
            }
        }
    }
    return false;
}

// ============================================================================
// High-Level RAID5/6 Batch Write (Full Stripe Coalescing + Controlled RMW)
// and Parity Read Reconstruction Engine
// ============================================================================

pub const WriteItem = struct {
    logical: u64,
    data: []const u8,
};

pub const WriteOptions = struct {
    full_zero_init: bool = false,
    metrics: ?*metrics_mod.BtrfsMetrics = null,
};

const SlotPatch = struct {
    off: u64,
    data: []const u8,
};

const FsKey = struct {
    chunk_logical: u64,
    stripe_nr: u64,
};

fn isRangeCovered(allocator: std.mem.Allocator, patches: []const SlotPatch, lo: u64, hi: u64) !bool {
    if (patches.len == 0 or hi <= lo) return false;
    if (patches.len == 1) {
        return patches[0].off <= lo and patches[0].off + patches[0].data.len >= hi;
    }
    const Iv = struct { s: u64, e: u64 };
    const ivs = try allocator.alloc(Iv, patches.len);
    defer allocator.free(ivs);
    for (patches, 0..) |p, i| ivs[i] = .{ .s = p.off, .e = p.off + p.data.len };
    std.mem.sort(Iv, ivs, {}, struct {
        fn lt(_: void, a: Iv, b: Iv) bool {
            return a.s < b.s;
        }
    }.lt);
    var cur = lo;
    for (ivs) |iv| {
        if (iv.e <= cur) continue;
        if (iv.s > cur) return false;
        cur = iv.e;
        if (cur >= hi) return true;
    }
    return cur >= hi;
}

pub fn writeBatch(
    allocator: std.mem.Allocator,
    pool: chunk.DevicePool,
    cm: *const chunk.ChunkMap,
    items: []const WriteItem,
    opts: WriteOptions,
) anyerror!void {
    if (items.len == 0) return;

    const Group = struct {
        ch: ondisk.ChunkItem, // cloned snapshot of ChunkItem
        stripe_nr: u64,
        patches: []std.ArrayList(SlotPatch),
    };

    var groups: std.AutoHashMapUnmanaged(FsKey, Group) = .empty;
    defer {
        var it = groups.valueIterator();
        while (it.next()) |g| {
            var ch_mut = g.ch;
            ch_mut.deinit(allocator);
            for (g.patches) |*pl| pl.deinit(allocator);
            allocator.free(g.patches);
        }
        groups.deinit(allocator);
    }
    var keys: std.ArrayList(FsKey) = .empty;
    defer keys.deinit(allocator);

    for (items) |it| {
        if (it.data.len == 0) continue;
        const ch_copy = blk: {
            const mut_cm: *chunk.ChunkMap = @constCast(cm);
            mut_cm.lock.lockShared();
            defer mut_cm.lock.unlockShared();
            const ch_ptr = try cm.findChunk(it.logical, it.data.len);
            break :blk try ch_ptr.clone(allocator);
        };
        defer {
            var tmp = ch_copy;
            tmp.deinit(allocator);
        }
        const nr_data = try dataStripes(&ch_copy);
        const slices = try splitSlices(allocator, &ch_copy, it.logical, it.data.len);
        defer allocator.free(slices);

        for (slices) |sl| {
            const k: FsKey = .{ .chunk_logical = ch_copy.logical, .stripe_nr = sl.stripe_nr };
            const gop = try groups.getOrPut(allocator, k);
            if (!gop.found_existing) {
                const cloned = try ch_copy.clone(allocator);
                errdefer {
                    var tmp = cloned;
                    tmp.deinit(allocator);
                }
                const patches = try allocator.alloc(std.ArrayList(SlotPatch), nr_data);
                for (patches) |*pl| pl.* = .empty;
                gop.value_ptr.* = .{ .ch = cloned, .stripe_nr = sl.stripe_nr, .patches = patches };
                try keys.append(allocator, k);
            }
            try gop.value_ptr.patches[sl.data_slot].append(allocator, .{
                .off = sl.in_stripe_off,
                .data = it.data[sl.buf_off .. sl.buf_off + sl.length],
            });
        }
    }

    std.mem.sort(FsKey, keys.items, {}, struct {
        fn lt(_: void, a: FsKey, b: FsKey) bool {
            if (a.chunk_logical != b.chunk_logical) return a.chunk_logical < b.chunk_logical;
            return a.stripe_nr < b.stripe_nr;
        }
    }.lt);

    for (keys.items) |k| {
        const g = groups.getPtr(k).?;
        try writeOneFullStripe(allocator, pool, &g.ch, g.stripe_nr, g.patches, opts);
    }
}

fn writeOneFullStripe(
    allocator: std.mem.Allocator,
    pool: chunk.DevicePool,
    ch: *const ondisk.ChunkItem,
    stripe_nr: u64,
    patches: []const std.ArrayList(SlotPatch),
    opts: WriteOptions,
) anyerror!void {
    var rfs = try mapFullStripe(allocator, ch, stripe_nr);
    defer rfs.deinit(allocator);

    const nr_data = rfs.nr_data;
    const nr_parity = rfs.nr_parity;
    const total_slots = nr_data + nr_parity;

    var lo: u64 = rfs.stripe_len;
    var hi: u64 = 0;
    if (opts.full_zero_init) {
        lo = 0;
        hi = rfs.stripe_len;
    } else {
        for (0..nr_data) |j| {
            for (patches[j].items) |p| {
                if (p.off < lo) lo = p.off;
                const end = p.off + p.data.len;
                if (end > hi) hi = end;
            }
        }
    }
    if (hi <= lo) return;
    const span: usize = @intCast(hi - lo);

    const slot_covered = try allocator.alloc(bool, nr_data);
    defer allocator.free(slot_covered);
    var all_covered = true;
    for (0..nr_data) |j| {
        slot_covered[j] = try isRangeCovered(allocator, patches[j].items, lo, hi);
        if (!slot_covered[j]) all_covered = false;
    }

    const slot_missing = try allocator.alloc(bool, total_slots);
    defer allocator.free(slot_missing);
    var missing_slots: std.ArrayList(usize) = .empty;
    defer missing_slots.deinit(allocator);
    for (0..total_slots) |s| {
        const loc = rfs.slotLoc(s);
        if (pool.get(loc.devid) == null) {
            slot_missing[s] = true;
            try missing_slots.append(allocator, s);
        } else {
            slot_missing[s] = false;
        }
    }
    if (missing_slots.items.len > 0) {
        if (!pool.allow_degraded_write or missing_slots.items.len > nr_parity) {
            return chunk.ChunkError.MissingDevice;
        }
    }

    const data_bufs = try allocator.alloc([]u8, nr_data);
    var allocated_data: usize = 0;
    defer {
        for (0..allocated_data) |j| allocator.free(data_bufs[j]);
        allocator.free(data_bufs);
    }
    for (0..nr_data) |j| {
        data_bufs[j] = try allocator.alloc(u8, span);
        allocated_data = j + 1;
    }
    const p_buf = try allocator.alloc(u8, span);
    defer allocator.free(p_buf);
    const q_buf: ?[]u8 = if (nr_parity == 2) try allocator.alloc(u8, span) else null;
    defer if (q_buf) |qb| allocator.free(qb);

    if (all_covered) {
        if (opts.metrics) |m| _ = m.raid56_full_stripe_writes.fetchAdd(1, .monotonic);
        for (0..nr_data) |j| {
            for (patches[j].items) |patch| {
                const dst_off: usize = @intCast(patch.off - lo);
                @memcpy(data_bufs[j][dst_off .. dst_off + patch.data.len], patch.data);
            }
        }
    } else if (opts.full_zero_init) {
        if (opts.metrics) |m| _ = m.raid56_full_stripe_writes.fetchAdd(1, .monotonic);
        for (0..nr_data) |j| {
            @memset(data_bufs[j], 0);
            for (patches[j].items) |patch| {
                const dst_off: usize = @intCast(patch.off - lo);
                @memcpy(data_bufs[j][dst_off .. dst_off + patch.data.len], patch.data);
            }
        }
    } else {
        if (opts.metrics) |m| _ = m.raid56_rmw_writes.fetchAdd(1, .monotonic);

        var missing_uncovered: std.ArrayList(usize) = .empty;
        defer missing_uncovered.deinit(allocator);
        for (0..nr_data) |j| {
            if (slot_missing[j] and !slot_covered[j]) try missing_uncovered.append(allocator, j);
        }

        if (missing_uncovered.items.len > 0) {
            for (0..nr_data) |j| {
                if (slot_missing[j]) continue;
                const dev = pool.get(rfs.data[j].devid) orelse return chunk.ChunkError.MissingDevice;
                if (try dev.readAt(data_bufs[j], rfs.data[j].phys_off + lo) != span) return blockdev.Error.IoFailed;
            }
            if (!slot_missing[nr_data]) {
                const dev = pool.get(rfs.p.devid) orelse return chunk.ChunkError.MissingDevice;
                if (try dev.readAt(p_buf, rfs.p.phys_off + lo) != span) return blockdev.Error.IoFailed;
            }
            if (nr_parity == 2 and !slot_missing[nr_data + 1]) {
                const dev = pool.get(rfs.q.devid) orelse return chunk.ChunkError.MissingDevice;
                if (try dev.readAt(q_buf.?, rfs.q.phys_off + lo) != span) return blockdev.Error.IoFailed;
            }

            const opt_data = try allocator.alloc(?[]const u8, nr_data);
            defer allocator.free(opt_data);
            for (0..nr_data) |j| opt_data[j] = if (slot_missing[j]) null else data_bufs[j];

            if (nr_parity == 1) {
                const m_slot = missing_uncovered.items[0];
                try recoverRaid5Single(opt_data, p_buf, m_slot, data_bufs[m_slot]);
            } else if (missing_slots.items.len == 1) {
                const m_slot = missing_slots.items[0];
                try recoverRaid6Single(allocator, opt_data, if (!slot_missing[nr_data]) p_buf else null, q_buf, m_slot, data_bufs[m_slot]);
            } else {
                const fa = missing_slots.items[0];
                const fb = missing_slots.items[1];
                const tmp_a: ?[]u8 = if (fa >= nr_data) try allocator.alloc(u8, span) else null;
                defer if (tmp_a) |ta| allocator.free(ta);
                const tmp_b: ?[]u8 = if (fb >= nr_data) try allocator.alloc(u8, span) else null;
                defer if (tmp_b) |tb| allocator.free(tb);
                const out_a = if (fa < nr_data) data_bufs[fa] else tmp_a.?;
                const out_b = if (fb < nr_data) data_bufs[fb] else tmp_b.?;
                try recoverRaid6Dual(
                    allocator,
                    opt_data,
                    if (!slot_missing[nr_data]) p_buf else null,
                    if (!slot_missing[nr_data + 1]) q_buf else null,
                    fa,
                    fb,
                    out_a,
                    out_b,
                );
            }
        } else {
            for (0..nr_data) |j| {
                if (slot_covered[j]) continue;
                const dev = pool.get(rfs.data[j].devid) orelse return chunk.ChunkError.MissingDevice;
                if (try dev.readAt(data_bufs[j], rfs.data[j].phys_off + lo) != span) return blockdev.Error.IoFailed;
            }
        }

        for (0..nr_data) |j| {
            for (patches[j].items) |patch| {
                const dst_off: usize = @intCast(patch.off - lo);
                @memcpy(data_bufs[j][dst_off .. dst_off + patch.data.len], patch.data);
            }
        }
    }

    const const_data = try allocator.alloc([]const u8, nr_data);
    defer allocator.free(const_data);
    for (0..nr_data) |j| const_data[j] = data_bufs[j];

    if (nr_parity == 1) {
        try genRaid5Parity(const_data, p_buf);
    } else {
        try genRaid6Parity(const_data, p_buf, q_buf.?);
    }

    for (0..nr_data) |j| {
        if (slot_missing[j]) continue;
        if (opts.full_zero_init) {
            const dev = pool.get(rfs.data[j].devid) orelse return chunk.ChunkError.MissingDevice;
            _ = try dev.writeAt(data_bufs[j], rfs.data[j].phys_off + lo);
            continue;
        }
        if (patches[j].items.len == 0) continue;
        const dev = pool.get(rfs.data[j].devid) orelse return chunk.ChunkError.MissingDevice;
        if (slot_covered[j]) {
            _ = try dev.writeAt(data_bufs[j], rfs.data[j].phys_off + lo);
        } else {
            for (patches[j].items) |patch| {
                _ = try dev.writeAt(patch.data, rfs.data[j].phys_off + patch.off);
            }
        }
    }
    if (!slot_missing[nr_data]) {
        const dev = pool.get(rfs.p.devid) orelse return chunk.ChunkError.MissingDevice;
        _ = try dev.writeAt(p_buf, rfs.p.phys_off + lo);
    }
    if (nr_parity == 2 and !slot_missing[nr_data + 1]) {
        const dev = pool.get(rfs.q.devid) orelse return chunk.ChunkError.MissingDevice;
        _ = try dev.writeAt(q_buf.?, rfs.q.phys_off + lo);
    }
}

pub fn tryRecoverUnit(
    allocator: std.mem.Allocator,
    pool: chunk.DevicePool,
    rfs: *const FullStripe,
    target_slot: usize,
    in_stripe_off: u64,
    unit_len: usize,
    val_ctx: anytype,
    comptime validateFn: ?fn (@TypeOf(val_ctx), []const u8) bool,
    other_ctx: anytype,
    comptime extraOtherVerifyFn: ?fn (@TypeOf(other_ctx), usize, []const u8) ?bool,
    out: []u8,
) anyerror!bool {
    const nr_data = rfs.nr_data;
    const nr_parity = rfs.nr_parity;
    const slot_p = nr_data;
    const slot_q = nr_data + 1;
    const total_slots = nr_data + nr_parity;

    const owned_data = try allocator.alloc(?[]u8, nr_data);
    for (owned_data) |*od| od.* = null;
    defer {
        for (owned_data) |opt_b| if (opt_b) |b| allocator.free(b);
        allocator.free(owned_data);
    }
    var p_buf: ?[]u8 = null;
    defer if (p_buf) |pb| allocator.free(pb);
    var q_buf: ?[]u8 = null;
    defer if (q_buf) |qb| allocator.free(qb);

    const io_failed = try allocator.alloc(bool, total_slots);
    defer allocator.free(io_failed);
    @memset(io_failed, false);
    io_failed[target_slot] = true;

    for (0..nr_data) |j| {
        if (j == target_slot) continue;
        const dev = pool.get(rfs.data[j].devid) orelse {
            io_failed[j] = true;
            continue;
        };
        const b = try allocator.alloc(u8, unit_len);
        const nr = dev.readAt(b, rfs.data[j].phys_off + in_stripe_off) catch {
            allocator.free(b);
            io_failed[j] = true;
            continue;
        };
        if (nr != unit_len) {
            allocator.free(b);
            io_failed[j] = true;
            continue;
        }
        owned_data[j] = b;
    }
    if (pool.get(rfs.p.devid)) |p_dev| {
        const b = try allocator.alloc(u8, unit_len);
        if (p_dev.readAt(b, rfs.p.phys_off + in_stripe_off)) |nr| {
            if (nr == unit_len) p_buf = b else {
                allocator.free(b);
                io_failed[slot_p] = true;
            }
        } else |_| {
            allocator.free(b);
            io_failed[slot_p] = true;
        }
    } else {
        io_failed[slot_p] = true;
    }
    if (nr_parity == 2) {
        if (pool.get(rfs.q.devid)) |q_dev| {
            const b = try allocator.alloc(u8, unit_len);
            if (q_dev.readAt(b, rfs.q.phys_off + in_stripe_off)) |nr| {
                if (nr == unit_len) q_buf = b else {
                    allocator.free(b);
                    io_failed[slot_q] = true;
                }
            } else |_| {
                allocator.free(b);
                io_failed[slot_q] = true;
            }
        } else {
            io_failed[slot_q] = true;
        }
    }

    var failed_slots: std.ArrayList(usize) = .empty;
    defer failed_slots.deinit(allocator);
    for (0..total_slots) |s| {
        if (io_failed[s]) try failed_slots.append(allocator, s);
    }
    if (failed_slots.items.len > nr_parity) return false;

    const opt_data = try allocator.alloc(?[]const u8, nr_data);
    defer allocator.free(opt_data);
    for (0..nr_data) |j| opt_data[j] = if (owned_data[j]) |b| b else null;

    const cand = try allocator.alloc(u8, unit_len);
    defer allocator.free(cand);

    if (nr_parity == 1) {
        const pb = p_buf orelse return false;
        try recoverRaid5Single(opt_data, pb, target_slot, cand);
        if (validateFn) |vf| {
            if (!vf(val_ctx, cand)) return false;
        }
        @memcpy(out, cand);
        return true;
    }

    if (failed_slots.items.len == 2) {
        const fa = failed_slots.items[0];
        const fb = failed_slots.items[1];
        const out_a = try allocator.alloc(u8, unit_len);
        defer allocator.free(out_a);
        const out_b = try allocator.alloc(u8, unit_len);
        defer allocator.free(out_b);
        try recoverRaid6Dual(allocator, opt_data, p_buf, q_buf, fa, fb, out_a, out_b);
        const target_cand = if (fb == target_slot) out_b else out_a;
        if (validateFn) |vf| {
            if (!vf(val_ctx, target_cand)) return false;
        }
        @memcpy(out, target_cand);
        return true;
    }

    // RAID6: 1 known failed slot (target_slot). Step 1: fast P recovery.
    if (p_buf) |pb| {
        try recoverRaid5Single(opt_data, pb, target_slot, cand);
        if (validateFn == null or validateFn.?(val_ctx, cand)) {
            @memcpy(out, cand);
            return true;
        }
    }
    const vf = validateFn orelse return false;

    // Step 2: Q-only recovery (handles silent Data + silent P dual corruption!).
    if (q_buf) |qb| {
        try recoverRaid6DataFromQ(opt_data, qb, target_slot, cand);
        if (vf(val_ctx, cand)) {
            @memcpy(out, cand);
            return true;
        }
    }

    // Step 3: Dual erasure trial (target_slot + each other data slot) for silent Data+Data corruption!
    if (p_buf != null and q_buf != null) {
        const out_a = try allocator.alloc(u8, unit_len);
        defer allocator.free(out_a);
        const out_b = try allocator.alloc(u8, unit_len);
        defer allocator.free(out_b);
        var fallback: ?[]u8 = null;
        defer if (fallback) |fb| allocator.free(fb);

        for (0..nr_data) |other| {
            if (other == target_slot) continue;
            const fa = @min(target_slot, other);
            const fb_slot = @max(target_slot, other);
            recoverRaid6Dual(allocator, opt_data, p_buf, q_buf, fa, fb_slot, out_a, out_b) catch continue;
            const target_cand = if (fb_slot == target_slot) out_b else out_a;
            const other_cand = if (fb_slot == target_slot) out_a else out_b;
            if (vf(val_ctx, target_cand)) {
                if (extraOtherVerifyFn == null) {
                    @memcpy(out, target_cand);
                    return true;
                }
                if (extraOtherVerifyFn.?(other_ctx, other, other_cand)) |ok| {
                    if (ok) {
                        @memcpy(out, target_cand);
                        return true;
                    }
                    continue;
                }
                if (fallback == null) {
                    fallback = try allocator.dupe(u8, target_cand);
                }
            }
        }
        if (fallback) |fb_buf| {
            @memcpy(out, fb_buf);
            return true;
        }
    }
    return false;
}

pub fn readBlock(
    allocator: std.mem.Allocator,
    pool: chunk.DevicePool,
    ch: *const ondisk.ChunkItem,
    logical: u64,
    buf: []u8,
    ctx: anytype,
    comptime validateFn: ?fn (@TypeOf(ctx), usize, []const u8) anyerror!void,
    allow_heal: bool,
) anyerror!void {
    if (buf.len == 0) return;
    const slices = try splitSlices(allocator, ch, logical, buf.len);
    defer allocator.free(slices);

    if (slices.len == 1) {
        const sl = slices[0];
        var direct_ok = false;
        if (pool.get(sl.devid)) |dev| {
            const read_ok = blk: {
                const nr = dev.readAt(buf, sl.phys_off) catch break :blk false;
                break :blk nr == buf.len;
            };
            if (read_ok) {
                if (validateFn) |vf| {
                    if (vf(ctx, 0, buf)) |_| {
                        direct_ok = true;
                    } else |_| {}
                } else {
                    direct_ok = true;
                }
            }
        }
        if (direct_ok) return;

        var rfs = try mapFullStripe(allocator, ch, sl.stripe_nr);
        defer rfs.deinit(allocator);

        const Wrap = struct {
            inner: @TypeOf(ctx),
            out_buf: []u8,
            fn check(w: @This(), cand: []const u8) bool {
                // Copy cand into out_buf first because B-tree validateInPlace validates blk.rawBufMut()!
                @memcpy(w.out_buf, cand);
                if (validateFn) |vf| {
                    vf(w.inner, 0, w.out_buf) catch return false;
                }
                return true;
            }
        };
        const recovered = try tryRecoverUnit(
            allocator,
            pool,
            &rfs,
            sl.data_slot,
            sl.in_stripe_off,
            buf.len,
            Wrap{ .inner = ctx, .out_buf = buf },
            if (validateFn != null) Wrap.check else null,
            {},
            null,
            buf,
        );
        if (!recovered) return Raid56Error.RecoveryFailed;

        if (pool.raid56_rebuilds_counter) |rc| _ = rc.fetchAdd(1, .monotonic);
        if (allow_heal and !pool.read_only) {
            if (pool.get(sl.devid)) |hdev| {
                if (!hdev.readOnly()) {
                    if (hdev.writeAt(buf, sl.phys_off)) |_| {
                        hdev.sync() catch {};
                        if (pool.healed_counter) |hc| _ = hc.fetchAdd(1, .monotonic);
                    } else |_| {}
                }
            }
        }
        return;
    }

    // Multi-slice read (unchecksummed NODATASUM extent across stripes/full stripes).
    for (slices) |sl| {
        const dst = buf[sl.buf_off .. sl.buf_off + sl.length];
        var ok = false;
        if (pool.get(sl.devid)) |dev| {
            if (dev.readAt(dst, sl.phys_off)) |nr| {
                if (nr == dst.len) ok = true;
            } else |_| {}
        }
        if (!ok) {
            var rfs = try mapFullStripe(allocator, ch, sl.stripe_nr);
            defer rfs.deinit(allocator);
            const rec = try tryRecoverUnit(allocator, pool, &rfs, sl.data_slot, sl.in_stripe_off, dst.len, {}, null, {}, null, dst);
            if (!rec) return Raid56Error.RecoveryFailed;
            if (pool.raid56_rebuilds_counter) |rc| _ = rc.fetchAdd(1, .monotonic);
        }
    }
    if (validateFn) |vf| {
        try vf(ctx, 0, buf);
    }
}

pub fn readDataVerified(
    allocator: std.mem.Allocator,
    pool: chunk.DevicePool,
    ch: *const ondisk.ChunkItem,
    logical: u64,
    buf: []u8,
    csum_type: u16,
    expected_csums: []const u8,
    csum_sz: usize,
    sector_size: usize,
    allow_heal: bool,
    extra_ctx: anytype,
    comptime extraLogicalVerifyFn: ?fn (@TypeOf(extra_ctx), u64, []const u8) ?bool,
) anyerror!void {
    if (buf.len == 0) return;
    const slices = try splitSlices(allocator, ch, logical, buf.len);
    defer allocator.free(slices);

    var healed_devs: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer healed_devs.deinit(allocator);

    for (slices) |sl| {
        const dst = buf[sl.buf_off .. sl.buf_off + sl.length];
        const start_sec = sl.buf_off / sector_size;
        const sl_sectors = (sl.length + sector_size - 1) / sector_size;
        const sl_exp = expected_csums[start_sec * csum_sz .. (start_sec + sl_sectors) * csum_sz];

        var direct_ok = false;
        if (pool.get(sl.devid)) |dev| {
            if (dev.readAt(dst, sl.phys_off)) |nr| {
                if (nr == dst.len) direct_ok = true;
            } else |_| {}
        }
        if (direct_ok) {
            if (sl.length % sector_size == 0) {
                if (csum.verifySectorCsumsParallel(csum_type, dst, sector_size, sl_exp)) |_| {
                    continue;
                } else |_| {}
            } else {
                var all_good = true;
                var o: usize = 0;
                while (o < sl.length) : (o += sector_size) {
                    const e_off = @min(o + sector_size, sl.length);
                    const s_idx = o / sector_size;
                    csum.verifyCsum(csum_type, dst[o..e_off], sl_exp[s_idx * csum_sz .. (s_idx + 1) * csum_sz]) catch {
                        all_good = false;
                        break;
                    };
                }
                if (all_good) continue;
            }
        }

        var rfs = try mapFullStripe(allocator, ch, sl.stripe_nr);
        defer rfs.deinit(allocator);

        var off: usize = 0;
        while (off < sl.length) : (off += sector_size) {
            const s_len = @min(sector_size, sl.length - off);
            const sec_idx = start_sec + (off / sector_size);
            const exp = expected_csums[sec_idx * csum_sz .. (sec_idx + 1) * csum_sz];
            const sec_dst = dst[off .. off + s_len];

            if (direct_ok) {
                if (csum.verifyCsum(csum_type, sec_dst, exp)) |_| continue else |_| {}
            }

            const in_stripe_sec_off = sl.in_stripe_off + off;
            const SecVal = struct {
                csum_type: u16,
                exp: []const u8,
                fn check(sv: @This(), cand: []const u8) bool {
                    csum.verifyCsum(sv.csum_type, cand, sv.exp) catch return false;
                    return true;
                }
            };
            const OtherWrap = struct {
                inner: @TypeOf(extra_ctx),
                rfs_ptr: *const FullStripe,
                in_off: u64,
                fn check(ow: @This(), other_slot: usize, cand: []const u8) ?bool {
                    if (extraLogicalVerifyFn) |ef| {
                        const other_log = ow.rfs_ptr.logical_base + @as(u64, other_slot) * ow.rfs_ptr.stripe_len + ow.in_off;
                        return ef(ow.inner, other_log, cand);
                    }
                    return null;
                }
            };
            const rec = try tryRecoverUnit(
                allocator,
                pool,
                &rfs,
                sl.data_slot,
                in_stripe_sec_off,
                s_len,
                SecVal{ .csum_type = csum_type, .exp = exp },
                SecVal.check,
                OtherWrap{ .inner = extra_ctx, .rfs_ptr = &rfs, .in_off = in_stripe_sec_off },
                if (extraLogicalVerifyFn != null) OtherWrap.check else null,
                sec_dst,
            );
            if (!rec) return Raid56Error.RecoveryFailed;

            if (pool.raid56_rebuilds_counter) |rc| _ = rc.fetchAdd(1, .monotonic);
            if (allow_heal and !pool.read_only) {
                if (pool.get(sl.devid)) |hdev| {
                    if (!hdev.readOnly()) {
                        if (hdev.writeAt(sec_dst, sl.phys_off + off)) |_| {
                            try healed_devs.put(allocator, sl.devid, {});
                            if (pool.healed_counter) |hc| _ = hc.fetchAdd(1, .monotonic);
                        } else |_| {}
                    }
                }
            }
        }
    }

    if (allow_heal and !pool.read_only) {
        var it = healed_devs.keyIterator();
        while (it.next()) |devid_ptr| {
            if (pool.get(devid_ptr.*)) |dev| dev.sync() catch {};
        }
    }
}

// ============================================================================
// Pure Layer-1 Unit Tests (GF(2^8), Full 2-6 Disk Erasure Matrix, Rotation)
// ============================================================================

fn naiveGfMul(a_in: u8, b_in: u8) u8 {
    var a = a_in;
    var b = b_in;
    var r: u8 = 0;
    for (0..8) |_| {
        if ((b & 1) != 0) r ^= a;
        const hi = (a & 0x80) != 0;
        a <<= 1;
        if (hi) a ^= 0x1d;
        b >>= 1;
    }
    return r;
}

test "raid56 GF(2^8) algebra matches naive 0x11d multiplication and inverse" {
    for (0..256) |a| {
        for (0..256) |b| {
            try std.testing.expectEqual(naiveGfMul(@intCast(a), @intCast(b)), gfMul(@intCast(a), @intCast(b)));
        }
    }
    try std.testing.expectEqual(@as(u8, 0), gfInv(0));
    for (1..256) |a| {
        try std.testing.expectEqual(@as(u8, 1), gfMul(@intCast(a), gfInv(@intCast(a))));
    }
    for (0..255) |p| {
        try std.testing.expectEqual(@as(u8, 1), gfMul(gfExp(@intCast(p)), gfExp(-@as(i32, @intCast(p)))));
    }
}

test "raid56 parity and full single/dual erasure matrix across 2-6 disks" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();
    const sizes = [_]usize{ 1, 7, 15, 64, 4096, 4099 };

    // RAID5: 2..6 disks
    for (2..7) |total| {
        const nr_data = total - 1;
        for (sizes) |sz| {
            const data = try alloc.alloc([]u8, nr_data);
            defer {
                for (data) |d| alloc.free(d);
                alloc.free(data);
            }
            const cdata = try alloc.alloc([]const u8, nr_data);
            defer alloc.free(cdata);
            for (0..nr_data) |j| {
                data[j] = try alloc.alloc(u8, sz);
                rng.bytes(data[j]);
                cdata[j] = data[j];
            }
            const p = try alloc.alloc(u8, sz);
            defer alloc.free(p);
            try genRaid5Parity(cdata, p);

            const opt = try alloc.alloc(?[]const u8, nr_data);
            defer alloc.free(opt);
            const got = try alloc.alloc(u8, sz);
            defer alloc.free(got);

            for (0..nr_data + 1) |fail| {
                for (0..nr_data) |j| opt[j] = if (j == fail) null else data[j];
                try recoverRaid5Single(opt, p, fail, got);
                try std.testing.expectEqualSlices(u8, if (fail < nr_data) data[fail] else p, got);
            }
        }
    }

    // RAID6: 3..6 disks (verify naive Linux 6.18 Q + ALL single & dual erasure combinations)
    for (3..7) |total| {
        const nr_data = total - 2;
        const slot_p = nr_data;
        const slot_q = nr_data + 1;
        for (sizes) |sz| {
            const data = try alloc.alloc([]u8, nr_data);
            defer {
                for (data) |d| alloc.free(d);
                alloc.free(data);
            }
            const cdata = try alloc.alloc([]const u8, nr_data);
            defer alloc.free(cdata);
            for (0..nr_data) |j| {
                data[j] = try alloc.alloc(u8, sz);
                rng.bytes(data[j]);
                cdata[j] = data[j];
            }
            const p = try alloc.alloc(u8, sz);
            defer alloc.free(p);
            const q = try alloc.alloc(u8, sz);
            defer alloc.free(q);
            try genRaid6Parity(cdata, p, q);

            for (0..sz) |i| {
                var wp: u8 = 0;
                var wq: u8 = 0;
                for (0..nr_data) |j| {
                    wp ^= data[j][i];
                    wq ^= naiveGfMul(data[j][i], gfExp(@intCast(j)));
                }
                try std.testing.expectEqual(wp, p[i]);
                try std.testing.expectEqual(wq, q[i]);
            }

            const opt = try alloc.alloc(?[]const u8, nr_data);
            defer alloc.free(opt);
            const got_a = try alloc.alloc(u8, sz);
            defer alloc.free(got_a);
            const got_b = try alloc.alloc(u8, sz);
            defer alloc.free(got_b);

            for (0..slot_q + 1) |a| {
                for (0..slot_q + 1) |b| {
                    if (a == b) continue;
                    for (0..nr_data) |j| opt[j] = if (j == a or j == b) null else data[j];
                    const want_a = if (a == slot_p) p else if (a == slot_q) q else data[a];
                    const want_b = if (b == slot_p) p else if (b == slot_q) q else data[b];
                    try recoverRaid6Dual(
                        alloc,
                        opt,
                        if (a == slot_p or b == slot_p) null else p,
                        if (a == slot_q or b == slot_q) null else q,
                        a,
                        b,
                        got_a,
                        got_b,
                    );
                    try std.testing.expectEqualSlices(u8, want_a, got_a);
                    try std.testing.expectEqualSlices(u8, want_b, got_b);
                }
            }
        }
    }
}

test "raid56 multi-rotation geometry over 3 full rotation cycles" {
    const alloc = std.testing.allocator;
    var stripes = [_]ondisk.Stripe{
        .{ .devid = 1, .offset = 0x100000 },
        .{ .devid = 2, .offset = 0x200000 },
        .{ .devid = 3, .offset = 0x300000 },
        .{ .devid = 4, .offset = 0x400000 },
        .{ .devid = 5, .offset = 0x500000 },
    };
    const ch: ondisk.ChunkItem = .{
        .logical = 0x1000000,
        .length = 20 * 3 * 65536,
        .stripe_len = 65536,
        .chunk_type = c.block_group_data | c.block_group_raid6,
        .num_stripes = 5,
        .sub_stripes = 1,
        .stripes = &stripes,
    };
    for (0..15) |sn| {
        var rfs = try mapFullStripe(alloc, &ch, sn);
        defer rfs.deinit(alloc);
        const rot = sn % 5;
        for (0..3) |j| {
            const want_idx = (rot + j) % 5;
            try std.testing.expectEqual(want_idx, rfs.data[j].stripe_idx);
            try std.testing.expectEqual(stripes[want_idx].offset + sn * 65536, rfs.data[j].phys_off);
        }
        try std.testing.expectEqual((rot + 3) % 5, rfs.p.stripe_idx);
        try std.testing.expectEqual((rot + 4) % 5, rfs.q.stripe_idx);
    }
}
