using System.Buffers;
using System.Buffers.Binary;
using System.IO.Compression;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using ZstdSharp;

namespace BtrfsWin.Core.Btrfs;

[SkipLocalsInit]
public static class Compression
{
    [ThreadStatic]
    private static Decompressor? t_zstdDecompressor;

    public static byte[] DecompressExtent(byte algo, ReadOnlySpan<byte> src, int expectedLen, int sectorSize)
    {
        return algo switch
        {
            BtrfsConstants.CompressNone => CopyPlain(src, expectedLen),
            BtrfsConstants.CompressZlib => DecompressZlib(src, expectedLen),
            BtrfsConstants.CompressZstd => DecompressZstd(src, expectedLen),
            BtrfsConstants.CompressLzo => DecompressBtrfsLzo(src, expectedLen, sectorSize),
            _ => throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported compression algorithm {algo}"),
        };
    }

    private static byte[] CopyPlain(ReadOnlySpan<byte> src, int expectedLen)
    {
        var outBuf = new byte[expectedLen];
        src[..Math.Min(src.Length, expectedLen)].CopyTo(outBuf);
        return outBuf;
    }

    private static byte[] DecompressZlib(ReadOnlySpan<byte> src, int expectedLen)
    {
        byte[] rented = ArrayPool<byte>.Shared.Rent(src.Length);
        try
        {
            src.CopyTo(rented);
            using var ms = new MemoryStream(rented, 0, src.Length, writable: false);
            using var zs = new ZLibStream(ms, CompressionMode.Decompress);
            return ReadUpTo(zs, expectedLen);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    private static byte[] DecompressZstd(ReadOnlySpan<byte> src, int expectedLen)
    {
        var dec = t_zstdDecompressor ??= new Decompressor();
        dec.ResetStream();

        var outBuf = new byte[expectedLen];
        int srcPos = 0;
        int dstPos = 0;

        while (srcPos < src.Length && dstPos < expectedLen)
        {
            var status = dec.UnwrapStream(src[srcPos..], outBuf.AsSpan(dstPos), out int consumed, out int written);
            srcPos += consumed;
            dstPos += written;

            if (status == OperationStatus.Done || status == OperationStatus.DestinationTooSmall)
                break;
            if (consumed == 0 && written == 0)
                break;
        }

        if (dstPos == expectedLen)
            return outBuf;
        var trimmed = new byte[dstPos];
        Buffer.BlockCopy(outBuf, 0, trimmed, 0, dstPos);
        return trimmed;
    }

    private static byte[] ReadUpTo(Stream stream, int expectedLen)
    {
        var outBuf = new byte[expectedLen];
        int total = 0;
        while (total < expectedLen)
        {
            int n = stream.Read(outBuf, total, expectedLen - total);
            if (n == 0)
                break;
            total += n;
        }
        if (total == expectedLen)
            return outBuf;
        var trimmed = new byte[total];
        Buffer.BlockCopy(outBuf, 0, trimmed, 0, total);
        return trimmed;
    }

    /// <summary>
    /// Decodes Btrfs-framed LZO1X-1 streams directly into the output buffer without per-segment allocations.
    /// </summary>
    private static byte[] DecompressBtrfsLzo(ReadOnlySpan<byte> src, int expectedLen, int sectorSize)
    {
        if (src.Length < 4)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: lzo stream too short ({src.Length} bytes)");
        if (sectorSize <= 0)
            sectorSize = 4096;

        int totalLen = checked((int)BinaryPrimitives.ReadUInt32LittleEndian(src[..4]));
        if (totalLen < 4 || totalLen > src.Length)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid lzo total length {totalLen} (src={src.Length})");

        var output = new byte[expectedLen];
        int outPos = 0;
        int pos = 4;

        while (pos < totalLen)
        {
            int remInPage = sectorSize - (pos % sectorSize);
            if (remInPage < 4)
                pos += remInPage;
            if (pos >= totalLen)
                break;
            if (pos + 4 > totalLen)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: truncated lzo segment header at {pos} (total={totalLen})");

            int segLen = checked((int)BinaryPrimitives.ReadUInt32LittleEndian(src.Slice(pos, 4)));
            pos += 4;
            if (segLen <= 0 || pos + segLen > totalLen)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid lzo segment length {segLen} at {pos} (total={totalLen})");

            int segBudget = Math.Min(sectorSize, expectedLen - outPos);
            int written = DecompressLzo1xInto(src.Slice(pos, segLen), output.AsSpan(outPos, segBudget));
            outPos += written;
            pos += segLen;
            if (outPos >= expectedLen)
                break;
        }

        if (outPos == expectedLen)
            return output;
        var trimmed = new byte[outPos];
        Buffer.BlockCopy(output, 0, trimmed, 0, outPos);
        return trimmed;
    }

    private static int DecompressLzo1xInto(ReadOnlySpan<byte> src, Span<byte> dst)
    {
        if (src.Length == 0)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: empty input");

        const int m2MaxOffset = 0x0800;
        int inLen = src.Length;
        int maxOut = dst.Length;
        ref byte srcRef = ref MemoryMarshal.GetReference(src);
        ref byte dstRef = ref MemoryMarshal.GetReference(dst);
        int ip = 0;
        int op = 0;

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static int ReadExtLen(ref byte s, int sLen, int baseVal, ref int curIp)
        {
            int n = 0;
            while (curIp < sLen && Unsafe.Add(ref s, curIp) == 0)
            {
                n += 255;
                curIp++;
            }
            if (curIp >= sLen)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated extended length");
            n += baseVal + Unsafe.Add(ref s, curIp++);
            return n;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static void CopyLiterals(ref byte s, int sLen, ref byte d, int dLen, int count, ref int curIp, ref int curOp)
        {
            if (curIp + count > sLen)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"lzo1x: literal overrun (ip={curIp} n={count} inLen={sLen})");
            if (curOp + count > dLen)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"lzo1x: output overflow on literals ({curOp}+{count} > {dLen})");
            Unsafe.CopyBlockUnaligned(ref Unsafe.Add(ref d, curOp), ref Unsafe.Add(ref s, curIp), (uint)count);
            curIp += count;
            curOp += count;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static void CopyMatch(ref byte d, int dLen, int dist, int length, ref int curOp)
        {
            if (dist <= 0 || dist > curOp)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"lzo1x: invalid match distance {dist} (outLen={curOp})");
            if (curOp + length > dLen)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"lzo1x: output overflow on match ({curOp}+{length} > {dLen})");

            if (dist >= length)
            {
                Unsafe.CopyBlockUnaligned(ref Unsafe.Add(ref d, curOp), ref Unsafe.Add(ref d, curOp - dist), (uint)length);
                curOp += length;
            }
            else if (dist == 1)
            {
                Unsafe.InitBlockUnaligned(ref Unsafe.Add(ref d, curOp), Unsafe.Add(ref d, curOp - 1), (uint)length);
                curOp += length;
            }
            else if (dist >= 8)
            {
                int rem = length;
                while (rem >= 8)
                {
                    ulong v = Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref d, curOp - dist));
                    Unsafe.WriteUnaligned(ref Unsafe.Add(ref d, curOp), v);
                    curOp += 8;
                    rem -= 8;
                }
                while (rem-- > 0)
                {
                    Unsafe.Add(ref d, curOp) = Unsafe.Add(ref d, curOp - dist);
                    curOp++;
                }
            }
            else
            {
                for (int i = 0; i < length; i++)
                {
                    Unsafe.Add(ref d, curOp) = Unsafe.Add(ref d, curOp - dist);
                    curOp++;
                }
            }
        }

        int t = 0;
        bool skipToMatch = false;
        bool skipToFirstLiteral = false;

        if (Unsafe.Add(ref srcRef, ip) > 17)
        {
            t = Unsafe.Add(ref srcRef, ip++) - 17;
            if (t < 4)
            {
                CopyLiterals(ref srcRef, inLen, ref dstRef, maxOut, t, ref ip, ref op);
                if (ip >= inLen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF after initial short literal");
                t = Unsafe.Add(ref srcRef, ip++);
                skipToMatch = true;
            }
            else
            {
                CopyLiterals(ref srcRef, inLen, ref dstRef, maxOut, t, ref ip, ref op);
                skipToFirstLiteral = true;
            }
        }

        while (true)
        {
            if (!skipToMatch && !skipToFirstLiteral)
            {
                if (ip >= inLen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF in main loop");
                t = Unsafe.Add(ref srcRef, ip++);
                if (t >= 16)
                {
                    skipToMatch = true;
                }
                else
                {
                    if (t == 0)
                        t = ReadExtLen(ref srcRef, inLen, 15, ref ip);
                    CopyLiterals(ref srcRef, inLen, ref dstRef, maxOut, t + 3, ref ip, ref op);
                    skipToFirstLiteral = true;
                }
            }

            if (skipToFirstLiteral)
            {
                skipToFirstLiteral = false;
                if (ip >= inLen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF at first_literal_run");
                t = Unsafe.Add(ref srcRef, ip++);
                if (t >= 16)
                {
                    skipToMatch = true;
                }
                else
                {
                    if (ip >= inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated M1/first match");
                    int dist = 1 + m2MaxOffset + (t >> 2) + (Unsafe.Add(ref srcRef, ip++) << 2);
                    CopyMatch(ref dstRef, maxOut, dist, 3, ref op);
                    int state = Unsafe.Add(ref srcRef, ip - 2) & 3;
                    if (state == 0)
                        continue;
                    CopyLiterals(ref srcRef, inLen, ref dstRef, maxOut, state, ref ip, ref op);
                    if (ip >= inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF after first match trailing literals");
                    t = Unsafe.Add(ref srcRef, ip++);
                    skipToMatch = true;
                }
            }

            while (skipToMatch)
            {
                skipToMatch = false;
                int dist, length;

                if (t >= 64)
                {
                    if (ip >= inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated M2 match");
                    dist = 1 + ((t >> 2) & 7) + (Unsafe.Add(ref srcRef, ip++) << 3);
                    length = (t >> 5) - 1 + 2;
                }
                else if (t >= 32)
                {
                    length = t & 31;
                    if (length == 0)
                        length = ReadExtLen(ref srcRef, inLen, 31, ref ip);
                    length += 2;
                    if (ip + 2 > inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated M3 offset");
                    int next2 = Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref srcRef, ip));
                    ip += 2;
                    dist = 1 + (next2 >> 2);
                }
                else if (t >= 16)
                {
                    dist = (t & 8) << 11;
                    length = t & 7;
                    if (length == 0)
                        length = ReadExtLen(ref srcRef, inLen, 7, ref ip);
                    length += 2;
                    if (ip + 2 > inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated M4 offset");
                    int next2 = Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref srcRef, ip));
                    ip += 2;
                    dist += next2 >> 2;
                    if (dist == 0)
                        return op;
                    dist += 0x4000;
                }
                else
                {
                    if (ip >= inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated M1 match");
                    dist = 1 + (t >> 2) + (Unsafe.Add(ref srcRef, ip++) << 2);
                    length = 2;
                }

                CopyMatch(ref dstRef, maxOut, dist, length, ref op);

                int trail = Unsafe.Add(ref srcRef, ip - 2) & 3;
                if (trail == 0)
                    break;
                CopyLiterals(ref srcRef, inLen, ref dstRef, maxOut, trail, ref ip, ref op);
                if (ip >= inLen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF after trailing literals");
                t = Unsafe.Add(ref srcRef, ip++);
                skipToMatch = true;
            }
        }
    }
}
