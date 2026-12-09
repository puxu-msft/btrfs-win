using System.Buffers.Binary;
using System.Text;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.BlockDev;

/// <summary>
/// Thin byte-range slice over an underlying <see cref="IBlockDevice"/> for accessing a single MBR/GPT partition
/// with zero intrusion into Btrfs filesystem internals.
/// </summary>
public sealed class PartitionSliceBlockDevice : IBlockDevice
{
    private readonly IBlockDevice _inner;
    private readonly long _baseOffset;
    private readonly long _length;
    private readonly bool _ownsInner;
    private int _disposed;

    public PartitionSliceBlockDevice(IBlockDevice inner, long baseOffset, long length, bool ownsInner = true)
    {
        ArgumentNullException.ThrowIfNull(inner);
        if (baseOffset < 0)
            throw new ArgumentOutOfRangeException(nameof(baseOffset), "Partition offset must be non-negative.");
        if (length < 0 || baseOffset > inner.Size || length > inner.Size - baseOffset)
            throw new ArgumentOutOfRangeException(nameof(length), $"Partition slice [{baseOffset}, +{length}) exceeds device size {inner.Size}.");

        _inner = inner;
        _baseOffset = baseOffset;
        _length = length;
        _ownsInner = ownsInner;
    }

    internal IBlockDevice Inner => _inner;
    public long BaseOffset => _baseOffset;
    public long Size => _length;
    public int SectorSize => _inner.SectorSize;
    public bool ReadOnly => _inner.ReadOnly;

    public int ReadAt(Span<byte> buffer, long offset)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (offset < 0)
            throw new ArgumentOutOfRangeException(nameof(offset));
        if (offset >= _length || buffer.IsEmpty)
            return 0;
        int toRead = (int)Math.Min(buffer.Length, _length - offset);
        return _inner.ReadAt(buffer[..toRead], _baseOffset + offset);
    }

    public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (_inner.ReadOnly)
            throw new UnauthorizedAccessException("Partition slice is read-only.");
        if (offset < 0 || offset > _length || buffer.Length > _length - offset)
            throw new ArgumentOutOfRangeException(nameof(offset), $"Write [{offset}, +{buffer.Length}) exceeds partition slice length {_length}.");
        if (buffer.IsEmpty)
            return 0;
        return _inner.WriteAt(buffer, _baseOffset + offset);
    }

    public void Sync()
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        _inner.Sync();
    }

    public bool Discard(long offset, long length)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (_inner.ReadOnly || offset < 0 || length <= 0 || offset >= _length)
            return false;
        long clamped = Math.Min(length, _length - offset);
        return _inner.Discard(_baseOffset + offset, clamped);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;
        if (_ownsInner)
            _inner.Dispose();
    }
}

public sealed record PartitionEntry(
    int Index,
    long StartOffset,
    long Length,
    bool IsBtrfs,
    string Name,
    string Label,
    string Fsid,
    string TypeInfo = "");

public sealed record PartitionProbeResult(
    string Scheme,
    List<PartitionEntry> Partitions);

/// <summary>
/// Clean-room GPT &amp; MBR partition table parser with Btrfs <c>_BHRfS_M</c> (@ +0x10040) signature probing.
/// </summary>
public static class PartitionTable
{
    private const long BtrfsMagicRelOffset = BtrfsConstants.SuperblockOffset0 + 0x40; // 0x10040
    private static ReadOnlySpan<byte> BtrfsMagic => "_BHRfS_M"u8;
    private static ReadOnlySpan<byte> GptSignature => "EFI PART"u8;

    private static readonly uint[] Crc32IeeeTable = BuildCrc32IeeeTable();

    private static uint[] BuildCrc32IeeeTable()
    {
        var table = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            uint c = i;
            for (int b = 0; b < 8; b++)
                c = (c & 1) != 0 ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            table[i] = c;
        }
        return table;
    }

    public static uint ComputeCrc32Ieee(ReadOnlySpan<byte> data)
    {
        uint crc = 0xFFFFFFFFu;
        foreach (byte b in data)
            crc = Crc32IeeeTable[(crc ^ b) & 0xFF] ^ (crc >> 8);
        return crc ^ 0xFFFFFFFFu;
    }

    /// <summary>
    /// Fast check for the 8-byte Btrfs magic <c>_BHRfS_M</c> at <paramref name="baseOffset"/> + 0x10040.
    /// </summary>
    public static bool HasBtrfsMagic(IBlockDevice dev, long baseOffset = 0, long sliceLength = -1)
    {
        long maxLen = sliceLength >= 0 ? sliceLength : (dev.Size - baseOffset);
        if (maxLen < BtrfsConstants.SuperblockOffset0 + BtrfsConstants.SuperblockSize)
            return false;
        Span<byte> magic = stackalloc byte[8];
        if (dev.ReadAt(magic, baseOffset + BtrfsMagicRelOffset) != 8)
            return false;
        return magic.SequenceEqual(BtrfsMagic);
    }

    /// <summary>
    /// Probes a disk or image file for GPT, MBR, or raw Btrfs layout and detects Btrfs partitions.
    /// </summary>
    public static PartitionProbeResult Probe(IBlockDevice dev)
    {
        ArgumentNullException.ThrowIfNull(dev);

        // 1. Try GPT (checking 512B LBA first, then 4096B LBA for 4Kn disks/images).
        foreach (int lbaSize in dev.SectorSize == 4096 ? new[] { 4096, 512 } : new[] { 512, 4096 })
        {
            if (TryParseGpt(dev, lbaSize, out var gptParts))
                return new PartitionProbeResult("gpt", gptParts);
        }

        // 2. If raw Btrfs exists at offset 0 (no valid GPT), prefer raw over any stale MBR bytes.
        if (TryInspectBtrfsSlice(dev, 0, dev.Size, out string rawLabel, out string rawFsid))
        {
            return new PartitionProbeResult(
                "raw",
                [new PartitionEntry(0, 0, dev.Size, true, string.Empty, rawLabel, rawFsid, "btrfs-raw")]);
        }

        // 3. Try MBR (primary partitions 1..4 + EBR logical partitions 5+).
        if (TryParseMbr(dev, out var mbrParts))
            return new PartitionProbeResult("mbr", mbrParts);

        return new PartitionProbeResult("none", []);
    }

    /// <summary>
    /// Resolves <paramref name="partIndex"/> against <paramref name="rawDev"/>:
    /// <list type="bullet">
    /// <item><c>partIndex &gt; 0</c>: selects 1-based MBR/GPT partition <paramref name="partIndex"/>.</item>
    /// <item><c>partIndex == 0</c>: returns raw device if offset 0 is Btrfs; otherwise auto-selects the unique Btrfs partition.</item>
    /// </list>
    /// Takes ownership of <paramref name="rawDev"/> when returning a <see cref="PartitionSliceBlockDevice"/>.
    /// </summary>
    public static IBlockDevice OpenSlice(IBlockDevice rawDev, int partIndex)
    {
        ArgumentNullException.ThrowIfNull(rawDev);
        if (partIndex < 0)
            throw new ArgumentOutOfRangeException(nameof(partIndex), "Partition index must be >= 0 (0 = auto, 1+ = 1-based partition).");

        if (partIndex == 0)
        {
            // Fast path: raw volume/image with Btrfs directly at offset 0 (zero partition-scan overhead!).
            if (HasBtrfsMagic(rawDev, 0, rawDev.Size))
                return rawDev;

            var autoProbe = Probe(rawDev);
            if (autoProbe.Scheme is "gpt" or "mbr")
            {
                var btrfsParts = autoProbe.Partitions.Where(p => p.IsBtrfs).ToList();
                if (btrfsParts.Count == 1)
                    return new PartitionSliceBlockDevice(rawDev, btrfsParts[0].StartOffset, btrfsParts[0].Length, ownsInner: true);
                if (btrfsParts.Count > 1)
                {
                    string ids = string.Join(", ", btrfsParts.Select(p => p.Index));
                    throw new BtrfsException(
                        BtrfsErrorKind.InvalidPath,
                        $"btrfs: multiple Btrfs partitions found ({autoProbe.Scheme} partitions: {ids}); specify -part N");
                }
            }
            return rawDev;
        }

        var probe = Probe(rawDev);
        if (probe.Scheme is not ("gpt" or "mbr"))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: -part {partIndex} requested but no GPT/MBR partition table found (scheme={probe.Scheme})");

        var match = probe.Partitions.FirstOrDefault(p => p.Index == partIndex);
        if (match is null)
        {
            string avail = probe.Partitions.Count == 0
                ? "none"
                : string.Join(", ", probe.Partitions.Select(p => p.Index));
            throw new BtrfsException(
                BtrfsErrorKind.NotFound,
                $"btrfs: partition {partIndex} not found in {probe.Scheme} table (available: {avail})");
        }

        return new PartitionSliceBlockDevice(rawDev, match.StartOffset, match.Length, ownsInner: true);
    }

    private static bool TryParseGpt(IBlockDevice dev, int lbaSize, out List<PartitionEntry> partitions)
    {
        partitions = [];
        if (lbaSize <= 0 || dev.Size < (long)lbaSize * 3)
            return false;

        ulong totalLbas = (ulong)(dev.Size / lbaSize);
        if (totalLbas < 3)
            return false;

        // Try primary GPT header at LBA 1 first; if corrupt/missing, fall back to backup GPT header at last LBA (partition-geometry).
        if (TryParseGptAtLba(dev, lbaSize, totalLbas, headerLba: 1UL, out partitions))
            return true;
        if (TryParseGptAtLba(dev, lbaSize, totalLbas, headerLba: totalLbas - 1, out partitions))
            return true;

        return false;
    }

    private static bool TryParseGptAtLba(IBlockDevice dev, int lbaSize, ulong totalLbas, ulong headerLba, out List<PartitionEntry> partitions)
    {
        partitions = [];
        if (headerLba >= totalLbas)
            return false;

        long hdrOff = (long)headerLba * lbaSize;
        byte[] hdr = new byte[lbaSize];
        if (dev.ReadAt(hdr, hdrOff) != lbaSize)
            return false;
        if (!hdr.AsSpan(0, 8).SequenceEqual(GptSignature))
            return false;

        uint hdrSize = BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(12, 4));
        if (hdrSize < 92 || hdrSize > (uint)lbaSize)
            return false;

        uint expectedHdrCrc = BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(16, 4));
        Span<byte> hdrCopy = stackalloc byte[(int)hdrSize];
        hdr.AsSpan(0, (int)hdrSize).CopyTo(hdrCopy);
        hdrCopy.Slice(16, 4).Clear();
        if (ComputeCrc32Ieee(hdrCopy) != expectedHdrCrc)
            return false;

        ulong myLba = BinaryPrimitives.ReadUInt64LittleEndian(hdr.AsSpan(24, 8));
        if (myLba != headerLba)
            return false;

        ulong firstUsableLba = BinaryPrimitives.ReadUInt64LittleEndian(hdr.AsSpan(40, 8));
        ulong lastUsableLba = BinaryPrimitives.ReadUInt64LittleEndian(hdr.AsSpan(48, 8));
        if (firstUsableLba < 2 || lastUsableLba < firstUsableLba || lastUsableLba >= totalLbas)
            return false;

        ulong partEntriesLba = BinaryPrimitives.ReadUInt64LittleEndian(hdr.AsSpan(72, 8));
        uint numEntries = BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(80, 4));
        uint entrySize = BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(84, 4));
        uint expectedEntriesCrc = BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(88, 4));

        if (numEntries == 0 || numEntries > 4096 || entrySize < 128 || entrySize > 4096 || (entrySize & (entrySize - 1)) != 0)
            return false;

        // Overflow-safe bounds verification using division/subtraction (never unchecked LBA * lbaSize!).
        ulong entriesByteLenU64 = (ulong)numEntries * entrySize;
        if (entriesByteLenU64 == 0 || entriesByteLenU64 > 16UL * 1024 * 1024)
            return false;
        if (partEntriesLba >= totalLbas)
            return false;
        long entriesOffset = (long)partEntriesLba * lbaSize;
        long entriesByteLen = (long)entriesByteLenU64;
        if (entriesOffset < 0 || entriesByteLen > dev.Size - entriesOffset)
            return false;

        byte[] entriesBuf = new byte[entriesByteLen];
        if (dev.ReadAt(entriesBuf, entriesOffset) != entriesByteLen)
            return false;
        if (ComputeCrc32Ieee(entriesBuf) != expectedEntriesCrc)
            return false;

        for (uint i = 0; i < numEntries; i++)
        {
            ReadOnlySpan<byte> ent = entriesBuf.AsSpan((int)(i * entrySize), (int)entrySize);
            ReadOnlySpan<byte> typeGuidBytes = ent.Slice(0, 16);
            bool allZero = true;
            foreach (byte b in typeGuidBytes)
            {
                if (b != 0) { allZero = false; break; }
            }
            if (allZero)
                continue;

            ulong firstLba = BinaryPrimitives.ReadUInt64LittleEndian(ent.Slice(32, 8));
            ulong lastLba = BinaryPrimitives.ReadUInt64LittleEndian(ent.Slice(40, 8));
            if (lastLba < firstLba || firstLba < firstUsableLba || lastLba > lastUsableLba)
                continue;

            ulong countLbas = lastLba - firstLba + 1;
            if (firstLba > totalLbas || countLbas > totalLbas - firstLba)
                continue;

            long startOffset = (long)firstLba * lbaSize;
            long length = (long)countLbas * lbaSize;
            if (startOffset < 0 || length <= 0 || length > dev.Size - startOffset)
                continue;

            string name = DecodeUtf16Z(ent.Slice(56, 72));
            string typeGuid = new Guid(typeGuidBytes).ToString("D");
            bool isBtrfs = TryInspectBtrfsSlice(dev, startOffset, length, out string label, out string fsid);

            partitions.Add(new PartitionEntry(
                Index: (int)(i + 1),
                StartOffset: startOffset,
                Length: length,
                IsBtrfs: isBtrfs,
                Name: name,
                Label: label,
                Fsid: fsid,
                TypeInfo: typeGuid));
        }

        return true;
    }

    private static bool TryParseMbr(IBlockDevice dev, out List<PartitionEntry> partitions)
    {
        partitions = [];
        // partition-geometry: respect the device's native logical sector size (512B or 4096B for 4Kn disks/VHDX)!
        int sectorSize = dev.SectorSize is 512 or 4096 ? dev.SectorSize : 512;
        if (dev.Size < sectorSize)
            return false;

        byte[] sectorBuf = new byte[sectorSize];
        if (dev.ReadAt(sectorBuf, 0) != sectorSize)
            return false;
        ReadOnlySpan<byte> mbr = sectorBuf.AsSpan(0, 512);
        if (mbr[510] != 0x55 || mbr[511] != 0xAA)
            return false;

        ulong totalLbas = (ulong)(dev.Size / sectorSize);
        long extendedBaseLba = -1;
        long extendedStartOff = 0;
        long extendedEndOff = 0;

        for (int i = 0; i < 4; i++)
        {
            ReadOnlySpan<byte> ent = mbr.Slice(446 + i * 16, 16);
            byte partType = ent[4];
            uint startLba = BinaryPrimitives.ReadUInt32LittleEndian(ent.Slice(8, 4));
            uint numSectors = BinaryPrimitives.ReadUInt32LittleEndian(ent.Slice(12, 4));
            if (partType == 0 || numSectors == 0 || startLba == 0)
                continue;
            if (startLba >= totalLbas || numSectors > totalLbas - startLba)
                continue;

            long startOffset = (long)startLba * sectorSize;
            long length = (long)numSectors * sectorSize;
            if (startOffset < sectorSize || length <= 0 || length > dev.Size - startOffset)
                continue;

            if (partType is 0x05 or 0x0F or 0x85)
            {
                if (extendedBaseLba < 0)
                {
                    extendedBaseLba = startLba;
                    extendedStartOff = startOffset;
                    extendedEndOff = startOffset + length;
                }
                partitions.Add(new PartitionEntry(
                    Index: i + 1,
                    StartOffset: startOffset,
                    Length: length,
                    IsBtrfs: false,
                    Name: MbrTypeName(partType),
                    Label: string.Empty,
                    Fsid: string.Empty,
                    TypeInfo: $"0x{partType:x2}"));
                continue;
            }

            bool isBtrfs = TryInspectBtrfsSlice(dev, startOffset, length, out string label, out string fsid);
            partitions.Add(new PartitionEntry(
                Index: i + 1,
                StartOffset: startOffset,
                Length: length,
                IsBtrfs: isBtrfs,
                Name: MbrTypeName(partType),
                Label: label,
                Fsid: fsid,
                TypeInfo: $"0x{partType:x2}"));
        }

        // Follow EBR linked list for logical partitions (indices 5, 6, ...), strictly confined inside the extended partition!
        if (extendedBaseLba > 0 && extendedEndOff > extendedStartOff)
        {
            long curEbrLba = extendedBaseLba;
            int logicalIdx = 5;
            var visited = new HashSet<long>();
            byte[] ebrSector = new byte[sectorSize];

            while (curEbrLba > 0 && visited.Add(curEbrLba) && logicalIdx <= 128)
            {
                if ((ulong)curEbrLba >= totalLbas)
                    break;
                long ebrOff = curEbrLba * sectorSize;
                if (ebrOff < extendedStartOff || sectorSize > extendedEndOff - ebrOff)
                    break;
                if (dev.ReadAt(ebrSector, ebrOff) != sectorSize)
                    break;
                ReadOnlySpan<byte> ebr = ebrSector.AsSpan(0, 512);
                if (ebr[510] != 0x55 || ebr[511] != 0xAA)
                    break;

                // Entry 0: logical partition relative to current EBR, bounded inside [ebrOff + sectorSize, extendedEndOff].
                var e0 = ebr.Slice(446, 16);
                byte t0 = e0[4];
                uint relStart = BinaryPrimitives.ReadUInt32LittleEndian(e0.Slice(8, 4));
                uint lenSectors = BinaryPrimitives.ReadUInt32LittleEndian(e0.Slice(12, 4));
                if (t0 != 0 && relStart > 0 && lenSectors > 0)
                {
                    ulong pStartLba = (ulong)curEbrLba + relStart;
                    if (pStartLba < totalLbas && lenSectors <= totalLbas - pStartLba)
                    {
                        long pStart = (long)pStartLba * sectorSize;
                        long pLen = (long)lenSectors * sectorSize;
                        if (pStart > ebrOff && pStart >= extendedStartOff && pLen > 0 && pLen <= extendedEndOff - pStart)
                        {
                            bool isBtrfs = TryInspectBtrfsSlice(dev, pStart, pLen, out string label, out string fsid);
                            partitions.Add(new PartitionEntry(
                                Index: logicalIdx++,
                                StartOffset: pStart,
                                Length: pLen,
                                IsBtrfs: isBtrfs,
                                Name: MbrTypeName(t0),
                                Label: label,
                                Fsid: fsid,
                                TypeInfo: $"0x{t0:x2}"));
                        }
                    }
                }

                // Entry 1: next EBR relative to extended partition base.
                var e1 = ebr.Slice(462, 16);
                byte t1 = e1[4];
                uint nextRel = BinaryPrimitives.ReadUInt32LittleEndian(e1.Slice(8, 4));
                if (t1 == 0 || nextRel == 0)
                    break;
                ulong nextLba = (ulong)extendedBaseLba + nextRel;
                if (nextLba >= totalLbas)
                    break;
                curEbrLba = (long)nextLba;
            }
        }

        return partitions.Count > 0;
    }

    private static bool TryInspectBtrfsSlice(IBlockDevice dev, long startOffset, long length, out string label, out string fsid)
    {
        label = string.Empty;
        fsid = string.Empty;
        if (!HasBtrfsMagic(dev, startOffset, length))
            return false;

        try
        {
            using var slice = new PartitionSliceBlockDevice(dev, startOffset, length, ownsInner: false);
            var sb = BtrfsFileSystem.ReadBestSuperblock(slice);
            label = sb.LabelString;
            fsid = BtrfsFormatting.FormatUuid(sb.Fsid);
            return true;
        }
        catch
        {
            // Magic matched at +0x10040, even if superblock checksum/metadata has issues; report IsBtrfs=true.
            return true;
        }
    }

    private static string DecodeUtf16Z(ReadOnlySpan<byte> utf16Bytes)
    {
        int chars = utf16Bytes.Length / 2;
        int len = 0;
        for (int i = 0; i < chars; i++)
        {
            ushort ch = BinaryPrimitives.ReadUInt16LittleEndian(utf16Bytes.Slice(i * 2, 2));
            if (ch == 0)
                break;
            len++;
        }
        if (len == 0)
            return string.Empty;
        return Encoding.Unicode.GetString(utf16Bytes.Slice(0, len * 2));
    }

    private static string MbrTypeName(byte partType) => partType switch
    {
        0x07 => "NTFS/exFAT",
        0x0B or 0x0C => "FAT32",
        0x05 or 0x0F or 0x85 => "Extended",
        0x82 => "Linux swap",
        0x83 => "Linux",
        0x8E => "Linux LVM",
        0xEE => "GPT Protective",
        0xEF => "EFI System",
        _ => $"MBR 0x{partType:x2}",
    };
}
