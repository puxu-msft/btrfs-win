const std = @import("std");
const builtin = @import("builtin");

pub const CpuFeatures = packed struct(u32) {
    sse2: bool = false,
    ssse3: bool = false,
    sse4_1: bool = false,
    sse4_2: bool = false,
    pclmulqdq: bool = false,
    popcnt: bool = false,
    avx: bool = false,
    avx2: bool = false,
    fma: bool = false,
    bmi1: bool = false,
    bmi2: bool = false,
    erms: bool = false,
    sha_ni: bool = false,
    avx512f: bool = false,
    avx512dq: bool = false,
    avx512bw: bool = false,
    avx512vl: bool = false,
    avx512cd: bool = false,
    avx512vnni: bool = false,
    vpclmulqdq: bool = false,
    arm_neon: bool = false,
    arm_crc32: bool = false,
    reserved: u10 = 0,

    pub fn formatActive(self: CpuFeatures, buf: []u8) []const u8 {
        const names = .{
            .{ "sse2", "SSE2" },              .{ "ssse3", "SSSE3" },           .{ "sse4_1", "SSE4.1" },
            .{ "sse4_2", "SSE4.2" },          .{ "pclmulqdq", "PCLMULQDQ" },   .{ "popcnt", "POPCNT" },
            .{ "avx", "AVX" },                .{ "avx2", "AVX2" },             .{ "fma", "FMA" },
            .{ "bmi1", "BMI1" },              .{ "bmi2", "BMI2" },             .{ "erms", "ERMS" },
            .{ "sha_ni", "SHA-NI" },          .{ "avx512f", "AVX-512F" },      .{ "avx512dq", "AVX-512DQ" },
            .{ "avx512bw", "AVX-512BW" },     .{ "avx512vl", "AVX-512VL" },    .{ "avx512cd", "AVX-512CD" },
            .{ "avx512vnni", "AVX-512VNNI" }, .{ "vpclmulqdq", "VPCLMULQDQ" }, .{ "arm_neon", "NEON" },
            .{ "arm_crc32", "CRC32" },
        };
        var pos: usize = 0;
        inline for (names) |entry| {
            if (@field(self, entry[0])) {
                const separator: usize = @intFromBool(pos != 0);
                if (buf.len - pos >= separator + entry[1].len) {
                    if (pos != 0) buf[pos] = ' ';
                    pos += separator;
                    @memcpy(buf[pos..][0..entry[1].len], entry[1]);
                    pos += entry[1].len;
                }
            }
        }
        return if (pos == 0) "scalar" else buf[0..pos];
    }
};

var cached: std.atomic.Value(u32) = .init(0);
const ready: u32 = 1 << 31;
const CpuidRegs = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

fn cpuid(leaf: u32, subleaf: u32) CpuidRegs {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (leaf),
          [subleaf] "{ecx}" (subleaf),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

fn xgetbv0() u64 {
    var eax: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("xgetbv"
        : [eax] "={eax}" (eax),
          [edx] "={edx}" (edx),
        : [ecx] "{ecx}" (@as(u32, 0)),
    );
    return (@as(u64, edx) << 32) | eax;
}

fn bit(reg: u32, index: u5) bool {
    return reg & (@as(u32, 1) << index) != 0;
}

const WinArmProbe = if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) struct {
    const PF_ARM_V8_CRC32_INSTRUCTIONS_AVAILABLE: u32 = 31;
    extern "kernel32" fn IsProcessorFeaturePresent(ProcessorFeature: u32) callconv(.winapi) i32;
} else struct {};

fn probe() CpuFeatures {
    if (comptime builtin.cpu.arch == .aarch64) {
        var f: CpuFeatures = .{ .arm_neon = true };
        if (comptime builtin.os.tag == .windows) {
            f.arm_crc32 = WinArmProbe.IsProcessorFeaturePresent(WinArmProbe.PF_ARM_V8_CRC32_INSTRUCTIONS_AVAILABLE) != 0;
        }
        return f;
    }
    if (comptime builtin.cpu.arch != .x86_64) return .{};
    const max_leaf = cpuid(0, 0).eax;
    if (max_leaf < 1) return .{};
    const r1 = cpuid(1, 0);
    const xcr0 = if (bit(r1.ecx, 27)) xgetbv0() else 0;
    const r7 = if (max_leaf >= 7) cpuid(7, 0) else CpuidRegs{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
    return decode(r1, r7, xcr0);
}

fn decode(r1: CpuidRegs, r7: CpuidRegs, xcr0: u64) CpuFeatures {
    const avx = bit(r1.ecx, 27) and bit(r1.ecx, 28) and xcr0 & 0x06 == 0x06;
    const avx512 = avx and bit(r7.ebx, 16) and xcr0 & 0xe6 == 0xe6;
    return .{
        .sse2 = bit(r1.edx, 26),
        .pclmulqdq = bit(r1.ecx, 1),
        .ssse3 = bit(r1.ecx, 9),
        .fma = avx and bit(r1.ecx, 12),
        .sse4_1 = bit(r1.ecx, 19),
        .sse4_2 = bit(r1.ecx, 20),
        .popcnt = bit(r1.ecx, 23),
        .avx = avx,
        .bmi1 = bit(r7.ebx, 3),
        .avx2 = avx and bit(r7.ebx, 5),
        .bmi2 = bit(r7.ebx, 8),
        .erms = bit(r7.ebx, 9),
        .sha_ni = bit(r7.ebx, 29),
        .avx512f = avx512,
        .avx512dq = avx512 and bit(r7.ebx, 17),
        .avx512cd = avx512 and bit(r7.ebx, 28),
        .avx512bw = avx512 and bit(r7.ebx, 30),
        .avx512vl = avx512 and bit(r7.ebx, 31),
        .avx512vnni = avx512 and bit(r7.ecx, 11),
        .vpclmulqdq = avx and bit(r7.ecx, 10),
    };
}

pub inline fn get() CpuFeatures {
    const bits = cached.load(.monotonic);
    return @bitCast((if (bits != 0) bits else initCache()) & ~ready);
}

noinline fn initCache() u32 {
    const bits = ready | @as(u32, @bitCast(probe()));
    return cached.cmpxchgStrong(0, bits, .monotonic, .monotonic) orelse bits;
}

test "AVX ISA dispatch requires OSXSAVE and the appropriate XCR0 bits" {
    const leaf1: CpuidRegs = .{ .eax = 0, .ebx = 0, .ecx = (1 << 27) | (1 << 28) | (1 << 12), .edx = 0 };
    const leaf7: CpuidRegs = .{ .eax = 0, .ebx = (1 << 5) | (1 << 16), .ecx = (1 << 11) | (1 << 10), .edx = 0 };
    try std.testing.expect(!decode(leaf1, leaf7, 0x02).avx2);
    try std.testing.expect(decode(leaf1, leaf7, 0x06).avx2);
    try std.testing.expect(!decode(leaf1, leaf7, 0x06).avx512vnni);
    try std.testing.expect(decode(leaf1, leaf7, 0xe7).avx512vnni);
    var no_os = leaf1;
    no_os.ecx &= ~@as(u32, 1 << 27);
    try std.testing.expect(!decode(no_os, leaf7, 0xe7).fma);
    if (comptime builtin.cpu.arch == .x86_64) try std.testing.expect(get().sse2);
}
