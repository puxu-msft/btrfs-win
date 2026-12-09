using System.Buffers.Binary;
using System.Runtime.InteropServices;
using BtrfsWin.Core.Btrfs;
using Microsoft.Win32.SafeHandles;

namespace BtrfsWin.Core.BlockDev;

/// <summary>
/// Options controlling VHDX container behavior when opened by <see cref="VhdxBlockDevice"/>.
/// Spec capabilities with zero hot-path overhead (strict validation, first-write GUID rotation,
/// dirty log replay, differencing chains, sparse discard) are always enabled.
/// Write-amplifying metadata log journaling is opt-in (default: false).
/// </summary>
public sealed class VhdxOpenOptions
{
    public static VhdxOpenOptions Default { get; } = new();

    /// <summary>
    /// When true, journals BAT and sector-bitmap updates into the [MS-VHDX] circular log region
    /// with flush barriers before applying them in place. Disabled by default for maximum throughput.
    /// </summary>
    public bool EnableWriteLog { get; init; }
}

public readonly record struct VhdxCompactReport(
    long OldFileBytes,
    long NewFileBytes,
    long BytesReclaimed,
    int ZeroBlocksFreed,
    int BlocksRelocated,
    bool WasSparse = false,
    bool SparseCleared = false,
    bool StillSparse = false);

internal sealed class VhdxHeaderState
{
    public int ActiveSlot { get; set; } // 0 = 0x10000, 1 = 0x20000
    public ulong SequenceNumber { get; set; }
    public byte[] FileWriteGuid { get; set; } = new byte[16];
    public byte[] DataWriteGuid { get; set; } = new byte[16];
    public byte[] LogGuid { get; set; } = new byte[16];
    public ushort LogVersion { get; set; }
    public ushort Version { get; set; } = 1;
    public uint LogLength { get; set; }
    public ulong LogOffset { get; set; }
}

internal readonly record struct VhdxLogReplayOverlay(
    Dictionary<long, byte[]> Sectors,
    long EffectiveFileLength,
    int EntriesReplayed,
    int DataDescriptorsApplied,
    int ZeroDescriptorsApplied);

/// <summary>
/// Implements [MS-VHDX] §2.2.5 and §4.3 circular metadata log parsing, validation, replay (RO overlay &amp; RW apply),
/// and opt-in metadata log journaling for BAT/Sector-Bitmap updates.
/// </summary>
internal static class VhdxLog
{
    public const int LogSectorSize = 4096;
    public const int LogEntryHeaderSize = 64;
    public const int LogDescriptorSize = 32;
    public const int MaxDescriptorsInFirstSector = (LogSectorSize - LogEntryHeaderSize) / LogDescriptorSize; // 126
    public const int MaxDescriptorsPerExtraSector = LogSectorSize / LogDescriptorSize; // 128
    public const long OneMiB = 1024L * 1024L;

    private static ReadOnlySpan<byte> EntrySig => "loge"u8;
    private static ReadOnlySpan<byte> DataDescSig => "desc"u8;
    private static ReadOnlySpan<byte> ZeroDescSig => "zero"u8;
    private static ReadOnlySpan<byte> DataSectorSig => "data"u8;

    private static readonly byte[] ZeroSector = new byte[LogSectorSize];

    private sealed class ParsedDescriptor
    {
        public bool IsZero { get; init; }
        public ulong FileOffset { get; init; }
        public ulong ZeroLength { get; init; }
        public byte[]? SectorData4K { get; init; }
    }

    private sealed class ParsedLogEntry
    {
        public uint StartOffset { get; init; }
        public uint EntryLength { get; init; }
        public uint Tail { get; init; }
        public ulong SequenceNumber { get; init; }
        public ulong FlushedFileOffset { get; init; }
        public ulong LastFileOffset { get; init; }
        public required List<ParsedDescriptor> Descriptors { get; init; }
    }

    /// <summary>
    /// Scans and validates the circular log region per [MS-VHDX] §4.3.1 without mutating disk, returning the
    /// complete read-only sector overlay so callers can validate resulting Region/Metadata/BAT layouts BEFORE
    /// applying any RW replay writes (vhdx-open-validation).
    /// </summary>
    public static VhdxLogReplayOverlay BuildOverlay(
        SafeFileHandle handle,
        VhdxHeaderState header,
        long currentFileLength)
    {
        if (header.LogVersion != 0)
            throw new IOException($"vhdx: unsupported log version {header.LogVersion} with non-zero LogGuid");
        if (header.LogLength < OneMiB || (header.LogLength % (uint)OneMiB) != 0 || header.LogLength > 256u * (uint)OneMiB)
            throw new IOException($"vhdx: invalid log length 0x{header.LogLength:x}");
        if (header.LogOffset < (ulong)OneMiB || (header.LogOffset % (ulong)OneMiB) != 0)
            throw new IOException($"vhdx: invalid log offset 0x{header.LogOffset:x}");
        if (header.LogOffset > (ulong)currentFileLength || header.LogLength > (ulong)currentFileLength - header.LogOffset)
            throw new IOException($"vhdx: log region [0x{header.LogOffset:x}, +0x{header.LogLength:x}) exceeds file length {currentFileLength}");

        uint logLen = header.LogLength;
        byte[] logBuf = new byte[checked((int)logLen)];
        ReadExactRaw(handle, logBuf, (long)header.LogOffset);

        var activeSeq = FindActiveSequence(logBuf, logLen, header.LogGuid);
        if (activeSeq is null || activeSeq.Count == 0)
            throw new IOException("vhdx: non-zero LogGuid but no valid log sequence found (corrupt log)");

        var headEntry = activeSeq[^1];
        if ((ulong)currentFileLength < headEntry.FlushedFileOffset)
        {
            throw new IOException(
                $"vhdx: file truncated below log FlushedFileOffset (file={currentFileLength}, flushed={headEntry.FlushedFileOffset})");
        }

        long effectiveLen = Math.Max(currentFileLength, checked((long)headEntry.LastFileOffset));
        int dataCount = 0;
        int zeroCount = 0;

        var overlay = new Dictionary<long, byte[]>();
        foreach (var entry in activeSeq)
        {
            foreach (var desc in entry.Descriptors)
            {
                if (desc.IsZero)
                {
                    zeroCount++;
                    if (desc.ZeroLength > (ulong)long.MaxValue || desc.FileOffset > (ulong)long.MaxValue - desc.ZeroLength)
                        throw new IOException("vhdx: zero descriptor offset+length overflow");
                    ulong end = desc.FileOffset + desc.ZeroLength;
                    if ((long)end > effectiveLen)
                        effectiveLen = (long)end;
                    for (ulong off = desc.FileOffset; off < end; off += LogSectorSize)
                        overlay[(long)off] = ZeroSector;
                }
                else
                {
                    dataCount++;
                    if (desc.FileOffset > (ulong)long.MaxValue - LogSectorSize)
                        throw new IOException("vhdx: data descriptor offset overflow");
                    long off = (long)desc.FileOffset;
                    if (off + LogSectorSize > effectiveLen)
                        effectiveLen = off + LogSectorSize;
                    overlay[off] = desc.SectorData4K!;
                }
            }
        }
        return new VhdxLogReplayOverlay(overlay, effectiveLen, activeSeq.Count, dataCount, zeroCount);
    }

    /// <summary>
    /// Applies a pre-validated log replay overlay to disk in RW mode per [MS-VHDX] §4.3.2:
    /// 1. Rotates FileWriteGuid (while keeping LogGuid non-zero) and flushes both headers (vhdx-replay-guid);
    /// 2. Writes all replayed sectors and flushes;
    /// 3. Clears LogGuid and flushes both headers.
    /// </summary>
    public static void ApplyOverlayAndClearLog(
        SafeFileHandle handle,
        VhdxHeaderState header,
        VhdxLogReplayOverlay overlay,
        long currentFileLength,
        Action<SafeFileHandle, VhdxHeaderState> persistHeaders)
    {
        // Step 1: Per [MS-VHDX] §4.3.2, rotate FileWriteGuid BEFORE modifying file contents while keeping LogGuid non-zero!
        System.Security.Cryptography.RandomNumberGenerator.Fill(header.FileWriteGuid);
        persistHeaders(handle, header);
        RandomAccess.FlushToDisk(handle);

        // Step 2: Expand file if required and write all overlay sectors in ascending offset order + flush barrier.
        if (overlay.EffectiveFileLength > currentFileLength)
            RandomAccess.SetLength(handle, overlay.EffectiveFileLength);

        var sortedOffsets = overlay.Sectors.Keys.ToArray();
        Array.Sort(sortedOffsets);
        foreach (long off in sortedOffsets)
            RandomAccess.Write(handle, overlay.Sectors[off], off);

        RandomAccess.FlushToDisk(handle);

        // Step 3: Clear LogGuid and persist both headers + flush barrier.
        Array.Clear(header.LogGuid);
        persistHeaders(handle, header);
        RandomAccess.FlushToDisk(handle);
    }

    public static VhdxLogReplayOverlay Replay(
        SafeFileHandle handle,
        VhdxHeaderState header,
        long currentFileLength,
        bool readOnly,
        Action<SafeFileHandle, VhdxHeaderState> persistHeaders)
    {
        var overlay = BuildOverlay(handle, header, currentFileLength);
        if (readOnly)
            return overlay;
        ApplyOverlayAndClearLog(handle, header, overlay, currentFileLength, persistHeaders);
        return new VhdxLogReplayOverlay(new Dictionary<long, byte[]>(), overlay.EffectiveFileLength, overlay.EntriesReplayed, overlay.DataDescriptorsApplied, overlay.ZeroDescriptorsApplied);
    }

    private static List<ParsedLogEntry>? FindActiveSequence(byte[] logBuf, uint logLen, ReadOnlySpan<byte> expectedLogGuid)
    {
        List<ParsedLogEntry>? candidate = null;
        ulong candidateSeq = 0;

        uint currentTail = 0;
        uint oldTail = 0;

        while (true)
        {
            var curSeq = new List<ParsedLogEntry>();
            uint head = currentTail;
            ulong lastSeq = 0;
            uint consumed = 0;

            while (consumed < logLen &&
                   TryParseLogEntry(logBuf, logLen, head, expectedLogGuid, out var entry) &&
                   entry is not null)
            {
                if (curSeq.Count > 0 && entry.SequenceNumber != lastSeq + 1)
                    break;
                if (consumed + entry.EntryLength > logLen)
                    break;

                curSeq.Add(entry);
                lastSeq = entry.SequenceNumber;
                consumed += entry.EntryLength;
                head = (head + entry.EntryLength) % logLen;
            }

            bool seqValid = false;
            if (curSeq.Count > 0)
            {
                uint requiredTail = curSeq[^1].Tail;
                int tailIdx = -1;
                for (int i = 0; i < curSeq.Count; i++)
                {
                    if (curSeq[i].StartOffset == requiredTail)
                    {
                        tailIdx = i;
                        break;
                    }
                }

                if (tailIdx >= 0)
                {
                    seqValid = true;
                    if (lastSeq > candidateSeq)
                    {
                        candidateSeq = lastSeq;
                        candidate = tailIdx == 0 ? curSeq : curSeq.GetRange(tailIdx, curSeq.Count - tailIdx);
                    }
                }
            }

            oldTail = currentTail;
            if (!seqValid)
            {
                currentTail = (currentTail + LogSectorSize) % logLen;
            }
            else
            {
                currentTail = head;
            }

            // Stop once the scan wraps around past the end of the circular log buffer.
            if (currentTail <= oldTail)
                break;
        }

        return candidate;
    }

    private static bool TryParseLogEntry(
        byte[] logBuf,
        uint logLen,
        uint startOffset,
        ReadOnlySpan<byte> expectedLogGuid,
        out ParsedLogEntry? parsed)
    {
        parsed = null;
        if ((startOffset % LogSectorSize) != 0 || startOffset >= logLen)
            return false;

        ReadOnlySpan<byte> sec0 = logBuf.AsSpan((int)startOffset, LogSectorSize);
        if (!sec0[0..4].SequenceEqual(EntrySig))
            return false;

        uint storedCrc = BinaryPrimitives.ReadUInt32LittleEndian(sec0[4..8]);
        uint entryLength = BinaryPrimitives.ReadUInt32LittleEndian(sec0[8..12]);
        uint tail = BinaryPrimitives.ReadUInt32LittleEndian(sec0[12..16]);
        ulong seq = BinaryPrimitives.ReadUInt64LittleEndian(sec0[16..24]);
        uint descCount = BinaryPrimitives.ReadUInt32LittleEndian(sec0[24..28]);
        uint reserved = BinaryPrimitives.ReadUInt32LittleEndian(sec0[28..32]);
        ReadOnlySpan<byte> entryGuid = sec0[32..48];
        ulong flushedFileOff = BinaryPrimitives.ReadUInt64LittleEndian(sec0[48..56]);
        ulong lastFileOff = BinaryPrimitives.ReadUInt64LittleEndian(sec0[56..64]);

        if (entryLength < LogSectorSize || (entryLength % LogSectorSize) != 0 || entryLength > logLen)
            return false;
        if ((tail % LogSectorSize) != 0 || tail >= logLen)
            return false;
        if (seq == 0 || reserved != 0)
            return false;
        if (!entryGuid.SequenceEqual(expectedLogGuid))
            return false;
        if ((flushedFileOff % (ulong)OneMiB) != 0 || (lastFileOff % (ulong)OneMiB) != 0)
            return false;

        // Materialize contiguous entry bytes across potential circular wrap-around.
        byte[] entryBuf = new byte[entryLength];
        uint firstPart = Math.Min(entryLength, logLen - startOffset);
        Buffer.BlockCopy(logBuf, (int)startOffset, entryBuf, 0, (int)firstPart);
        if (firstPart < entryLength)
            Buffer.BlockCopy(logBuf, 0, entryBuf, (int)firstPart, (int)(entryLength - firstPart));

        // Verify CRC32C over entire entry with Checksum [4..8] zeroed.
        BinaryPrimitives.WriteUInt32LittleEndian(entryBuf.AsSpan(4, 4), 0);
        if (Checksums.Crc32c(entryBuf) != storedCrc)
            return false;

        // Compute descriptor sector count.
        uint descSectors = descCount <= MaxDescriptorsInFirstSector
            ? 1u
            : 1u + ((descCount - MaxDescriptorsInFirstSector + MaxDescriptorsPerExtraSector - 1u) / MaxDescriptorsPerExtraSector);

        uint totalSectors = entryLength / LogSectorSize;
        if (descSectors > totalSectors)
            return false;

        var rawDescs = new List<(bool IsZero, ulong FileOffset, ulong ZeroLength, byte[]? Lead8, byte[]? Trail4)>((int)descCount);
        uint dataDescCount = 0;

        for (uint i = 0; i < descCount; i++)
        {
            int off;
            if (i < MaxDescriptorsInFirstSector)
            {
                off = LogEntryHeaderSize + (int)i * LogDescriptorSize;
            }
            else
            {
                uint rem = i - MaxDescriptorsInFirstSector;
                uint secIdx = 1u + rem / MaxDescriptorsPerExtraSector;
                uint slot = rem % MaxDescriptorsPerExtraSector;
                off = (int)secIdx * LogSectorSize + (int)slot * LogDescriptorSize;
            }

            if (off + LogDescriptorSize > entryBuf.Length)
                return false;

            ReadOnlySpan<byte> d = entryBuf.AsSpan(off, LogDescriptorSize);
            if (d[0..4].SequenceEqual(DataDescSig))
            {
                ulong fileOff = BinaryPrimitives.ReadUInt64LittleEndian(d[16..24]);
                ulong dSeq = BinaryPrimitives.ReadUInt64LittleEndian(d[24..32]);
                if ((fileOff % LogSectorSize) != 0 || dSeq != seq)
                    return false;
                rawDescs.Add((false, fileOff, 0, d[8..16].ToArray(), d[4..8].ToArray()));
                dataDescCount++;
            }
            else if (d[0..4].SequenceEqual(ZeroDescSig))
            {
                uint zRes = BinaryPrimitives.ReadUInt32LittleEndian(d[4..8]);
                ulong zeroLen = BinaryPrimitives.ReadUInt64LittleEndian(d[8..16]);
                ulong fileOff = BinaryPrimitives.ReadUInt64LittleEndian(d[16..24]);
                ulong dSeq = BinaryPrimitives.ReadUInt64LittleEndian(d[24..32]);
                if (zRes != 0 || (zeroLen % LogSectorSize) != 0 || (fileOff % LogSectorSize) != 0 || dSeq != seq)
                    return false;
                rawDescs.Add((true, fileOff, zeroLen, null, null));
            }
            else
            {
                return false;
            }
        }

        if (descSectors + dataDescCount != totalSectors)
            return false;

        uint expectedHigh = (uint)(seq >> 32);
        uint expectedLow = (uint)(seq & 0xFFFFFFFFUL);
        var descriptors = new List<ParsedDescriptor>(rawDescs.Count);
        uint dataSecCursor = descSectors;

        foreach (var rd in rawDescs)
        {
            if (rd.IsZero)
            {
                descriptors.Add(new ParsedDescriptor
                {
                    IsZero = true,
                    FileOffset = rd.FileOffset,
                    ZeroLength = rd.ZeroLength,
                });
            }
            else
            {
                ReadOnlySpan<byte> ds = entryBuf.AsSpan((int)(dataSecCursor * LogSectorSize), LogSectorSize);
                if (!ds[0..4].SequenceEqual(DataSectorSig))
                    return false;
                uint seqHigh = BinaryPrimitives.ReadUInt32LittleEndian(ds[4..8]);
                uint seqLow = BinaryPrimitives.ReadUInt32LittleEndian(ds[4092..4096]);
                if (seqHigh != expectedHigh || seqLow != expectedLow)
                    return false;

                byte[] reconstructed = new byte[LogSectorSize];
                rd.Lead8!.CopyTo(reconstructed, 0);
                ds[8..4092].CopyTo(reconstructed.AsSpan(8, 4084));
                rd.Trail4!.CopyTo(reconstructed, 4092);

                descriptors.Add(new ParsedDescriptor
                {
                    IsZero = false,
                    FileOffset = rd.FileOffset,
                    SectorData4K = reconstructed,
                });
                dataSecCursor++;
            }
        }

        parsed = new ParsedLogEntry
        {
            StartOffset = startOffset,
            EntryLength = entryLength,
            Tail = tail,
            SequenceNumber = seq,
            FlushedFileOffset = flushedFileOff,
            LastFileOffset = lastFileOff,
            Descriptors = descriptors,
        };
        return true;
    }

    /// <summary>
    /// Builds a spec-compliant [MS-VHDX] log entry containing one or more 4 KiB sector updates
    /// and/or zero-range descriptors, ready to be written into the circular log buffer.
    /// </summary>
    /// <summary>
    /// Computes the encoded byte length of a single [MS-VHDX] log entry containing the specified update counts.
    /// </summary>
    public static int EntryByteLength(int dataUpdateCount, int zeroUpdateCount = 0)
    {
        int totalDesc = dataUpdateCount + zeroUpdateCount;
        int descSectors = totalDesc <= MaxDescriptorsInFirstSector
            ? 1
            : 1 + ((totalDesc - MaxDescriptorsInFirstSector + MaxDescriptorsPerExtraSector - 1) / MaxDescriptorsPerExtraSector);
        return (descSectors + dataUpdateCount) * LogSectorSize;
    }

    /// <summary>
    /// Computes the maximum number of 4 KiB data sector updates per journaled log entry for a circular log
    /// region of <paramref name="logLength"/> bytes. Caps each entry to at most half of the circular log region
    /// (when possible) so writing batch K never overwrites the previously flushed valid batch K-1 mid-write!
    /// </summary>
    public static int MaxDataUpdatesPerEntry(uint logLength)
    {
        if (logLength < (uint)(LogSectorSize * 2))
            return 0;

        uint budget = logLength >= (uint)(LogSectorSize * 4) ? logLength / 2u : logLength;
        int n = (int)(budget / LogSectorSize) - 1;
        while (n > 0 && (uint)EntryByteLength(n) > budget)
            n--;
        return Math.Max(n, (uint)EntryByteLength(1) <= logLength ? 1 : 0);
    }

    public static byte[] BuildLogEntry(
        uint tailOffset,
        ulong sequenceNumber,
        ReadOnlySpan<byte> logGuid,
        ulong flushedFileOffset,
        ulong lastFileOffset,
        IReadOnlyList<(ulong FileOffset, byte[] Sector4K)> dataUpdates,
        IReadOnlyList<(ulong FileOffset, ulong ZeroLength)>? zeroUpdates = null)
    {
        int zCount = zeroUpdates?.Count ?? 0;
        int totalDesc = dataUpdates.Count + zCount;
        int descSectors = totalDesc <= MaxDescriptorsInFirstSector
            ? 1
            : 1 + ((totalDesc - MaxDescriptorsInFirstSector + MaxDescriptorsPerExtraSector - 1) / MaxDescriptorsPerExtraSector);

        int totalSectors = descSectors + dataUpdates.Count;
        int entryLen = totalSectors * LogSectorSize;
        byte[] buf = new byte[entryLen];

        // Entry Header (64 bytes)
        EntrySig.CopyTo(buf.AsSpan(0, 4));
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(8, 4), (uint)entryLen);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(12, 4), tailOffset);
        BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(16, 8), sequenceNumber);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(24, 4), (uint)totalDesc);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(28, 4), 0u);
        logGuid[..16].CopyTo(buf.AsSpan(32, 16));
        BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(48, 8), flushedFileOffset);
        BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(56, 8), lastFileOffset);

        uint seqHigh = (uint)(sequenceNumber >> 32);
        uint seqLow = (uint)(sequenceNumber & 0xFFFFFFFFUL);

        int descIdx = 0;
        int dataSecIdx = descSectors;

        static int DescriptorOffset(int idx)
        {
            if (idx < MaxDescriptorsInFirstSector)
                return LogEntryHeaderSize + idx * LogDescriptorSize;
            int rem = idx - MaxDescriptorsInFirstSector;
            return (1 + rem / MaxDescriptorsPerExtraSector) * LogSectorSize + (rem % MaxDescriptorsPerExtraSector) * LogDescriptorSize;
        }

        foreach (var (fileOffset, sector4K) in dataUpdates)
        {
            if ((fileOffset % LogSectorSize) != 0 || sector4K.Length != LogSectorSize)
                throw new ArgumentException("vhdx log: data descriptor must be 4 KiB aligned and 4 KiB in length");

            Span<byte> d = buf.AsSpan(DescriptorOffset(descIdx++), LogDescriptorSize);
            DataDescSig.CopyTo(d[0..4]);
            sector4K.AsSpan(4092, 4).CopyTo(d[4..8]);  // TrailingBytes
            sector4K.AsSpan(0, 8).CopyTo(d[8..16]);    // LeadingBytes
            BinaryPrimitives.WriteUInt64LittleEndian(d[16..24], fileOffset);
            BinaryPrimitives.WriteUInt64LittleEndian(d[24..32], sequenceNumber);

            Span<byte> ds = buf.AsSpan(dataSecIdx * LogSectorSize, LogSectorSize);
            DataSectorSig.CopyTo(ds[0..4]);
            BinaryPrimitives.WriteUInt32LittleEndian(ds[4..8], seqHigh);
            sector4K.AsSpan(8, 4084).CopyTo(ds[8..4092]);
            BinaryPrimitives.WriteUInt32LittleEndian(ds[4092..4096], seqLow);
            dataSecIdx++;
        }

        if (zeroUpdates is not null)
        {
            foreach (var (fileOffset, zeroLen) in zeroUpdates)
            {
                if ((fileOffset % LogSectorSize) != 0 || (zeroLen % LogSectorSize) != 0)
                    throw new ArgumentException("vhdx log: zero descriptor offset and length must be 4 KiB aligned");

                Span<byte> d = buf.AsSpan(DescriptorOffset(descIdx++), LogDescriptorSize);
                ZeroDescSig.CopyTo(d[0..4]);
                BinaryPrimitives.WriteUInt32LittleEndian(d[4..8], 0u);
                BinaryPrimitives.WriteUInt64LittleEndian(d[8..16], zeroLen);
                BinaryPrimitives.WriteUInt64LittleEndian(d[16..24], fileOffset);
                BinaryPrimitives.WriteUInt64LittleEndian(d[24..32], sequenceNumber);
            }
        }

        // Compute CRC32C over entire entry (with [4..8] == 0)
        uint crc = Checksums.Crc32c(buf);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(4, 4), crc);
        return buf;
    }

    public static void WriteCircularLogEntry(
        SafeFileHandle handle,
        ulong logRegionOffset,
        uint logLength,
        uint writeOffset,
        ReadOnlySpan<byte> entryBytes)
    {
        uint firstPart = (uint)Math.Min(entryBytes.Length, (int)(logLength - writeOffset));
        RandomAccess.Write(handle, entryBytes[..(int)firstPart], checked((long)(logRegionOffset + writeOffset)));
        if (firstPart < (uint)entryBytes.Length)
            RandomAccess.Write(handle, entryBytes[(int)firstPart..], checked((long)logRegionOffset));
    }

    private static void ReadExactRaw(SafeFileHandle handle, Span<byte> dest, long offset)
    {
        int total = 0;
        while (total < dest.Length)
        {
            int n = RandomAccess.Read(handle, dest[total..], offset + total);
            if (n == 0)
                throw new EndOfStreamException($"vhdx log: unexpected EOF at 0x{offset + total:x}");
            total += n;
        }
    }
}
