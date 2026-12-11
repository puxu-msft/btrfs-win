using System.Buffers;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Linux 6.x Zoned Btrfs (BTRFS_FEATURE_INCOMPAT_ZONED) helpers: dual-zone circular superblock log,
/// profile &amp; zone-size validation, strict SWR sequential write-pointer padding, open-zone quota management,
/// and crash-safe post-commit zone write-pointer reset.
/// </summary>
public static class BtrfsZoned
{
    public const ulong MinZoneSize = 4UL * 1024 * 1024;             // 4 MiB
    public const ulong MaxZoneSize = 8UL * 1024 * 1024 * 1024;      // 8 GiB
    public const uint NrSbLogZones = 2;
    public const ulong SbLogPrimaryOffset = 0;
    public const ulong SbLogFirstOffset = 512UL * 1024 * 1024 * 1024;   // 512 GiB
    public const ulong SbLogSecondOffset = 4096UL * 1024 * 1024 * 1024; // 4 TiB
    public const ulong StripeAlign = 65536;

    public static uint SbZoneNumber(ulong zoneSize, int mirror) => mirror switch
    {
        0 => 0u,
        1 => (uint)(SbLogFirstOffset / zoneSize),
        2 => (uint)(SbLogSecondOffset / zoneSize),
        _ => uint.MaxValue,
    };

    public static bool SbLogExists(in ZonedInfo zinfo, int mirror)
    {
        if (zinfo.ZoneSize == 0 || mirror < 0 || mirror >= BtrfsConstants.SuperblockOffsets.Length)
            return false;
        ulong z = SbZoneNumber(zinfo.ZoneSize, mirror);
        return z + NrSbLogZones <= zinfo.NumZones;
    }

    public static bool IsReservedZone(ulong zoneStart, ulong zoneSize)
    {
        if (zoneSize == 0) return true;
        ulong zno = zoneStart / zoneSize;
        ulong zoneEnd = zoneStart + zoneSize;
        for (int mirror = 0; mirror < BtrfsConstants.SuperblockOffsets.Length; mirror++)
        {
            ulong sbZone = SbZoneNumber(zoneSize, mirror);
            if (zno >= sbZone && zno < sbZone + NrSbLogZones)
                return true;
            ulong legacyOff = (ulong)BtrfsConstants.SuperblockOffsets[mirror];
            if (legacyOff < zoneEnd && legacyOff + BtrfsConstants.SuperblockSize > zoneStart)
                return true;
        }
        return false;
    }

    public static bool ProfileSupported(ulong mapType, bool hasRst)
    {
        bool isData = (mapType & BtrfsConstants.BlockGroupData) != 0;
        bool isMeta = (mapType & BtrfsConstants.BlockGroupMetadata) != 0;
        if (isData && isMeta)
            return false;
        ulong profile = mapType & BtrfsConstants.BlockGroupProfileMask;
        if ((profile & (BtrfsConstants.BlockGroupRaid5 | BtrfsConstants.BlockGroupRaid6)) != 0)
            return false;
        if (profile == 0)
            return true;
        if (isData)
        {
            return profile switch
            {
                BtrfsConstants.BlockGroupDup or
                BtrfsConstants.BlockGroupRaid0 or
                BtrfsConstants.BlockGroupRaid1 or
                BtrfsConstants.BlockGroupRaid1C3 or
                BtrfsConstants.BlockGroupRaid1C4 or
                BtrfsConstants.BlockGroupRaid10 => hasRst,
                _ => false,
            };
        }
        return profile switch
        {
            BtrfsConstants.BlockGroupDup or
            BtrfsConstants.BlockGroupRaid0 or
            BtrfsConstants.BlockGroupRaid1 or
            BtrfsConstants.BlockGroupRaid1C3 or
            BtrfsConstants.BlockGroupRaid1C4 or
            BtrfsConstants.BlockGroupRaid10 => true,
            _ => false,
        };
    }

    public static void ValidateZoneSize(ulong zoneSize)
    {
        if (zoneSize == 0 || (zoneSize & (zoneSize - 1)) != 0)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs zoned: zone size {zoneSize} is not a power of 2");
        if (zoneSize < MinZoneSize || zoneSize > MaxZoneSize)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs zoned: zone size {zoneSize} out of range [{MinZoneSize}, {MaxZoneSize}]");
        if (zoneSize % StripeAlign != 0)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs zoned: zone size {zoneSize} not aligned to 64 KiB stripe length");
    }

    internal static (ulong Wp, int ResetIdx, bool EmptyBoth) SbLogWritePointer(
        IBlockDevice dev,
        ZoneInfo[] zones,
        ulong expectedBytenr)
    {
        if (zones.Length < 2)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs zoned: need 2 SB log zones, got {zones.Length}");

        var z0 = zones[0];
        var z1 = zones[1];
        bool empty0 = z0.Condition == ZoneCondition.Empty;
        bool empty1 = z1.Condition == ZoneCondition.Empty;
        bool full0 = z0.Condition == ZoneCondition.Full;
        bool full1 = z1.Condition == ZoneCondition.Full;

        if (empty0 && empty1)
            return (z0.Start, -1, true);

        if (full0 && full1)
        {
            var raw0 = new byte[BtrfsConstants.SuperblockSize];
            var raw1 = new byte[BtrfsConstants.SuperblockSize];
            Superblock? sb0 = null, sb1 = null;
            try
            {
                dev.ReadAt(raw0, (long)(z0.Start + z0.Capacity - BtrfsConstants.SuperblockSize));
                sb0 = Superblock.Parse(raw0, expectedBytenr);
            }
            catch { }
            try
            {
                dev.ReadAt(raw1, (long)(z1.Start + z1.Capacity - BtrfsConstants.SuperblockSize));
                sb1 = Superblock.Parse(raw1, expectedBytenr);
            }
            catch { }

            if (sb0 is not null && sb1 is not null)
                return sb0.Generation > sb1.Generation ? (z1.Start, 1, false) : (z0.Start, 0, false);
            if (sb0 is not null) return (z1.Start, 1, false);
            if (sb1 is not null) return (z0.Start, 0, false);
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs zoned: both full SB log zones [0x{z0.Start:x}, 0x{z1.Start:x}] are corrupt");
        }

        if (!full0 && (empty1 || full1))
            return (z0.WritePointer, -1, false);
        if (full0)
            return (z1.WritePointer, -1, false);

        throw new BtrfsException(BtrfsErrorKind.CorruptData,
            $"btrfs zoned: invalid SB log state (z0={z0.Condition} wp=0x{z0.WritePointer:x}, z1={z1.Condition} wp=0x{z1.WritePointer:x})");
    }

    internal static Superblock? TryReadSuperblockMirror(
        IBlockDevice dev,
        IZonedBlockDevice zd,
        int mirror,
        out bool mirrorExists,
        out Exception? error)
    {
        error = null;
        var zinfo = zd.ZonedInfo;
        if (!SbLogExists(in zinfo, mirror))
        {
            mirrorExists = false;
            return null;
        }
        mirrorExists = true;
        ulong expectedBytenr = (ulong)BtrfsConstants.SuperblockOffsets[mirror];
        ulong sbZoneStart = SbZoneNumber(zinfo.ZoneSize, mirror) * zinfo.ZoneSize;
        var zones = zd.ReportZones(sbZoneStart, NrSbLogZones);
        if (zones.Length < 2)
        {
            mirrorExists = false;
            return null;
        }

        var buf = new byte[BtrfsConstants.SuperblockSize];
        if (zones[0].Type == ZoneType.Conventional || zones[1].Type == ZoneType.Conventional)
        {
            var conv = zones[0].Type == ZoneType.Conventional ? zones[0] : zones[1];
            Superblock? best = null;
            Span<ulong> offsets = stackalloc ulong[2];
            int count = 1;
            offsets[0] = conv.Start;
            if (mirror == 0 && conv.Start == 0 && (ulong)BtrfsConstants.SuperblockOffset0 + BtrfsConstants.SuperblockSize <= conv.Start + conv.Capacity)
                offsets[count++] = (ulong)BtrfsConstants.SuperblockOffset0;

            for (int i = 0; i < count; i++)
            {
                try
                {
                    dev.ReadAt(buf, (long)offsets[i]);
                    var sb = Superblock.Parse(buf, expectedBytenr);
                    if (best is null || sb.Generation > best.Generation)
                        best = sb;
                }
                catch (Exception ex)
                {
                    error = ex;
                }
            }
            if (best is not null) error = null;
            return best;
        }

        try
        {
            var (wp, _, emptyBoth) = SbLogWritePointer(dev, zones, expectedBytenr);
            if (emptyBoth)
            {
                error = new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs zoned: SB mirror {mirror} zones are empty");
                return null;
            }
            ulong readOff;
            if (wp == zones[0].Start)
                readOff = zones[1].Start + zones[1].Capacity - BtrfsConstants.SuperblockSize;
            else if (wp == zones[1].Start)
                readOff = zones[0].Start + zones[0].Capacity - BtrfsConstants.SuperblockSize;
            else
                readOff = wp - BtrfsConstants.SuperblockSize;

            dev.ReadAt(buf, (long)readOff);
            return Superblock.Parse(buf, expectedBytenr);
        }
        catch (Exception ex)
        {
            var fallback = ScanBestSuperblockInPair(dev, zones, expectedBytenr);
            if (fallback is not null)
                return fallback;
            error = ex;
            return null;
        }
    }

    private static Superblock? ScanBestSuperblockInPair(IBlockDevice dev, ZoneInfo[] zones, ulong expectedBytenr)
    {
        var buf = new byte[BtrfsConstants.SuperblockSize];
        Superblock? best = null;
        foreach (var z in zones)
        {
            if (z.Condition is ZoneCondition.Empty or ZoneCondition.Offline)
                continue;
            ulong end = z.Condition == ZoneCondition.Full || z.WritePointer > z.Start + z.Capacity
                ? z.Start + z.Capacity
                : z.WritePointer;
            if (end < z.Start + BtrfsConstants.SuperblockSize)
                continue;
            ulong slots = (end - z.Start) / BtrfsConstants.SuperblockSize;
            ulong check = Math.Min(slots, 16UL);
            for (ulong k = 1; k <= check; k++)
            {
                try
                {
                    dev.ReadAt(buf, (long)(end - k * BtrfsConstants.SuperblockSize));
                    var sb = Superblock.Parse(buf, expectedBytenr);
                    if (best is null || sb.Generation > best.Generation)
                        best = sb;
                    break;
                }
                catch { }
            }
        }
        return best;
    }

    internal static Superblock ReadBestSuperblock(IBlockDevice dev, IZonedBlockDevice zd)
    {
        Superblock? best = null;
        Exception? lastErr = null;
        for (int mirror = 0; mirror < BtrfsConstants.SuperblockOffsets.Length; mirror++)
        {
            var sb = TryReadSuperblockMirror(dev, zd, mirror, out bool exists, out var err);
            if (!exists) continue;
            if (sb is not null && (best is null || sb.Generation > best.Generation))
                best = sb;
            else if (err is not null)
                lastErr = err;
        }
        if (best is null)
            throw lastErr is not null
                ? new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs zoned: no valid superblock found: {lastErr.Message}", lastErr)
                : new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs zoned: no superblock log zones found");
        return best;
    }

    internal static void EnsureOpenZoneSlot(IZonedBlockDevice zd, ulong targetZoneStart)
    {
        var zinfo = zd.ZonedInfo;
        if (zinfo.MaxOpenZones == 0)
            return;
        var zones = zd.ReportZones(0, zinfo.NumZones);
        int openCount = 0;
        ulong victim = ulong.MaxValue;
        ulong reservedVictim = ulong.MaxValue;
        foreach (var z in zones)
        {
            if (z.Type == ZoneType.Conventional) continue;
            if (!z.IsOpen) continue;
            openCount++;
            if (z.Start == targetZoneStart)
                return;
            if (!IsReservedZone(z.Start, zinfo.ZoneSize))
            {
                if (victim == ulong.MaxValue) victim = z.Start;
            }
            else if (reservedVictim == ulong.MaxValue)
            {
                reservedVictim = z.Start;
            }
        }
        if (openCount < zinfo.MaxOpenZones)
            return;
        ulong toClose = victim != ulong.MaxValue ? victim : reservedVictim;
        if (toClose != ulong.MaxValue)
            zd.CloseZone(toClose);
    }

    internal static void WriteSuperblock(
        IBlockDevice dev,
        IZonedBlockDevice zd,
        Superblock sb,
        BtrfsMetrics? metrics,
        BtrfsEventLog? eventLog)
    {
        var zinfo = zd.ZonedInfo;
        ulong devId = sb.DevItem.DevId;

        for (int mirror = 0; mirror < BtrfsConstants.SuperblockOffsets.Length; mirror++)
        {
            if (!SbLogExists(in zinfo, mirror))
                break;

            ulong expectedBytenr = (ulong)BtrfsConstants.SuperblockOffsets[mirror];
            byte[] rawSb = sb.Marshal(expectedBytenr);
            ulong sbZoneStart = SbZoneNumber(zinfo.ZoneSize, mirror) * zinfo.ZoneSize;
            var zones = zd.ReportZones(sbZoneStart, NrSbLogZones);
            if (zones.Length < 2)
                break;

            if (zones[0].Type == ZoneType.Conventional)
            {
                dev.WriteAt(rawSb, (long)zones[0].Start);
                if (mirror == 0 && zones[0].Start == 0 && (ulong)BtrfsConstants.SuperblockOffset0 + BtrfsConstants.SuperblockSize <= zones[0].Start + zones[0].Capacity)
                    dev.WriteAt(rawSb, BtrfsConstants.SuperblockOffset0);
                if (metrics is not null) Interlocked.Increment(ref metrics.ZonedSbLogWrites);
                continue;
            }
            if (zones[1].Type == ZoneType.Conventional)
            {
                dev.WriteAt(rawSb, (long)zones[1].Start);
                if (metrics is not null) Interlocked.Increment(ref metrics.ZonedSbLogWrites);
                continue;
            }

            var (wp, resetIdx, _) = SbLogWritePointer(dev, zones, expectedBytenr);
            var targetZone = (wp >= zones[1].Start && wp <= zones[1].Start + zones[1].Capacity) ? zones[1] : zones[0];
            if (resetIdx >= 0)
            {
                var rz = zones[resetIdx];
                zd.ResetZone(rz.Start);
                if (metrics is not null) Interlocked.Increment(ref metrics.ZonedResets);
                eventLog?.LogZonedZoneReset(devId, rz.Start, rz.Start / zinfo.ZoneSize, "sb_log_wrap");
                targetZone = rz;
                wp = rz.Start;
            }
            else if (wp == targetZone.Start && targetZone.Condition != ZoneCondition.Empty)
            {
                zd.ResetZone(targetZone.Start);
                if (metrics is not null) Interlocked.Increment(ref metrics.ZonedResets);
                eventLog?.LogZonedZoneReset(devId, targetZone.Start, targetZone.Start / zinfo.ZoneSize, "sb_log_wrap");
            }

            EnsureOpenZoneSlot(zd, targetZone.Start);
            try
            {
                dev.WriteAt(rawSb, (long)wp);
            }
            catch (ZonedDeviceException zex)
            {
                if (metrics is not null) Interlocked.Increment(ref metrics.ZonedWpErrors);
                eventLog?.LogZonedWpError(devId, wp, targetZone.WritePointer, BtrfsConstants.SuperblockSize, zex.Message);
                throw;
            }
            if (metrics is not null) Interlocked.Increment(ref metrics.ZonedSbLogWrites);
        }
    }

    internal static void WritePhysical(
        IBlockDevice dev,
        IZonedBlockDevice zd,
        ulong devId,
        ulong physOff,
        ReadOnlySpan<byte> data,
        BtrfsMetrics? metrics,
        BtrfsEventLog? eventLog)
    {
        if (data.IsEmpty)
            return;
        var zinfo = zd.ZonedInfo;
        ulong zoneStart = (physOff / zinfo.ZoneSize) * zinfo.ZoneSize;
        var zones = zd.ReportZones(zoneStart, 1);
        if (zones.Length == 0 || zones[0].Start != zoneStart)
            throw new IOException($"btrfs zoned: zone 0x{zoneStart:x} not found on devid={devId}");

        var z = zones[0];
        if (z.Type == ZoneType.Conventional)
        {
            dev.WriteAt(data, (long)physOff);
            return;
        }

        if (physOff < z.WritePointer)
        {
            string msg = $"UNALIGNED WRITE COMMAND: devid={devId} zone 0x{zoneStart:x} write at 0x{physOff:x} behind wp 0x{z.WritePointer:x}";
            if (metrics is not null) Interlocked.Increment(ref metrics.ZonedWpErrors);
            eventLog?.LogZonedWpError(devId, physOff, z.WritePointer, (ulong)data.Length, msg);
            throw new ZonedDeviceException(ZonedErrorKind.UnalignedWrite, msg);
        }

        EnsureOpenZoneSlot(zd, zoneStart);

        if (physOff > z.WritePointer)
        {
            ulong gap = physOff - z.WritePointer;
            const int padChunk = 256 * 1024;
            int rentLen = (int)Math.Min(gap, (ulong)padChunk);
            byte[] zeros = ArrayPool<byte>.Shared.Rent(rentLen);
            try
            {
                zeros.AsSpan(0, rentLen).Clear();
                ulong cur = z.WritePointer;
                while (cur < physOff)
                {
                    int step = (int)Math.Min((ulong)rentLen, physOff - cur);
                    try
                    {
                        dev.WriteAt(zeros.AsSpan(0, step), (long)cur);
                    }
                    catch (ZonedDeviceException zex)
                    {
                        if (metrics is not null) Interlocked.Increment(ref metrics.ZonedWpErrors);
                        eventLog?.LogZonedWpError(devId, cur, cur, (ulong)step, zex.Message);
                        throw;
                    }
                    cur += (ulong)step;
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(zeros);
            }
        }

        try
        {
            dev.WriteAt(data, (long)physOff);
        }
        catch (ZonedDeviceException zex)
        {
            if (metrics is not null) Interlocked.Increment(ref metrics.ZonedWpErrors);
            eventLog?.LogZonedWpError(devId, physOff, z.WritePointer, (ulong)data.Length, zex.Message);
            throw;
        }
    }

    internal static void WriteLogical(
        BtrfsFileSystem fs,
        ChunkMap chunks,
        ulong logical,
        ReadOnlySpan<byte> data)
    {
        if (!fs.IsZoned)
        {
            chunks.WriteLogical(fs.Devices, logical, data);
            return;
        }
        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        ulong pos = 0;
        while (pos < (ulong)data.Length)
        {
            var chunk = chunks.FindChunk(logical + pos, (ulong)data.Length - pos);
            int repCount = ChunkMap.MapStripeSegment(chunk, logical + pos, (ulong)data.Length - pos, reps, out ulong segLen);
            var slice = data.Slice((int)pos, (int)segLen);
            for (int r = 0; r < repCount; r++)
            {
                var dev = fs.Devices.GetDevice(reps[r].DevId);
                var zd = ZonedFormatting.AsZoned(dev);
                if (zd is not null)
                    WritePhysical(dev, zd, reps[r].DevId, (ulong)reps[r].PhysOffset, slice, fs.Metrics, fs.Options.EventLog);
                else
                    dev.WriteAt(slice, reps[r].PhysOffset);
            }
            pos += segLen;
        }
    }

    internal static bool IsPhysicalOffsetSequential(IBlockDevice dev, ulong physOff)
    {
        var zd = ZonedFormatting.AsZoned(dev);
        if (zd is null) return false;
        var zinfo = zd.ZonedInfo;
        ulong zoneStart = (physOff / zinfo.ZoneSize) * zinfo.ZoneSize;
        try
        {
            var zones = zd.ReportZones(zoneStart, 1);
            return zones.Length == 0 || zones[0].IsSequential;
        }
        catch
        {
            return true;
        }
    }

    internal static void RefreshActiveZones(BtrfsFileSystem fs)
    {
        if (!fs.IsZoned) return;
        long active = 0;
        foreach (var m in fs.Devices.Members)
        {
            var zd = ZonedFormatting.AsZoned(m.Device);
            if (zd is null) continue;
            try
            {
                var zones = zd.ReportZones(0, zd.ZonedInfo.NumZones);
                foreach (var z in zones)
                {
                    if (z.Type != ZoneType.Conventional && z.IsActive)
                        active++;
                }
            }
            catch { }
        }
        Volatile.Write(ref fs.Metrics.ZonedActiveZones, active);
    }

    internal static void ResetFreedStripes(BtrfsFileSystem fs, IReadOnlyList<(ulong DevId, ulong Offset)>? freedStripes, string reason = "bg_reclaim")
    {
        if (!fs.IsZoned || freedStripes is null || freedStripes.Count == 0)
            return;
        foreach (var (devId, offset) in freedStripes)
        {
            var dev = fs.Devices.GetDevice(devId);
            if (dev.ReadOnly) continue;
            var zd = ZonedFormatting.AsZoned(dev);
            if (zd is null) continue;
            var zones = zd.ReportZones(offset, 1);
            if (zones.Length == 0 || !zones[0].IsSequential) continue;
            if (zones[0].Condition == ZoneCondition.Empty && zones[0].WritePointer == zones[0].Start)
                continue;
            zd.ResetZone(offset);
            Interlocked.Increment(ref fs.Metrics.ZonedResets);
            fs.Options.EventLog?.LogZonedZoneReset(devId, offset, offset / fs.ZoneSize, reason);
        }
        RefreshActiveZones(fs);
    }

    internal static void InitBlockGroupState(BtrfsFileSystem fs, ChunkMap chunks, BlockGroupState bg)
    {
        if (!fs.IsZoned) return;
        var chunk = chunks.FindChunk(bg.Item.Start, bg.Item.Length);
        if (!ProfileSupported(chunk.Type, fs.CurrentSnapshotSafeHasRst()))
            throw new BtrfsException(BtrfsErrorKind.Unsupported,
                $"btrfs zoned: BG 0x{bg.Item.Start:x} uses unsupported profile {BtrfsFormatting.BlockGroupFlagsString(chunk.Type)}");
        if (bg.Item.Length % fs.ZoneSize != 0)
            throw new BtrfsException(BtrfsErrorKind.CorruptData,
                $"btrfs zoned: unaligned BG 0x{bg.Item.Start:x} length 0x{bg.Item.Length:x} (zone_size=0x{fs.ZoneSize:x})");

        ulong maxAllocRel = bg.Allocated.Count > 0 ? bg.Allocated[^1].End - bg.Item.Start : 0;
        ulong minCap = bg.Item.Length;
        bool hasSeq = false;
        ulong seqAllocOff = 0;
        bool seqSet = false;

        foreach (var s in chunk.Stripes)
        {
            var dev = fs.Devices.GetDevice(s.DevId);
            var zd = ZonedFormatting.AsZoned(dev)
                ?? throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs zoned: devid={s.DevId} is not a ZonedBlockDevice");
            if (s.Offset % fs.ZoneSize != 0)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs zoned: stripe offset 0x{s.Offset:x} unaligned to zone_size 0x{fs.ZoneSize:x}");

            var zones = zd.ReportZones(s.Offset, 1);
            if (zones.Length == 0)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs zoned: zone 0x{s.Offset:x} missing on devid={s.DevId}");
            var z = zones[0];
            if (z.Condition == ZoneCondition.Offline)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs zoned: zone 0x{s.Offset:x} on devid={s.DevId} is offline");

            ulong stripeCap = z.Capacity;
            if ((chunk.Type & BtrfsConstants.BlockGroupRaid0) != 0 && chunk.Stripes.Length > 0)
                stripeCap = z.Capacity * (ulong)chunk.Stripes.Length;
            else if ((chunk.Type & BtrfsConstants.BlockGroupRaid10) != 0 && chunk.SubStripes > 0)
                stripeCap = z.Capacity * (ulong)(chunk.Stripes.Length / chunk.SubStripes);
            if (stripeCap < minCap)
                minCap = stripeCap;

            if (!z.IsSequential)
                continue;
            hasSeq = true;
            ulong off = z.Condition switch
            {
                ZoneCondition.Empty => 0,
                ZoneCondition.Full => z.Capacity,
                _ => z.WritePointer > z.Start ? z.WritePointer - z.Start : 0,
            };
            if ((chunk.Type & (BtrfsConstants.BlockGroupRaid0 | BtrfsConstants.BlockGroupRaid10)) != 0)
                off = maxAllocRel;
            if (!seqSet || off > seqAllocOff)
            {
                seqAllocOff = off;
                seqSet = true;
            }
        }

        bg.IsSequential = hasSeq;
        bg.ZoneCapacity = minCap;
        if (hasSeq)
        {
            if (maxAllocRel > seqAllocOff)
                throw new BtrfsException(BtrfsErrorKind.CorruptData,
                    $"btrfs zoned: BG 0x{bg.Item.Start:x} highest allocated offset 0x{maxAllocRel:x} exceeds physical wp 0x{seqAllocOff:x}");
            bg.AllocOffset = seqAllocOff;
        }
        else
        {
            bg.AllocOffset = maxAllocRel;
        }
        bg.HintCursor = bg.Item.Start + bg.AllocOffset;
    }
}
