using System.Runtime.CompilerServices;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

public readonly record struct PhysicalLocation(ulong DevId, long PhysOffset);

[SkipLocalsInit]
public sealed class ChunkMap
{
    private readonly List<ChunkItem> _chunks;

    public ChunkMap(ulong ignoredSingleDevId = 0)
    {
        _ = ignoredSingleDevId;
        _chunks = [];
    }

    private ChunkMap(List<ChunkItem> chunks)
    {
        _chunks = chunks;
    }

    public ChunkMap Clone() => new(new List<ChunkItem>(_chunks));

    public void Add(ChunkItem chunk)
    {
        int lo = 0, hi = _chunks.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (_chunks[mid].Logical < chunk.Logical) lo = mid + 1;
            else hi = mid;
        }
        if (lo < _chunks.Count && _chunks[lo].Logical == chunk.Logical)
        {
            _chunks[lo] = chunk;
            return;
        }
        _chunks.Insert(lo, chunk);
    }

    public bool Remove(ulong logical)
    {
        int lo = 0, hi = _chunks.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (_chunks[mid].Logical < logical) lo = mid + 1;
            else hi = mid;
        }
        if (lo < _chunks.Count && _chunks[lo].Logical == logical)
        {
            _chunks.RemoveAt(lo);
            return true;
        }
        return false;
    }

    public ChunkItem[] Chunks => _chunks.ToArray();

    public void LoadSysChunkArray(ReadOnlySpan<byte> raw)
    {
        int pos = 0;
        while (pos < raw.Length)
        {
            if (pos + BtrfsConstants.DiskKeySize > raw.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: truncated key in sys_chunk_array at {pos}/{raw.Length}");
            var key = DiskKey.Parse(raw.Slice(pos, BtrfsConstants.DiskKeySize));
            pos += BtrfsConstants.DiskKeySize;
            if (key.Type != BtrfsConstants.ChunkItemKey)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: unexpected key type {key.Type} in sys_chunk_array");
            var chunk = ChunkItem.Parse(key.Offset, raw[pos..], out int consumed);
            pos += consumed;
            Add(chunk);
        }
    }

    /// <summary>
    /// Rebuilds the superblock's 2048-byte sys_chunk_array from all SYSTEM chunks currently in this ChunkMap.
    /// </summary>
    public uint RebuildSysChunkArray(Span<byte> dest2048)
    {
        dest2048.Clear();
        int pos = 0;
        foreach (var c in _chunks)
        {
            if ((c.Type & BtrfsConstants.BlockGroupSystem) == 0)
                continue;
            byte[] raw = c.Marshal();
            int needed = BtrfsConstants.DiskKeySize + raw.Length;
            if (pos + needed > dest2048.Length)
                throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: sys_chunk_array exceeded 2048-byte superblock limit");
            var key = new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, c.Logical);
            key.WriteTo(dest2048.Slice(pos, BtrfsConstants.DiskKeySize));
            pos += BtrfsConstants.DiskKeySize;
            raw.CopyTo(dest2048.Slice(pos, raw.Length));
            pos += raw.Length;
        }
        return (uint)pos;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public ChunkItem FindChunk(ulong logical, ulong length)
    {
        int count = _chunks.Count;
        if (count == 0)
            throw new BtrfsException(BtrfsErrorKind.UnmappedLogical, $"btrfs: logical address 0x{logical:x} not mapped");

        int lo = 0, hi = count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (_chunks[mid].Logical <= logical) lo = mid + 1;
            else hi = mid;
        }
        int idx = lo - 1;
        if (idx < 0)
            throw new BtrfsException(BtrfsErrorKind.UnmappedLogical, $"btrfs: logical address 0x{logical:x} not mapped");

        var c = _chunks[idx];
        if (logical < c.Logical || logical + length > c.Logical + c.Length)
            throw new BtrfsException(
                BtrfsErrorKind.UnmappedLogical,
                $"btrfs: [0x{logical:x}, 0x{logical + length:x}) outside chunk [0x{c.Logical:x}, 0x{c.Logical + c.Length:x})");
        return c;
    }

    /// <summary>
    /// Maps the first contiguous physical segment starting at <paramref name="logical"/> (up to <paramref name="remaining"/> bytes,
    /// capped at the chunk's <c>StripeLen</c> boundary for striped profiles RAID0/RAID10) into <paramref name="replicas"/>.
    /// Returns the number of replicas (1 for SINGLE/RAID0, 2 for DUP/RAID1/RAID10, 3 for RAID1C3, 4 for RAID1C4).
    /// </summary>
    public static int MapStripeSegment(
        ChunkItem c,
        ulong logical,
        ulong remaining,
        Span<PhysicalLocation> replicas,
        out ulong segLen)
    {
        if (c.Stripes.Length == 0)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: chunk at 0x{c.Logical:x} has no stripes");

        ulong rel = logical - c.Logical;
        ulong profile = c.Type & BtrfsConstants.BlockGroupProfileMask;
        ulong stripeLen = c.StripeLen > 0 ? c.StripeLen : 65536UL;

        switch (profile)
        {
            case 0: // SINGLE
                segLen = remaining;
                replicas[0] = new PhysicalLocation(c.Stripes[0].DevId, checked((long)(c.Stripes[0].Offset + rel)));
                return 1;

            case BtrfsConstants.BlockGroupDup:
            case BtrfsConstants.BlockGroupRaid1:
            case BtrfsConstants.BlockGroupRaid1C3:
            case BtrfsConstants.BlockGroupRaid1C4:
            {
                int n = c.Stripes.Length;
                if (n > replicas.Length)
                    throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs: chunk has {n} stripes");
                segLen = remaining;
                for (int i = 0; i < n; i++)
                    replicas[i] = new PhysicalLocation(c.Stripes[i].DevId, checked((long)(c.Stripes[i].Offset + rel)));
                return n;
            }

            case BtrfsConstants.BlockGroupRaid0:
            {
                ulong n = (ulong)c.Stripes.Length;
                ulong stripeNr = rel / stripeLen;
                ulong stripeOff = rel % stripeLen;
                int stripeIdx = (int)(stripeNr % n);
                ulong stripeRow = stripeNr / n;
                segLen = Math.Min(remaining, stripeLen - stripeOff);
                var s = c.Stripes[stripeIdx];
                replicas[0] = new PhysicalLocation(s.DevId, checked((long)(s.Offset + stripeRow * stripeLen + stripeOff)));
                return 1;
            }

            case BtrfsConstants.BlockGroupRaid10:
            {
                int sub = Math.Max(1, (int)c.SubStripes);
                int numSets = c.Stripes.Length / sub;
                if (numSets <= 0 || sub > replicas.Length)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid RAID10 chunk stripes={c.Stripes.Length} sub={sub}");
                ulong stripeNr = rel / stripeLen;
                ulong stripeOff = rel % stripeLen;
                int setIdx = (int)(stripeNr % (ulong)numSets);
                ulong stripeRow = stripeNr / (ulong)numSets;
                segLen = Math.Min(remaining, stripeLen - stripeOff);
                int baseStripe = setIdx * sub;
                for (int j = 0; j < sub; j++)
                {
                    var s = c.Stripes[baseStripe + j];
                    replicas[j] = new PhysicalLocation(s.DevId, checked((long)(s.Offset + stripeRow * stripeLen + stripeOff)));
                }
                return sub;
            }

            default:
                throw new BtrfsException(
                    BtrfsErrorKind.UnsupportedProfile,
                    $"btrfs: chunk at 0x{c.Logical:x} has unsupported profile {BtrfsFormatting.BlockGroupFlagsString(c.Type)}");
        }
    }

    /// <summary>
    /// Checks whether any physical replica of any stripe segment in [logical, logical + length) overlaps any superblock window.
    /// </summary>
    public bool OverlapsSuperblock(ulong logical, ulong length)
    {
        ChunkItem c;
        try { c = FindChunk(logical, length); }
        catch { return true; }

        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        ulong pos = 0;
        while (pos < length)
        {
            int count = MapStripeSegment(c, logical + pos, length - pos, reps, out ulong segLen);
            for (int i = 0; i < count; i++)
            {
                long pStart = reps[i].PhysOffset;
                long pEnd = pStart + (long)segLen;
                foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
                {
                    long sbEnd = sbOff + BtrfsConstants.SuperblockSize;
                    if (pStart < sbEnd && pEnd > sbOff)
                        return true;
                }
            }
            pos += segLen;
        }
        return false;
    }

    /// <summary>
    /// Backwards-compatible single-device mapping helper for non-striped unit tests.
    /// </summary>
    public int MapPhysical(ulong logical, ulong length, Span<long> dest)
    {
        var c = FindChunk(logical, length);
        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        int count = MapStripeSegment(c, logical, length, reps, out ulong segLen);
        if (segLen != length)
            throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs: range [0x{logical:x}, +0x{length:x}) crosses stripe boundary");
        if (count > dest.Length)
            throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs: chunk has {count} replicas");
        for (int i = 0; i < count; i++)
            dest[i] = reps[i].PhysOffset;
        return count;
    }

    public long[] MapPhysical(ulong logical, ulong length)
    {
        Span<long> tmp = stackalloc long[4];
        int count = MapPhysical(logical, length, tmp);
        return tmp[..count].ToArray();
    }

    /// <summary>
    /// Reads a logical range across one or more RAID stripes with per-segment replica failover.
    /// </summary>
    public void ReadLogical(DeviceSet devs, ulong logical, Span<byte> buf)
    {
        if (buf.Length == 0)
            return;
        var c = FindChunk(logical, (ulong)buf.Length);
        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        ulong pos = 0;
        ulong total = (ulong)buf.Length;

        while (pos < total)
        {
            int count = MapStripeSegment(c, logical + pos, total - pos, reps, out ulong segLen);
            Span<byte> segBuf = buf.Slice((int)pos, (int)segLen);
            Exception? lastErr = null;
            bool ok = false;
            for (int r = 0; r < count; r++)
            {
                try
                {
                    devs.GetDevice(reps[r].DevId).ReadAt(segBuf, reps[r].PhysOffset);
                    ok = true;
                    break;
                }
                catch (Exception ex)
                {
                    lastErr = ex;
                }
            }
            if (!ok)
                throw lastErr ?? new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: failed to read logical 0x{logical + pos:x}");
            pos += segLen;
        }
    }

    /// <summary>
    /// Writes a logical range across all stripes and all mirror replicas on their respective member devices.
    /// </summary>
    public void WriteLogical(DeviceSet devs, ulong logical, ReadOnlySpan<byte> data)
    {
        if (data.Length == 0)
            return;
        var c = FindChunk(logical, (ulong)data.Length);
        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        ulong pos = 0;
        ulong total = (ulong)data.Length;

        while (pos < total)
        {
            int count = MapStripeSegment(c, logical + pos, total - pos, reps, out ulong segLen);
            ReadOnlySpan<byte> segData = data.Slice((int)pos, (int)segLen);
            for (int r = 0; r < count; r++)
                devs.GetDevice(reps[r].DevId).WriteAt(segData, reps[r].PhysOffset);
            pos += segLen;
        }
    }

    /// <summary>
    /// Backwards-compatible single-device ReadLogical overload.
    /// </summary>
    public void ReadLogical(IBlockDevice dev, ulong logical, Span<byte> buf, Action<ReadOnlySpan<byte>>? validate = null)
    {
        Span<long> offsets = stackalloc long[4];
        int count = MapPhysical(logical, (ulong)buf.Length, offsets);
        Exception? lastErr = null;
        for (int i = 0; i < count; i++)
        {
            try
            {
                dev.ReadAt(buf, offsets[i]);
                validate?.Invoke(buf);
                return;
            }
            catch (Exception ex)
            {
                lastErr = ex;
            }
        }
        throw lastErr ?? new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: failed to read logical 0x{logical:x}");
    }

    /// <summary>
    /// Backwards-compatible single-device WriteLogical overload.
    /// </summary>
    public void WriteLogical(IBlockDevice dev, ulong logical, ReadOnlySpan<byte> data)
    {
        Span<long> offsets = stackalloc long[4];
        int count = MapPhysical(logical, (ulong)data.Length, offsets);
        for (int i = 0; i < count; i++)
            dev.WriteAt(data, offsets[i]);
    }
}
