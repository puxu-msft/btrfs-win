using System.Buffers;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

public sealed class ScrubReport
{
    public int TreeBlocksChecked { get; set; }
    public int TreeReplicasChecked { get; set; }
    public int DataExtentsChecked { get; set; }
    public long DataSectorsChecked { get; set; }
    public int MetadataErrors { get; set; }
    public int DataErrors { get; set; }
    public int ParityErrors { get; set; }
    public int ParityRepaired { get; set; }
    public int RepairedCount { get; set; }
    public int UnrepairableCount { get; set; }
    public int TotalErrors => MetadataErrors + DataErrors + ParityErrors;
}

public sealed class DiscardReport
{
    public int RangesDiscarded { get; set; }
    public int RangesSkipped { get; set; }
    public ulong BytesDiscarded { get; set; }
}

public sealed class BalanceOptions
{
    public ulong? DataConvertProfile { get; init; }
    public ulong? MetadataConvertProfile { get; init; }
    public int DataUsageMaxPct { get; init; } = 100;
    public bool? BalanceData { get; init; }
    public bool? BalanceMeta { get; init; }
}

public sealed class BalanceReport
{
    public int DataChunksRelocated { get; set; }
    public int DataExtentsRelocated { get; set; }
    public int MetadataChunksRelocated { get; set; }
    public int MetadataBlocksRelocated { get; set; }
    public int SystemChunksRelocated { get; set; }
    public int ChunksRemoved { get; set; }
}

public sealed partial class BtrfsFileSystem
{
    // --- Online Scrub (All Replicas Verification + Repair) ---

    public ScrubReport Scrub(bool repair = false) =>
        ScrubWithControl(repair, CancellationToken.None, null);

    public ScrubReport ScrubWithControl(bool repair, CancellationToken ct, Action<ScrubProgress>? onProgress)
    {
        if (repair && ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot run scrub -repair on read-only filesystem");
        if (ct.IsCancellationRequested)
            throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online scrub cancelled");

        if (repair)
        {
            ThrowIfStickyWriteError();
            Dictionary<ulong, int>? zonedDataReloc = null;
            Dictionary<ulong, int>? zonedMetaReloc = null;
            ScrubReport rep;
            lock (_commitLock)
            {
                ThrowIfStickyWriteError();
                CommitStagedAndDirtyAlreadyLocked(syncToDisk: true);
                rep = ScrubCore(_committedSnap, repair: true, ct, onProgress, out zonedDataReloc, out zonedMetaReloc);
            }
            if (IsZoned && (zonedDataReloc is { Count: > 0 } || zonedMetaReloc is { Count: > 0 }))
            {
                ApplyZonedScrubRelocations(rep, zonedDataReloc, zonedMetaReloc);
            }
            return rep;
        }

        if (!ReadOnly)
            Flush();
        using var lease = AcquireSnapshotLease();
        return ScrubCore(lease.Snapshot, repair: false, ct, onProgress, out _, out _);
    }

    private readonly record struct Raid56TreeExpect(byte Level, ulong Gen, DiskKey? FirstKey);

    private void ApplyZonedScrubRelocations(
        ScrubReport report,
        Dictionary<ulong, int>? zonedDataReloc,
        Dictionary<ulong, int>? zonedMetaReloc)
    {
        if (zonedDataReloc is not null)
        {
            foreach (var (bgStart, cnt) in zonedDataReloc)
            {
                try
                {
                    var bg = BlockGroups().FirstOrDefault(b => b.Start == bgStart);
                    if (bg is null) { report.UnrepairableCount += cnt; continue; }
                    RelocateSingleDataBlockGroup(bg.Start, bg.Length, bg.Flags & BtrfsConstants.BlockGroupProfileMask);
                    report.RepairedCount += cnt;
                }
                catch
                {
                    report.UnrepairableCount += cnt;
                }
            }
        }
        if (zonedMetaReloc is not null)
        {
            foreach (var (bgStart, cnt) in zonedMetaReloc)
            {
                try
                {
                    var bg = BlockGroups().FirstOrDefault(b => b.Start == bgStart);
                    if (bg is null) { report.UnrepairableCount += cnt; continue; }
                    ulong targetProf = bg.Flags & BtrfsConstants.BlockGroupProfileMask;
                    bool hasOtherMeta = BlockGroups().Any(b =>
                        b.Start != bgStart &&
                        (b.Flags & BtrfsConstants.BlockGroupMetadata) != 0 &&
                        (b.Flags & BtrfsConstants.BlockGroupProfileMask) == targetProf);
                    if (!hasOtherMeta)
                    {
                        RunTx(tx => tx.AllocateNewChunk(BtrfsConstants.BlockGroupMetadata, targetProf), forceSync: true);
                    }
                    var excluded = new HashSet<ulong> { bgStart };
                    RunTx(tx =>
                    {
                        tx.SkipQuotaEnforcement = true;
                        tx.ExcludedBgs = excluded;
                        tx.PreferredMetadataProfile = targetProf;
                        tx.RelocateTreeExcludedBgs = excluded;
                        var snap0 = tx.BaseSnap;
                        foreach (ulong svId in snap0.Subvols.Keys.OrderBy(k => k))
                            tx.Tree(svId, allowReadOnlySubvol: true).ForceRelocateNodesInExcludedBgs(excluded);
                        foreach (ulong extraId in snap0.ExtraRoots.Keys.OrderBy(k => k))
                            tx.Tree(extraId).ForceRelocateNodesInExcludedBgs(excluded);
                        tx.Tree(BtrfsConstants.CsumTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                        tx.Tree(BtrfsConstants.DevTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                        if (snap0.HasUuidTree) tx.Tree(BtrfsConstants.UuidTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                        if (snap0.HasQuotaTree) tx.Tree(BtrfsConstants.QuotaTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                        if (snap0.HasRaidStripeTree) tx.Tree(BtrfsConstants.RaidStripeTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                        if (snap0.HasFreeSpace) tx.Tree(BtrfsConstants.FreeSpaceTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                        if (snap0.HasBlockGroup) tx.Tree(BtrfsConstants.BlockGroupTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                        tx.Tree(BtrfsConstants.ExtentTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                        tx.Tree(BtrfsConstants.RootTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                    }, forceSync: true);
                    RunTx(tx =>
                    {
                        var st = tx.Alloc.FindBg(bgStart);
                        if (st is not null && st.Item.Used == 0 && st.Allocated.Count == 0 && st.Pinned.Count == 0 && st.PinnedByGen.Count == 0)
                            tx.RemoveEmptyChunk(bgStart);
                    }, forceSync: true);
                    report.RepairedCount += cnt;
                }
                catch
                {
                    report.UnrepairableCount += cnt;
                }
            }
        }
        NodeCache.Clear();
        _compressedExtentCache.Clear();
    }

    private ScrubReport ScrubCore(
        FsSnapshot snap,
        bool repair,
        CancellationToken ct,
        Action<ScrubProgress>? onProgress,
        out Dictionary<ulong, int>? zonedDataReloc,
        out Dictionary<ulong, int>? zonedMetaReloc)
    {
        var report = new ScrubReport();
        var visitedTrees = new HashSet<ulong>();
        var dirtyDevIds = new HashSet<ulong>();
        var raid56TreeBlocks = new Dictionary<ulong, Raid56TreeExpect>();
        ulong totalChunks = (ulong)Math.Max(1, snap.ChunksMap.Chunks.Length);
        ulong bytesScrubbed = 0;
        zonedDataReloc = IsZoned && repair ? new Dictionary<ulong, int>() : null;
        zonedMetaReloc = IsZoned && repair ? new Dictionary<ulong, int>() : null;
        var localZonedMeta = zonedMetaReloc;

        void Emit(ulong left) => onProgress?.Invoke(new ScrubProgress(totalChunks, left, bytesScrubbed, report));
        Emit(totalChunks);

        void SyncHealedIfNeeded()
        {
            if (repair && dirtyDevIds.Count > 0)
            {
                foreach (ulong devId in dirtyDevIds)
                    Devices.GetDevice(devId).Sync();
                NodeCache.Clear();
                _compressedExtentCache.Clear();
                dirtyDevIds.Clear();
            }
        }

        try
        {
            void ScrubRoot(ulong rootBytenr, byte expectedLevel, ulong expectedGen)
            {
                if (rootBytenr == 0)
                    return;
                ScrubTreeRecursive(snap, rootBytenr, expectedLevel, expectedGen, null, visitedTrees, raid56TreeBlocks, repair, report, dirtyDevIds, ct, ref bytesScrubbed, Emit, totalChunks, localZonedMeta);
            }

            // 1. Scrub all metadata trees across EVERY physical replica with generation/level/firstKey verification.
            ScrubRoot(snap.Sb.Root, snap.Sb.RootLevel, snap.Sb.Generation);
            ScrubRoot(snap.Sb.ChunkRoot, snap.Sb.ChunkRootLevel, snap.Sb.ChunkRootGeneration);
            ScrubRoot(snap.ExtentRoot.Bytenr, snap.ExtentRoot.Level, snap.ExtentRoot.Generation);
            ScrubRoot(snap.DevRoot.Bytenr, snap.DevRoot.Level, snap.DevRoot.Generation);
            ScrubRoot(snap.CsumRoot.Bytenr, snap.CsumRoot.Level, snap.CsumRoot.Generation);
            if (snap.HasFreeSpace) ScrubRoot(snap.FreeSpaceRoot.Bytenr, snap.FreeSpaceRoot.Level, snap.FreeSpaceRoot.Generation);
            if (snap.HasBlockGroup) ScrubRoot(snap.BlockGroupRoot.Bytenr, snap.BlockGroupRoot.Level, snap.BlockGroupRoot.Generation);
            if (snap.HasUuidTree) ScrubRoot(snap.UuidRoot.Bytenr, snap.UuidRoot.Level, snap.UuidRoot.Generation);
            if (snap.HasQuotaTree) ScrubRoot(snap.QuotaRoot.Bytenr, snap.QuotaRoot.Level, snap.QuotaRoot.Generation);
            if (snap.HasRaidStripeTree) ScrubRoot(snap.RaidStripeRoot.Bytenr, snap.RaidStripeRoot.Level, snap.RaidStripeRoot.Generation);
            foreach (var (_, extraRi) in snap.ExtraRoots)
                ScrubRoot(extraRi.Bytenr, extraRi.Level, extraRi.Generation);
            foreach (var (_, ri) in snap.Subvols)
                ScrubRoot(ri.Bytenr, ri.Level, ri.Generation);

            // 2. Scrub all committed data extents in EXTENT_TREE across EVERY physical replica.
            var dataExtents = new List<(ulong Bytenr, ulong Length)>();
            var raid56DataExtents = new List<(ulong Bytenr, ulong Length)>();
            ScanRangeSnap(
                snap,
                snap.ExtentRoot.Bytenr,
                new DiskKey(0, 0, 0),
                new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                item =>
                {
                    if (item.Key.Type != BtrfsConstants.ExtentItemKey)
                        return true;
                    var ei = ExtentItem.Parse(item.Key, item.Span, snap.Sb.NodeSize);
                    if ((ei.Flags & BtrfsConstants.ExtentFlagData) != 0)
                    {
                        var sp = (item.Key.ObjectId, item.Key.Offset);
                        var ch = snap.ChunksMap.FindChunk(sp.ObjectId, sp.Offset);
                        if (Raid56.IsRaid56Profile(ch.Type))
                            raid56DataExtents.Add(sp);
                        else
                            dataExtents.Add(sp);
                    }
                    return true;
                });

            ulong sectorSize = snap.Sb.SectorSize;
            int sectorSizeInt = (int)sectorSize;
            ushort csumType = snap.Sb.CsumType;
            int csumSz = Checksums.CsumSize(csumType);
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];

            int totalExtents = dataExtents.Count;
            for (int extIdx = 0; extIdx < totalExtents; extIdx++)
            {
                if (ct.IsCancellationRequested)
                    throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online scrub cancelled");
                var (extStart, extLen) = dataExtents[extIdx];
                report.DataExtentsChecked++;
                bytesScrubbed += extLen;
                int numSectors = checked((int)(extLen / sectorSize));
                if (numSectors <= 0)
                    continue;

                int csumBytesLen = numSectors * csumSz;
                byte[] csumRented = ArrayPool<byte>.Shared.Rent(csumBytesLen);
                try
                {
                    Span<byte> expectedCsums = csumRented.AsSpan(0, csumBytesLen);
                    if (!TryLookupDataCsumsSnap(snap, extStart, numSectors, csumSz, expectedCsums))
                    {
                        // NODATASUM extent (no CSUM_TREE entries): skip checksum verification.
                        continue;
                    }

                    var chunk = snap.ChunksMap.FindChunk(extStart, extLen);
                    ulong pos = 0;

                    while (pos < extLen)
                    {
                        int repCount = ResolveDataSegmentSnap(snap, chunk, extStart + pos, extLen - pos, reps, out ulong segLen);
                        int segLenInt = checked((int)segLen);
                        int startSec = (int)(pos / sectorSize);
                        int segSectors = segLenInt / sectorSizeInt;
                        report.DataSectorsChecked += segSectors;

                        // Read every replica for this stripe segment.
                        var repBufs = new byte[repCount][];
                        var repIoOk = new bool[repCount];
                        for (int r = 0; r < repCount; r++)
                        {
                            repBufs[r] = ArrayPool<byte>.Shared.Rent(segLenInt);
                            try
                            {
                                Devices.GetDevice(reps[r].DevId).ReadAt(repBufs[r].AsSpan(0, segLenInt), reps[r].PhysOffset);
                                repIoOk[r] = true;
                            }
                            catch
                            {
                                repIoOk[r] = false;
                            }
                        }

                        try
                        {
                            for (int s = 0; s < segSectors; s++)
                            {
                                int secOff = s * sectorSizeInt;
                                ReadOnlySpan<byte> exp = expectedCsums.Slice((startSec + s) * csumSz, csumSz);

                                int goodIdx = -1;
                                int badMask = 0;
                                for (int r = 0; r < repCount; r++)
                                {
                                    bool valid = false;
                                    if (repIoOk[r])
                                    {
                                        try
                                        {
                                            Checksums.VerifySectorCsum(
                                                csumType,
                                                repBufs[r].AsSpan(secOff, sectorSizeInt),
                                                exp,
                                                extStart + pos + (ulong)secOff);
                                            valid = true;
                                        }
                                        catch
                                        {
                                            valid = false;
                                        }
                                    }
                                    if (valid)
                                    {
                                        if (goodIdx < 0) goodIdx = r;
                                    }
                                    else
                                    {
                                        badMask |= 1 << r;
                                        report.DataErrors++;
                                    }
                                }

                                if (badMask != 0)
                                {
                                    if (goodIdx < 0)
                                    {
                                        report.UnrepairableCount++;
                                    }
                                    else if (repair)
                                    {
                                        ReadOnlySpan<byte> goodSec = repBufs[goodIdx].AsSpan(secOff, sectorSizeInt);
                                        for (int r = 0; r < repCount; r++)
                                        {
                                            if ((badMask & (1 << r)) == 0) continue;
                                            try
                                            {
                                                var devR = Devices.GetDevice(reps[r].DevId);
                                                if (IsZoned && BtrfsZoned.IsPhysicalOffsetSequential(devR, (ulong)(reps[r].PhysOffset + secOff)))
                                                {
                                                    var ch = snap.ChunksMap.FindChunk(extStart, extLen);
                                                    zonedDataReloc![ch.Logical] = zonedDataReloc.GetValueOrDefault(ch.Logical) + 1;
                                                    continue;
                                                }
                                                devR.WriteAt(goodSec, reps[r].PhysOffset + secOff);
                                                dirtyDevIds.Add(reps[r].DevId);
                                                report.RepairedCount++;
                                            }
                                            catch
                                            {
                                                report.UnrepairableCount++;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        finally
                        {
                            for (int r = 0; r < repCount; r++)
                                ArrayPool<byte>.Shared.Return(repBufs[r]);
                        }

                        pos += segLen;
                    }
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(csumRented);
                }

                if (totalExtents > 0 && ((extIdx + 1) % 8 == 0 || extIdx + 1 == totalExtents))
                {
                    ulong rem = (ulong)(totalExtents - (extIdx + 1));
                    Emit((rem * totalChunks) / (ulong)totalExtents);
                }
            }

            // 3. Full-Stripe RAID5/6 scrub & repair pass (SYSTEM/METADATA/DATA/MIXED).
            if (raid56TreeBlocks.Count > 0 || raid56DataExtents.Count > 0)
            {
                ScrubRaid56Chunks(snap, raid56TreeBlocks, raid56DataExtents, repair, report, dirtyDevIds, ct, ref bytesScrubbed, () => Emit(1));
            }
            if (report.ParityErrors > 0)
                Interlocked.Add(ref Metrics.Raid56ScrubParityErrors, report.ParityErrors);
            if (report.ParityRepaired > 0)
                Interlocked.Add(ref Metrics.Raid56ScrubParityRepaired, report.ParityRepaired);

            SyncHealedIfNeeded();
            Emit(0);
            return report;
        }
        finally
        {
            SyncHealedIfNeeded();
        }
    }

    private enum Raid56ScrubUnitKind : byte { None, Tree, DataCsum, DataNoCsum }

    private struct Raid56ScrubUnit
    {
        public Raid56ScrubUnitKind Kind;
        public ulong Logical;
        public Raid56TreeExpect TreeExp;
        public byte[]? ExpCsum;
    }

    private void ScrubRaid56Chunks(
        FsSnapshot snap,
        Dictionary<ulong, Raid56TreeExpect> treeBlocks,
        List<(ulong Bytenr, ulong Length)> dataExtents,
        bool repair,
        ScrubReport report,
        HashSet<ulong> dirtyDevIds,
        CancellationToken ct,
        ref ulong bytesScrubbed,
        Action onStep)
    {
        ulong nodeSize = snap.Sb.NodeSize;
        ulong sectorSize = snap.Sb.SectorSize;
        ushort csumType = snap.Sb.CsumType;
        int csumSz = Checksums.CsumSize(csumType);
        byte[] metaUuid = snap.Sb.EffectiveMetadataUuid;

        foreach (var ch in snap.ChunksMap.Chunks)
        {
            if (!Raid56.IsRaid56Profile(ch.Type))
                continue;
            if (ct.IsCancellationRequested)
                throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online scrub cancelled");

            int nrData = Raid56.DataStripes(ch);
            int nrParity = Raid56.ParityCount(ch.Type);
            ulong sl = ch.StripeLen > 0 ? ch.StripeLen : Raid56.DefaultStripeLen;
            int slInt = checked((int)sl);
            ulong fullLen = (ulong)nrData * sl;

            ulong unitSize = (ch.Type & BtrfsConstants.BlockGroupData) != 0 ? sectorSize : nodeSize;
            if (unitSize == 0 || sl % unitSize != 0) unitSize = sectorSize;
            int unitSizeInt = checked((int)unitSize);
            int unitsPerStripe = (int)(sl / unitSize);

            var active = new Dictionary<ulong, Raid56ScrubUnit[,]>();
            Raid56ScrubUnit[,] GetStripeUnits(ulong sn)
            {
                if (!active.TryGetValue(sn, out var grid))
                {
                    grid = new Raid56ScrubUnit[nrData, unitsPerStripe];
                    active[sn] = grid;
                }
                return grid;
            }

            ulong chEnd = ch.Logical + ch.Length;
            foreach (var (bytenr, exp) in treeBlocks)
            {
                if (bytenr < ch.Logical || bytenr + nodeSize > chEnd) continue;
                ulong rel = bytenr - ch.Logical;
                ulong sn = rel / fullLen;
                ulong inFull = rel % fullLen;
                int dSlot = (int)(inFull / sl);
                int uIdx = (int)((inFull % sl) / unitSize);
                GetStripeUnits(sn)[dSlot, uIdx] = new Raid56ScrubUnit
                {
                    Kind = Raid56ScrubUnitKind.Tree,
                    Logical = bytenr,
                    TreeExp = exp,
                };
            }

            foreach (var (extStart, extLen) in dataExtents)
            {
                if (extStart < ch.Logical || extStart + extLen > chEnd) continue;
                report.DataExtentsChecked++;
                int numSectors = checked((int)((extLen + sectorSize - 1) / sectorSize));
                byte[]? expAll = null;
                bool hasAllCsums = false;
                if (numSectors > 0 && snap.CsumRoot.Bytenr != 0)
                {
                    expAll = new byte[numSectors * csumSz];
                    hasAllCsums = TryLookupDataCsumsSnap(snap, extStart, numSectors, csumSz, expAll);
                }
                for (int s = 0; s < numSectors; s++)
                {
                    ulong secLog = extStart + (ulong)s * sectorSize;
                    ulong rel = secLog - ch.Logical;
                    ulong sn = rel / fullLen;
                    ulong inFull = rel % fullLen;
                    int dSlot = (int)(inFull / sl);
                    int uIdx = (int)((inFull % sl) / unitSize);
                    byte[]? oneCsum = null;
                    if (hasAllCsums && expAll is not null)
                    {
                        oneCsum = expAll.AsSpan(s * csumSz, csumSz).ToArray();
                    }
                    else if (snap.CsumRoot.Bytenr != 0)
                    {
                        byte[] tmp = new byte[csumSz];
                        if (TryLookupDataCsumsSnap(snap, secLog, 1, csumSz, tmp))
                            oneCsum = tmp;
                    }
                    GetStripeUnits(sn)[dSlot, uIdx] = new Raid56ScrubUnit
                    {
                        Kind = oneCsum is not null ? Raid56ScrubUnitKind.DataCsum : Raid56ScrubUnitKind.DataNoCsum,
                        Logical = secLog,
                        ExpCsum = oneCsum,
                    };
                }
            }

            if (active.Count == 0) continue;

            var stripeNrs = active.Keys.Order().ToList();
            int totalSlots = nrData + nrParity;
            int slotP = nrData;
            int slotQ = nrData + 1;

            var dataBufs = new byte[nrData][];
            for (int j = 0; j < nrData; j++) dataBufs[j] = new byte[slInt];
            byte[] pBuf = new byte[slInt];
            byte[]? qBuf = nrParity == 2 ? new byte[slInt] : null;
            var uData = new byte[nrData][];
            for (int j = 0; j < nrData; j++) uData[j] = new byte[unitSizeInt];
            var uDataOpt = new byte[]?[nrData];
            var merged = new byte[nrData][];
            byte[] expP = new byte[unitSizeInt];
            byte[] expQ = new byte[unitSizeInt];
            byte[] recA = new byte[unitSizeInt];
            byte[] recB = new byte[unitSizeInt];
            byte[] uP = new byte[unitSizeInt];
            byte[] uQ = new byte[unitSizeInt];

            for (int si = 0; si < stripeNrs.Count; si++)
            {
                if (ct.IsCancellationRequested)
                    throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online scrub cancelled");
                ulong sn = stripeNrs[si];
                var rfs = Raid56.MapFullStripe(ch, sn);
                var ioErr = new bool[totalSlots];
                var devMissing = new bool[totalSlots];

                for (int j = 0; j < nrData; j++)
                {
                    if (!Devices.TryGetDevice(rfs.Data[j].DevId, out var dev) || dev is null)
                    {
                        ioErr[j] = true; devMissing[j] = true; continue;
                    }
                    try { dev.ReadAt(dataBufs[j], rfs.Data[j].PhysOff); }
                    catch { ioErr[j] = true; }
                }
                if (!Devices.TryGetDevice(rfs.P.DevId, out var pDev) || pDev is null)
                {
                    ioErr[slotP] = true; devMissing[slotP] = true;
                }
                else
                {
                    try { pDev.ReadAt(pBuf, rfs.P.PhysOff); }
                    catch { ioErr[slotP] = true; }
                }
                if (nrParity == 2)
                {
                    if (!Devices.TryGetDevice(rfs.Q.DevId, out var qDev) || qDev is null)
                    {
                        ioErr[slotQ] = true; devMissing[slotQ] = true;
                    }
                    else
                    {
                        try { qDev.ReadAt(qBuf!, rfs.Q.PhysOff); }
                        catch { ioErr[slotQ] = true; }
                    }
                }
                bytesScrubbed += (ulong)totalSlots * sl;

                var grid = active[sn];
                for (int uIdx = 0; uIdx < unitsPerStripe; uIdx++)
                {
                    bool hasAlloc = false;
                    for (int j = 0; j < nrData; j++)
                        if (grid[j, uIdx].Kind != Raid56ScrubUnitKind.None) { hasAlloc = true; break; }
                    if (!hasAlloc) continue;

                    int off = uIdx * unitSizeInt;
                    for (int j = 0; j < nrData; j++)
                    {
                        Buffer.BlockCopy(dataBufs[j], off, uData[j], 0, unitSizeInt);
                        uDataOpt[j] = ioErr[j] ? null : uData[j];
                    }
                    Buffer.BlockCopy(pBuf, off, uP, 0, unitSizeInt);
                    if (nrParity == 2) Buffer.BlockCopy(qBuf!, off, uQ, 0, unitSizeInt);

                    bool VerifySlot(int j, ReadOnlySpan<byte> cand)
                    {
                        var um = grid[j, uIdx];
                        if (um.Kind == Raid56ScrubUnitKind.Tree)
                        {
                            try
                            {
                                var n = TreeNode.ParseOwned(cand.ToArray(), csumType, metaUuid, um.Logical);
                                if (n.Header.Level != um.TreeExp.Level) return false;
                                if (um.TreeExp.Gen != 0 && n.Header.Generation != um.TreeExp.Gen) return false;
                                if (um.TreeExp.FirstKey.HasValue && n.FirstKey() != um.TreeExp.FirstKey.Value) return false;
                                return true;
                            }
                            catch { return false; }
                        }
                        if (um.Kind == Raid56ScrubUnitKind.DataCsum)
                            return Checksums.TryVerifySectorCsum(csumType, cand, um.ExpCsum!);
                        return true;
                    }

                    void RecordErr(int j)
                    {
                        if (grid[j, uIdx].Kind == Raid56ScrubUnitKind.Tree) report.MetadataErrors++;
                        else report.DataErrors++;
                    }
                    bool WriteSlot(Raid56StripeLoc loc, ReadOnlySpan<byte> data)
                    {
                        if (!Devices.TryGetDevice(loc.DevId, out var dev) || dev is null || dev.ReadOnly) return false;
                        try
                        {
                            dev.WriteAt(data, loc.PhysOff + off);
                            dirtyDevIds.Add(loc.DevId);
                            return true;
                        }
                        catch { return false; }
                    }

                    var badData = new List<int>(nrData);
                    for (int j = 0; j < nrData; j++)
                    {
                        var um = grid[j, uIdx];
                        if (um.Kind == Raid56ScrubUnitKind.Tree)
                        {
                            report.TreeBlocksChecked++;
                            report.TreeReplicasChecked++;
                        }
                        else if (um.Kind == Raid56ScrubUnitKind.DataCsum)
                        {
                            report.DataSectorsChecked++;
                        }
                        if (ioErr[j])
                            badData.Add(j);
                        else if ((um.Kind is Raid56ScrubUnitKind.Tree or Raid56ScrubUnitKind.DataCsum) && !VerifySlot(j, uData[j]))
                            badData.Add(j);
                    }

                    if (badData.Count == 0)
                    {
                        if (nrParity == 1)
                        {
                            Raid56.GenRaid5Parity(uData, unitSizeInt, expP);
                            if (ioErr[slotP] || !uP.AsSpan().SequenceEqual(expP))
                            {
                                report.ParityErrors++;
                                if (repair)
                                {
                                    if (!devMissing[slotP] && WriteSlot(rfs.P, expP)) { report.ParityRepaired++; report.RepairedCount++; }
                                    else report.UnrepairableCount++;
                                }
                            }
                        }
                        else
                        {
                            Raid56.GenRaid6Parity(uData, unitSizeInt, expP, expQ);
                            bool pOk = !ioErr[slotP] && uP.AsSpan().SequenceEqual(expP);
                            bool qOk = !ioErr[slotQ] && uQ.AsSpan().SequenceEqual(expQ);
                            if (pOk && qOk) continue;

                            if (!pOk && qOk)
                            {
                                report.ParityErrors++;
                                if (repair)
                                {
                                    if (!devMissing[slotP] && WriteSlot(rfs.P, expP)) { report.ParityRepaired++; report.RepairedCount++; }
                                    else report.UnrepairableCount++;
                                }
                            }
                            else if (pOk && !qOk)
                            {
                                report.ParityErrors++;
                                if (repair)
                                {
                                    if (!devMissing[slotQ] && WriteSlot(rfs.Q, expQ)) { report.ParityRepaired++; report.RepairedCount++; }
                                    else report.UnrepairableCount++;
                                }
                            }
                            else
                            {
                                int uniqueUnverified = -1;
                                byte[]? uniqueRec = null;
                                if (!ioErr[slotP] && !ioErr[slotQ])
                                {
                                    int matches = 0;
                                    for (int u = 0; u < nrData; u++)
                                    {
                                        var k = grid[u, uIdx].Kind;
                                        if (k is not (Raid56ScrubUnitKind.None or Raid56ScrubUnitKind.DataNoCsum)) continue;
                                        Raid56.RecoverRaid5Single(uDataOpt, uP, unitSizeInt, u, recA);
                                        for (int j = 0; j < nrData; j++) merged[j] = j == u ? recA : uData[j];
                                        Raid56.GenRaid6Parity(merged, unitSizeInt, recB, expQ);
                                        if (expQ.AsSpan().SequenceEqual(uQ))
                                        {
                                            matches++;
                                            uniqueUnverified = u;
                                            uniqueRec = recA.ToArray();
                                        }
                                    }
                                    if (matches != 1) uniqueUnverified = -1;
                                }
                                if (uniqueUnverified >= 0 && uniqueRec is not null)
                                {
                                    RecordErr(uniqueUnverified);
                                    if (repair)
                                    {
                                        if (!devMissing[uniqueUnverified] && WriteSlot(rfs.Data[uniqueUnverified], uniqueRec))
                                            report.RepairedCount++;
                                        else
                                            report.UnrepairableCount++;
                                    }
                                }
                                else
                                {
                                    Raid56.GenRaid6Parity(uData, unitSizeInt, expP, expQ);
                                    report.ParityErrors += 2;
                                    if (repair)
                                    {
                                        if (!devMissing[slotP] && WriteSlot(rfs.P, expP)) { report.ParityRepaired++; report.RepairedCount++; }
                                        else report.UnrepairableCount++;
                                        if (!devMissing[slotQ] && WriteSlot(rfs.Q, expQ)) { report.ParityRepaired++; report.RepairedCount++; }
                                        else report.UnrepairableCount++;
                                    }
                                }
                            }
                        }
                    }
                    else if (badData.Count == 1)
                    {
                        int badA = badData[0];
                        RecordErr(badA);
                        if (nrParity == 1)
                        {
                            if (ioErr[slotP])
                            {
                                report.ParityErrors++;
                                report.UnrepairableCount += 2;
                                continue;
                            }
                            Raid56.RecoverRaid5Single(uDataOpt, uP, unitSizeInt, badA, recA);
                            if (VerifySlot(badA, recA))
                            {
                                if (repair)
                                {
                                    if (!devMissing[badA] && WriteSlot(rfs.Data[badA], recA)) report.RepairedCount++;
                                    else report.UnrepairableCount++;
                                }
                            }
                            else report.UnrepairableCount++;
                        }
                        else
                        {
                            bool repairedA = false;
                            if (!ioErr[slotP])
                            {
                                Raid56.RecoverRaid5Single(uDataOpt, uP, unitSizeInt, badA, recA);
                                if (VerifySlot(badA, recA))
                                {
                                    repairedA = true;
                                    if (repair)
                                    {
                                        if (!devMissing[badA] && WriteSlot(rfs.Data[badA], recA)) report.RepairedCount++;
                                        else report.UnrepairableCount++;
                                    }
                                    for (int j = 0; j < nrData; j++) merged[j] = j == badA ? recA : uData[j];
                                    Raid56.GenRaid6Parity(merged, unitSizeInt, expP, expQ);
                                    if (ioErr[slotQ] || !uQ.AsSpan().SequenceEqual(expQ))
                                    {
                                        report.ParityErrors++;
                                        if (repair)
                                        {
                                            if (!devMissing[slotQ] && WriteSlot(rfs.Q, expQ)) { report.ParityRepaired++; report.RepairedCount++; }
                                            else report.UnrepairableCount++;
                                        }
                                    }
                                }
                            }
                            if (!repairedA && !ioErr[slotQ])
                            {
                                Raid56.RecoverRaid6Dual(uDataOpt, uP, uQ, unitSizeInt, badA, slotP, recA, recB);
                                if (VerifySlot(badA, recA))
                                {
                                    repairedA = true;
                                    report.ParityErrors++;
                                    if (repair)
                                    {
                                        if (!devMissing[badA] && WriteSlot(rfs.Data[badA], recA)) report.RepairedCount++;
                                        else report.UnrepairableCount++;
                                        if (!devMissing[slotP] && WriteSlot(rfs.P, recB)) { report.ParityRepaired++; report.RepairedCount++; }
                                        else report.UnrepairableCount++;
                                    }
                                }
                            }
                            if (!repairedA && !ioErr[slotP] && !ioErr[slotQ])
                            {
                                for (int u = 0; u < nrData; u++)
                                {
                                    if (u == badA) continue;
                                    var k = grid[u, uIdx].Kind;
                                    if (k is not (Raid56ScrubUnitKind.None or Raid56ScrubUnitKind.DataNoCsum)) continue;
                                    int fa = Math.Min(badA, u), fb = Math.Max(badA, u);
                                    Raid56.RecoverRaid6Dual(uDataOpt, uP, uQ, unitSizeInt, fa, fb, recA, recB);
                                    byte[] candBad = fb == badA ? recB : recA;
                                    byte[] candU = fb == badA ? recA : recB;
                                    if (VerifySlot(badA, candBad))
                                    {
                                        repairedA = true;
                                        RecordErr(u);
                                        if (repair)
                                        {
                                            if (!devMissing[badA] && WriteSlot(rfs.Data[badA], candBad)) report.RepairedCount++;
                                            else report.UnrepairableCount++;
                                            if (!devMissing[u] && WriteSlot(rfs.Data[u], candU)) report.RepairedCount++;
                                            else report.UnrepairableCount++;
                                        }
                                        break;
                                    }
                                }
                            }
                            if (!repairedA) report.UnrepairableCount++;
                        }
                    }
                    else if (badData.Count == 2)
                    {
                        int badA = badData[0], badB = badData[1];
                        RecordErr(badA);
                        RecordErr(badB);
                        if (nrParity < 2 || ioErr[slotP] || ioErr[slotQ])
                        {
                            report.UnrepairableCount += 2;
                            continue;
                        }
                        Raid56.RecoverRaid6Dual(uDataOpt, uP, uQ, unitSizeInt, badA, badB, recA, recB);
                        if (VerifySlot(badA, recA) && VerifySlot(badB, recB))
                        {
                            if (repair)
                            {
                                if (!devMissing[badA] && WriteSlot(rfs.Data[badA], recA)) report.RepairedCount++;
                                else report.UnrepairableCount++;
                                if (!devMissing[badB] && WriteSlot(rfs.Data[badB], recB)) report.RepairedCount++;
                                else report.UnrepairableCount++;
                            }
                        }
                        else
                        {
                            report.UnrepairableCount += 2;
                        }
                    }
                    else
                    {
                        foreach (int b in badData)
                        {
                            RecordErr(b);
                            report.UnrepairableCount++;
                        }
                    }
                }

                if ((si + 1) % 8 == 0)
                    onStep();
            }
        }
    }

    private void ScrubTreeRecursive(
        FsSnapshot snap,
        ulong bytenr,
        byte expectedLevel,
        ulong expectedGen,
        DiskKey? expectedFirstKey,
        HashSet<ulong> visited,
        Dictionary<ulong, Raid56TreeExpect> raid56TreeBlocks,
        bool repair,
        ScrubReport report,
        HashSet<ulong> dirtyDevIds,
        CancellationToken ct,
        ref ulong bytesScrubbed,
        Action<ulong> emit,
        ulong totalChunks,
        Dictionary<ulong, int>? zonedMetaReloc)
    {
        if (ct.IsCancellationRequested)
            throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online scrub cancelled");
        if (!visited.Add(bytenr))
            return;

        int nodeSize = (int)snap.Sb.NodeSize;
        ReadOnlySpan<byte> metaUuid = snap.Sb.EffectiveMetadataUuid;
        var chunk = snap.ChunksMap.FindChunk(bytenr, (ulong)nodeSize);

        // Tree blocks in RAID5/6 chunks are recorded for the Full-Stripe parity scrub pass while
        // still being read/reconstructed in memory so all child pointers are discovered.
        if (Raid56.IsRaid56Profile(chunk.Type))
        {
            raid56TreeBlocks[bytenr] = new Raid56TreeExpect(expectedLevel, expectedGen, expectedFirstKey);
            byte[] metaUuidArr = metaUuid.ToArray();
            ushort csumType = snap.Sb.CsumType;
            TreeNode? r56Node = null;
            try
            {
                var buf = new byte[nodeSize];
                Raid56.ReadBlock(Devices, chunk, bytenr, buf, cand =>
                {
                    try
                    {
                        var n = TreeNode.ParseOwned(cand.ToArray(), csumType, metaUuidArr, bytenr);
                        if (n.Header.Level != expectedLevel) return false;
                        if (expectedGen != 0 && n.Header.Generation != expectedGen) return false;
                        if (expectedFirstKey.HasValue && n.FirstKey() != expectedFirstKey.Value) return false;
                        r56Node = n;
                        return true;
                    }
                    catch { return false; }
                });
            }
            catch { }
            if (r56Node is not null && r56Node.Header.Level > 0)
            {
                byte childLvl = (byte)(r56Node.Header.Level - 1);
                foreach (var kp in r56Node.KeyPtrs)
                    ScrubTreeRecursive(snap, kp.BlockPtr, childLvl, kp.Generation, kp.Key, visited, raid56TreeBlocks, repair, report, dirtyDevIds, ct, ref bytesScrubbed, emit, totalChunks, zonedMetaReloc);
            }
            return;
        }

        report.TreeBlocksChecked++;
        bytesScrubbed += (ulong)nodeSize;
        if (report.TreeBlocksChecked % 16 == 0)
            emit(totalChunks);
        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        int repCount = ChunkMap.MapStripeSegment(chunk, bytenr, (ulong)nodeSize, reps, out ulong segLen);

        TreeNode? goodNode = null;
        byte[]? goodBuf = null;
        int badMask = 0;

        if (segLen == (ulong)nodeSize)
        {
            for (int r = 0; r < repCount; r++)
            {
                report.TreeReplicasChecked++;
                var buf = new byte[nodeSize];
                try
                {
                    Devices.GetDevice(reps[r].DevId).ReadAt(buf, reps[r].PhysOffset);
                    var parsed = TreeNode.ParseOwned(buf, snap.Sb.CsumType, metaUuid, bytenr);
                    // CHECK-STALE-REPLICA: verify level, generation, and first_key BEFORE accepting as a healing source!
                    if (parsed.Header.Level != expectedLevel)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"level mismatch ({parsed.Header.Level} != {expectedLevel})");
                    if (expectedGen != 0 && parsed.Header.Generation != expectedGen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"generation mismatch ({parsed.Header.Generation} != {expectedGen})");
                    if (expectedFirstKey.HasValue && parsed.FirstKey() != expectedFirstKey.Value)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"first_key mismatch ({parsed.FirstKey()} != {expectedFirstKey.Value})");
                    if (goodNode is null)
                    {
                        goodNode = parsed;
                        goodBuf = buf;
                    }
                }
                catch
                {
                    badMask |= 1 << r;
                    report.MetadataErrors++;
                }
            }

            if (badMask != 0)
            {
                if (goodBuf is null)
                {
                    report.UnrepairableCount++;
                }
                else if (repair)
                {
                    for (int r = 0; r < repCount; r++)
                    {
                        if ((badMask & (1 << r)) == 0) continue;
                        try
                        {
                            var devR = Devices.GetDevice(reps[r].DevId);
                            if (IsZoned && BtrfsZoned.IsPhysicalOffsetSequential(devR, (ulong)reps[r].PhysOffset))
                            {
                                if ((chunk.Type & BtrfsConstants.BlockGroupSystem) == 0 && zonedMetaReloc is not null)
                                    zonedMetaReloc[chunk.Logical] = zonedMetaReloc.GetValueOrDefault(chunk.Logical) + 1;
                                else
                                    report.UnrepairableCount++;
                                continue;
                            }
                            devR.WriteAt(goodBuf, reps[r].PhysOffset);
                            dirtyDevIds.Add(reps[r].DevId);
                            report.RepairedCount++;
                        }
                        catch
                        {
                            report.UnrepairableCount++;
                        }
                    }
                }
            }
        }
        else
        {
            report.TreeReplicasChecked++;
            try
            {
                var buf = new byte[nodeSize];
                snap.ChunksMap.ReadLogical(Devices, bytenr, buf);
                var parsed = TreeNode.ParseOwned(buf, snap.Sb.CsumType, metaUuid, bytenr);
                if (parsed.Header.Level != expectedLevel)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"level mismatch ({parsed.Header.Level} != {expectedLevel})");
                if (expectedGen != 0 && parsed.Header.Generation != expectedGen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"generation mismatch ({parsed.Header.Generation} != {expectedGen})");
                if (expectedFirstKey.HasValue && parsed.FirstKey() != expectedFirstKey.Value)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"first_key mismatch ({parsed.FirstKey()} != {expectedFirstKey.Value})");
                goodNode = parsed;
            }
            catch
            {
                report.MetadataErrors++;
                report.UnrepairableCount++;
            }
        }

        if (goodNode is not null && goodNode.Header.Level > 0)
        {
            byte childLvl = (byte)(goodNode.Header.Level - 1);
            foreach (var kp in goodNode.KeyPtrs)
                ScrubTreeRecursive(snap, kp.BlockPtr, childLvl, kp.Generation, kp.Key, visited, raid56TreeBlocks, repair, report, dirtyDevIds, ct, ref bytesScrubbed, emit, totalChunks, zonedMetaReloc);
        }
    }

    // --- Safe Discard / TRIM (Unallocated Device Space + Block Group Free Space) ---

    public DiscardReport DiscardFreeSpace() =>
        DiscardFreeSpaceWithControl(CancellationToken.None, null);

    public DiscardReport DiscardFreeSpaceWithControl(CancellationToken ct, Action<DiscardProgress>? onProgress)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot discard on read-only filesystem");
        if (ct.IsCancellationRequested)
            throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online discard cancelled");

        ThrowIfStickyWriteError();
        var report = new DiscardReport();

        // Serialize the durability barrier, committed-snapshot scan, and physical discard execution against
        // concurrent commits/allocations, and exclude BOTH Allocated AND Pinned (unsynced or active-reader) intervals!
        lock (_commitLock)
        {
            ThrowIfStickyWriteError();
            CommitStagedAndDirtyAlreadyLocked(syncToDisk: true, WritebackTrigger.ExplicitFlush);

            if (IsZoned)
            {
                int reclaimed = ReclaimEmptyZonedBlockGroupsAlreadyCommitLocked();
                report.RangesDiscarded += reclaimed;
                report.BytesDiscarded += (ulong)reclaimed * ZoneSize;

                lock (_metaLock)
                {
                    var zsnap = _committedSnap;
                    var usedZones = new Dictionary<ulong, HashSet<ulong>>(Devices.Count);
                    foreach (var m in Devices.Members) usedZones[m.DevId] = [];
                    ScanRangeSnap(
                        zsnap,
                        zsnap.DevRoot.Bytenr,
                        new DiskKey(0, BtrfsConstants.DevExtentKey, 0),
                        new DiskKey(ulong.MaxValue, BtrfsConstants.DevExtentKey, ulong.MaxValue),
                        item =>
                        {
                            if (item.Key.Type != BtrfsConstants.DevExtentKey) return true;
                            var de = DevExtent.Parse(item.Span);
                            if (usedZones.TryGetValue(item.Key.ObjectId, out var set))
                            {
                                for (ulong off = item.Key.Offset; off < item.Key.Offset + de.Length; off += ZoneSize)
                                    set.Add((off / ZoneSize) * ZoneSize);
                            }
                            return true;
                        });

                    foreach (var m in Devices.Members)
                    {
                        var zd = ZonedFormatting.AsZoned(m.Device);
                        if (zd is null) continue;
                        var set = usedZones[m.DevId];
                        foreach (var z in zd.ReportZones(0, zd.ZonedInfo.NumZones))
                        {
                            if (BtrfsZoned.IsReservedZone(z.Start, ZoneSize) || set.Contains(z.Start))
                                continue;
                            if (z.IsSequential)
                            {
                                if (z.Condition is not ZoneCondition.Empty and not ZoneCondition.ReadOnly and not ZoneCondition.Offline)
                                {
                                    zd.ResetZone(z.Start);
                                    report.RangesDiscarded++;
                                    report.BytesDiscarded += z.Length;
                                    Interlocked.Increment(ref Metrics.ZonedResets);
                                    Options.EventLog?.LogZonedZoneReset(m.DevId, z.Start, z.Start / ZoneSize, "discard");
                                }
                            }
                            else if (z.Type == ZoneType.Conventional)
                            {
                                if (m.Device.Discard((long)z.Start, (long)z.Length))
                                {
                                    report.RangesDiscarded++;
                                    report.BytesDiscarded += z.Length;
                                }
                            }
                        }
                    }
                    BtrfsZoned.RefreshActiveZones(this);
                    Devices.SyncAll();
                    return report;
                }
            }

            lock (_metaLock)
            {
                var snap = _committedSnap;
                ulong sectorSize = snap.Sb.SectorSize;

                // 1. Collect per-device DEV_EXTENT intervals from DEV_TREE.
                var devUsed = new Dictionary<ulong, List<ByteInterval>>(Devices.Count);
                foreach (var m in Devices.Members)
                    devUsed[m.DevId] = [];

                ScanRangeSnap(
                    snap,
                    snap.DevRoot.Bytenr,
                    new DiskKey(0, BtrfsConstants.DevExtentKey, 0),
                    new DiskKey(ulong.MaxValue, BtrfsConstants.DevExtentKey, ulong.MaxValue),
                    item =>
                    {
                        if (item.Key.Type != BtrfsConstants.DevExtentKey) return true;
                        var de = DevExtent.Parse(item.Span);
                        if (devUsed.TryGetValue(item.Key.ObjectId, out var list))
                            SpaceAllocator.InsertIntervalInPlace(list, new ByteInterval(item.Key.Offset, item.Key.Offset + de.Length));
                        return true;
                    });

                // Build per-device candidate discard intervals.
                var candidates = new Dictionary<ulong, List<ByteInterval>>(Devices.Count);
                foreach (var m in Devices.Members)
                    candidates[m.DevId] = [];

                // 2. Unallocated physical gaps outside all DEV_EXTENTs on each member device.
                foreach (var m in Devices.Members)
                {
                    if (ct.IsCancellationRequested)
                        throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online discard cancelled");
                    ulong devTotal = (ulong)m.Device.Size;
                    ulong cur = 1024UL * 1024UL; // NEVER touch [0, 1 MiB)!
                    foreach (var iv in devUsed[m.DevId])
                    {
                        if (iv.Start > cur)
                            SpaceAllocator.InsertIntervalInPlace(candidates[m.DevId], new ByteInterval(cur, iv.Start));
                        if (iv.End > cur)
                            cur = iv.End;
                    }
                    if (devTotal > cur)
                        SpaceAllocator.InsertIntervalInPlace(candidates[m.DevId], new ByteInterval(cur, devTotal));
                }

                // 3. Free space inside all block groups excluding BOTH Allocated AND Pinned ranges.
                Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
                var alloc = GetOrCreateAllocatorLocked(snap);
                foreach (var bg in alloc.Groups)
                {
                    if (ct.IsCancellationRequested)
                        throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online discard cancelled");
                    var freeIvs = SpaceAllocator.FreeSpaceIntervalsExcludingPinned(bg);
                    var chunk = snap.ChunksMap.FindChunk(bg.Item.Start, bg.Item.Length);
                    if (Raid56.IsRaid56Profile(chunk.Type))
                    {
                        CollectRaid56SafeDiscardRanges(chunk, freeIvs, candidates);
                        continue;
                    }
                    foreach (var iv in freeIvs)
                    {
                        ulong pos = iv.Start;
                        while (pos < iv.End)
                        {
                            int count = ChunkMap.MapStripeSegment(chunk, pos, iv.End - pos, reps, out ulong segLen);
                            for (int r = 0; r < count; r++)
                            {
                                if (candidates.TryGetValue(reps[r].DevId, out var list))
                                    SpaceAllocator.InsertIntervalInPlace(list, new ByteInterval((ulong)reps[r].PhysOffset, (ulong)reps[r].PhysOffset + segLen));
                            }
                            pos += segLen;
                        }
                    }
                }

                ulong totalRanges = 0;
                foreach (var m in Devices.Members)
                    totalRanges += (ulong)candidates[m.DevId].Count;
                ulong rangesLeft = totalRanges;
                onProgress?.Invoke(new DiscardProgress(totalRanges, rangesLeft, report));

                // 4. Subtract protected windows ([0, 1 MiB) and all Superblock offsets) and execute aligned discards
                //    while holding _commitLock + _metaLock so no concurrent allocation can claim these ranges mid-TRIM.
                foreach (var m in Devices.Members)
                {
                    ulong align = Math.Max(sectorSize, (ulong)m.Device.SectorSize);
                    foreach (var rawIv in candidates[m.DevId])
                    {
                        if (ct.IsCancellationRequested)
                        {
                            Devices.SyncAll();
                            throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online discard cancelled");
                        }
                        DiscardIntervalProtectingSuperblocks(m.Device, rawIv.Start, rawIv.End, align, report);
                        if (rangesLeft > 0) rangesLeft--;
                        onProgress?.Invoke(new DiscardProgress(totalRanges, rangesLeft, report));
                    }
                }

                Devices.SyncAll();
                return report;
            }
        }
    }

    internal void TryDiscardLogicalRangeSafe(ChunkMap chunks, ulong logical, ulong length)
    {
        if (ReadOnly || length == 0)
            return;
        try
        {
            var chunk = chunks.FindChunk(logical, length);
            if (Raid56.IsRaid56Profile(chunk.Type))
            {
                // Never discard partial RAID5/6 Full Stripes during online post-commit discard;
                // offline/online full DiscardFreeSpace safely discards 100%-free Full Stripes only.
                return;
            }
            ulong sectorSize = CurrentSnapshot().Sb.SectorSize;
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            ulong pos = 0;
            while (pos < length)
            {
                int count = ChunkMap.MapStripeSegment(chunk, logical + pos, length - pos, reps, out ulong segLen);
                for (int r = 0; r < count; r++)
                {
                    var dev = Devices.GetDevice(reps[r].DevId);
                    ulong align = Math.Max(sectorSize, (ulong)dev.SectorSize);
                    DiscardIntervalProtectingSuperblocks(dev, (ulong)reps[r].PhysOffset, (ulong)reps[r].PhysOffset + segLen, align, report: null);
                }
                pos += segLen;
            }
        }
        catch
        {
            // Best-effort post-commit discard must never fail an already-committed transaction.
        }
    }

    private static void DiscardIntervalProtectingSuperblocks(
        IBlockDevice dev,
        ulong start,
        ulong end,
        ulong align,
        DiscardReport? report)
    {
        const ulong reservedHead = 1024UL * 1024UL;
        if (end <= reservedHead)
            return;
        if (start < reservedHead)
            start = reservedHead;
        if (end > (ulong)dev.Size)
            end = (ulong)dev.Size;
        if (end <= start)
            return;

        // Split interval around every Superblock window [sbOff, sbOff + max(4096, align)).
        var safeSlices = new List<ByteInterval> { new(start, end) };
        ulong sbWin = Math.Max((ulong)BtrfsConstants.SuperblockSize, align);
        foreach (long sbOffLong in BtrfsConstants.SuperblockOffsets)
        {
            ulong sbStart = (ulong)sbOffLong;
            ulong sbEnd = sbStart + sbWin;
            SpaceAllocator.RemoveIntervalInPlace(safeSlices, new ByteInterval(sbStart, sbEnd));
        }

        foreach (var slice in safeSlices)
        {
            // Align strictly INWARD so we never touch neighboring allocated sectors!
            ulong aStart = SpaceAllocator.AlignUp(slice.Start, align);
            ulong aEnd = (slice.End / align) * align;
            if (aEnd <= aStart)
                continue;
            ulong aLen = aEnd - aStart;
            if (dev.Discard((long)aStart, (long)aLen))
            {
                if (report is not null)
                {
                    report.RangesDiscarded++;
                    report.BytesDiscarded += aLen;
                }
            }
            else if (report is not null)
            {
                report.RangesSkipped++;
            }
        }
    }

    private static void CollectRaid56SafeDiscardRanges(
        ChunkItem ch,
        List<ByteInterval> freeIvs,
        Dictionary<ulong, List<ByteInterval>> candidates)
    {
        int nrData = Raid56.DataStripes(ch);
        ulong sl = ch.StripeLen > 0 ? ch.StripeLen : Raid56.DefaultStripeLen;
        ulong fullLen = (ulong)nrData * sl;
        foreach (var iv in freeIvs)
        {
            if (iv.End <= ch.Logical || iv.Start >= ch.Logical + ch.Length) continue;
            ulong relStart = Math.Max(iv.Start, ch.Logical) - ch.Logical;
            ulong relEnd = Math.Min(iv.End, ch.Logical + ch.Length) - ch.Logical;
            ulong firstFull = SpaceAllocator.AlignUp(relStart, fullLen);
            ulong lastFull = (relEnd / fullLen) * fullLen;
            if (lastFull <= firstFull) continue;
            ulong startNr = firstFull / fullLen;
            ulong endNr = lastFull / fullLen;
            for (ulong sn = startNr; sn < endNr; sn++)
            {
                var rfs = Raid56.MapFullStripe(ch, sn);
                foreach (var loc in rfs.AllSlots())
                {
                    if (loc.PhysOff >= 0 && candidates.TryGetValue(loc.DevId, out var list))
                        SpaceAllocator.InsertIntervalInPlace(list, new ByteInterval((ulong)loc.PhysOff, (ulong)loc.PhysOff + sl));
                }
            }
        }
    }

    // --- Online COW Balance (Profile Conversion & Chunk Compaction) ---

    public BalanceReport Balance(BalanceOptions opts) =>
        BalanceWithControl(opts, CancellationToken.None, null);

    public BalanceReport BalanceWithControl(BalanceOptions opts, CancellationToken ct, Action<BalanceProgress>? onProgress)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot balance a read-only filesystem");
        if (opts.DataUsageMaxPct is < 0 or > 100)
            throw new ArgumentOutOfRangeException(nameof(opts), "btrfs: -dusage must be between 0 and 100");
        if (ct.IsCancellationRequested)
            throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online balance cancelled");

        if (opts.DataConvertProfile.HasValue)
            ValidateProfileForDeviceCount(opts.DataConvertProfile.Value, Devices.Count);
        if (opts.MetadataConvertProfile.HasValue)
            ValidateProfileForDeviceCount(opts.MetadataConvertProfile.Value, Devices.Count);

        var curSnapForBal = CurrentSnapshot();
        if ((curSnapForBal.HasRaidStripeTree || (curSnapForBal.Sb.IncompatFlags & BtrfsConstants.IncompatRaidStripeTree) != 0) &&
            ((opts.DataConvertProfile.HasValue && Raid56.IsRaid56Profile(opts.DataConvertProfile.Value)) ||
             (opts.MetadataConvertProfile.HasValue && Raid56.IsRaid56Profile(opts.MetadataConvertProfile.Value))))
        {
            throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs balance: RAID5/6 cannot be combined with RAID_STRIPE_TREE");
        }
        if (IsZoned)
        {
            bool hasRst = curSnapForBal.HasRaidStripeTree;
            if (opts.DataConvertProfile.HasValue && !BtrfsZoned.ProfileSupported(BtrfsConstants.BlockGroupData | opts.DataConvertProfile.Value, hasRst))
                throw new BtrfsException(BtrfsErrorKind.Unsupported,
                    $"btrfs zoned: balance does not support data profile {BtrfsOptions.ProfileName(opts.DataConvertProfile.Value)} (non-SINGLE requires RAID_STRIPE_TREE)");
            if (opts.MetadataConvertProfile.HasValue && !BtrfsZoned.ProfileSupported(BtrfsConstants.BlockGroupMetadata | opts.MetadataConvertProfile.Value, hasRst))
                throw new BtrfsException(BtrfsErrorKind.Unsupported,
                    $"btrfs zoned: balance does not support metadata profile {BtrfsOptions.ProfileName(opts.MetadataConvertProfile.Value)}");
        }

        Flush();
        var report = new BalanceReport();
        bool isMixedBg = (CurrentSnapshot().Sb.IncompatFlags & BtrfsConstants.IncompatMixedGroups) != 0;

        if (isMixedBg)
        {
            // mixed-balance-conflict: reject conflicting -dconvert vs -mconvert before modifying anything!
            if (opts.DataConvertProfile.HasValue && opts.MetadataConvertProfile.HasValue)
            {
                ulong dProf = opts.DataConvertProfile.Value & BtrfsConstants.BlockGroupProfileMask;
                ulong mProf = opts.MetadataConvertProfile.Value & BtrfsConstants.BlockGroupProfileMask;
                if (dProf != mProf)
                {
                    throw new BtrfsException(
                        BtrfsErrorKind.InvalidPath,
                        $"btrfs balance: conflicting -dconvert ({BtrfsOptions.ProfileName(dProf)}) and -mconvert ({BtrfsOptions.ProfileName(mProf)}) on mixed-bg filesystem (must match)");
                }
            }
            ulong? targetMixed = opts.DataConvertProfile ?? opts.MetadataConvertProfile;
            bool runMixed = (opts.BalanceData ?? true) || (opts.BalanceMeta ?? false);
            if (runMixed)
            {
                onProgress?.Invoke(new BalanceProgress(1, 1, report));
                RelocateMixedBlockGroups(targetMixed, opts.DataUsageMaxPct, report);
                onProgress?.Invoke(new BalanceProgress(1, 0, report));
            }
            _compressedExtentCache.Clear();
            return report;
        }

        // Phase A: Collect eligible DATA block groups.
        bool balanceData = opts.BalanceData ?? (opts.DataConvertProfile.HasValue || opts.DataUsageMaxPct < 100 || !opts.MetadataConvertProfile.HasValue);
        bool balanceMeta = opts.BalanceMeta ?? opts.MetadataConvertProfile.HasValue;
        var eligibleDataBgs = new List<(BlockGroupItem Bg, ulong TargetProfile)>();
        if (balanceData)
        {
            var initialBgs = BlockGroups()
                .Where(bg => (bg.Flags & BtrfsConstants.BlockGroupData) != 0)
                .OrderBy(bg => bg.Start)
                .ToList();

            foreach (var bgInfo in initialBgs)
            {
                ulong curProfile = bgInfo.Flags & BtrfsConstants.BlockGroupProfileMask;
                ulong targetProfile = opts.DataConvertProfile ?? curProfile;

                double usedPct = bgInfo.Length > 0 ? (bgInfo.Used * 100.0) / bgInfo.Length : 0.0;
                if (usedPct > opts.DataUsageMaxPct + 1e-9)
                    continue;

                if (opts.DataConvertProfile.HasValue && curProfile == targetProfile && opts.DataUsageMaxPct == 100)
                    continue;

                eligibleDataBgs.Add((bgInfo, targetProfile));
            }
        }

        ulong totalChunks = (ulong)eligibleDataBgs.Count + (balanceMeta ? 1UL : 0UL);
        ulong chunksLeft = totalChunks;
        onProgress?.Invoke(new BalanceProgress(totalChunks, chunksLeft, report));

        foreach (var (bgInfo, targetProfile) in eligibleDataBgs)
        {
            if (ct.IsCancellationRequested)
                throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online balance cancelled");
            var (extentsMoved, removed) = RelocateSingleDataBlockGroup(bgInfo.Start, bgInfo.Length, targetProfile);
            report.DataChunksRelocated++;
            report.DataExtentsRelocated += extentsMoved;
            if (removed) report.ChunksRemoved++;
            if (chunksLeft > 0) chunksLeft--;
            onProgress?.Invoke(new BalanceProgress(totalChunks, chunksLeft, report));
        }

        // Phase B: Relocate METADATA (+ SYSTEM) block groups to target profile.
        if (balanceMeta)
        {
            if (ct.IsCancellationRequested)
                throw new BtrfsException(BtrfsErrorKind.Cancelled, "btrfs: online balance cancelled");
            ulong? targetMeta = opts.MetadataConvertProfile.HasValue
                ? (opts.MetadataConvertProfile.Value & BtrfsConstants.BlockGroupProfileMask)
                : (ulong?)null;
            RelocateMetadataAndSystemBlockGroups(targetMeta, report);
            if (chunksLeft > 0) chunksLeft--;
            onProgress?.Invoke(new BalanceProgress(totalChunks, chunksLeft, report));
        }

        _compressedExtentCache.Clear();
        return report;
    }

    private static void ValidateProfileForDeviceCount(ulong profile, int devCount)
    {
        ulong p = profile & BtrfsConstants.BlockGroupProfileMask;
        int minDevs = p switch
        {
            0 or BtrfsConstants.BlockGroupDup => 1,
            BtrfsConstants.BlockGroupRaid0 => devCount >= 2 ? 2 : 1,
            BtrfsConstants.BlockGroupRaid1 or BtrfsConstants.BlockGroupRaid5 => 2,
            BtrfsConstants.BlockGroupRaid1C3 or BtrfsConstants.BlockGroupRaid6 => 3,
            BtrfsConstants.BlockGroupRaid1C4 => 4,
            BtrfsConstants.BlockGroupRaid10 => 4,
            _ => throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs: unsupported balance profile {BtrfsOptions.ProfileName(p)}"),
        };
        if (devCount < minDevs)
            throw new BtrfsException(
                BtrfsErrorKind.UnsupportedProfile,
                $"btrfs: target profile {BtrfsOptions.ProfileName(p)} requires at least {minDevs} devices (volume has {devCount})");
    }

    private (int ExtentsMoved, bool Removed) RelocateSingleDataBlockGroup(ulong bgStart, ulong bgLength, ulong targetProfile)
    {
        int movedCount = 0;
        bool removed = false;

        // Hold _commitLock across both evacuation (Tx1) and empty-chunk removal (Tx2) for this BG so
        // concurrent live-volume writers cannot allocate back into bgStart between Tx1 and Tx2!
        ThrowIfStickyWriteError();
        lock (_commitLock)
        {
            ThrowIfStickyWriteError();
            CommitStagedAndDirtyAlreadyLocked(syncToDisk: true, WritebackTrigger.ExplicitFlush);

            // Transaction 1: Relocate all data extents out of [bgStart, bgStart + bgLength) into targetProfile chunks.
            RunTxAlreadyLocked(tx =>
            {
                var bg = tx.Alloc.FindBg(bgStart);
                if (bg is null)
                    return;

                tx.SkipQuotaEnforcement = true;
                tx.ExcludedBgs = [bgStart];
                tx.PreferredDataProfile = targetProfile;

                // Collect every committed data EXTENT_ITEM inside this block group.
                var extTree = tx.Tree(BtrfsConstants.ExtentTreeObjectId);
                var extentsToMove = new List<(ulong OldBytenr, ulong DiskLen)>();
                extTree.ScanRange(
                    new DiskKey(bgStart, BtrfsConstants.ExtentItemKey, 0),
                    new DiskKey(bgStart + bgLength - 1, BtrfsConstants.ExtentItemKey, ulong.MaxValue),
                    item =>
                    {
                        if (item.Key.Type != BtrfsConstants.ExtentItemKey) return true;
                        var ei = ExtentItem.Parse(item.Key, item.Span, tx.BaseSnap.Sb.NodeSize);
                        if ((ei.Flags & BtrfsConstants.ExtentFlagData) != 0)
                            extentsToMove.Add((item.Key.ObjectId, item.Key.Offset));
                        return true;
                    });

                if (extentsToMove.Count > 0)
                {
                    ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
                    int csumSz = Checksums.CsumSize(tx.BaseSnap.Sb.CsumType);
                    var oldToNew = new Dictionary<ulong, ulong>(extentsToMove.Count);

                    // Step 1a: Copy raw disk bytes (preserving compressed extents as-is) + csums to targetProfile chunk!
                    foreach (var (oldBytenr, diskLen) in extentsToMove)
                    {
                        int lenInt = checked((int)diskLen);
                        int numSectors = checked((int)(diskLen / sectorSize));
                        byte[] rawRented = ArrayPool<byte>.Shared.Rent(lenInt);
                        byte[] csumRented = ArrayPool<byte>.Shared.Rent(Math.Max(1, numSectors * csumSz));
                        try
                        {
                            Span<byte> rawSpan = rawRented.AsSpan(0, lenInt);
                            Span<byte> csumSpan = csumRented.AsSpan(0, numSectors * csumSz);
                            bool hasCsums = TryLookupDataCsumsSnap(tx.BaseSnap, oldBytenr, numSectors, csumSz, csumSpan);
                            ReadExtentVerifiedSnap(tx.BaseSnap, oldBytenr, rawSpan, verifyCsum: hasCsums);

                            ulong newBytenr = tx.AllocRelocatedDataExtent(rawSpan, hasCsums ? csumSpan : ReadOnlySpan<byte>.Empty);
                            oldToNew[oldBytenr] = newBytenr;
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(rawRented);
                            ArrayPool<byte>.Shared.Return(csumRented);
                        }
                    }

                    // Step 1b: Rewrite every FileExtent across ALL subvolumes (including RO snapshots!) referencing oldToNew.
                    var subvolIds = tx.BaseSnap.Subvols.Keys.Order().ToArray();
                    foreach (ulong svId in subvolIds)
                    {
                        var svTree = tx.Tree(svId, allowReadOnlySubvol: true);
                        var updates = new List<(DiskKey Key, FileExtent Fe, ulong OldAddr, ulong NewAddr)>();
                        svTree.ScanRange(
                            new DiskKey(0, 0, 0),
                            new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                            item =>
                            {
                                if (item.Key.Type != BtrfsConstants.ExtentDataKey) return true;
                                var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                                if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) &&
                                    fe.DiskBytenr != 0 &&
                                    oldToNew.TryGetValue(fe.DiskBytenr, out ulong newAddr))
                                {
                                    updates.Add((item.Key, fe, fe.DiskBytenr, newAddr));
                                }
                                return true;
                            });

                        foreach (var (key, fe, oldAddr, newAddr) in updates)
                        {
                            fe.DiskBytenr = newAddr;
                            svTree.Put(key, fe.Marshal());
                            ulong origOff = unchecked(fe.FileOffset - fe.Offset);
                            tx.QueueDataRefAdd(newAddr, fe.DiskNumBytes, svId, key.ObjectId, origOff);
                            tx.QueueDataFree(oldAddr, fe.DiskNumBytes, svId, key.ObjectId, origOff);
                        }
                    }

                    movedCount = extentsToMove.Count;
                }
            }, syncToDisk: true);

            // Transaction 2: Remove the now-empty old DATA block group, CHUNK_ITEM, DEV_EXTENTs, and FREE_SPACE_* items.
            RunTxAlreadyLocked(tx =>
            {
                var bg = tx.Alloc.FindBg(bgStart);
                if (bg is null || bg.Item.Used != 0 || bg.Allocated.Count != 0 || bg.Pinned.Count != 0 || bg.PinnedByGen.Count != 0)
                    return;
                tx.PreferredDataProfile = targetProfile;
                tx.RemoveEmptyChunk(bgStart);
                removed = true;
            }, syncToDisk: true);
        }

        return (movedCount, removed);
    }

    private void RelocateMetadataAndSystemBlockGroups(ulong? targetProfileOpt, BalanceReport report)
    {
        ThrowIfStickyWriteError();
        lock (_commitLock)
        {
            ThrowIfStickyWriteError();
            CommitStagedAndDirtyAlreadyLocked(syncToDisk: true, WritebackTrigger.ExplicitFlush);

            var currentBgs = BlockGroups();
            var oldMetaBgs = currentBgs
                .Where(bg => (bg.Flags & BtrfsConstants.BlockGroupMetadata) != 0 &&
                             (!targetProfileOpt.HasValue || (bg.Flags & BtrfsConstants.BlockGroupProfileMask) != targetProfileOpt.Value))
                .Select(bg => bg.Start)
                .ToList();
            var oldSysBgs = targetProfileOpt.HasValue
                ? currentBgs
                    .Where(bg => (bg.Flags & BtrfsConstants.BlockGroupSystem) != 0 &&
                                 (bg.Flags & BtrfsConstants.BlockGroupProfileMask) != targetProfileOpt.Value)
                    .Select(bg => bg.Start)
                    .ToList()
                : [];

            if (oldMetaBgs.Count == 0 && oldSysBgs.Count == 0)
                return;

            ulong targetProfile = targetProfileOpt ??
                (currentBgs.First(bg => (bg.Flags & BtrfsConstants.BlockGroupMetadata) != 0).Flags & BtrfsConstants.BlockGroupProfileMask);

            // Transaction 0 (Pre-allocate): ensure at least one fresh METADATA and SYSTEM chunk of targetProfile exists
            // BEFORE excluding old chunks (avoids recursive chunk allocation while updating CHUNK_TREE/DEV_TREE!).
            bool hasTargetMeta = targetProfileOpt.HasValue && currentBgs.Any(bg =>
                (bg.Flags & BtrfsConstants.BlockGroupMetadata) != 0 &&
                (bg.Flags & BtrfsConstants.BlockGroupProfileMask) == targetProfile);
            bool hasTargetSys = targetProfileOpt.HasValue && currentBgs.Any(bg =>
                (bg.Flags & BtrfsConstants.BlockGroupSystem) != 0 &&
                (bg.Flags & BtrfsConstants.BlockGroupProfileMask) == targetProfile);

            if ((oldMetaBgs.Count > 0 && !hasTargetMeta) || (oldSysBgs.Count > 0 && !hasTargetSys))
            {
                RunTxAlreadyLocked(tx =>
                {
                    if (oldMetaBgs.Count > 0 && !hasTargetMeta)
                        tx.AllocateNewChunk(BtrfsConstants.BlockGroupMetadata, targetProfile);
                    if (oldSysBgs.Count > 0 && !hasTargetSys)
                        tx.AllocateNewChunk(BtrfsConstants.BlockGroupSystem, targetProfile);
                }, syncToDisk: true);
            }

            // Transaction 1: COW-relocate every node of every B-tree out of all old-profile METADATA and SYSTEM chunks!
            var excluded = new HashSet<ulong>(oldMetaBgs);
            foreach (ulong s in oldSysBgs)
                excluded.Add(s);

            int blocksRelocated = 0;
            RunTxAlreadyLocked(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                tx.ExcludedBgs = excluded;
                tx.RelocateTreeExcludedBgs = excluded;
                tx.PreferredMetadataProfile = targetProfile;
                if (oldSysBgs.Count > 0)
                    tx.PreferredSystemProfile = targetProfile;

                foreach (ulong svId in tx.BaseSnap.Subvols.Keys.Order())
                {
                    var svTree = tx.Tree(svId, allowReadOnlySubvol: true);
                    blocksRelocated += svTree.ForceRelocateNodesInExcludedBgs(excluded);
                }
                foreach (ulong extraId in tx.BaseSnap.ExtraRoots.Keys.Order())
                {
                    var extraTree = tx.Tree(extraId);
                    blocksRelocated += extraTree.ForceRelocateNodesInExcludedBgs(excluded);
                }

                blocksRelocated += tx.Tree(BtrfsConstants.CsumTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                blocksRelocated += tx.Tree(BtrfsConstants.DevTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasUuidTree)
                    blocksRelocated += tx.Tree(BtrfsConstants.UuidTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasQuotaTree)
                    blocksRelocated += tx.Tree(BtrfsConstants.QuotaTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasRaidStripeTree)
                    blocksRelocated += tx.Tree(BtrfsConstants.RaidStripeTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasFreeSpace)
                    blocksRelocated += tx.Tree(BtrfsConstants.FreeSpaceTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasBlockGroup)
                    blocksRelocated += tx.Tree(BtrfsConstants.BlockGroupTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                blocksRelocated += tx.Tree(BtrfsConstants.ExtentTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                blocksRelocated += tx.Tree(BtrfsConstants.RootTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (oldSysBgs.Count > 0)
                    blocksRelocated += tx.Tree(BtrfsConstants.ChunkTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
            }, syncToDisk: true);

            // Transaction 2: Remove every now-empty old-profile METADATA and SYSTEM chunk!
            RunTxAlreadyLocked(tx =>
            {
                tx.ExcludedBgs = excluded;
                tx.PreferredMetadataProfile = targetProfile;
                if (oldSysBgs.Count > 0)
                    tx.PreferredSystemProfile = targetProfile;

                foreach (ulong bgStart in oldMetaBgs)
                {
                    var bg = tx.Alloc.FindBg(bgStart);
                    if (bg is not null && bg.Item.Used == 0)
                    {
                        tx.RemoveEmptyChunk(bgStart);
                        report.MetadataChunksRelocated++;
                        report.ChunksRemoved++;
                    }
                }
                foreach (ulong bgStart in oldSysBgs)
                {
                    var bg = tx.Alloc.FindBg(bgStart);
                    if (bg is not null && bg.Item.Used == 0)
                    {
                        tx.RemoveEmptyChunk(bgStart);
                        report.SystemChunksRelocated++;
                        report.ChunksRemoved++;
                    }
                }
            }, syncToDisk: true);

            report.MetadataBlocksRelocated += blocksRelocated;
        }
    }

    private void RelocateMixedBlockGroups(ulong? targetProfileOpt, int dUsageMaxPct, BalanceReport report)
    {
        ThrowIfStickyWriteError();
        lock (_commitLock)
        {
            ThrowIfStickyWriteError();
            CommitStagedAndDirtyAlreadyLocked(syncToDisk: true, WritebackTrigger.ExplicitFlush);

            var currentBgs = BlockGroups();
            var oldMixedBgs = new List<BlockGroupItem>();
            foreach (var bg in currentBgs)
            {
                if ((bg.Flags & (BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata)) !=
                    (BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata))
                {
                    continue;
                }
                ulong curProf = bg.Flags & BtrfsConstants.BlockGroupProfileMask;
                double usedPct = bg.Length > 0 ? (bg.Used * 100.0) / bg.Length : 0.0;
                if (usedPct > dUsageMaxPct + 1e-9)
                    continue;
                if (targetProfileOpt.HasValue && curProf == targetProfileOpt.Value && dUsageMaxPct == 100)
                    continue;
                oldMixedBgs.Add(bg);
            }

            var oldSysBgs = targetProfileOpt.HasValue
                ? currentBgs
                    .Where(bg => (bg.Flags & BtrfsConstants.BlockGroupSystem) != 0 &&
                                 (bg.Flags & BtrfsConstants.BlockGroupProfileMask) != targetProfileOpt.Value)
                    .Select(bg => bg.Start)
                    .ToList()
                : [];

            if (oldMixedBgs.Count == 0 && oldSysBgs.Count == 0)
                return;

            ulong targetProfile = targetProfileOpt ?? (oldMixedBgs[0].Flags & BtrfsConstants.BlockGroupProfileMask);

            RunTxAlreadyLocked(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                if (oldMixedBgs.Count > 0)
                    tx.AllocateNewChunk(BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata, targetProfile);
                if (oldSysBgs.Count > 0)
                    tx.AllocateNewChunk(BtrfsConstants.BlockGroupSystem, targetProfile);
            }, syncToDisk: true);

            var excluded = new HashSet<ulong>(oldMixedBgs.Select(b => b.Start));
            foreach (ulong s in oldSysBgs)
                excluded.Add(s);

            int extentsMoved = 0;
            int blocksRelocated = 0;

            RunTxAlreadyLocked(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                tx.ExcludedBgs = excluded;
                tx.RelocateTreeExcludedBgs = excluded;
                tx.PreferredDataProfile = targetProfile;
                tx.PreferredMetadataProfile = targetProfile;
                if (oldSysBgs.Count > 0)
                    tx.PreferredSystemProfile = targetProfile;

                var extTree = tx.Tree(BtrfsConstants.ExtentTreeObjectId);
                var extentsToMove = new List<(ulong OldBytenr, ulong DiskLen)>();
                foreach (var bg in oldMixedBgs)
                {
                    extTree.ScanRange(
                        new DiskKey(bg.Start, BtrfsConstants.ExtentItemKey, 0),
                        new DiskKey(bg.Start + bg.Length - 1, BtrfsConstants.ExtentItemKey, ulong.MaxValue),
                        item =>
                        {
                            if (item.Key.Type != BtrfsConstants.ExtentItemKey) return true;
                            var ei = ExtentItem.Parse(item.Key, item.Span, tx.BaseSnap.Sb.NodeSize);
                            if ((ei.Flags & BtrfsConstants.ExtentFlagData) != 0)
                                extentsToMove.Add((item.Key.ObjectId, item.Key.Offset));
                            return true;
                        });
                }

                if (extentsToMove.Count > 0)
                {
                    ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
                    int csumSz = Checksums.CsumSize(tx.BaseSnap.Sb.CsumType);
                    var oldToNew = new Dictionary<ulong, ulong>(extentsToMove.Count);
                    foreach (var (oldBytenr, diskLen) in extentsToMove)
                    {
                        int lenInt = checked((int)diskLen);
                        int numSectors = checked((int)(diskLen / sectorSize));
                        byte[] rawRented = ArrayPool<byte>.Shared.Rent(lenInt);
                        byte[] csumRented = ArrayPool<byte>.Shared.Rent(Math.Max(1, numSectors * csumSz));
                        try
                        {
                            Span<byte> rawSpan = rawRented.AsSpan(0, lenInt);
                            Span<byte> csumSpan = csumRented.AsSpan(0, numSectors * csumSz);
                            bool hasCsums = TryLookupDataCsumsSnap(tx.BaseSnap, oldBytenr, numSectors, csumSz, csumSpan);
                            ReadExtentVerifiedSnap(tx.BaseSnap, oldBytenr, rawSpan, verifyCsum: hasCsums);
                            oldToNew[oldBytenr] = tx.AllocRelocatedDataExtent(rawSpan, hasCsums ? csumSpan : ReadOnlySpan<byte>.Empty);
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(rawRented);
                            ArrayPool<byte>.Shared.Return(csumRented);
                        }
                    }

                    foreach (ulong svId in tx.BaseSnap.Subvols.Keys.Order())
                    {
                        var svTree = tx.Tree(svId, allowReadOnlySubvol: true);
                        var updates = new List<(DiskKey Key, FileExtent Fe, ulong OldAddr, ulong NewAddr)>();
                        svTree.ScanRange(
                            new DiskKey(0, 0, 0),
                            new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                            item =>
                            {
                                if (item.Key.Type != BtrfsConstants.ExtentDataKey) return true;
                                var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                                if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) &&
                                    fe.DiskBytenr != 0 &&
                                    oldToNew.TryGetValue(fe.DiskBytenr, out ulong newAddr))
                                {
                                    updates.Add((item.Key, fe, fe.DiskBytenr, newAddr));
                                }
                                return true;
                            });
                        foreach (var (key, fe, oldAddr, newAddr) in updates)
                        {
                            fe.DiskBytenr = newAddr;
                            svTree.Put(key, fe.Marshal());
                            ulong origOff = unchecked(fe.FileOffset - fe.Offset);
                            tx.QueueDataRefAdd(newAddr, fe.DiskNumBytes, svId, key.ObjectId, origOff);
                            tx.QueueDataFree(oldAddr, fe.DiskNumBytes, svId, key.ObjectId, origOff);
                        }
                    }
                    extentsMoved = extentsToMove.Count;
                }

                foreach (ulong svId in tx.BaseSnap.Subvols.Keys.Order())
                    blocksRelocated += tx.Tree(svId, allowReadOnlySubvol: true).ForceRelocateNodesInExcludedBgs(excluded);
                foreach (ulong extraId in tx.BaseSnap.ExtraRoots.Keys.Order())
                    blocksRelocated += tx.Tree(extraId).ForceRelocateNodesInExcludedBgs(excluded);

                blocksRelocated += tx.Tree(BtrfsConstants.CsumTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                blocksRelocated += tx.Tree(BtrfsConstants.DevTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasUuidTree)
                    blocksRelocated += tx.Tree(BtrfsConstants.UuidTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasQuotaTree)
                    blocksRelocated += tx.Tree(BtrfsConstants.QuotaTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasRaidStripeTree)
                    blocksRelocated += tx.Tree(BtrfsConstants.RaidStripeTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasFreeSpace)
                    blocksRelocated += tx.Tree(BtrfsConstants.FreeSpaceTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (tx.BaseSnap.HasBlockGroup)
                    blocksRelocated += tx.Tree(BtrfsConstants.BlockGroupTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                blocksRelocated += tx.Tree(BtrfsConstants.ExtentTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                blocksRelocated += tx.Tree(BtrfsConstants.RootTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
                if (oldSysBgs.Count > 0)
                    blocksRelocated += tx.Tree(BtrfsConstants.ChunkTreeObjectId).ForceRelocateNodesInExcludedBgs(excluded);
            }, syncToDisk: true);

            RunTxAlreadyLocked(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                tx.ExcludedBgs = excluded;
                tx.PreferredDataProfile = targetProfile;
                tx.PreferredMetadataProfile = targetProfile;
                if (oldSysBgs.Count > 0)
                    tx.PreferredSystemProfile = targetProfile;

                foreach (var bg in oldMixedBgs)
                {
                    var st = tx.Alloc.FindBg(bg.Start);
                    if (st is not null && st.Item.Used == 0)
                    {
                        tx.RemoveEmptyChunk(bg.Start);
                        report.DataChunksRelocated++;
                        report.MetadataChunksRelocated++;
                        report.ChunksRemoved++;
                    }
                }
                foreach (ulong s in oldSysBgs)
                {
                    var st = tx.Alloc.FindBg(s);
                    if (st is not null && st.Item.Used == 0)
                    {
                        tx.RemoveEmptyChunk(s);
                        report.SystemChunksRelocated++;
                        report.ChunksRemoved++;
                    }
                }
            }, syncToDisk: true);

            report.DataExtentsRelocated += extentsMoved;
            report.MetadataBlocksRelocated += blocksRelocated;
        }
    }
}
