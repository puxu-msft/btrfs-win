using System.Buffers;
using System.Buffers.Binary;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

#if CODEC_BACKEND_BUILTIN
using ActiveCodecBackend = BtrfsWin.Core.Btrfs.BuiltinCodecBackend;
#else
using ActiveCodecBackend = BtrfsWin.Core.Btrfs.OssCodecBackend;
#endif

namespace BtrfsWin.Core.Btrfs;

[SkipLocalsInit]
public static class Compression
{
    public const int MaxCompressedExtentBytes = 128 * 1024;
    public static string ActiveBackendName => ActiveCodecBackend.Name;
    public static string ActiveBackendDetails => ActiveCodecBackend.DescribeAlgorithms();

    /// <summary>
    /// Fast compressibility micro-probe (~1.5 us per 128 KiB) inspired by Linux btrfs_compress_heuristic.
    /// Samples 16 evenly spaced 256-byte windows (4 KiB total) to measure byte alphabet spread and 4-byte repetition.
    /// Returns false only when the data exhibits near-uniform high entropy (&gt;= 244 distinct byte values)
    /// AND negligible 4-byte matches (&lt; 16 hits out of 1024 probes), letting incompressible data (.vhd/.zst/.7z/encrypted)
    /// skip codec overhead and coalesce into large uncompressed extents without missing compressible regions.
    /// </summary>
    public static bool IsLikelyCompressible(ReadOnlySpan<byte> src)
    {
        int len = src.Length;
        if (len < 8192)
            return true;

        const int numSamples = 16;
        const int sampleLen = 256;
        int stride = (len - sampleLen) / (numSamples - 1);

        Span<byte> seen = stackalloc byte[256];
        seen.Clear();
        Span<uint> hashTable = stackalloc uint[256];
        hashTable.Clear();

        int uniqueBytes = 0;
        int matchHits = 0;
        ref byte baseRef = ref MemoryMarshal.GetReference(src);
        ref byte seenRef = ref MemoryMarshal.GetReference(seen);
        ref uint htRef = ref MemoryMarshal.GetReference(hashTable);

        for (int s = 0; s < numSamples; s++)
        {
            ref byte p = ref Unsafe.Add(ref baseRef, s * stride);
            // Branchless 4-byte unrolled alphabet tracking + 4-byte repetition probe in a single pass!
            for (int i = 0; i < sampleLen; i += 4)
            {
                uint v = Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref p, i));
                byte b0 = (byte)v;
                byte b1 = (byte)(v >> 8);
                byte b2 = (byte)(v >> 16);
                byte b3 = (byte)(v >> 24);

                ref byte s0 = ref Unsafe.Add(ref seenRef, b0);
                uniqueBytes += s0 ^ 1;
                s0 = 1;
                ref byte s1 = ref Unsafe.Add(ref seenRef, b1);
                uniqueBytes += s1 ^ 1;
                s1 = 1;
                ref byte s2 = ref Unsafe.Add(ref seenRef, b2);
                uniqueBytes += s2 ^ 1;
                s2 = 1;
                ref byte s3 = ref Unsafe.Add(ref seenRef, b3);
                uniqueBytes += s3 ^ 1;
                s3 = 1;

                if (v == 0)
                {
                    matchHits++;
                }
                else
                {
                    int h = (int)((v * 2654435761u) >> 24);
                    ref uint slot = ref Unsafe.Add(ref htRef, h);
                    if (slot == v)
                        matchHits++;
                    else
                        slot = v;
                }
            }
        }

        return uniqueBytes < 244 || matchHits >= 16;
    }

    /// <summary>
    /// Attempts to compress a sector-aligned uncompressed buffer (at most 128 KiB) into <paramref name="dest"/>.
    /// Returns true only when the sector-aligned compressed output saves at least one full sector compared to
    /// <paramref name="src"/>; the trailing bytes up to <paramref name="diskNumBytes"/> are zero-filled for CSUM hashing.
    /// </summary>
    public static bool TryCompressExtent(
        byte algo,
        ReadOnlySpan<byte> src,
        int sectorSize,
        Span<byte> dest,
        out int diskNumBytes)
    {
        diskNumBytes = 0;
        if (algo == BtrfsConstants.CompressNone || src.Length <= sectorSize || src.Length > MaxCompressedExtentBytes)
            return false;

        int uncompAligned = (int)SpaceAllocator.AlignUp((ulong)src.Length, (uint)sectorSize);
        int maxAllowed = uncompAligned - sectorSize; // Must save at least 1 full sector.
        if (maxAllowed <= 0 || dest.Length < maxAllowed)
            return false;

        int compLen = algo switch
        {
            BtrfsConstants.CompressZstd => ActiveCodecBackend.TryCompressZstd(src, dest[..maxAllowed]),
            BtrfsConstants.CompressZlib => ActiveCodecBackend.TryCompressZlib(src, dest[..maxAllowed]),
            BtrfsConstants.CompressLzo => ActiveCodecBackend.TryCompressLzo(src, dest[..maxAllowed], sectorSize),
            _ => throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported compression algorithm {algo}"),
        };

        if (compLen <= 0 || compLen > maxAllowed)
            return false;

        int aligned = (int)SpaceAllocator.AlignUp((ulong)compLen, (uint)sectorSize);
        if (aligned >= uncompAligned || aligned > dest.Length)
            return false;

        if (aligned > compLen)
            dest.Slice(compLen, aligned - compLen).Clear();
        diskNumBytes = aligned;
        return true;
    }

    /// <summary>
    /// Attempts to compress a small single-sector inline file payload (<c>src.Length &lt;= sectorSize</c>).
    /// Succeeds ONLY when the compressed length is strictly smaller than <c>src.Length</c> AND fits within
    /// <paramref name="maxInline"/> so the resulting inline leaf item (<c>21 + compLen</c>) respects leaf limits.
    /// </summary>
    public static bool TryCompressInline(
        byte algo,
        ReadOnlySpan<byte> src,
        int sectorSize,
        int maxInline,
        out byte[]? compressed)
    {
        compressed = null;
        if (algo == BtrfsConstants.CompressNone || src.Length <= 1 || maxInline <= 0)
            return false;
        if (sectorSize <= 0)
            sectorSize = 4096;
        if (src.Length > sectorSize)
            return false;

        int maxAllowed = Math.Min(src.Length - 1, maxInline);
        if (maxAllowed <= 0)
            return false;

        byte[]? rented = maxAllowed > 2048 ? ArrayPool<byte>.Shared.Rent(maxAllowed) : null;
        try
        {
            Span<byte> scratch = rented is not null
                ? rented.AsSpan(0, maxAllowed)
                : stackalloc byte[maxAllowed];

            int compLen = algo switch
            {
                BtrfsConstants.CompressZstd => ActiveCodecBackend.TryCompressZstd(src, scratch),
                BtrfsConstants.CompressZlib => ActiveCodecBackend.TryCompressZlib(src, scratch),
                BtrfsConstants.CompressLzo => ActiveCodecBackend.TryCompressLzo(src, scratch, sectorSize),
                _ => throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported compression algorithm {algo}"),
            };

            if (compLen <= 0 || compLen > maxAllowed)
                return false;

            compressed = scratch[..compLen].ToArray();
            return true;
        }
        finally
        {
            if (rented is not null)
                ArrayPool<byte>.Shared.Return(rented);
        }
    }

    /// <summary>
    /// Encodes a buffer into Btrfs-framed LZO1X-1 format (4B totalLen + per-sector 4B segLen + LZO1X-1 stream).
    /// Respects Btrfs's 4-byte page-boundary padding rule so Linux btrfs.ko decodes it identically.
    /// </summary>
    internal static int TryCompressBtrfsLzoBuiltin(ReadOnlySpan<byte> src, Span<byte> dest, int sectorSize)
    {
        if (sectorSize <= 0) sectorSize = 4096;
        if (dest.Length < 8) return -1;

        int pos = 4;
        int srcOff = 0;
        int[] hashTable = ArrayPool<int>.Shared.Rent(4096);
        try
        {
            while (srcOff < src.Length)
            {
                int remInPage = sectorSize - (pos % sectorSize);
                if (remInPage < 4)
                {
                    if (pos + remInPage > dest.Length)
                        return -1;
                    dest.Slice(pos, remInPage).Clear();
                    pos += remInPage;
                }
                if (pos + 4 >= dest.Length)
                    return -1;

                int pageLen = Math.Min(sectorSize, src.Length - srcOff);
                int segStart = pos + 4;
                int segLen = TryCompressLzo1xPage(src.Slice(srcOff, pageLen), dest[segStart..], hashTable.AsSpan(0, 4096));
                if (segLen <= 0 || segStart + segLen > dest.Length)
                    return -1;

                BinaryPrimitives.WriteUInt32LittleEndian(dest.Slice(pos, 4), (uint)segLen);
                pos = segStart + segLen;
                srcOff += pageLen;
            }
        }
        finally
        {
            ArrayPool<int>.Shared.Return(hashTable);
        }

        BinaryPrimitives.WriteUInt32LittleEndian(dest[..4], (uint)pos);
        return pos;
    }

    private static int TryCompressLzo1xPage(ReadOnlySpan<byte> src, Span<byte> dst, Span<int> hashTable)
    {
        int inLen = src.Length;
        int outCap = dst.Length;
        if (inLen == 0)
        {
            if (outCap < 3) return -1;
            dst[0] = 0x11;
            dst[1] = 0x00;
            dst[2] = 0x00;
            return 3;
        }

        hashTable.Fill(-1);
        ref byte s = ref MemoryMarshal.GetReference(src);
        ref byte d = ref MemoryMarshal.GetReference(dst);

        int ip = 0;
        int litStart = 0;
        int op = 0;
        int prevTrailPos = -1;
        int inLimit = inLen - 5; // Keep safe 4-byte lookahead + tail

        static bool EmitExtLen(ref byte dRef, int cap, ref int curOp, int rem)
        {
            while (rem > 255)
            {
                if (curOp >= cap) return false;
                Unsafe.Add(ref dRef, curOp++) = 0;
                rem -= 255;
            }
            if (curOp >= cap) return false;
            Unsafe.Add(ref dRef, curOp++) = (byte)rem;
            return true;
        }

        static bool EmitLiterals(ref byte sRef, ref byte dRef, int cap, int prevTrail, ref int curOp, int start, int count)
        {
            if (count <= 0)
                return true;

            if (prevTrail < 0)
            {
                // Very first literal run at start of stream.
                if (count <= 238)
                {
                    if (curOp + 1 + count > cap) return false;
                    Unsafe.Add(ref dRef, curOp++) = (byte)(count + 17);
                }
                else
                {
                    if (curOp >= cap) return false;
                    Unsafe.Add(ref dRef, curOp++) = 0;
                    if (!EmitExtLen(ref dRef, cap, ref curOp, count - 18)) return false;
                    if (curOp + count > cap) return false;
                }
            }
            else if (count <= 3)
            {
                // Encode 1..3 trailing literals in previous match's low 2 bits.
                if (curOp + count > cap) return false;
                Unsafe.Add(ref dRef, prevTrail) |= (byte)count;
            }
            else
            {
                // Main-loop literal run (>= 4 bytes), previous match trail remains 0.
                if (count <= 18)
                {
                    if (curOp + 1 + count > cap) return false;
                    Unsafe.Add(ref dRef, curOp++) = (byte)(count - 3);
                }
                else
                {
                    if (curOp >= cap) return false;
                    Unsafe.Add(ref dRef, curOp++) = 0;
                    if (!EmitExtLen(ref dRef, cap, ref curOp, count - 18)) return false;
                    if (curOp + count > cap) return false;
                }
            }

            Unsafe.CopyBlockUnaligned(ref Unsafe.Add(ref dRef, curOp), ref Unsafe.Add(ref sRef, start), (uint)count);
            curOp += count;
            return true;
        }

        while (ip < inLimit)
        {
            uint v4 = Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref s, ip));
            int h = (int)(((v4 * 2654435761u) >> 20) & 0xFFF);
            int refPos = hashTable[h];
            hashTable[h] = ip;

            int dist = ip - refPos;
            if (refPos >= 0 && dist > 0 && dist <= 0xBFFF &&
                Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref s, refPos)) == v4)
            {
                int matchLen = 4;
                int maxLen = inLen - ip;
                while (matchLen + 8 <= maxLen &&
                       Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref s, refPos + matchLen)) ==
                       Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref s, ip + matchLen)))
                {
                    matchLen += 8;
                }
                while (matchLen < maxLen &&
                       Unsafe.Add(ref s, refPos + matchLen) == Unsafe.Add(ref s, ip + matchLen))
                {
                    matchLen++;
                }

                // Emit any pending literals before this match.
                if (!EmitLiterals(ref s, ref d, outCap, prevTrailPos, ref op, litStart, ip - litStart))
                    return -1;

                // Emit M2, M3, or M4 match.
                if (dist <= 0x0800 && matchLen <= 8)
                {
                    // M2: 2 bytes
                    if (op + 2 > outCap) return -1;
                    int dd = dist - 1;
                    prevTrailPos = op;
                    Unsafe.Add(ref d, op++) = (byte)(((matchLen - 1) << 5) | ((dd & 7) << 2));
                    Unsafe.Add(ref d, op++) = (byte)(dd >> 3);
                }
                else if (dist <= 0x4000)
                {
                    // M3
                    int mLen = matchLen - 2;
                    if (mLen <= 31)
                    {
                        if (op + 3 > outCap) return -1;
                        Unsafe.Add(ref d, op++) = (byte)(32 | mLen);
                    }
                    else
                    {
                        if (op >= outCap) return -1;
                        Unsafe.Add(ref d, op++) = 32;
                        if (!EmitExtLen(ref d, outCap, ref op, mLen - 31)) return -1;
                        if (op + 2 > outCap) return -1;
                    }
                    int dd = dist - 1;
                    prevTrailPos = op;
                    Unsafe.Add(ref d, op++) = (byte)((dd & 0x3F) << 2);
                    Unsafe.Add(ref d, op++) = (byte)(dd >> 6);
                }
                else
                {
                    // M4 (dist in 0x4001..0xBFFF)
                    int dd = dist - 0x4000;
                    int bit14 = (dd >> 11) & 8;
                    int mLen = matchLen - 2;
                    if (mLen <= 7)
                    {
                        if (op + 3 > outCap) return -1;
                        Unsafe.Add(ref d, op++) = (byte)(16 | bit14 | mLen);
                    }
                    else
                    {
                        if (op >= outCap) return -1;
                        Unsafe.Add(ref d, op++) = (byte)(16 | bit14);
                        if (!EmitExtLen(ref d, outCap, ref op, mLen - 7)) return -1;
                        if (op + 2 > outCap) return -1;
                    }
                    prevTrailPos = op;
                    Unsafe.Add(ref d, op++) = (byte)((dd & 0x3F) << 2);
                    Unsafe.Add(ref d, op++) = (byte)((dd >> 6) & 0xFF);
                }

                ip += matchLen;
                litStart = ip;
                continue;
            }

            ip++;
        }

        // Flush remaining trailing literals.
        if (!EmitLiterals(ref s, ref d, outCap, prevTrailPos, ref op, litStart, inLen - litStart))
            return -1;

        // Emit LZO1X EOF marker (M4 with dist == 0).
        if (op + 3 > outCap) return -1;
        Unsafe.Add(ref d, op++) = 0x11;
        Unsafe.Add(ref d, op++) = 0x00;
        Unsafe.Add(ref d, op++) = 0x00;
        return op;
    }

    public static byte[] DecompressExtent(byte algo, ReadOnlySpan<byte> src, int expectedLen, int sectorSize)
    {
        return algo switch
        {
            BtrfsConstants.CompressNone => CopyPlain(src, expectedLen),
            BtrfsConstants.CompressZlib => ActiveCodecBackend.DecompressZlib(src, expectedLen),
            BtrfsConstants.CompressZstd => ActiveCodecBackend.DecompressZstd(src, expectedLen),
            BtrfsConstants.CompressLzo => ActiveCodecBackend.DecompressLzo(src, expectedLen, sectorSize),
            _ => throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported compression algorithm {algo}"),
        };
    }

    private static byte[] CopyPlain(ReadOnlySpan<byte> src, int expectedLen)
    {
        var outBuf = new byte[expectedLen];
        src[..Math.Min(src.Length, expectedLen)].CopyTo(outBuf);
        return outBuf;
    }

    /// <summary>
    /// Decodes Btrfs-framed LZO1X-1 streams directly into the output buffer without per-segment allocations.
    /// </summary>
    internal static byte[] DecompressBtrfsLzoBuiltin(ReadOnlySpan<byte> src, int expectedLen, int sectorSize)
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
