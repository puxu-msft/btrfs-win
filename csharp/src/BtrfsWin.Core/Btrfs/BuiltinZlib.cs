using System.Buffers;
using System.Buffers.Binary;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Pure-managed built-in RFC 1950 (Zlib) + RFC 1951 (DEFLATE) codec with zero external native library calls.
/// Used when building with -p:CodecBackend=builtin (and benchmarked against BCL ZLibStream / zlib-ng).
/// </summary>
[SkipLocalsInit]
internal static class BuiltinZlib
{
    private static readonly ushort[] LengthBase =
    [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    ];

    private static readonly byte[] LengthExtra =
    [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    ];

    private static readonly ushort[] DistBase =
    [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
    ];

    private static readonly byte[] DistExtra =
    [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
    ];

    private static readonly byte[] CodeLenOrder =
    [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
    ];

    private static readonly (ushort Code, byte Bits)[] FixedLitEnc = BuildFixedLitEncoder();

    private static (ushort Code, byte Bits)[] BuildFixedLitEncoder()
    {
        var tbl = new (ushort Code, byte Bits)[288];
        for (int i = 0; i <= 143; i++) tbl[i] = (ReverseBits((ushort)(0x30 + i), 8), 8);
        for (int i = 144; i <= 255; i++) tbl[i] = (ReverseBits((ushort)(0x190 + (i - 144)), 9), 9);
        for (int i = 256; i <= 279; i++) tbl[i] = (ReverseBits((ushort)(i - 256), 7), 7);
        for (int i = 280; i <= 287; i++) tbl[i] = (ReverseBits((ushort)(0xC0 + (i - 280)), 8), 8);
        return tbl;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ushort ReverseBits(ushort v, int bits)
    {
        ushort r = 0;
        for (int i = 0; i < bits; i++)
        {
            r = (ushort)((r << 1) | (v & 1));
            v >>= 1;
        }
        return r;
    }

    public static uint Adler32(ReadOnlySpan<byte> data)
    {
        const uint mod = 65521u;
        uint s1 = 1u;
        uint s2 = 0u;
        int pos = 0;
        while (pos < data.Length)
        {
            int chunk = Math.Min(5552, data.Length - pos);
            ReadOnlySpan<byte> slice = data.Slice(pos, chunk);
            for (int i = 0; i < slice.Length; i++)
            {
                s1 += slice[i];
                s2 += s1;
            }
            s1 %= mod;
            s2 %= mod;
            pos += chunk;
        }
        return (s2 << 16) | s1;
    }

    public static byte[] Decompress(ReadOnlySpan<byte> src, int expectedLen)
    {
        if (src.Length < 6)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"zlib(builtin): stream too short ({src.Length})");
        byte cmf = src[0];
        byte flg = src[1];
        if ((cmf & 0x0F) != 8 || (((cmf << 8) | flg) % 31) != 0)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"zlib(builtin): invalid header 0x{cmf:x2}{flg:x2}");
        int start = (flg & 0x20) != 0 ? 6 : 2;
        if (start >= src.Length)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, "zlib(builtin): truncated header");

        var output = new byte[Math.Max(expectedLen, 0)];
        int outPos = 0;
        var br = new BitReader(src[start..]);

        bool finalBlock = false;
        while (!finalBlock)
        {
            finalBlock = br.ReadBits(1) != 0;
            uint btype = br.ReadBits(2);
            if (btype == 0)
            {
                br.AlignToByte();
                int len = (int)br.ReadUInt16();
                int nlen = (int)br.ReadUInt16();
                if ((len ^ 0xFFFF) != nlen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "zlib(builtin): stored block LEN/NLEN mismatch");
                br.ReadBytes(output, ref outPos, len);
            }
            else if (btype is 1 or 2)
            {
                HuffmanDecoder litDec;
                HuffmanDecoder distDec;
                if (btype == 1)
                {
                    litDec = FixedLitDecoder;
                    distDec = FixedDistDecoder;
                }
                else
                {
                    ReadDynamicTables(ref br, out litDec, out distDec);
                }

                while (true)
                {
                    int sym = litDec.Decode(ref br);
                    if (sym < 256)
                    {
                        if (outPos < output.Length)
                            output[outPos++] = (byte)sym;
                        else
                            outPos++;
                    }
                    else if (sym == 256)
                    {
                        break;
                    }
                    else if (sym <= 285)
                    {
                        int lIdx = sym - 257;
                        int length = LengthBase[lIdx] + (LengthExtra[lIdx] > 0 ? (int)br.ReadBits(LengthExtra[lIdx]) : 0);
                        int dSym = distDec.Decode(ref br);
                        if (dSym >= 30)
                            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"zlib(builtin): invalid distance symbol {dSym}");
                        int dist = DistBase[dSym] + (DistExtra[dSym] > 0 ? (int)br.ReadBits(DistExtra[dSym]) : 0);
                        if (dist <= 0 || dist > outPos)
                            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"zlib(builtin): invalid match distance {dist} at {outPos}");
                        int copyLimit = Math.Min(length, Math.Max(0, output.Length - outPos));
                        for (int k = 0; k < copyLimit; k++)
                            output[outPos + k] = output[outPos - dist + k];
                        outPos += length;
                    }
                    else
                    {
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"zlib(builtin): invalid symbol {sym}");
                    }
                }
            }
            else
            {
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "zlib(builtin): reserved block type 3");
            }
        }

        int finalLen = Math.Min(outPos, output.Length);
        if (finalLen == output.Length)
            return output;
        var trimmed = new byte[finalLen];
        Buffer.BlockCopy(output, 0, trimmed, 0, finalLen);
        return trimmed;
    }

    /// <summary>
    /// Compresses <paramref name="src"/> into a valid RFC 1950 Zlib stream (fixed-Huffman LZ77) inside <paramref name="dest"/>.
    /// Returns compressed byte length or -1 if it does not fit in <paramref name="dest"/>.
    /// </summary>
    public static int TryCompress(ReadOnlySpan<byte> src, Span<byte> dest)
    {
        if (dest.Length < 10)
            return -1;

        // Zlib header: CMF=0x78 (DEFLATE, 32K window), FLG=0x01 (fastest/default check bits)
        dest[0] = 0x78;
        dest[1] = 0x01;

        var bw = new BitWriter(dest[2..^4]);
        // BFINAL=1, BTYPE=01 (fixed Huffman)
        if (!bw.WriteBits(1, 1) || !bw.WriteBits(1, 2))
            return -1;

        int[] hashHead = ArrayPool<int>.Shared.Rent(4096);
        try
        {
            hashHead.AsSpan(0, 4096).Fill(-1);
            int ip = 0;
            int len = src.Length;
            ref byte sRef = ref MemoryMarshal.GetReference(src);

            while (ip < len)
            {
                int bestLen = 0;
                int bestDist = 0;

                if (ip + 3 <= len)
                {
                    uint v3 = Unsafe.Add(ref sRef, ip) | ((uint)Unsafe.Add(ref sRef, ip + 1) << 8) | ((uint)Unsafe.Add(ref sRef, ip + 2) << 16);
                    int h = (int)(((v3 * 2654435761u) >> 20) & 0xFFF);
                    int cand = hashHead[h];
                    hashHead[h] = ip;

                    int dist = ip - cand;
                    if (cand >= 0 && dist > 0 && dist <= 32768 &&
                        Unsafe.Add(ref sRef, cand) == Unsafe.Add(ref sRef, ip) &&
                        Unsafe.Add(ref sRef, cand + 1) == Unsafe.Add(ref sRef, ip + 1) &&
                        Unsafe.Add(ref sRef, cand + 2) == Unsafe.Add(ref sRef, ip + 2))
                    {
                        int maxMatch = Math.Min(258, len - ip);
                        int m = 3;
                        while (m + 8 <= maxMatch &&
                               Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref sRef, cand + m)) ==
                               Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref sRef, ip + m)))
                            m += 8;
                        while (m < maxMatch && Unsafe.Add(ref sRef, cand + m) == Unsafe.Add(ref sRef, ip + m))
                            m++;
                        bestLen = m;
                        bestDist = dist;
                    }
                }

                if (bestLen >= 3)
                {
                    int lCode = FindBaseIndex(LengthBase, bestLen);
                    var (code, bits) = FixedLitEnc[257 + lCode];
                    if (!bw.WriteBits(code, bits)) return -1;
                    int lEx = LengthExtra[lCode];
                    if (lEx > 0 && !bw.WriteBits((uint)(bestLen - LengthBase[lCode]), lEx)) return -1;

                    int dCode = FindBaseIndex(DistBase, bestDist);
                    if (!bw.WriteBits(ReverseBits((ushort)dCode, 5), 5)) return -1;
                    int dEx = DistExtra[dCode];
                    if (dEx > 0 && !bw.WriteBits((uint)(bestDist - DistBase[dCode]), dEx)) return -1;

                    ip += bestLen;
                }
                else
                {
                    var (code, bits) = FixedLitEnc[Unsafe.Add(ref sRef, ip++)];
                    if (!bw.WriteBits(code, bits)) return -1;
                }
            }

            // End-of-block symbol 256
            var (eobCode, eobBits) = FixedLitEnc[256];
            if (!bw.WriteBits(eobCode, eobBits)) return -1;
            if (!bw.FlushToByte(out int deflateLen)) return -1;

            int total = 2 + deflateLen + 4;
            if (total > dest.Length) return -1;
            uint adler = Adler32(src);
            BinaryPrimitives.WriteUInt32BigEndian(dest.Slice(2 + deflateLen, 4), adler);
            return total;
        }
        finally
        {
            ArrayPool<int>.Shared.Return(hashHead);
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static int FindBaseIndex(ushort[] bases, int val)
    {
        int lo = 0, hi = bases.Length - 1;
        while (lo < hi)
        {
            int mid = (lo + hi + 1) >> 1;
            if (bases[mid] <= val) lo = mid;
            else hi = mid - 1;
        }
        return lo;
    }

    private static readonly HuffmanDecoder FixedLitDecoder = BuildFixedLitDecoder();
    private static readonly HuffmanDecoder FixedDistDecoder = BuildFixedDistDecoder();

    private static HuffmanDecoder BuildFixedLitDecoder()
    {
        Span<byte> lens = stackalloc byte[288];
        lens[..144].Fill(8);
        lens[144..256].Fill(9);
        lens[256..280].Fill(7);
        lens[280..288].Fill(8);
        return new HuffmanDecoder(lens);
    }

    private static HuffmanDecoder BuildFixedDistDecoder()
    {
        Span<byte> lens = stackalloc byte[32];
        lens.Fill(5);
        return new HuffmanDecoder(lens);
    }

    private static void ReadDynamicTables(ref BitReader br, out HuffmanDecoder litDec, out HuffmanDecoder distDec)
    {
        int hlit = (int)br.ReadBits(5) + 257;
        int hdist = (int)br.ReadBits(5) + 1;
        int hclen = (int)br.ReadBits(4) + 4;

        Span<byte> clLens = stackalloc byte[19];
        clLens.Clear();
        for (int i = 0; i < hclen; i++)
            clLens[CodeLenOrder[i]] = (byte)br.ReadBits(3);

        var clDec = new HuffmanDecoder(clLens);
        int total = hlit + hdist;
        Span<byte> allLens = stackalloc byte[total];
        int idx = 0;
        while (idx < total)
        {
            int sym = clDec.Decode(ref br);
            if (sym < 16)
            {
                allLens[idx++] = (byte)sym;
            }
            else if (sym == 16)
            {
                if (idx == 0) throw new BtrfsException(BtrfsErrorKind.CorruptData, "zlib(builtin): repeat code at 0");
                int rep = (int)br.ReadBits(2) + 3;
                byte prev = allLens[idx - 1];
                while (rep-- > 0 && idx < total) allLens[idx++] = prev;
            }
            else if (sym == 17)
            {
                int rep = (int)br.ReadBits(3) + 3;
                while (rep-- > 0 && idx < total) allLens[idx++] = 0;
            }
            else if (sym == 18)
            {
                int rep = (int)br.ReadBits(7) + 11;
                while (rep-- > 0 && idx < total) allLens[idx++] = 0;
            }
            else
            {
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"zlib(builtin): invalid code-length symbol {sym}");
            }
        }

        litDec = new HuffmanDecoder(allLens[..hlit]);
        distDec = new HuffmanDecoder(allLens.Slice(hlit, hdist));
    }

    private ref struct BitReader
    {
        private readonly ReadOnlySpan<byte> _src;
        private int _pos;
        private ulong _buf;
        private int _bits;

        public BitReader(ReadOnlySpan<byte> src)
        {
            _src = src;
            _pos = 0;
            _buf = 0;
            _bits = 0;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void EnsureBits(int n)
        {
            while (_bits < n && _pos < _src.Length)
            {
                _buf |= (ulong)_src[_pos++] << _bits;
                _bits += 8;
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public uint PeekBits(int n)
        {
            EnsureBits(n);
            return (uint)(_buf & ((1UL << n) - 1));
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void DropBits(int n)
        {
            _buf >>= n;
            _bits -= n;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public uint ReadBits(int n)
        {
            EnsureBits(n);
            if (_bits < n)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "zlib(builtin): unexpected EOF in bit stream");
            uint v = (uint)(_buf & ((1UL << n) - 1));
            _buf >>= n;
            _bits -= n;
            return v;
        }

        public void AlignToByte()
        {
            int drop = _bits & 7;
            if (drop > 0) DropBits(drop);
        }

        public ushort ReadUInt16() => (ushort)ReadBits(16);

        public void ReadBytes(byte[] dst, ref int dstPos, int count)
        {
            for (int i = 0; i < count; i++)
            {
                byte b = (byte)ReadBits(8);
                if (dstPos < dst.Length)
                    dst[dstPos] = b;
                dstPos++;
            }
        }
    }

    private ref struct BitWriter
    {
        private readonly Span<byte> _dst;
        private int _pos;
        private ulong _buf;
        private int _bits;

        public BitWriter(Span<byte> dst)
        {
            _dst = dst;
            _pos = 0;
            _buf = 0;
            _bits = 0;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public bool WriteBits(uint value, int count)
        {
            _buf |= (ulong)value << _bits;
            _bits += count;
            while (_bits >= 8)
            {
                if (_pos >= _dst.Length) return false;
                _dst[_pos++] = (byte)_buf;
                _buf >>= 8;
                _bits -= 8;
            }
            return true;
        }

        public bool FlushToByte(out int written)
        {
            if (_bits > 0)
            {
                if (_pos >= _dst.Length) { written = 0; return false; }
                _dst[_pos++] = (byte)_buf;
                _buf = 0;
                _bits = 0;
            }
            written = _pos;
            return true;
        }
    }

    private sealed class HuffmanDecoder
    {
        private readonly int[] _counts = new int[16];
        private readonly short[] _symbols;
        private readonly int _maxBits;

        public HuffmanDecoder(ReadOnlySpan<byte> lengths)
        {
            int maxB = 0;
            for (int i = 0; i < lengths.Length; i++)
            {
                int l = lengths[i];
                if (l > 15) throw new BtrfsException(BtrfsErrorKind.CorruptData, "zlib(builtin): code length > 15");
                _counts[l]++;
                if (l > maxB) maxB = l;
            }
            _counts[0] = 0;
            _maxBits = maxB;

            Span<int> offsets = stackalloc int[16];
            int total = 0;
            for (int b = 1; b <= 15; b++)
            {
                offsets[b] = total;
                total += _counts[b];
            }
            _symbols = new short[Math.Max(1, total)];
            for (int sym = 0; sym < lengths.Length; sym++)
            {
                int l = lengths[sym];
                if (l != 0)
                    _symbols[offsets[l]++] = (short)sym;
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public int Decode(ref BitReader br)
        {
            int code = 0;
            int first = 0;
            int index = 0;
            for (int len = 1; len <= _maxBits; len++)
            {
                code |= (int)br.ReadBits(1);
                int count = _counts[len];
                if (code - count < first)
                    return _symbols[index + (code - first)];
                index += count;
                first = (first + count) << 1;
                code <<= 1;
            }
            throw new BtrfsException(BtrfsErrorKind.CorruptData, "zlib(builtin): invalid Huffman code");
        }
    }
}
