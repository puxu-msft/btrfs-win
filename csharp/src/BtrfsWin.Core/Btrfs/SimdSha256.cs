using System.Buffers.Binary;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using System.Security.Cryptography;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Multi-buffer SIMD SHA-256 for batch 4 KiB blocks (Btrfs CSUM_TREE SHA256 sectors &amp; fs-verity Merkle trees).
/// Computes 16 independent 4 KiB SHA-256 digests in parallel with AVX-512F (using single-cycle VPRORD)
/// or 8 independent 4 KiB digests in parallel with AVX2, safely falling back to BCL SHA256.HashData.
/// </summary>
[SkipLocalsInit]
public static class SimdSha256
{
    private static readonly uint[] K =
    [
        0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
        0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
        0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
        0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
        0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
        0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
        0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
        0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u,
    ];

    private const uint IV0 = 0x6a09e667u;
    private const uint IV1 = 0xbb67ae85u;
    private const uint IV2 = 0x3c6ef372u;
    private const uint IV3 = 0xa54ff53au;
    private const uint IV4 = 0x510e527fu;
    private const uint IV5 = 0x9b05688cu;
    private const uint IV6 = 0x1f83d9abu;
    private const uint IV7 = 0x5be0cd19u;

    public static void HashBatch4K(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN)
    {
        if (blockCount <= 0)
            return;
        if (Avx512F.IsSupported && blockCount >= 16)
        {
            HashBatch4K_Avx512(blocks, blockCount, dest32xN);
            return;
        }
        if (Avx2.IsSupported && blockCount >= 8)
        {
            HashBatch4K_Avx2(blocks, blockCount, dest32xN);
            return;
        }
        HashBatch4K_Bcl(blocks, blockCount, dest32xN);
    }

    public static void HashBatch4K_Bcl(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN)
    {
        for (int i = 0; i < blockCount; i++)
            SHA256.HashData(blocks.Slice(i * 4096, 4096), dest32xN.Slice(i * 32, 32));
    }

    public static void HashBatch4K_Avx2(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN)
    {
        int idx = 0;
        if (Avx2.IsSupported)
        {
            Span<Vector256<uint>> w = stackalloc Vector256<uint>[16];
            Span<uint> tmp = stackalloc uint[8];
            ref byte srcBase = ref MemoryMarshal.GetReference(blocks);

            while (idx + 8 <= blockCount)
            {
                var h0 = Vector256.Create(IV0);
                var h1 = Vector256.Create(IV1);
                var h2 = Vector256.Create(IV2);
                var h3 = Vector256.Create(IV3);
                var h4 = Vector256.Create(IV4);
                var h5 = Vector256.Create(IV5);
                var h6 = Vector256.Create(IV6);
                var h7 = Vector256.Create(IV7);

                // 64 data chunks of 64 bytes = 4096 bytes
                for (int chunk = 0; chunk < 64; chunk++)
                {
                    int chunkOff = chunk * 64;
                    for (int t = 0; t < 16; t++)
                    {
                        int wordOff = chunkOff + t * 4;
                        for (int lane = 0; lane < 8; lane++)
                        {
                            uint raw = Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref srcBase, (idx + lane) * 4096 + wordOff));
                            tmp[lane] = BinaryPrimitives.ReverseEndianness(raw);
                        }
                        w[t] = Vector256.Create(tmp[0], tmp[1], tmp[2], tmp[3], tmp[4], tmp[5], tmp[6], tmp[7]);
                    }
                    CompressAvx2(w, ref h0, ref h1, ref h2, ref h3, ref h4, ref h5, ref h6, ref h7);
                }

                // Final padding block for exact 4096-byte (32768-bit = 0x8000) message:
                // w[0] = 0x80000000, w[1..14] = 0, w[15] = 0x8000
                w[0] = Vector256.Create(0x80000000u);
                for (int t = 1; t < 15; t++) w[t] = Vector256<uint>.Zero;
                w[15] = Vector256.Create(4096u * 8u);
                CompressAvx2(w, ref h0, ref h1, ref h2, ref h3, ref h4, ref h5, ref h6, ref h7);

                StoreDigest8(h0, h1, h2, h3, h4, h5, h6, h7, dest32xN.Slice(idx * 32, 8 * 32));
                idx += 8;
            }
        }

        while (idx < blockCount)
        {
            SHA256.HashData(blocks.Slice(idx * 4096, 4096), dest32xN.Slice(idx * 32, 32));
            idx++;
        }
    }

    public static void HashBatch4K_Avx512(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN)
    {
        int idx = 0;
        if (Avx512F.IsSupported)
        {
            Span<Vector512<uint>> w = stackalloc Vector512<uint>[16];
            Span<uint> tmp = stackalloc uint[16];
            ref byte srcBase = ref MemoryMarshal.GetReference(blocks);

            while (idx + 16 <= blockCount)
            {
                var h0 = Vector512.Create(IV0);
                var h1 = Vector512.Create(IV1);
                var h2 = Vector512.Create(IV2);
                var h3 = Vector512.Create(IV3);
                var h4 = Vector512.Create(IV4);
                var h5 = Vector512.Create(IV5);
                var h6 = Vector512.Create(IV6);
                var h7 = Vector512.Create(IV7);

                for (int chunk = 0; chunk < 64; chunk++)
                {
                    int chunkOff = chunk * 64;
                    for (int t = 0; t < 16; t++)
                    {
                        int wordOff = chunkOff + t * 4;
                        for (int lane = 0; lane < 16; lane++)
                        {
                            uint raw = Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref srcBase, (idx + lane) * 4096 + wordOff));
                            tmp[lane] = BinaryPrimitives.ReverseEndianness(raw);
                        }
                        w[t] = Vector512.LoadUnsafe(ref MemoryMarshal.GetReference(tmp));
                    }
                    CompressAvx512(w, ref h0, ref h1, ref h2, ref h3, ref h4, ref h5, ref h6, ref h7);
                }

                w[0] = Vector512.Create(0x80000000u);
                for (int t = 1; t < 15; t++) w[t] = Vector512<uint>.Zero;
                w[15] = Vector512.Create(4096u * 8u);
                CompressAvx512(w, ref h0, ref h1, ref h2, ref h3, ref h4, ref h5, ref h6, ref h7);

                StoreDigest16(h0, h1, h2, h3, h4, h5, h6, h7, dest32xN.Slice(idx * 32, 16 * 32));
                idx += 16;
            }
        }

        if (idx < blockCount)
            HashBatch4K_Avx2(blocks.Slice(idx * 4096), blockCount - idx, dest32xN.Slice(idx * 32));
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_2(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 2) : Avx2.Or(Avx2.ShiftRightLogical(v, 2), Avx2.ShiftLeftLogical(v, 30));
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_6(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 6) : Avx2.Or(Avx2.ShiftRightLogical(v, 6), Avx2.ShiftLeftLogical(v, 26));
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_7(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 7) : Avx2.Or(Avx2.ShiftRightLogical(v, 7), Avx2.ShiftLeftLogical(v, 25));
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_11(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 11) : Avx2.Or(Avx2.ShiftRightLogical(v, 11), Avx2.ShiftLeftLogical(v, 21));
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_13(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 13) : Avx2.Or(Avx2.ShiftRightLogical(v, 13), Avx2.ShiftLeftLogical(v, 19));
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_17(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 17) : Avx2.Or(Avx2.ShiftRightLogical(v, 17), Avx2.ShiftLeftLogical(v, 15));
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_18(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 18) : Avx2.Or(Avx2.ShiftRightLogical(v, 18), Avx2.ShiftLeftLogical(v, 14));
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_19(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 19) : Avx2.Or(Avx2.ShiftRightLogical(v, 19), Avx2.ShiftLeftLogical(v, 13));
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_22(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 22) : Avx2.Or(Avx2.ShiftRightLogical(v, 22), Avx2.ShiftLeftLogical(v, 10));
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector256<uint> Rotr256_25(Vector256<uint> v) =>
        Avx512F.VL.IsSupported ? Avx512F.VL.RotateRight(v, 25) : Avx2.Or(Avx2.ShiftRightLogical(v, 25), Avx2.ShiftLeftLogical(v, 7));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void CompressAvx2(
        Span<Vector256<uint>> w,
        ref Vector256<uint> h0, ref Vector256<uint> h1, ref Vector256<uint> h2, ref Vector256<uint> h3,
        ref Vector256<uint> h4, ref Vector256<uint> h5, ref Vector256<uint> h6, ref Vector256<uint> h7)
    {
        Vector256<uint> a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
        uint[] kArr = K;

        for (int i = 0; i < 64; i++)
        {
            Vector256<uint> wi;
            if (i < 16)
            {
                wi = w[i];
            }
            else
            {
                Vector256<uint> w15 = w[(i - 15) & 15];
                Vector256<uint> s0 = Avx2.Xor(Avx2.Xor(Rotr256_7(w15), Rotr256_18(w15)), Avx2.ShiftRightLogical(w15, 3));
                Vector256<uint> w2 = w[(i - 2) & 15];
                Vector256<uint> s1 = Avx2.Xor(Avx2.Xor(Rotr256_17(w2), Rotr256_19(w2)), Avx2.ShiftRightLogical(w2, 10));
                wi = Avx2.Add(Avx2.Add(w[i & 15], s0), Avx2.Add(w[(i - 7) & 15], s1));
                w[i & 15] = wi;
            }

            Vector256<uint> S1 = Avx2.Xor(Avx2.Xor(Rotr256_6(e), Rotr256_11(e)), Rotr256_25(e));
            Vector256<uint> ch = Avx2.Xor(Avx2.And(e, f), Avx2.AndNot(e, g));
            Vector256<uint> t1 = Avx2.Add(Avx2.Add(Avx2.Add(h, S1), ch), Avx2.Add(Vector256.Create(kArr[i]), wi));

            Vector256<uint> S0 = Avx2.Xor(Avx2.Xor(Rotr256_2(a), Rotr256_13(a)), Rotr256_22(a));
            Vector256<uint> maj = Avx2.Xor(Avx2.Xor(Avx2.And(a, b), Avx2.And(a, c)), Avx2.And(b, c));
            Vector256<uint> t2 = Avx2.Add(S0, maj);

            h = g;
            g = f;
            f = e;
            e = Avx2.Add(d, t1);
            d = c;
            c = b;
            b = a;
            a = Avx2.Add(t1, t2);
        }

        h0 = Avx2.Add(h0, a);
        h1 = Avx2.Add(h1, b);
        h2 = Avx2.Add(h2, c);
        h3 = Avx2.Add(h3, d);
        h4 = Avx2.Add(h4, e);
        h5 = Avx2.Add(h5, f);
        h6 = Avx2.Add(h6, g);
        h7 = Avx2.Add(h7, h);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static void CompressAvx512(
        Span<Vector512<uint>> w,
        ref Vector512<uint> h0, ref Vector512<uint> h1, ref Vector512<uint> h2, ref Vector512<uint> h3,
        ref Vector512<uint> h4, ref Vector512<uint> h5, ref Vector512<uint> h6, ref Vector512<uint> h7)
    {
        Vector512<uint> a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
        uint[] kArr = K;

        for (int i = 0; i < 64; i++)
        {
            Vector512<uint> wi;
            if (i < 16)
            {
                wi = w[i];
            }
            else
            {
                Vector512<uint> w15 = w[(i - 15) & 15];
                Vector512<uint> s0 = Avx512F.TernaryLogic(Avx512F.RotateRight(w15, 7), Avx512F.RotateRight(w15, 18), Avx512F.ShiftRightLogical(w15, 3), 0x96);
                Vector512<uint> w2 = w[(i - 2) & 15];
                Vector512<uint> s1 = Avx512F.TernaryLogic(Avx512F.RotateRight(w2, 17), Avx512F.RotateRight(w2, 19), Avx512F.ShiftRightLogical(w2, 10), 0x96);
                wi = Avx512F.Add(Avx512F.Add(w[i & 15], s0), Avx512F.Add(w[(i - 7) & 15], s1));
                w[i & 15] = wi;
            }

            // VPTERNLOGD 0x96 = A ^ B ^ C; 0xCA = (A & B) | (~A & C) = Ch(e,f,g); 0xE8 = Maj(a,b,c)!
            Vector512<uint> S1 = Avx512F.TernaryLogic(Avx512F.RotateRight(e, 6), Avx512F.RotateRight(e, 11), Avx512F.RotateRight(e, 25), 0x96);
            Vector512<uint> ch = Avx512F.TernaryLogic(e, f, g, 0xCA);
            Vector512<uint> t1 = Avx512F.Add(Avx512F.Add(Avx512F.Add(h, S1), ch), Avx512F.Add(Vector512.Create(kArr[i]), wi));

            Vector512<uint> S0 = Avx512F.TernaryLogic(Avx512F.RotateRight(a, 2), Avx512F.RotateRight(a, 13), Avx512F.RotateRight(a, 22), 0x96);
            Vector512<uint> maj = Avx512F.TernaryLogic(a, b, c, 0xE8);
            Vector512<uint> t2 = Avx512F.Add(S0, maj);

            h = g;
            g = f;
            f = e;
            e = Avx512F.Add(d, t1);
            d = c;
            c = b;
            b = a;
            a = Avx512F.Add(t1, t2);
        }

        h0 = Avx512F.Add(h0, a);
        h1 = Avx512F.Add(h1, b);
        h2 = Avx512F.Add(h2, c);
        h3 = Avx512F.Add(h3, d);
        h4 = Avx512F.Add(h4, e);
        h5 = Avx512F.Add(h5, f);
        h6 = Avx512F.Add(h6, g);
        h7 = Avx512F.Add(h7, h);
    }

    private static void StoreDigest8(
        Vector256<uint> h0, Vector256<uint> h1, Vector256<uint> h2, Vector256<uint> h3,
        Vector256<uint> h4, Vector256<uint> h5, Vector256<uint> h6, Vector256<uint> h7,
        Span<byte> dst)
    {
        Span<uint> s0 = stackalloc uint[8], s1 = stackalloc uint[8], s2 = stackalloc uint[8], s3 = stackalloc uint[8];
        Span<uint> s4 = stackalloc uint[8], s5 = stackalloc uint[8], s6 = stackalloc uint[8], s7 = stackalloc uint[8];
        h0.CopyTo(s0); h1.CopyTo(s1); h2.CopyTo(s2); h3.CopyTo(s3);
        h4.CopyTo(s4); h5.CopyTo(s5); h6.CopyTo(s6); h7.CopyTo(s7);

        for (int lane = 0; lane < 8; lane++)
        {
            Span<byte> d = dst.Slice(lane * 32, 32);
            BinaryPrimitives.WriteUInt32BigEndian(d[0..4], s0[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[4..8], s1[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[8..12], s2[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[12..16], s3[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[16..20], s4[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[20..24], s5[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[24..28], s6[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[28..32], s7[lane]);
        }
    }

    private static void StoreDigest16(
        Vector512<uint> h0, Vector512<uint> h1, Vector512<uint> h2, Vector512<uint> h3,
        Vector512<uint> h4, Vector512<uint> h5, Vector512<uint> h6, Vector512<uint> h7,
        Span<byte> dst)
    {
        Span<uint> s0 = stackalloc uint[16], s1 = stackalloc uint[16], s2 = stackalloc uint[16], s3 = stackalloc uint[16];
        Span<uint> s4 = stackalloc uint[16], s5 = stackalloc uint[16], s6 = stackalloc uint[16], s7 = stackalloc uint[16];
        h0.CopyTo(s0); h1.CopyTo(s1); h2.CopyTo(s2); h3.CopyTo(s3);
        h4.CopyTo(s4); h5.CopyTo(s5); h6.CopyTo(s6); h7.CopyTo(s7);

        for (int lane = 0; lane < 16; lane++)
        {
            Span<byte> d = dst.Slice(lane * 32, 32);
            BinaryPrimitives.WriteUInt32BigEndian(d[0..4], s0[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[4..8], s1[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[8..12], s2[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[12..16], s3[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[16..20], s4[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[20..24], s5[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[24..28], s6[lane]);
            BinaryPrimitives.WriteUInt32BigEndian(d[28..32], s7[lane]);
        }
    }
}
