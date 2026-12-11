using System.Buffers;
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

            case BtrfsConstants.BlockGroupRaid5:
            case BtrfsConstants.BlockGroupRaid6:
            {
                int nrData = Raid56.DataStripes(c);
                ulong n = (ulong)c.Stripes.Length;
                ulong fullLen = (ulong)nrData * stripeLen;
                ulong stripeNr = rel / fullLen;
                ulong inFull = rel % fullLen;
                int dataSlot = (int)(inFull / stripeLen);
                ulong stripeOff = inFull % stripeLen;
                ulong rot = stripeNr % n;
                int stripeIdx = (int)((rot + (ulong)dataSlot) % n);
                segLen = Math.Min(remaining, stripeLen - stripeOff);
                var s = c.Stripes[stripeIdx];
                replicas[0] = new PhysicalLocation(s.DevId, checked((long)(s.Offset + stripeNr * stripeLen + stripeOff)));
                return 1;
            }

            default:
                throw new BtrfsException(
                    BtrfsErrorKind.UnsupportedProfile,
                    $"btrfs: chunk at 0x{c.Logical:x} has unsupported profile {BtrfsFormatting.BlockGroupFlagsString(c.Type)}");
        }
    }

    /// <summary>
    /// Checks whether any physical replica of any stripe segment in [logical, logical + length) overlaps any superblock window.
    /// For RAID5/6 chunks, checks ALL data, P, and Q stripes of every touched Full Stripe so parity writes
    /// can never overwrite any superblock mirror.
    /// </summary>
    public bool OverlapsSuperblock(ulong logical, ulong length)
    {
        ChunkItem c;
        try { c = FindChunk(logical, length); }
        catch { return true; }

        if (Raid56.IsRaid56Profile(c.Type))
            return Raid56.FullStripeOverlapsSuperblock(c, logical, length);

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
        ulong profile = c.Type & BtrfsConstants.BlockGroupProfileMask;
        if (profile != 0 && profile != BtrfsConstants.BlockGroupDup)
            throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs: chunk at 0x{c.Logical:x} has striped/multi-dev profile {BtrfsFormatting.BlockGroupFlagsString(c.Type)}");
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
    /// Reads a logical range across one or more RAID stripes with per-segment replica failover
    /// or RAID5/6 parity reconstruction.
    /// </summary>
    public void ReadLogical(DeviceSet devs, ulong logical, Span<byte> buf)
    {
        if (buf.Length == 0)
            return;
        var c = FindChunk(logical, (ulong)buf.Length);
        if (Raid56.IsRaid56Profile(c.Type))
        {
            Raid56.ReadBlock(devs, c, logical, buf);
            return;
        }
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

    public static int MinDevicesForProfile(ulong profile) => (profile & BtrfsConstants.BlockGroupProfileMask) switch
    {
        0 or BtrfsConstants.BlockGroupDup => 1,
        BtrfsConstants.BlockGroupRaid0 or BtrfsConstants.BlockGroupRaid1 or BtrfsConstants.BlockGroupRaid5 => 2,
        BtrfsConstants.BlockGroupRaid1C3 or BtrfsConstants.BlockGroupRaid6 => 3,
        BtrfsConstants.BlockGroupRaid10 or BtrfsConstants.BlockGroupRaid1C4 => 4,
        _ => 999,
    };

    /// <summary>
    /// Validates whether <paramref name="c"/> satisfies per-profile RAID missing-device tolerance.
    /// </summary>
    public static bool ValidateChunkDegraded(
        ChunkItem c,
        Func<ulong, bool> hasDev,
        out List<ulong> missingDevIds,
        out string? error)
    {
        var missing = new List<ulong>();
        missingDevIds = missing;
        error = null;
        if (c.Stripes.Length == 0)
        {
            error = $"btrfs: chunk 0x{c.Logical:x} has no stripes";
            return false;
        }

        ulong profile = c.Type & BtrfsConstants.BlockGroupProfileMask;
        var seenMissing = new HashSet<ulong>();
        void AddMissing(ulong id)
        {
            if (seenMissing.Add(id)) missing.Add(id);
        }

        switch (profile)
        {
            case 0:
            case BtrfsConstants.BlockGroupDup:
            case BtrfsConstants.BlockGroupRaid0:
            {
                foreach (var s in c.Stripes)
                    if (!hasDev(s.DevId)) AddMissing(s.DevId);
                missingDevIds.Sort();
                if (missingDevIds.Count > 0)
                {
                    error = $"btrfs: chunk 0x{c.Logical:x} ({BtrfsFormatting.BlockGroupFlagsString(c.Type)}) tolerates 0 missing devices; missing dev_id=[{string.Join(",", missingDevIds)}]";
                    return false;
                }
                return true;
            }

            case BtrfsConstants.BlockGroupRaid1:
            case BtrfsConstants.BlockGroupRaid1C3:
            case BtrfsConstants.BlockGroupRaid1C4:
            {
                int maxMissing = profile switch
                {
                    BtrfsConstants.BlockGroupRaid1 => 1,
                    BtrfsConstants.BlockGroupRaid1C3 => 2,
                    _ => 3,
                };
                int miss = 0, healthy = 0;
                foreach (var s in c.Stripes)
                {
                    if (hasDev(s.DevId)) healthy++;
                    else { miss++; AddMissing(s.DevId); }
                }
                missingDevIds.Sort();
                if (miss > maxMissing || healthy < 1)
                {
                    error = $"btrfs: chunk 0x{c.Logical:x} ({BtrfsFormatting.BlockGroupFlagsString(c.Type)}) has {miss} missing / {healthy} healthy replicas (max tolerated missing={maxMissing}); missing dev_id=[{string.Join(",", missingDevIds)}]";
                    return false;
                }
                return true;
            }

            case BtrfsConstants.BlockGroupRaid10:
            {
                int sub = Math.Max(2, (int)c.SubStripes);
                if (c.Stripes.Length < sub || c.Stripes.Length % sub != 0)
                {
                    error = $"btrfs: invalid RAID10 chunk 0x{c.Logical:x} (stripes={c.Stripes.Length} sub={sub})";
                    return false;
                }
                int maxGroupMiss = sub - 1;
                for (int g = 0; g < c.Stripes.Length; g += sub)
                {
                    int gMiss = 0, gHealthy = 0;
                    var gIds = new List<ulong>();
                    for (int j = 0; j < sub; j++)
                    {
                        ulong id = c.Stripes[g + j].DevId;
                        if (hasDev(id)) gHealthy++;
                        else { gMiss++; gIds.Add(id); AddMissing(id); }
                    }
                    if ((gMiss > maxGroupMiss || gHealthy < 1) && error is null)
                    {
                        error = $"btrfs: RAID10 chunk 0x{c.Logical:x} stripe group {g / sub} has {gMiss} missing / {gHealthy} healthy replicas (max tolerated={maxGroupMiss}); missing dev_id=[{string.Join(",", gIds)}]";
                    }
                }
                missingDevIds.Sort();
                return error is null;
            }

            case BtrfsConstants.BlockGroupRaid5:
            case BtrfsConstants.BlockGroupRaid6:
            {
                int maxMissing = Raid56.ParityCount(profile);
                int minStripes = maxMissing + 1;
                if (c.Stripes.Length < minStripes)
                {
                    error = $"btrfs: invalid {BtrfsFormatting.BlockGroupFlagsString(c.Type)} chunk 0x{c.Logical:x} (stripes={c.Stripes.Length} < minimum {minStripes})";
                    return false;
                }
                int miss = 0, healthy = 0;
                foreach (var s in c.Stripes)
                {
                    if (hasDev(s.DevId)) healthy++;
                    else { miss++; AddMissing(s.DevId); }
                }
                missingDevIds.Sort();
                if (miss > maxMissing || healthy < c.Stripes.Length - maxMissing)
                {
                    error = $"btrfs: chunk 0x{c.Logical:x} ({BtrfsFormatting.BlockGroupFlagsString(c.Type)}) has {miss} missing / {healthy} healthy stripes (max tolerated missing={maxMissing}); missing dev_id=[{string.Join(",", missingDevIds)}]";
                    return false;
                }
                return true;
            }

            default:
                error = $"btrfs: chunk 0x{c.Logical:x} has unsupported profile {BtrfsFormatting.BlockGroupFlagsString(c.Type)}";
                return false;
        }
    }

    /// <summary>
    /// Writes a logical range across all stripes and all mirror replicas on their respective member devices.
    /// For RAID5/6 chunks, executes full-stripe parity generation or controlled RMW automatically.
    /// In degraded-write mode (<see cref="DeviceSet.AllowDegradedWrite"/>), missing devices are skipped while
    /// enforcing at least one healthy replica write per segment.
    /// </summary>
    public void WriteLogical(DeviceSet devs, ulong logical, ReadOnlySpan<byte> data, BtrfsMetrics? metrics = null)
    {
        if (data.Length == 0)
            return;
        var c = FindChunk(logical, (ulong)data.Length);
        if (Raid56.IsRaid56Profile(c.Type))
        {
            byte[] copy = ArrayPool<byte>.Shared.Rent(data.Length);
            try
            {
                data.CopyTo(copy);
                Raid56.WriteBatch(devs, this, [new Raid56WriteItem(logical, copy, 0, data.Length)], new Raid56WriteOptions(FullZeroInit: false, Metrics: metrics));
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(copy);
            }
            return;
        }
        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        ulong pos = 0;
        ulong total = (ulong)data.Length;

        while (pos < total)
        {
            int count = MapStripeSegment(c, logical + pos, total - pos, reps, out ulong segLen);
            ReadOnlySpan<byte> segData = data.Slice((int)pos, (int)segLen);
            int written = 0;
            ulong lastMissing = 0;
            for (int r = 0; r < count; r++)
            {
                if (!devs.TryGetDevice(reps[r].DevId, out var targetDev) || targetDev is null)
                {
                    if (devs.AllowDegradedWrite)
                    {
                        lastMissing = reps[r].DevId;
                        continue;
                    }
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: missing member device devid={reps[r].DevId}");
                }
                targetDev.WriteAt(segData, reps[r].PhysOffset);
                written++;
            }
            if (written == 0)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: degraded write logical 0x{logical + pos:x} has no healthy replica (missing devid={lastMissing})");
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
