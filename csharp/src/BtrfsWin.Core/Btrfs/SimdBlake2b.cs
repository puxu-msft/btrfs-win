using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Multi-buffer SIMD BLAKE2b-256 for batch 4 KiB Btrfs data sectors (32 exact 128-byte blocks per sector).
/// Computes 4 independent 4 KiB BLAKE2b-256 digests in parallel with AVX2 (<see cref="Vector256{T}"/>, using
/// single-cycle AVX-512VL VPRORQ when available) or 8 independent 4 KiB digests in parallel with AVX-512F
/// (<see cref="Vector512{T}"/>), with zero managed heap allocations and full NativeAOT/Trim compatibility.
/// </summary>
[SkipLocalsInit]
public static unsafe class SimdBlake2b
{
    private const ulong IV0 = 0x6a09e667f3bcc908UL;
    private const ulong IV1 = 0xbb67ae8584caa73bUL;
    private const ulong IV2 = 0x3c6ef372fe94f82bUL;
    private const ulong IV3 = 0xa54ff53a5f1d36f1UL;
    private const ulong IV4 = 0x510e527fade682d1UL;
    private const ulong IV5 = 0x9b05688c2b3e6c1fUL;
    private const ulong IV6 = 0x1f83d9abfb41bd6bUL;
    private const ulong IV7 = 0x5be0cd19137e2179UL;
    private const ulong H0Init = IV0 ^ 0x01010020UL; // digest_length=32, fanout=1, depth=1

    private static ReadOnlySpan<byte> Sigma12 =>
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
        0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15,
        14, 10,  4,  8,  9, 15, 13,  6,  1, 12,  0,  2, 11,  7,  5,  3,
    ];

    private static readonly Vector256<byte> ShufRotr24 = Vector256.Create(
        (byte)3, 4, 5, 6, 7, 0, 1, 2, 11, 12, 13, 14, 15, 8, 9, 10,
        3, 4, 5, 6, 7, 0, 1, 2, 11, 12, 13, 14, 15, 8, 9, 10);

    private static readonly Vector256<byte> ShufRotr16 = Vector256.Create(
        (byte)2, 3, 4, 5, 6, 7, 0, 1, 10, 11, 12, 13, 14, 15, 8, 9,
        2, 3, 4, 5, 6, 7, 0, 1, 10, 11, 12, 13, 14, 15, 8, 9);

    internal static string DescribeBatchMode() =>
        Avx512F.IsSupported ? "AVX-512F 8-lane batch"
        : (Avx2.IsSupported ? (Avx512F.VL.IsSupported ? "AVX2+512VL 4-lane batch" : "AVX2 4-lane batch")
        : "single-sector");

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void ValidateBatchArgs(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN)
    {
        if (blockCount > blocks.Length / 4096)
            throw new ArgumentException("Input blocks buffer too small.", nameof(blocks));
        if (blockCount > dest32xN.Length / 32)
            throw new ArgumentException("Destination buffer too small.", nameof(dest32xN));
    }

    /// <summary>
    /// Hashes <paramref name="blockCount"/> contiguous 4 KiB blocks into <paramref name="dest32xN"/>.
    /// Processes groups of 8 (AVX-512F) and/or 4 (AVX2) and returns how many blocks were processed.
    /// </summary>
    public static int HashBatch4KCore(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN)
    {
        if (blockCount <= 0)
            return 0;
        ValidateBatchArgs(blocks, blockCount, dest32xN);

        int done = 0;
        if (Avx512F.IsSupported && blockCount >= 8)
            done = HashBatch4K_Avx512(blocks, blockCount, dest32xN);

        if (Avx2.IsSupported && blockCount - done >= 4)
        {
            done += HashBatch4K_Avx2(
                blocks[(done * 4096)..],
                blockCount - done,
                dest32xN[(done * 32)..]);
        }

        return done;
    }

    /// <summary>
    /// 4-lane AVX2 (with single-cycle AVX-512VL VPRORQ when available) BLAKE2b-256 across 4 independent 4 KiB sectors.
    /// Returns the number of sectors hashed (multiple of 4).
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    internal static int HashBatch4K_Avx2(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN)
    {
        if (blockCount <= 0)
            return 0;
        ValidateBatchArgs(blocks, blockCount, dest32xN);
        if (!Avx2.IsSupported || blockCount < 4)
            return 0;

        Vector256<ulong>* h = stackalloc Vector256<ulong>[8];
        Vector256<ulong>* m = stackalloc Vector256<ulong>[16];

        fixed (byte* pSrcBase = blocks)
        fixed (byte* pDstBase = dest32xN)
        {
            int idx = 0;
            while (idx + 4 <= blockCount)
            {
                h[0] = Vector256.Create(H0Init);
                h[1] = Vector256.Create(IV1);
                h[2] = Vector256.Create(IV2);
                h[3] = Vector256.Create(IV3);
                h[4] = Vector256.Create(IV4);
                h[5] = Vector256.Create(IV5);
                h[6] = Vector256.Create(IV6);
                h[7] = Vector256.Create(IV7);

                byte* p0 = pSrcBase + (nuint)idx * 4096;
                byte* p1 = p0 + 4096;
                byte* p2 = p0 + 8192;
                byte* p3 = p0 + 12288;

                for (int blk = 0; blk < 32; blk++)
                {
                    nuint boff = (nuint)blk * 128;
                    Transpose4x4ToMsg(p0 + boff, p1 + boff, p2 + boff, p3 + boff, m);
                    Compress4(h, m, (ulong)(blk + 1) * 128UL, blk == 31);
                }

                Transpose4x4Store(h[0], h[1], h[2], h[3], pDstBase + (nuint)idx * 32);
                idx += 4;
            }
            return idx;
        }
    }

    /// <summary>
    /// 8-lane AVX-512F BLAKE2b-256 across 8 independent 4 KiB sectors using 512-bit ZMM registers and
    /// single-cycle VPRORQ rotations. Returns the number of sectors hashed (multiple of 8).
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    internal static int HashBatch4K_Avx512(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN)
    {
        if (blockCount <= 0)
            return 0;
        ValidateBatchArgs(blocks, blockCount, dest32xN);
        if (!Avx512F.IsSupported || blockCount < 8)
            return 0;

        Vector512<ulong>* h = stackalloc Vector512<ulong>[8];
        Vector512<ulong>* m = stackalloc Vector512<ulong>[16];

        fixed (byte* pSrcBase = blocks)
        fixed (byte* pDstBase = dest32xN)
        {
            int idx = 0;
            while (idx + 8 <= blockCount)
            {
                h[0] = Vector512.Create(H0Init);
                h[1] = Vector512.Create(IV1);
                h[2] = Vector512.Create(IV2);
                h[3] = Vector512.Create(IV3);
                h[4] = Vector512.Create(IV4);
                h[5] = Vector512.Create(IV5);
                h[6] = Vector512.Create(IV6);
                h[7] = Vector512.Create(IV7);

                byte* p0 = pSrcBase + (nuint)idx * 4096;
                byte* p1 = p0 + 4096;
                byte* p2 = p0 + 8192;
                byte* p3 = p0 + 12288;
                byte* p4 = p0 + 16384;
                byte* p5 = p0 + 20480;
                byte* p6 = p0 + 24576;
                byte* p7 = p0 + 28672;

                for (int blk = 0; blk < 32; blk++)
                {
                    nuint boff = (nuint)blk * 128;
                    Transpose8x4ToMsg(p0 + boff, p1 + boff, p2 + boff, p3 + boff, p4 + boff, p5 + boff, p6 + boff, p7 + boff, m);
                    Compress8(h, m, (ulong)(blk + 1) * 128UL, blk == 31);
                }

                byte* dst = pDstBase + (nuint)idx * 32;
                Transpose4x4Store(h[0].GetLower(), h[1].GetLower(), h[2].GetLower(), h[3].GetLower(), dst);
                Transpose4x4Store(h[0].GetUpper(), h[1].GetUpper(), h[2].GetUpper(), h[3].GetUpper(), dst + 128);
                idx += 8;
            }
            return idx;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void Transpose4x4Group(byte* p0, byte* p1, byte* p2, byte* p3, Vector256<ulong>* dst)
    {
        var r0 = Avx.LoadVector256((ulong*)p0);
        var r1 = Avx.LoadVector256((ulong*)p1);
        var r2 = Avx.LoadVector256((ulong*)p2);
        var r3 = Avx.LoadVector256((ulong*)p3);

        var t0 = Avx2.UnpackLow(r0, r1);
        var t1 = Avx2.UnpackHigh(r0, r1);
        var t2 = Avx2.UnpackLow(r2, r3);
        var t3 = Avx2.UnpackHigh(r2, r3);

        dst[0] = Avx2.Permute2x128(t0, t2, 0x20);
        dst[1] = Avx2.Permute2x128(t1, t3, 0x20);
        dst[2] = Avx2.Permute2x128(t0, t2, 0x31);
        dst[3] = Avx2.Permute2x128(t1, t3, 0x31);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void Transpose4x4ToMsg(byte* p0, byte* p1, byte* p2, byte* p3, Vector256<ulong>* m)
    {
        Transpose4x4Group(p0 + 0, p1 + 0, p2 + 0, p3 + 0, m + 0);
        Transpose4x4Group(p0 + 32, p1 + 32, p2 + 32, p3 + 32, m + 4);
        Transpose4x4Group(p0 + 64, p1 + 64, p2 + 64, p3 + 64, m + 8);
        Transpose4x4Group(p0 + 96, p1 + 96, p2 + 96, p3 + 96, m + 12);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void Transpose8x4Group(
        byte* p0, byte* p1, byte* p2, byte* p3,
        byte* p4, byte* p5, byte* p6, byte* p7,
        Vector512<ulong>* dst)
    {
        var r0 = Avx.LoadVector256((ulong*)p0);
        var r1 = Avx.LoadVector256((ulong*)p1);
        var r2 = Avx.LoadVector256((ulong*)p2);
        var r3 = Avx.LoadVector256((ulong*)p3);
        var t0 = Avx2.UnpackLow(r0, r1);
        var t1 = Avx2.UnpackHigh(r0, r1);
        var t2 = Avx2.UnpackLow(r2, r3);
        var t3 = Avx2.UnpackHigh(r2, r3);
        var l0 = Avx2.Permute2x128(t0, t2, 0x20);
        var l1 = Avx2.Permute2x128(t1, t3, 0x20);
        var l2 = Avx2.Permute2x128(t0, t2, 0x31);
        var l3 = Avx2.Permute2x128(t1, t3, 0x31);

        var r4 = Avx.LoadVector256((ulong*)p4);
        var r5 = Avx.LoadVector256((ulong*)p5);
        var r6 = Avx.LoadVector256((ulong*)p6);
        var r7 = Avx.LoadVector256((ulong*)p7);
        var u0 = Avx2.UnpackLow(r4, r5);
        var u1 = Avx2.UnpackHigh(r4, r5);
        var u2 = Avx2.UnpackLow(r6, r7);
        var u3 = Avx2.UnpackHigh(r6, r7);

        dst[0] = Vector512.Create(l0, Avx2.Permute2x128(u0, u2, 0x20));
        dst[1] = Vector512.Create(l1, Avx2.Permute2x128(u1, u3, 0x20));
        dst[2] = Vector512.Create(l2, Avx2.Permute2x128(u0, u2, 0x31));
        dst[3] = Vector512.Create(l3, Avx2.Permute2x128(u1, u3, 0x31));
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void Transpose8x4ToMsg(
        byte* p0, byte* p1, byte* p2, byte* p3,
        byte* p4, byte* p5, byte* p6, byte* p7,
        Vector512<ulong>* m)
    {
        Transpose8x4Group(p0 + 0, p1 + 0, p2 + 0, p3 + 0, p4 + 0, p5 + 0, p6 + 0, p7 + 0, m + 0);
        Transpose8x4Group(p0 + 32, p1 + 32, p2 + 32, p3 + 32, p4 + 32, p5 + 32, p6 + 32, p7 + 32, m + 4);
        Transpose8x4Group(p0 + 64, p1 + 64, p2 + 64, p3 + 64, p4 + 64, p5 + 64, p6 + 64, p7 + 64, m + 8);
        Transpose8x4Group(p0 + 96, p1 + 96, p2 + 96, p3 + 96, p4 + 96, p5 + 96, p6 + 96, p7 + 96, m + 12);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void Transpose4x4Store(
        Vector256<ulong> h0, Vector256<ulong> h1, Vector256<ulong> h2, Vector256<ulong> h3,
        byte* dst)
    {
        var t0 = Avx2.UnpackLow(h0, h1);
        var t1 = Avx2.UnpackHigh(h0, h1);
        var t2 = Avx2.UnpackLow(h2, h3);
        var t3 = Avx2.UnpackHigh(h2, h3);

        Avx.Store((ulong*)(dst + 0), Avx2.Permute2x128(t0, t2, 0x20));
        Avx.Store((ulong*)(dst + 32), Avx2.Permute2x128(t1, t3, 0x20));
        Avx.Store((ulong*)(dst + 64), Avx2.Permute2x128(t0, t2, 0x31));
        Avx.Store((ulong*)(dst + 96), Avx2.Permute2x128(t1, t3, 0x31));
    }

    [MethodImpl(MethodImplOptions.NoInlining | MethodImplOptions.AggressiveOptimization)]
    private static void Compress4(Vector256<ulong>* h, Vector256<ulong>* m, ulong t0, bool isLast)
    {
        var v0 = h[0]; var v1 = h[1]; var v2 = h[2]; var v3 = h[3];
        var v4 = h[4]; var v5 = h[5]; var v6 = h[6]; var v7 = h[7];
        var v8 = Vector256.Create(IV0);
        var v9 = Vector256.Create(IV1);
        var v10 = Vector256.Create(IV2);
        var v11 = Vector256.Create(IV3);
        var v12 = Vector256.Create(IV4 ^ t0);
        var v13 = Vector256.Create(IV5);
        var v14 = Vector256.Create(isLast ? ~IV6 : IV6);
        var v15 = Vector256.Create(IV7);

        ref byte sigBase = ref MemoryMarshal.GetReference(Sigma12);
        for (int r = 0; r < 12; r++)
        {
            ref byte s = ref Unsafe.Add(ref sigBase, r * 16);

            G4(ref v0, ref v4, ref v8, ref v12, m[Unsafe.Add(ref s, 0)], m[Unsafe.Add(ref s, 1)]);
            G4(ref v1, ref v5, ref v9, ref v13, m[Unsafe.Add(ref s, 2)], m[Unsafe.Add(ref s, 3)]);
            G4(ref v2, ref v6, ref v10, ref v14, m[Unsafe.Add(ref s, 4)], m[Unsafe.Add(ref s, 5)]);
            G4(ref v3, ref v7, ref v11, ref v15, m[Unsafe.Add(ref s, 6)], m[Unsafe.Add(ref s, 7)]);

            G4(ref v0, ref v5, ref v10, ref v15, m[Unsafe.Add(ref s, 8)], m[Unsafe.Add(ref s, 9)]);
            G4(ref v1, ref v6, ref v11, ref v12, m[Unsafe.Add(ref s, 10)], m[Unsafe.Add(ref s, 11)]);
            G4(ref v2, ref v7, ref v8, ref v13, m[Unsafe.Add(ref s, 12)], m[Unsafe.Add(ref s, 13)]);
            G4(ref v3, ref v4, ref v9, ref v14, m[Unsafe.Add(ref s, 14)], m[Unsafe.Add(ref s, 15)]);
        }

        h[0] = Avx2.Xor(h[0], Avx2.Xor(v0, v8));
        h[1] = Avx2.Xor(h[1], Avx2.Xor(v1, v9));
        h[2] = Avx2.Xor(h[2], Avx2.Xor(v2, v10));
        h[3] = Avx2.Xor(h[3], Avx2.Xor(v3, v11));
        h[4] = Avx2.Xor(h[4], Avx2.Xor(v4, v12));
        h[5] = Avx2.Xor(h[5], Avx2.Xor(v5, v13));
        h[6] = Avx2.Xor(h[6], Avx2.Xor(v6, v14));
        h[7] = Avx2.Xor(h[7], Avx2.Xor(v7, v15));
    }

    [MethodImpl(MethodImplOptions.NoInlining | MethodImplOptions.AggressiveOptimization)]
    private static void Compress8(Vector512<ulong>* h, Vector512<ulong>* m, ulong t0, bool isLast)
    {
        var v0 = h[0]; var v1 = h[1]; var v2 = h[2]; var v3 = h[3];
        var v4 = h[4]; var v5 = h[5]; var v6 = h[6]; var v7 = h[7];
        var v8 = Vector512.Create(IV0);
        var v9 = Vector512.Create(IV1);
        var v10 = Vector512.Create(IV2);
        var v11 = Vector512.Create(IV3);
        var v12 = Vector512.Create(IV4 ^ t0);
        var v13 = Vector512.Create(IV5);
        var v14 = Vector512.Create(isLast ? ~IV6 : IV6);
        var v15 = Vector512.Create(IV7);

        ref byte sigBase = ref MemoryMarshal.GetReference(Sigma12);
        for (int r = 0; r < 12; r++)
        {
            ref byte s = ref Unsafe.Add(ref sigBase, r * 16);

            G8(ref v0, ref v4, ref v8, ref v12, m[Unsafe.Add(ref s, 0)], m[Unsafe.Add(ref s, 1)]);
            G8(ref v1, ref v5, ref v9, ref v13, m[Unsafe.Add(ref s, 2)], m[Unsafe.Add(ref s, 3)]);
            G8(ref v2, ref v6, ref v10, ref v14, m[Unsafe.Add(ref s, 4)], m[Unsafe.Add(ref s, 5)]);
            G8(ref v3, ref v7, ref v11, ref v15, m[Unsafe.Add(ref s, 6)], m[Unsafe.Add(ref s, 7)]);

            G8(ref v0, ref v5, ref v10, ref v15, m[Unsafe.Add(ref s, 8)], m[Unsafe.Add(ref s, 9)]);
            G8(ref v1, ref v6, ref v11, ref v12, m[Unsafe.Add(ref s, 10)], m[Unsafe.Add(ref s, 11)]);
            G8(ref v2, ref v7, ref v8, ref v13, m[Unsafe.Add(ref s, 12)], m[Unsafe.Add(ref s, 13)]);
            G8(ref v3, ref v4, ref v9, ref v14, m[Unsafe.Add(ref s, 14)], m[Unsafe.Add(ref s, 15)]);
        }

        h[0] = Avx512F.Xor(h[0], Avx512F.Xor(v0, v8));
        h[1] = Avx512F.Xor(h[1], Avx512F.Xor(v1, v9));
        h[2] = Avx512F.Xor(h[2], Avx512F.Xor(v2, v10));
        h[3] = Avx512F.Xor(h[3], Avx512F.Xor(v3, v11));
        h[4] = Avx512F.Xor(h[4], Avx512F.Xor(v4, v12));
        h[5] = Avx512F.Xor(h[5], Avx512F.Xor(v5, v13));
        h[6] = Avx512F.Xor(h[6], Avx512F.Xor(v6, v14));
        h[7] = Avx512F.Xor(h[7], Avx512F.Xor(v7, v15));
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void G4(
        ref Vector256<ulong> a, ref Vector256<ulong> b, ref Vector256<ulong> c, ref Vector256<ulong> d,
        Vector256<ulong> x, Vector256<ulong> y)
    {
        a = Avx2.Add(Avx2.Add(a, b), x);
        var da = Avx2.Xor(d, a);
        d = Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(da, 32) : Avx2.Shuffle(da.AsUInt32(), 0xB1).AsUInt64();
        c = Avx2.Add(c, d);
        var bc = Avx2.Xor(b, c);
        b = Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(bc, 24) : Avx2.Shuffle(bc.AsByte(), ShufRotr24).AsUInt64();

        a = Avx2.Add(Avx2.Add(a, b), y);
        da = Avx2.Xor(d, a);
        d = Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(da, 16) : Avx2.Shuffle(da.AsByte(), ShufRotr16).AsUInt64();
        c = Avx2.Add(c, d);
        bc = Avx2.Xor(b, c);
        b = Avx512F.VL.IsSupported
            ? Avx512F.VL.RotateRight(bc, 63)
            : Avx2.Or(Avx2.ShiftLeftLogical(bc, 1), Avx2.ShiftRightLogical(bc, 63));
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void G8(
        ref Vector512<ulong> a, ref Vector512<ulong> b, ref Vector512<ulong> c, ref Vector512<ulong> d,
        Vector512<ulong> x, Vector512<ulong> y)
    {
        a = Avx512F.Add(Avx512F.Add(a, b), x);
        d = Avx512F.RotateRight(Avx512F.Xor(d, a), 32);
        c = Avx512F.Add(c, d);
        b = Avx512F.RotateRight(Avx512F.Xor(b, c), 24);

        a = Avx512F.Add(Avx512F.Add(a, b), y);
        d = Avx512F.RotateRight(Avx512F.Xor(d, a), 16);
        c = Avx512F.Add(c, d);
        b = Avx512F.RotateRight(Avx512F.Xor(b, c), 63);
    }
}
