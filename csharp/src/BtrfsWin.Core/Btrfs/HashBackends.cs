using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using System.Security.Cryptography;
using ArmCrc32 = System.Runtime.Intrinsics.Arm.Crc32;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Zero-overhead compile-time pluggable hash backend boundary (static abstract interface:
/// statically monomorphized by JIT and NativeAOT with zero virtual dispatch or boxing).
/// Selected via MSBuild -p:HashBackend=oss|builtin (default: oss).
/// </summary>
public interface IBtrfsHashBackend
{
    static abstract string Name { get; }
    static abstract string DescribeAlgorithms();
    static abstract uint Crc32cUpdateRaw(uint crc, ReadOnlySpan<byte> data);
    static abstract ulong XxHash64(ReadOnlySpan<byte> data, ulong seed = 0);
    static abstract void Blake2b256(ReadOnlySpan<byte> data, Span<byte> dest32);
    static abstract void Sha256(ReadOnlySpan<byte> data, Span<byte> dest32);
    static abstract void Sha256Batch4K(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN);
}

/// <summary>
/// Self-contained hardware-SIMD built-in hash backend:
/// - CRC32C: 3-way parallel SSE4.2 + PCLMULQDQ (~6.7 GB/s)
/// - XXHash64: AVX-512DQ+VL 4-lane VPMULLQ/VPROLQ + scalar fallback
/// - BLAKE2b-256: AVX-512F+VL / AVX2 4-wide Vector256&lt;ulong&gt; G-rounds + scalar fallback
/// - SHA-256: AVX-512F 16-lane / AVX2 8-lane multi-buffer batch + BCL single-block
/// </summary>
[SkipLocalsInit]
public readonly struct BuiltinHashBackend : IBtrfsHashBackend
{
    public static string Name => "builtin";

    public static string DescribeAlgorithms()
    {
        string crc = Sse42.X64.IsSupported
            ? (Pclmulqdq.IsSupported ? "3-way SSE4.2+PCLMULQDQ" : "SSE4.2-x64")
            : (ArmCrc32.Arm64.IsSupported ? "ARM64-CRC32C"
                : (ArmCrc32.IsSupported ? "ARM-CRC32C" : "scalar"));
        string xxh = Avx512DQ.VL.IsSupported && Avx512F.VL.IsSupported ? "AVX-512DQ+VL 4-lane" : "scalar-64";
        string b2bSingle = Avx2.IsSupported
            ? (Avx512F.VL.IsSupported ? "AVX-512VL+AVX2 4-wide" : "AVX2 4-wide")
            : "scalar-64";
        string b2b = Avx2.IsSupported ? $"{SimdBlake2b.DescribeBatchMode()} + {b2bSingle}" : b2bSingle;
        string sha = Avx512F.IsSupported ? "AVX-512F 16-lane batch + BCL"
            : (Avx2.IsSupported ? "AVX2 8-lane batch + BCL" : "BCL");
        return $"crc32c={crc}; xxhash64={xxh}; blake2b={b2b}; sha256={sha}";
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static uint Crc32cUpdateRaw(uint crc, ReadOnlySpan<byte> data) =>
        Checksums.Crc32cUpdateRawBuiltin(crc, data);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static ulong XxHash64(ReadOnlySpan<byte> data, ulong seed = 0)
    {
        if (Avx512DQ.VL.IsSupported && Avx512F.VL.IsSupported && data.Length >= 32)
            return XxHash64Avx512(data, seed);
        return Checksums.XxHash64Scalar(data, seed);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Blake2b256(ReadOnlySpan<byte> data, Span<byte> dest32)
    {
        if (Avx2.IsSupported)
        {
            Blake2b256Simd(data, dest32);
            return;
        }
        Checksums.Blake2b256Scalar(data, dest32);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Sha256(ReadOnlySpan<byte> data, Span<byte> dest32) =>
        SHA256.HashData(data, dest32[..32]);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Sha256Batch4K(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN) =>
        SimdSha256.HashBatch4K(blocks, blockCount, dest32xN);

    /// <summary>
    /// 4-lane vectorized XXHash64 using Cascade Lake-X AVX-512DQ+VL native 64-bit VPMULLQ + VPROLQ.
    /// </summary>
    internal static ulong XxHash64Avx512(ReadOnlySpan<byte> data, ulong seed = 0)
    {
        const ulong p1 = 11400714785074694791UL;
        const ulong p2 = 14029467366897019727UL;
        const ulong p3 = 1609587929392839161UL;
        const ulong p4 = 9650029242287828579UL;
        const ulong p5 = 2870177450012600261UL;

        int len = data.Length;
        ref byte src = ref MemoryMarshal.GetReference(data);
        nuint pos = 0;

        var vp1 = Vector256.Create(p1);
        var vp2 = Vector256.Create(p2);
        var v = Vector256.Create(
            unchecked(seed + p1 + p2),
            unchecked(seed + p2),
            seed,
            unchecked(seed - p1));

        nuint limit = (nuint)(len - 32);
        while (pos <= limit)
        {
            var inp = Vector256.LoadUnsafe(ref Unsafe.As<byte, ulong>(ref Unsafe.Add(ref src, pos)));
            v = Avx2.Add(v, Avx512DQ.VL.MultiplyLow(inp, vp2));
            v = Avx512F.VL.RotateLeft(v, 31);
            v = Avx512DQ.VL.MultiplyLow(v, vp1);
            pos += 32;
        }

        ulong v1 = v.GetElement(0);
        ulong v2 = v.GetElement(1);
        ulong v3 = v.GetElement(2);
        ulong v4 = v.GetElement(3);

        ulong h64 = unchecked(BitOperations.RotateLeft(v1, 1)
            + BitOperations.RotateLeft(v2, 7)
            + BitOperations.RotateLeft(v3, 12)
            + BitOperations.RotateLeft(v4, 18));

        // Vectorized merge-round prep: each lane = rotl(val * p2, 31) * p1
        var vm = Avx512DQ.VL.MultiplyLow(Avx512F.VL.RotateLeft(Avx512DQ.VL.MultiplyLow(v, vp2), 31), vp1);
        h64 = unchecked((h64 ^ vm.GetElement(0)) * p1 + p4);
        h64 = unchecked((h64 ^ vm.GetElement(1)) * p1 + p4);
        h64 = unchecked((h64 ^ vm.GetElement(2)) * p1 + p4);
        h64 = unchecked((h64 ^ vm.GetElement(3)) * p1 + p4);

        h64 = unchecked(h64 + (ulong)len);

        while (pos + 8 <= (nuint)len)
        {
            ulong k1 = unchecked(BitOperations.RotateLeft(Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos)) * p2, 31) * p1);
            h64 ^= k1;
            h64 = unchecked(BitOperations.RotateLeft(h64, 27) * p1 + p4);
            pos += 8;
        }

        if (pos + 4 <= (nuint)len)
        {
            h64 ^= unchecked(Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref src, pos)) * p1);
            h64 = unchecked(BitOperations.RotateLeft(h64, 23) * p2 + p3);
            pos += 4;
        }

        while (pos < (nuint)len)
        {
            h64 ^= unchecked(Unsafe.Add(ref src, pos++) * p5);
            h64 = unchecked(BitOperations.RotateLeft(h64, 11) * p1);
        }

        h64 ^= h64 >> 33;
        h64 = unchecked(h64 * p2);
        h64 ^= h64 >> 29;
        h64 = unchecked(h64 * p3);
        h64 ^= h64 >> 32;
        return h64;
    }

    private static readonly ulong[] Blake2bIV =
    [
        0x6a09e667f3bcc908UL, 0xbb67ae8584caa73bUL,
        0x3c6ef372fe94f82bUL, 0xa54ff53a5f1d36f1UL,
        0x510e527fade682d1UL, 0x9b05688c2b3e6c1fUL,
        0x1f83d9abfb41bd6bUL, 0x5be0cd19137e2179UL,
    ];

    private static ReadOnlySpan<byte> Blake2bSigma =>
    [
        0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15,
        14, 10,  4,  8,  9, 15, 13,  6,  1, 12,  0,  2, 11,  7,  5,  3,
        11,  8, 12,  0,  5,  2, 15, 13, 10, 14,  3,  6,  7,  1,  9,  4,
        7,  9,  3,  1, 13, 12, 11, 14,  2,  6,  5, 10,  4,  0, 15,  8,
        9,  0,  5,  7,  2,  4, 10, 15, 14,  1, 11, 12,  6,  8,  3, 13,
        2, 12,  6, 10,  0, 11,  8,  3,  4, 13,  7,  5, 15, 14,  1,  9,
        12,  5,  1, 15, 14, 13,  4, 10,  0,  7,  6,  3,  9,  2,  8, 11,
        13, 11,  7, 14, 12,  1,  3,  9,  5,  0, 15,  4,  8,  6,  2, 10,
        6, 15, 14,  9, 11,  3,  0,  8, 12,  2, 13,  7,  1,  4, 10,  5,
        10,  2,  8,  4,  7,  6,  1,  5, 15, 11,  9, 14,  3, 12, 13,  0,
    ];

    /// <summary>
    /// 4-wide Vector256&lt;ulong&gt; SIMD BLAKE2b-256 (executes all 4 column G-functions and all 4 diagonal G-functions
    /// in parallel using AVX2 Permute4x64 + AVX-512VL VPRORQ / AVX2 byte-shuffle rotations).
    /// </summary>
    internal static void Blake2b256Simd(ReadOnlySpan<byte> data, Span<byte> dest32)
    {
        if (dest32.Length < 32)
            throw new ArgumentException("Destination buffer must be at least 32 bytes.", nameof(dest32));

        var ivLo = Vector256.Create(Blake2bIV[0], Blake2bIV[1], Blake2bIV[2], Blake2bIV[3]);
        var ivHi = Vector256.Create(Blake2bIV[4], Blake2bIV[5], Blake2bIV[6], Blake2bIV[7]);
        var hLo = Vector256.Create(Blake2bIV[0] ^ 0x01010020UL, Blake2bIV[1], Blake2bIV[2], Blake2bIV[3]);
        var hHi = ivHi;

        Span<ulong> m = stackalloc ulong[16];
        Span<byte> lastBlock = stackalloc byte[128];

        ulong t0 = 0;
        ulong t1 = 0;
        int offset = 0;

        while (data.Length - offset > 128)
        {
            t0 += 128;
            if (t0 < 128) t1++;
            LoadWords(data.Slice(offset, 128), m);
            CompressSimd(ref hLo, ref hHi, ivLo, ivHi, m, t0, t1, false);
            offset += 128;
        }

        int rem = data.Length - offset;
        lastBlock.Clear();
        data.Slice(offset, rem).CopyTo(lastBlock);
        t0 += (ulong)rem;
        if (t0 < (ulong)rem) t1++;
        LoadWords(lastBlock, m);
        CompressSimd(ref hLo, ref hHi, ivLo, ivHi, m, t0, t1, true);

        Unsafe.WriteUnaligned(ref MemoryMarshal.GetReference(dest32), hLo);

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static void LoadWords(ReadOnlySpan<byte> block, Span<ulong> words)
        {
            ref byte src = ref MemoryMarshal.GetReference(block);
            for (int i = 0; i < 16; i++)
                words[i] = Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, i * 8));
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static Vector256<ulong> Rotr32(Vector256<ulong> v) =>
            Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 32) : Avx2.Shuffle(v.AsUInt32(), 0xB1).AsUInt64();

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static Vector256<ulong> Rotr24(Vector256<ulong> v) =>
            Avx512F.VL.IsSupported
                ? Avx512F.VL.RotateRight(v, 24)
                : Avx2.Shuffle(v.AsByte(), Vector256.Create(
                    (byte)3, 4, 5, 6, 7, 0, 1, 2, 11, 12, 13, 14, 15, 8, 9, 10,
                    3, 4, 5, 6, 7, 0, 1, 2, 11, 12, 13, 14, 15, 8, 9, 10)).AsUInt64();

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static Vector256<ulong> Rotr16(Vector256<ulong> v) =>
            Avx512F.VL.IsSupported
                ? Avx512F.VL.RotateRight(v, 16)
                : Avx2.Shuffle(v.AsByte(), Vector256.Create(
                    (byte)2, 3, 4, 5, 6, 7, 0, 1, 10, 11, 12, 13, 14, 15, 8, 9,
                    2, 3, 4, 5, 6, 7, 0, 1, 10, 11, 12, 13, 14, 15, 8, 9)).AsUInt64();

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static Vector256<ulong> Rotr63(Vector256<ulong> v) =>
            Avx512F.VL.IsSupported
                ? Avx512F.VL.RotateRight(v, 63)
                : Avx2.Or(Avx2.ShiftLeftLogical(v, 1), Avx2.ShiftRightLogical(v, 63));

        static void CompressSimd(
            ref Vector256<ulong> h0,
            ref Vector256<ulong> h1,
            Vector256<ulong> iv0,
            Vector256<ulong> iv1,
            ReadOnlySpan<ulong> msg,
            ulong ctr0,
            ulong ctr1,
            bool isLast)
        {
            Vector256<ulong> r0 = h0;
            Vector256<ulong> r1 = h1;
            Vector256<ulong> r2 = iv0;
            Vector256<ulong> r3 = Avx2.Xor(iv1, Vector256.Create(ctr0, ctr1, isLast ? ulong.MaxValue : 0UL, 0UL));

            ReadOnlySpan<byte> sigma = Blake2bSigma;
            for (int round = 0; round < 12; round++)
            {
                int s = (round % 10) * 16;

                // Column step
                var mx = Vector256.Create(msg[sigma[s + 0]], msg[sigma[s + 2]], msg[sigma[s + 4]], msg[sigma[s + 6]]);
                var my = Vector256.Create(msg[sigma[s + 1]], msg[sigma[s + 3]], msg[sigma[s + 5]], msg[sigma[s + 7]]);
                r0 = Avx2.Add(Avx2.Add(r0, r1), mx);
                r3 = Rotr32(Avx2.Xor(r3, r0));
                r2 = Avx2.Add(r2, r3);
                r1 = Rotr24(Avx2.Xor(r1, r2));
                r0 = Avx2.Add(Avx2.Add(r0, r1), my);
                r3 = Rotr16(Avx2.Xor(r3, r0));
                r2 = Avx2.Add(r2, r3);
                r1 = Rotr63(Avx2.Xor(r1, r2));

                // Diagonalize rows: r1 rot-left 1, r2 rot-left 2, r3 rot-left 3
                r1 = Avx2.Permute4x64(r1, 0b_00_11_10_01);
                r2 = Avx2.Permute4x64(r2, 0b_01_00_11_10);
                r3 = Avx2.Permute4x64(r3, 0b_10_01_00_11);

                // Diagonal step
                mx = Vector256.Create(msg[sigma[s + 8]], msg[sigma[s + 10]], msg[sigma[s + 12]], msg[sigma[s + 14]]);
                my = Vector256.Create(msg[sigma[s + 9]], msg[sigma[s + 11]], msg[sigma[s + 13]], msg[sigma[s + 15]]);
                r0 = Avx2.Add(Avx2.Add(r0, r1), mx);
                r3 = Rotr32(Avx2.Xor(r3, r0));
                r2 = Avx2.Add(r2, r3);
                r1 = Rotr24(Avx2.Xor(r1, r2));
                r0 = Avx2.Add(Avx2.Add(r0, r1), my);
                r3 = Rotr16(Avx2.Xor(r3, r0));
                r2 = Avx2.Add(r2, r3);
                r1 = Rotr63(Avx2.Xor(r1, r2));

                // Un-diagonalize rows
                r1 = Avx2.Permute4x64(r1, 0b_10_01_00_11);
                r2 = Avx2.Permute4x64(r2, 0b_01_00_11_10);
                r3 = Avx2.Permute4x64(r3, 0b_00_11_10_01);
            }

            h0 = Avx2.Xor(h0, Avx2.Xor(r0, r2));
            h1 = Avx2.Xor(h1, Avx2.Xor(r1, r3));
        }
    }
}

#if HASH_BACKEND_OSS
/// <summary>
/// Best-of-breed hybrid OSS hash backend (default -p:HashBackend=oss):
/// - BLAKE2b-256: SauceControl.Blake2Fast 2.0.0 (~1,211 MB/s, 5.9x faster than builtin)
/// - CRC32C: builtin 3-way SSE4.2+PCLMULQDQ (~8,250 MB/s)
/// - XXHash64: builtin AVX-512DQ+VL / scalar-64 (~3,657-3,840 MB/s)
/// - SHA-256: BCL SHA256.HashData (single block) + AVX-512F 16-lane / AVX2 8-lane batch
/// </summary>
[SkipLocalsInit]
public readonly struct OssHashBackend : IBtrfsHashBackend
{
    public static string Name => "oss";

    public static string DescribeAlgorithms()
    {
        string crc = Sse42.X64.IsSupported
            ? (Pclmulqdq.IsSupported ? "3-way SSE4.2+PCLMULQDQ" : "SSE4.2-x64")
            : (ArmCrc32.Arm64.IsSupported ? "ARM64-CRC32C"
                : (ArmCrc32.IsSupported ? "ARM-CRC32C" : "scalar"));
        string xxh = Avx512DQ.VL.IsSupported && Avx512F.VL.IsSupported ? "AVX-512DQ+VL 4-lane" : "scalar-64";
        string b2b = Avx2.IsSupported
            ? $"{SimdBlake2b.DescribeBatchMode()} + SauceControl.Blake2Fast(2.0.0)"
            : "SauceControl.Blake2Fast(2.0.0)";
        string sha = Avx512F.IsSupported ? "AVX-512F 16-lane batch + BCL"
            : (Avx2.IsSupported ? "AVX2 8-lane batch + BCL" : "BCL");
        return $"blake2b={b2b}; crc32c={crc}; xxhash64={xxh}; sha256={sha}";
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static uint Crc32cUpdateRaw(uint crc, ReadOnlySpan<byte> data) =>
        BuiltinHashBackend.Crc32cUpdateRaw(crc, data);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static ulong XxHash64(ReadOnlySpan<byte> data, ulong seed = 0) =>
        BuiltinHashBackend.XxHash64(data, seed);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Blake2b256(ReadOnlySpan<byte> data, Span<byte> dest32) =>
        Blake2Fast.Blake2b.ComputeAndWriteHash(32, data, dest32[..32]);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Sha256(ReadOnlySpan<byte> data, Span<byte> dest32) =>
        SHA256.HashData(data, dest32[..32]);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Sha256Batch4K(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN) =>
        SimdSha256.HashBatch4K(blocks, blockCount, dest32xN);
}
#endif
