using System.Buffers.Binary;
using System.IO.Compression;
using ZstdSharp;

namespace BtrfsWin.Core.Btrfs;

public static class Compression
{
    public static byte[] DecompressExtent(byte algo, byte[] src, int expectedLen, int sectorSize)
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

    private static byte[] CopyPlain(byte[] src, int expectedLen)
    {
        var outBuf = new byte[expectedLen];
        Buffer.BlockCopy(src, 0, outBuf, 0, Math.Min(src.Length, expectedLen));
        return outBuf;
    }

    private static byte[] DecompressZlib(byte[] src, int expectedLen)
    {
        using var ms = new MemoryStream(src, writable: false);
        using var zs = new ZLibStream(ms, CompressionMode.Decompress);
        return ReadUpTo(zs, expectedLen);
    }

    private static byte[] DecompressZstd(byte[] src, int expectedLen)
    {
        using var ms = new MemoryStream(src, writable: false);
        using var dec = new DecompressionStream(ms);
        return ReadUpTo(dec, expectedLen);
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
    /// Decodes Btrfs-framed LZO1X-1 streams:
    ///   [0..4): totalLen (uint32 LE, including this 4-byte header)
    ///   Segments: [segLen uint32 LE][LZO1X-1 payload of segLen bytes]
    ///   If remaining bytes before next sectorSize boundary are &lt; 4, padding skips to the next boundary.
    /// </summary>
    private static byte[] DecompressBtrfsLzo(byte[] src, int expectedLen, int sectorSize)
    {
        if (src.Length < 4)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: lzo stream too short ({src.Length} bytes)");
        if (sectorSize <= 0)
            sectorSize = 4096;

        int totalLen = checked((int)BinaryPrimitives.ReadUInt32LittleEndian(src.AsSpan(0, 4)));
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

            int segLen = checked((int)BinaryPrimitives.ReadUInt32LittleEndian(src.AsSpan(pos, 4)));
            pos += 4;
            if (segLen <= 0 || pos + segLen > totalLen)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid lzo segment length {segLen} at {pos} (total={totalLen})");

            var segOut = DecompressLzo1x(src.AsSpan(pos, segLen), sectorSize);
            int take = Math.Min(segOut.Length, expectedLen - outPos);
            Buffer.BlockCopy(segOut, 0, output, outPos, take);
            outPos += take;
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

    private static byte[] DecompressLzo1x(ReadOnlySpan<byte> src, int maxOut)
    {
        if (src.Length == 0)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: empty input");

        const int m2MaxOffset = 0x0800;
        var outBuf = new byte[maxOut];
        int op = 0;
        int ip = 0;
        int inLen = src.Length;

        static int ReadExtLen(ReadOnlySpan<byte> s, int baseVal, ref int curIp)
        {
            int n = 0;
            while (curIp < s.Length && s[curIp] == 0)
            {
                n += 255;
                curIp++;
            }
            if (curIp >= s.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated extended length");
            n += baseVal + s[curIp++];
            return n;
        }

        static void CopyLiterals(ReadOnlySpan<byte> s, byte[] dst, int count, ref int curIp, ref int curOp)
        {
            if (curIp + count > s.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"lzo1x: literal overrun (ip={curIp} n={count} inLen={s.Length})");
            if (curOp + count > dst.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"lzo1x: output overflow on literals ({curOp}+{count} > {dst.Length})");
            s.Slice(curIp, count).CopyTo(dst.AsSpan(curOp, count));
            curIp += count;
            curOp += count;
        }

        static void CopyMatch(byte[] dst, int dist, int length, ref int curOp)
        {
            if (dist <= 0 || dist > curOp)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"lzo1x: invalid match distance {dist} (outLen={curOp})");
            if (curOp + length > dst.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"lzo1x: output overflow on match ({curOp}+{length} > {dst.Length})");
            for (int i = 0; i < length; i++)
            {
                dst[curOp] = dst[curOp - dist];
                curOp++;
            }
        }

        int t = 0;
        bool skipToMatch = false;
        bool skipToFirstLiteral = false;

        if (src[ip] > 17)
        {
            t = src[ip++] - 17;
            if (t < 4)
            {
                CopyLiterals(src, outBuf, t, ref ip, ref op);
                if (ip >= inLen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF after initial short literal");
                t = src[ip++];
                skipToMatch = true;
            }
            else
            {
                CopyLiterals(src, outBuf, t, ref ip, ref op);
                skipToFirstLiteral = true;
            }
        }

        while (true)
        {
            if (!skipToMatch && !skipToFirstLiteral)
            {
                if (ip >= inLen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF in main loop");
                t = src[ip++];
                if (t >= 16)
                {
                    skipToMatch = true;
                }
                else
                {
                    if (t == 0)
                        t = ReadExtLen(src, 15, ref ip);
                    CopyLiterals(src, outBuf, t + 3, ref ip, ref op);
                    skipToFirstLiteral = true;
                }
            }

            if (skipToFirstLiteral)
            {
                skipToFirstLiteral = false;
                if (ip >= inLen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF at first_literal_run");
                t = src[ip++];
                if (t >= 16)
                {
                    skipToMatch = true;
                }
                else
                {
                    if (ip >= inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated M1/first match");
                    int dist = 1 + m2MaxOffset + (t >> 2) + (src[ip++] << 2);
                    CopyMatch(outBuf, dist, 3, ref op);
                    int state = src[ip - 2] & 3;
                    if (state == 0)
                        continue;
                    CopyLiterals(src, outBuf, state, ref ip, ref op);
                    if (ip >= inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF after first match trailing literals");
                    t = src[ip++];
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
                    dist = 1 + ((t >> 2) & 7) + (src[ip++] << 3);
                    length = (t >> 5) - 1 + 2;
                }
                else if (t >= 32)
                {
                    length = t & 31;
                    if (length == 0)
                        length = ReadExtLen(src, 31, ref ip);
                    length += 2;
                    if (ip + 2 > inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated M3 offset");
                    int next2 = BinaryPrimitives.ReadUInt16LittleEndian(src.Slice(ip, 2));
                    ip += 2;
                    dist = 1 + (next2 >> 2);
                }
                else if (t >= 16)
                {
                    dist = (t & 8) << 11;
                    length = t & 7;
                    if (length == 0)
                        length = ReadExtLen(src, 7, ref ip);
                    length += 2;
                    if (ip + 2 > inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated M4 offset");
                    int next2 = BinaryPrimitives.ReadUInt16LittleEndian(src.Slice(ip, 2));
                    ip += 2;
                    dist += next2 >> 2;
                    if (dist == 0)
                    {
                        var result = new byte[op];
                        Buffer.BlockCopy(outBuf, 0, result, 0, op);
                        return result;
                    }
                    dist += 0x4000;
                }
                else
                {
                    if (ip >= inLen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: truncated M1 match");
                    dist = 1 + (t >> 2) + (src[ip++] << 2);
                    length = 2;
                }

                CopyMatch(outBuf, dist, length, ref op);

                int trail = src[ip - 2] & 3;
                if (trail == 0)
                    break;
                CopyLiterals(src, outBuf, trail, ref ip, ref op);
                if (ip >= inLen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "lzo1x: unexpected EOF after trailing literals");
                t = src[ip++];
                skipToMatch = true;
            }
        }
    }
}
