using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using System.Security.Cryptography;
using ArmCrc32 = System.Runtime.Intrinsics.Arm.Crc32;

#if HASH_BACKEND_BUILTIN
using ActiveHashBackend = BtrfsWin.Core.Btrfs.BuiltinHashBackend;
#else
using ActiveHashBackend = BtrfsWin.Core.Btrfs.OssHashBackend;
#endif

namespace BtrfsWin.Core.Btrfs;

[SkipLocalsInit]
public static class Checksums
{
    public static string ActiveBackendName => ActiveHashBackend.Name;
    public static string ActiveBackendDetails => ActiveHashBackend.DescribeAlgorithms();
    private static readonly uint[] Crc32cTable = BuildCrc32cTable();

    // Precomputed GF(2) CRC32C zero-shift polynomials: K(len) = x^(8*len - 32) mod P_crc32c(x) in reflected form.
    // Combining adjacent chunks: crc_combined = crc32q(0, pclmulqdq(crcA, K(lenB)) << 1) ^ crcB.
    private static readonly ulong K256 = ComputeShiftPoly(256);
    private static readonly ulong K512 = ComputeShiftPoly(512);
    private static readonly ulong K1024 = ComputeShiftPoly(1024);
    private static readonly ulong K2048 = ComputeShiftPoly(2048);

    private static uint[] BuildCrc32cTable()
    {
        const uint poly = 0x82F63B78u;
        var table = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            uint c = i;
            for (int k = 0; k < 8; k++)
                c = (c & 1) != 0 ? (poly ^ (c >> 1)) : (c >> 1);
            table[i] = c;
        }
        return table;
    }

    private static ulong ComputeShiftPoly(int byteLen)
    {
        // In reflected bit order, x^0 = 0x80000000u.
        // Stepping 1 zero byte multiplies by x^8 mod P(x).
        // crc32q(0, pclmulqdq(A, K) << 1) evaluates A(x) * K(x) * x^32 mod P(x),
        // so K(x) = x^(8 * byteLen - 32) mod P(x) = (byteLen - 4) zero-byte steps from x^0.
        uint k = 0x80000000u;
        uint[] tab = Crc32cTable;
        for (int i = 0; i < byteLen - 4; i++)
            k = tab[k & 0xFF] ^ (k >> 8);
        return k;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ulong ShiftCrc(ulong crc, ulong shiftPoly)
    {
        Vector128<ulong> prod = Pclmulqdq.CarrylessMultiply(
            Vector128.CreateScalar(crc),
            Vector128.CreateScalar(shiftPoly),
            0x00);
        return Sse42.X64.Crc32(0UL, prod.ToScalar() << 1);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static int CsumSize(ushort csumType) => csumType switch
    {
        BtrfsConstants.CsumTypeCrc32c => 4,
        BtrfsConstants.CsumTypeXxHash => 8,
        BtrfsConstants.CsumTypeSha256 => 32,
        BtrfsConstants.CsumTypeBlake2 => 32,
        _ => throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported csum type {csumType}"),
    };

    public static string CsumTypeName(ushort csumType) => csumType switch
    {
        BtrfsConstants.CsumTypeCrc32c => "crc32c",
        BtrfsConstants.CsumTypeXxHash => "xxhash64",
        BtrfsConstants.CsumTypeSha256 => "sha256",
        BtrfsConstants.CsumTypeBlake2 => "blake2b",
        _ => $"unknown({csumType})",
    };

    /// <summary>
    /// Scalar reference Castagnoli CRC32C (used as fallback and test oracle).
    /// </summary>
    internal static uint Crc32cUpdateRawScalar(uint crc, ReadOnlySpan<byte> data)
    {
        uint[] tab = Crc32cTable;
        for (int i = 0; i < data.Length; i++)
            crc = tab[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
        return crc;
    }

    /// <summary>
    /// Dispatches Castagnoli CRC32C update through the compile-time selected zero-overhead IBtrfsHashBackend.
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static uint Crc32cUpdateRaw(uint crc, ReadOnlySpan<byte> data) =>
        ActiveHashBackend.Crc32cUpdateRaw(crc, data);

    /// <summary>
    /// Built-in hardware-accelerated Castagnoli CRC32C update using 3-way parallel SSE4.2 + PCLMULQDQ lanes
    /// on x86-64 (~6.7 GB/s), ARMv8 hardware CRC32C instructions on ARM64, and a safe scalar fallback.
    /// </summary>
    internal static uint Crc32cUpdateRawBuiltin(uint crc, ReadOnlySpan<byte> data)
    {
        int len = data.Length;
        if (len == 0)
            return crc;

        if (Sse42.X64.IsSupported)
        {
            ref byte src = ref MemoryMarshal.GetReference(data);
            nuint pos = 0;
            ulong c0 = crc;

            if (Pclmulqdq.IsSupported)
            {
                // 3-way x 1024-byte stride = 3072 bytes per iteration
                while ((nuint)len - pos >= 3072)
                {
                    ulong c1 = 0;
                    ulong c2 = 0;
                    ref byte p0 = ref Unsafe.Add(ref src, pos);
                    ref byte p1 = ref Unsafe.Add(ref p0, 1024);
                    ref byte p2 = ref Unsafe.Add(ref p0, 2048);

                    for (nuint j = 0; j < 1024; j += 32)
                    {
                        c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p0, j)));
                        c1 = Sse42.X64.Crc32(c1, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p1, j)));
                        c2 = Sse42.X64.Crc32(c2, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p2, j)));

                        c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p0, j + 8)));
                        c1 = Sse42.X64.Crc32(c1, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p1, j + 8)));
                        c2 = Sse42.X64.Crc32(c2, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p2, j + 8)));

                        c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p0, j + 16)));
                        c1 = Sse42.X64.Crc32(c1, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p1, j + 16)));
                        c2 = Sse42.X64.Crc32(c2, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p2, j + 16)));

                        c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p0, j + 24)));
                        c1 = Sse42.X64.Crc32(c1, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p1, j + 24)));
                        c2 = Sse42.X64.Crc32(c2, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p2, j + 24)));
                    }

                    c0 = ShiftCrc(c0, K2048) ^ ShiftCrc(c1, K1024) ^ c2;
                    pos += 3072;
                }

                // 3-way x 256-byte stride = 768 bytes (handles remainder of 4096B = 3072 + 768 + 256)
                while ((nuint)len - pos >= 768)
                {
                    ulong c1 = 0;
                    ulong c2 = 0;
                    ref byte p0 = ref Unsafe.Add(ref src, pos);
                    ref byte p1 = ref Unsafe.Add(ref p0, 256);
                    ref byte p2 = ref Unsafe.Add(ref p0, 512);

                    for (nuint j = 0; j < 256; j += 16)
                    {
                        c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p0, j)));
                        c1 = Sse42.X64.Crc32(c1, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p1, j)));
                        c2 = Sse42.X64.Crc32(c2, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p2, j)));

                        c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p0, j + 8)));
                        c1 = Sse42.X64.Crc32(c1, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p1, j + 8)));
                        c2 = Sse42.X64.Crc32(c2, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref p2, j + 8)));
                    }

                    c0 = ShiftCrc(c0, K512) ^ ShiftCrc(c1, K256) ^ c2;
                    pos += 768;
                }
            }

            while ((nuint)len - pos >= 32)
            {
                c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos)));
                c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos + 8)));
                c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos + 16)));
                c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos + 24)));
                pos += 32;
            }
            while ((nuint)len - pos >= 8)
            {
                c0 = Sse42.X64.Crc32(c0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos)));
                pos += 8;
            }

            uint c32 = (uint)c0;
            if ((nuint)len - pos >= 4)
            {
                c32 = Sse42.Crc32(c32, Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref src, pos)));
                pos += 4;
            }
            while (pos < (nuint)len)
            {
                c32 = Sse42.Crc32(c32, Unsafe.Add(ref src, pos));
                pos++;
            }
            return c32;
        }

        if (Sse42.IsSupported)
        {
            int i = 0;
            while (i + 4 <= len)
            {
                crc = Sse42.Crc32(crc, BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(i, 4)));
                i += 4;
            }
            while (i < len)
                crc = Sse42.Crc32(crc, data[i++]);
            return crc;
        }

        if (ArmCrc32.Arm64.IsSupported)
        {
            ref byte src = ref MemoryMarshal.GetReference(data);
            nuint pos = 0;
            uint c = crc;

            while ((nuint)len - pos >= 32)
            {
                c = ArmCrc32.Arm64.ComputeCrc32C(c, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos)));
                c = ArmCrc32.Arm64.ComputeCrc32C(c, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos + 8)));
                c = ArmCrc32.Arm64.ComputeCrc32C(c, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos + 16)));
                c = ArmCrc32.Arm64.ComputeCrc32C(c, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos + 24)));
                pos += 32;
            }
            while ((nuint)len - pos >= 8)
            {
                c = ArmCrc32.Arm64.ComputeCrc32C(c, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos)));
                pos += 8;
            }
            if ((nuint)len - pos >= 4)
            {
                c = ArmCrc32.ComputeCrc32C(c, Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref src, pos)));
                pos += 4;
            }
            if ((nuint)len - pos >= 2)
            {
                c = ArmCrc32.ComputeCrc32C(c, Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref src, pos)));
                pos += 2;
            }
            if (pos < (nuint)len)
                c = ArmCrc32.ComputeCrc32C(c, Unsafe.Add(ref src, pos));
            return c;
        }

        if (ArmCrc32.IsSupported)
        {
            ref byte src = ref MemoryMarshal.GetReference(data);
            nuint pos = 0;
            uint c = crc;
            while ((nuint)len - pos >= 4)
            {
                c = ArmCrc32.ComputeCrc32C(c, Unsafe.ReadUnaligned<uint>(ref Unsafe.Add(ref src, pos)));
                pos += 4;
            }
            if ((nuint)len - pos >= 2)
            {
                c = ArmCrc32.ComputeCrc32C(c, Unsafe.ReadUnaligned<ushort>(ref Unsafe.Add(ref src, pos)));
                pos += 2;
            }
            if (pos < (nuint)len)
                c = ArmCrc32.ComputeCrc32C(c, Unsafe.Add(ref src, pos));
            return c;
        }

        return Crc32cUpdateRawScalar(crc, data);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static uint Crc32c(ReadOnlySpan<byte> data) => ~Crc32cUpdateRaw(0xFFFFFFFFu, data);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static ulong NameHash(ReadOnlySpan<byte> name) => Crc32cUpdateRaw(0xFFFFFFFEu, name);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static ulong ExtRefHash(ulong parentObjectId, ReadOnlySpan<byte> name)
    {
        Span<byte> pBuf = stackalloc byte[8];
        BinaryPrimitives.WriteUInt64LittleEndian(pBuf, parentObjectId);
        uint crc = Crc32cUpdateRaw(0xFFFFFFFEu, pBuf);
        return Crc32cUpdateRaw(crc, name);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static ulong ExtentDataRefHash(ulong root, ulong objectId, ulong offset)
    {
        // Linux fs/btrfs/extent-tree.c hash_extent_data_ref:
        // high_crc = crc32c(~0, le64(root)), low_crc = crc32c(crc32c(~0, le64(owner)), le64(offset)),
        // return ((u64)high_crc << 31) ^ (u64)low_crc.
        Span<byte> buf = stackalloc byte[24];
        BinaryPrimitives.WriteUInt64LittleEndian(buf[0..8], root);
        BinaryPrimitives.WriteUInt64LittleEndian(buf[8..16], objectId);
        BinaryPrimitives.WriteUInt64LittleEndian(buf[16..24], offset);
        uint highCrc = Crc32cUpdateRaw(0xFFFFFFFFu, buf[0..8]);
        uint lowCrc = Crc32cUpdateRaw(0xFFFFFFFFu, buf[8..24]);
        return ((ulong)highCrc << 31) ^ (ulong)lowCrc;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static int ComputeCsum(ushort csumType, ReadOnlySpan<byte> data, Span<byte> dest32)
    {
        if (dest32.Length < 32)
            throw new ArgumentException("Destination buffer must be at least 32 bytes.", nameof(dest32));
        dest32[..32].Clear();

        switch (csumType)
        {
            case BtrfsConstants.CsumTypeCrc32c:
                BinaryPrimitives.WriteUInt32LittleEndian(dest32[..4], Crc32c(data));
                return 4;
            case BtrfsConstants.CsumTypeXxHash:
                BinaryPrimitives.WriteUInt64LittleEndian(dest32[..8], XxHash64(data));
                return 8;
            case BtrfsConstants.CsumTypeSha256:
                ActiveHashBackend.Sha256(data, dest32[..32]);
                return 32;
            case BtrfsConstants.CsumTypeBlake2:
                Blake2b256(data, dest32[..32]);
                return 32;
            default:
                throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported csum type {csumType}");
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Sha256(ReadOnlySpan<byte> data, Span<byte> dest32) =>
        ActiveHashBackend.Sha256(data, dest32);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Sha256Batch4K(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN) =>
        ActiveHashBackend.Sha256Batch4K(blocks, blockCount, dest32xN);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Blake2b256Batch4K(ReadOnlySpan<byte> blocks, int blockCount, Span<byte> dest32xN)
    {
        int done = SimdBlake2b.HashBatch4KCore(blocks, blockCount, dest32xN);
        for (int i = done; i < blockCount; i++)
            ActiveHashBackend.Blake2b256(blocks.Slice(i * 4096, 4096), dest32xN.Slice(i * 32, 32));
    }

    /// <summary>
    /// Fast sector-by-sector checksum calculation directly into a packed csum buffer.
    /// </summary>
    public static void ComputeSectorCsums(ushort csumType, ReadOnlySpan<byte> data, int sectorSize, Span<byte> dest)
    {
        int numSectors = data.Length / sectorSize;
        switch (csumType)
        {
            case BtrfsConstants.CsumTypeCrc32c:
                for (int i = 0; i < numSectors; i++)
                {
                    uint sum = Crc32c(data.Slice(i * sectorSize, sectorSize));
                    BinaryPrimitives.WriteUInt32LittleEndian(dest.Slice(i * 4, 4), sum);
                }
                break;
            case BtrfsConstants.CsumTypeXxHash:
                for (int i = 0; i < numSectors; i++)
                {
                    ulong sum = XxHash64(data.Slice(i * sectorSize, sectorSize));
                    BinaryPrimitives.WriteUInt64LittleEndian(dest.Slice(i * 8, 8), sum);
                }
                break;
            case BtrfsConstants.CsumTypeSha256:
                if (sectorSize == 4096 && numSectors >= 8)
                {
                    ActiveHashBackend.Sha256Batch4K(data, numSectors, dest);
                }
                else
                {
                    for (int i = 0; i < numSectors; i++)
                        ActiveHashBackend.Sha256(data.Slice(i * sectorSize, sectorSize), dest.Slice(i * 32, 32));
                }
                break;
            case BtrfsConstants.CsumTypeBlake2:
                if (sectorSize == 4096 && numSectors >= 4)
                {
                    Blake2b256Batch4K(data, numSectors, dest);
                }
                else
                {
                    for (int i = 0; i < numSectors; i++)
                        Blake2b256(data.Slice(i * sectorSize, sectorSize), dest.Slice(i * 32, 32));
                }
                break;
            default:
                throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported csum type {csumType}");
        }
    }

    private readonly record struct SegmentCsumTask(byte[] Buffer, int DataOffset, int Length, int DestOffset);

    /// <summary>
    /// Window-level parallel sector checksum computation across multiple contiguous <see cref="DirtySegment"/>s
    /// (e.g., an 8 MiB incompressible window of 8 x 1 MiB segments) using a SINGLE <see cref="Parallel.For"/>
    /// dispatch so all CPU cores stay saturated with minimal fork/join overhead.
    /// </summary>
    internal static void ComputeSectorCsumsSegmentsParallel(
        ushort csumType,
        List<DirtySegment> segments,
        int startIdx,
        int endIdx,
        int sectorSize,
        byte[] dest,
        int destOffset)
    {
        int segCount = endIdx - startIdx;
        if (segCount <= 0)
            return;
        if (segCount == 1)
        {
            var only = segments[startIdx];
            ComputeSectorCsumsParallel(csumType, only.Buffer, 0, only.Length, sectorSize, dest, destOffset);
            return;
        }

        int csumSz = CsumSize(csumType);
        int totalSectors = 0;
        for (int i = startIdx; i < endIdx; i++)
            totalSectors += segments[i].Length / sectorSize;
        if (totalSectors <= 0)
            return;

        int minParallelSectors = (csumType is BtrfsConstants.CsumTypeBlake2 or BtrfsConstants.CsumTypeSha256) ? 64 : 512;
        int maxDop = Math.Min(Environment.ProcessorCount, 16);
        if (maxDop <= 1 || totalSectors < minParallelSectors)
        {
            int curDest = destOffset;
            for (int i = startIdx; i < endIdx; i++)
            {
                var seg = segments[i];
                int secs = seg.Length / sectorSize;
                if (secs > 0)
                {
                    ComputeSectorCsums(csumType, seg.Buffer.AsSpan(0, secs * sectorSize), sectorSize, dest.AsSpan(curDest, secs * csumSz));
                    curDest += secs * csumSz;
                }
            }
            return;
        }

        const int sectorsPerTask = 64;
        int taskCap = 0;
        for (int i = startIdx; i < endIdx; i++)
        {
            int secs = segments[i].Length / sectorSize;
            if (secs > 0)
                taskCap += (secs + sectorsPerTask - 1) / sectorsPerTask;
        }

        var tasks = new SegmentCsumTask[taskCap];
        int taskCount = 0;
        int curDst = destOffset;
        for (int i = startIdx; i < endIdx; i++)
        {
            var seg = segments[i];
            int secs = seg.Length / sectorSize;
            for (int s = 0; s < secs; s += sectorsPerTask)
            {
                int cnt = Math.Min(sectorsPerTask, secs - s);
                tasks[taskCount++] = new SegmentCsumTask(seg.Buffer, s * sectorSize, cnt * sectorSize, curDst);
                curDst += cnt * csumSz;
            }
        }

        Parallel.For(0, taskCount, new ParallelOptions { MaxDegreeOfParallelism = maxDop }, t =>
        {
            ref readonly var task = ref tasks[t];
            int cnt = task.Length / sectorSize;
            ComputeSectorCsums(
                csumType,
                task.Buffer.AsSpan(task.DataOffset, task.Length),
                sectorSize,
                dest.AsSpan(task.DestOffset, cnt * csumSz));
        });
    }

    /// <summary>
    /// Multi-core parallel sector checksum calculation for large contiguous buffers.
    /// Falls back to inline single-threaded execution for small inputs to avoid dispatch overhead.
    /// </summary>
    public static void ComputeSectorCsumsParallel(
        ushort csumType,
        byte[] data,
        int dataOffset,
        int dataLength,
        int sectorSize,
        byte[] dest,
        int destOffset)
    {
        int numSectors = dataLength / sectorSize;
        if (numSectors <= 0)
            return;

        int csumSz = CsumSize(csumType);
        int minParallelSectors = (csumType is BtrfsConstants.CsumTypeBlake2 or BtrfsConstants.CsumTypeSha256) ? 64 : 512;
        int maxDop = Math.Min(Environment.ProcessorCount, 16);
        if (maxDop <= 1 || numSectors < minParallelSectors)
        {
            ComputeSectorCsums(csumType, data.AsSpan(dataOffset, numSectors * sectorSize), sectorSize, dest.AsSpan(destOffset, numSectors * csumSz));
            return;
        }

        const int sectorsPerTask = 64;
        int numTasks = (numSectors + sectorsPerTask - 1) / sectorsPerTask;
        Parallel.For(0, numTasks, new ParallelOptions { MaxDegreeOfParallelism = maxDop }, t =>
        {
            int startSec = t * sectorsPerTask;
            int count = Math.Min(sectorsPerTask, numSectors - startSec);
            ComputeSectorCsums(
                csumType,
                data.AsSpan(dataOffset + startSec * sectorSize, count * sectorSize),
                sectorSize,
                dest.AsSpan(destOffset + startSec * csumSz, count * csumSz));
        });
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void VerifyCsum(ushort csumType, ReadOnlySpan<byte> data, ReadOnlySpan<byte> expected, string? context = null)
    {
        if (csumType == BtrfsConstants.CsumTypeCrc32c)
        {
            if (expected.Length < 4)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: expected csum slice too short ({expected.Length} < 4)");
            uint got32 = Crc32c(data);
            uint want32 = BinaryPrimitives.ReadUInt32LittleEndian(expected);
            if (got32 != want32)
                ThrowMismatch(csumType, got32, want32, context);
            return;
        }
        if (csumType == BtrfsConstants.CsumTypeXxHash)
        {
            if (expected.Length < 8)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: expected csum slice too short ({expected.Length} < 8)");
            ulong got64 = XxHash64(data);
            ulong want64 = BinaryPrimitives.ReadUInt64LittleEndian(expected);
            if (got64 != want64)
                ThrowMismatch64(csumType, got64, want64, context);
            return;
        }

        Span<byte> got = stackalloc byte[32];
        int sz = ComputeCsum(csumType, data, got);
        if (expected.Length < sz)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: expected csum slice too short ({expected.Length} < {sz})");
        if (!got[..sz].SequenceEqual(expected[..sz]))
            ThrowMismatchBytes(csumType, got[..sz], expected[..sz], context);
    }

    /// <summary>
    /// Exception-free, zero-allocation sector checksum verifier for hot read and offline check paths.
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static bool TryVerifySectorCsum(ushort csumType, ReadOnlySpan<byte> data, ReadOnlySpan<byte> expected)
    {
        if (csumType == BtrfsConstants.CsumTypeCrc32c)
            return expected.Length >= 4 && Crc32c(data) == BinaryPrimitives.ReadUInt32LittleEndian(expected);
        if (csumType == BtrfsConstants.CsumTypeXxHash)
            return expected.Length >= 8 && XxHash64(data) == BinaryPrimitives.ReadUInt64LittleEndian(expected);

        Span<byte> got = stackalloc byte[32];
        int sz = ComputeCsum(csumType, data, got);
        return expected.Length >= sz && got[..sz].SequenceEqual(expected[..sz]);
    }

    /// <summary>
    /// Verifies a contiguous sector range against packed expected checksums and returns the lowest failing
    /// sector index (or -1 when all sectors match). Uses multi-core <see cref="Parallel.For"/> for large
    /// cryptographic-checksum extents while keeping zero-copy <see cref="ReadOnlySpan{T}"/> compatibility
    /// (including native WinFsp buffers) and deterministic first-bad reporting.
    /// </summary>
    public static unsafe int VerifySectorsFirstBad(
        ushort csumType,
        ReadOnlySpan<byte> data,
        ReadOnlySpan<byte> expectedCsums,
        int sectorSize,
        int csumSz)
    {
        if (data.Length == 0)
            return -1;
        if (sectorSize <= 0)
            throw new ArgumentOutOfRangeException(nameof(sectorSize));
        if (csumSz <= 0)
            throw new ArgumentOutOfRangeException(nameof(csumSz));
        long numSectorsLong = ((long)data.Length + sectorSize - 1) / sectorSize;
        if ((long)expectedCsums.Length < numSectorsLong * csumSz)
            return 0;
        int numSectors = checked((int)numSectorsLong);

        int minParallelSectors = (csumType is BtrfsConstants.CsumTypeBlake2 or BtrfsConstants.CsumTypeSha256) ? 64 : 512;
        int maxDop = Math.Min(Environment.ProcessorCount, 16);
        if (maxDop <= 1 || numSectors < minParallelSectors)
            return VerifySectorRangeFirstBad(csumType, data, expectedCsums, 0, numSectors, sectorSize, csumSz);

        const int sectorsPerTask = 64;
        int numTasks = (numSectors + sectorsPerTask - 1) / sectorsPerTask;
        int dataLen = data.Length;
        int expLen = expectedCsums.Length;
        int firstBad = int.MaxValue;

        fixed (byte* pData = data)
        fixed (byte* pExp = expectedCsums)
        {
            nint dataPtr = (nint)pData;
            nint expPtr = (nint)pExp;
            Parallel.For(0, numTasks, new ParallelOptions { MaxDegreeOfParallelism = maxDop }, t =>
            {
                int startSec = t * sectorsPerTask;
                if (startSec >= Volatile.Read(ref firstBad))
                    return;
                int count = Math.Min(sectorsPerTask, numSectors - startSec);
                var dataSpan = new ReadOnlySpan<byte>((byte*)dataPtr, dataLen);
                var expSpan = new ReadOnlySpan<byte>((byte*)expPtr, expLen);
                int bad = VerifySectorRangeFirstBad(csumType, dataSpan, expSpan, startSec, count, sectorSize, csumSz);
                if (bad >= 0)
                {
                    int cur;
                    do
                    {
                        cur = Volatile.Read(ref firstBad);
                        if (bad >= cur) break;
                    }
                    while (Interlocked.CompareExchange(ref firstBad, bad, cur) != cur);
                }
            });
        }

        return firstBad == int.MaxValue ? -1 : firstBad;
    }

    internal static int VerifySectorRangeFirstBad(
        ushort csumType,
        ReadOnlySpan<byte> data,
        ReadOnlySpan<byte> expectedCsums,
        int startSec,
        int count,
        int sectorSize,
        int csumSz)
    {
        int endSec = startSec + count;
        int s = startSec;

        if (sectorSize == 4096 && csumSz == 32 && csumType is BtrfsConstants.CsumTypeBlake2 or BtrfsConstants.CsumTypeSha256)
        {
            int fullEndSec = Math.Min(endSec, data.Length / 4096);
            int minBatch = csumType == BtrfsConstants.CsumTypeBlake2 ? 4 : 8;
            if (fullEndSec - s >= minBatch)
            {
                Span<byte> batchOut = stackalloc byte[16 * 32];
                while (s + minBatch <= fullEndSec)
                {
                    int batchCount = Math.Min(16, fullEndSec - s);
                    Span<byte> outSlice = batchOut[..(batchCount * 32)];
                    if (csumType == BtrfsConstants.CsumTypeBlake2)
                        Blake2b256Batch4K(data.Slice(s * 4096, batchCount * 4096), batchCount, outSlice);
                    else
                        ActiveHashBackend.Sha256Batch4K(data.Slice(s * 4096, batchCount * 4096), batchCount, outSlice);

                    ReadOnlySpan<byte> expBatch = expectedCsums.Slice(s * 32, batchCount * 32);
                    if (!outSlice.SequenceEqual(expBatch))
                    {
                        for (int k = 0; k < batchCount; k++)
                        {
                            if (!outSlice.Slice(k * 32, 32).SequenceEqual(expBatch.Slice(k * 32, 32)))
                                return s + k;
                        }
                    }
                    s += batchCount;
                }
            }
        }

        for (; s < endSec; s++)
        {
            int off = s * sectorSize;
            int secLen = Math.Min(sectorSize, data.Length - off);
            if (!TryVerifySectorCsum(csumType, data.Slice(off, secLen), expectedCsums.Slice(s * csumSz, csumSz)))
                return s;
        }
        return -1;
    }

    /// <summary>
    /// Zero-allocation sector checksum verifier (defers hex formatting to the cold mismatch throw path).
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void VerifySectorCsum(ushort csumType, ReadOnlySpan<byte> data, ReadOnlySpan<byte> expected, ulong logicalAddr)
    {
        if (csumType == BtrfsConstants.CsumTypeCrc32c)
        {
            if (expected.Length < 4)
                ThrowShortExpected(expected.Length, 4);
            uint got32 = Crc32c(data);
            uint want32 = BinaryPrimitives.ReadUInt32LittleEndian(expected);
            if (got32 != want32)
                ThrowMismatch(csumType, got32, want32, $"data sector 0x{logicalAddr:x}");
            return;
        }
        if (csumType == BtrfsConstants.CsumTypeXxHash)
        {
            if (expected.Length < 8)
                ThrowShortExpected(expected.Length, 8);
            ulong got64 = XxHash64(data);
            ulong want64 = BinaryPrimitives.ReadUInt64LittleEndian(expected);
            if (got64 != want64)
                ThrowMismatch64(csumType, got64, want64, $"data sector 0x{logicalAddr:x}");
            return;
        }

        Span<byte> got = stackalloc byte[32];
        int sz = ComputeCsum(csumType, data, got);
        if (expected.Length < sz)
            ThrowShortExpected(expected.Length, sz);
        if (!got[..sz].SequenceEqual(expected[..sz]))
            ThrowMismatchBytes(csumType, got[..sz], expected[..sz], $"data sector 0x{logicalAddr:x}");
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void ThrowShortExpected(int len, int need) =>
        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: expected csum slice too short ({len} < {need})");

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void ThrowMismatchBytes(ushort csumType, ReadOnlySpan<byte> got, ReadOnlySpan<byte> want, string? context)
    {
        string prefix = string.IsNullOrEmpty(context) ? "" : $"{context}: ";
        throw new BtrfsException(
            BtrfsErrorKind.CorruptData,
            $"btrfs: {prefix}{CsumTypeName(csumType)} checksum mismatch: got {Convert.ToHexStringLower(got)} want {Convert.ToHexStringLower(want)}");
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void ThrowMismatch(ushort csumType, uint got, uint want, string? context)
    {
        string prefix = string.IsNullOrEmpty(context) ? "" : $"{context}: ";
        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: {prefix}{CsumTypeName(csumType)} checksum mismatch: got 0x{got:x8} want 0x{want:x8}");
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static void ThrowMismatch64(ushort csumType, ulong got, ulong want, string? context)
    {
        string prefix = string.IsNullOrEmpty(context) ? "" : $"{context}: ";
        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: {prefix}{CsumTypeName(csumType)} checksum mismatch: got 0x{got:x16} want 0x{want:x16}");
    }

    /// <summary>
    /// Dispatches XXHash64 through the compile-time selected zero-overhead IBtrfsHashBackend.
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static ulong XxHash64(ReadOnlySpan<byte> data, ulong seed = 0) =>
        ActiveHashBackend.XxHash64(data, seed);

    /// <summary>
    /// Scalar zero-bounds-check XXHash64 (seed = 0).
    /// </summary>
    internal static ulong XxHash64Scalar(ReadOnlySpan<byte> data, ulong seed = 0)
    {
        const ulong p1 = 11400714785074694791UL;
        const ulong p2 = 14029467366897019727UL;
        const ulong p3 = 1609587929392839161UL;
        const ulong p4 = 9650029242287828579UL;
        const ulong p5 = 2870177450012600261UL;

        int len = data.Length;
        ref byte src = ref MemoryMarshal.GetReference(data);
        nuint pos = 0;
        ulong h64;

        if (len >= 32)
        {
            ulong v1 = unchecked(seed + p1 + p2);
            ulong v2 = unchecked(seed + p2);
            ulong v3 = seed;
            ulong v4 = unchecked(seed - p1);

            nuint limit = (nuint)(len - 32);
            while (pos <= limit)
            {
                v1 = XxhRound(v1, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos)));
                v2 = XxhRound(v2, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos + 8)));
                v3 = XxhRound(v3, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos + 16)));
                v4 = XxhRound(v4, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos + 24)));
                pos += 32;
            }

            h64 = unchecked(BitOperations.RotateLeft(v1, 1)
                + BitOperations.RotateLeft(v2, 7)
                + BitOperations.RotateLeft(v3, 12)
                + BitOperations.RotateLeft(v4, 18));

            h64 = XxhMergeRound(h64, v1);
            h64 = XxhMergeRound(h64, v2);
            h64 = XxhMergeRound(h64, v3);
            h64 = XxhMergeRound(h64, v4);
        }
        else
        {
            h64 = unchecked(seed + p5);
        }

        h64 = unchecked(h64 + (ulong)len);

        while (pos + 8 <= (nuint)len)
        {
            ulong k1 = XxhRound(0, Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos)));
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

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static ulong XxhRound(ulong acc, ulong input)
        {
            acc = unchecked(acc + input * p2);
            acc = BitOperations.RotateLeft(acc, 31);
            return unchecked(acc * p1);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static ulong XxhMergeRound(ulong acc, ulong val)
        {
            val = XxhRound(0, val);
            acc ^= val;
            return unchecked(acc * p1 + p4);
        }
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
    /// Dispatches RFC 7693 BLAKE2b-256 through the compile-time selected zero-overhead IBtrfsHashBackend.
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static void Blake2b256(ReadOnlySpan<byte> data, Span<byte> dest32) =>
        ActiveHashBackend.Blake2b256(data, dest32);

    /// <summary>
    /// Scalar RFC 7693 BLAKE2b-256 (unkeyed, 32-byte digest).
    /// </summary>
    internal static void Blake2b256Scalar(ReadOnlySpan<byte> data, Span<byte> dest32)
    {
        if (dest32.Length < 32)
            throw new ArgumentException("Destination buffer must be at least 32 bytes.", nameof(dest32));

        Span<ulong> h = stackalloc ulong[8];
        Blake2bIV.CopyTo(h);
        h[0] ^= 0x01010020UL;

        Span<ulong> m = stackalloc ulong[16];
        Span<ulong> v = stackalloc ulong[16];
        Span<byte> lastBlock = stackalloc byte[128];

        ulong t0 = 0;
        ulong t1 = 0;
        int offset = 0;

        while (data.Length - offset > 128)
        {
            t0 += 128;
            if (t0 < 128) t1++;
            LoadWords(data.Slice(offset, 128), m);
            Compress(h, m, v, t0, t1, false);
            offset += 128;
        }

        int rem = data.Length - offset;
        lastBlock.Clear();
        data.Slice(offset, rem).CopyTo(lastBlock);
        t0 += (ulong)rem;
        if (t0 < (ulong)rem) t1++;
        LoadWords(lastBlock, m);
        Compress(h, m, v, t0, t1, true);

        for (int i = 0; i < 4; i++)
            BinaryPrimitives.WriteUInt64LittleEndian(dest32.Slice(i * 8, 8), h[i]);

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static void LoadWords(ReadOnlySpan<byte> block, Span<ulong> words)
        {
            ref byte src = ref MemoryMarshal.GetReference(block);
            for (int i = 0; i < 16; i++)
                words[i] = Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, i * 8));
        }

        static void Compress(Span<ulong> state, ReadOnlySpan<ulong> msg, Span<ulong> work, ulong ctr0, ulong ctr1, bool isLast)
        {
            for (int i = 0; i < 8; i++)
            {
                work[i] = state[i];
                work[i + 8] = Blake2bIV[i];
            }
            work[12] ^= ctr0;
            work[13] ^= ctr1;
            if (isLast)
                work[14] = ~work[14];

            ReadOnlySpan<byte> sigma = Blake2bSigma;
            for (int round = 0; round < 12; round++)
            {
                int s = (round % 10) * 16;
                G(work, 0, 4, 8, 12, msg[sigma[s + 0]], msg[sigma[s + 1]]);
                G(work, 1, 5, 9, 13, msg[sigma[s + 2]], msg[sigma[s + 3]]);
                G(work, 2, 6, 10, 14, msg[sigma[s + 4]], msg[sigma[s + 5]]);
                G(work, 3, 7, 11, 15, msg[sigma[s + 6]], msg[sigma[s + 7]]);
                G(work, 0, 5, 10, 15, msg[sigma[s + 8]], msg[sigma[s + 9]]);
                G(work, 1, 6, 11, 12, msg[sigma[s + 10]], msg[sigma[s + 11]]);
                G(work, 2, 7, 8, 13, msg[sigma[s + 12]], msg[sigma[s + 13]]);
                G(work, 3, 4, 9, 14, msg[sigma[s + 14]], msg[sigma[s + 15]]);
            }

            for (int i = 0; i < 8; i++)
                state[i] ^= work[i] ^ work[i + 8];
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        static void G(Span<ulong> w, int a, int b, int c, int d, ulong x, ulong y)
        {
            w[a] = unchecked(w[a] + w[b] + x);
            w[d] = BitOperations.RotateRight(w[d] ^ w[a], 32);
            w[c] = unchecked(w[c] + w[d]);
            w[b] = BitOperations.RotateRight(w[b] ^ w[c], 24);
            w[a] = unchecked(w[a] + w[b] + y);
            w[d] = BitOperations.RotateRight(w[d] ^ w[a], 16);
            w[c] = unchecked(w[c] + w[d]);
            w[b] = BitOperations.RotateRight(w[b] ^ w[c], 63);
        }
    }
}
