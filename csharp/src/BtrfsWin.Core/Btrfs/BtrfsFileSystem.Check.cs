using System.Buffers;
using System.Buffers.Binary;
using System.Text;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

public readonly record struct CheckFinding(int Dimension, string Category, string Message, bool Repaired);

public sealed class CheckReport
{
    public int Errors { get; set; }
    public int Repaired { get; set; }
    public int Remaining => Math.Max(0, Errors - Repaired);
    public int SuperblocksChecked { get; set; }
    public int ChunksChecked { get; set; }
    public int TreeBlocksChecked { get; set; }
    public int ExtentsChecked { get; set; }
    public int DataExtentsChecked { get; set; }
    public long DataSectorsChecked { get; set; }
    public int SubvolsChecked { get; set; }
    public List<CheckFinding> Findings { get; } = [];

    internal void AddFinding(int dimension, string category, string message, bool repaired = false)
    {
        Errors++;
        if (repaired) Repaired++;
        Findings.Add(new CheckFinding(dimension, category, message, repaired));
    }
}

public sealed partial class BtrfsFileSystem
{
    private readonly record struct DirRefEntry(string Name, DiskKey Location, byte FileType);

    private sealed class FsInodeCheckState
    {
        public InodeItem? Item { get; set; }
        public uint RefCount { get; set; }
        public Dictionary<string, DirRefEntry> DirItems { get; } = new(StringComparer.Ordinal);
        public Dictionary<ulong, DirRefEntry> DirIndexes { get; } = [];
        public List<FileExtent> Extents { get; } = [];
    }

    private sealed class PendingInodeRepair
    {
        public ulong? FixedNLink { get; set; }
        public ulong? FixedNBytes { get; set; }
        public ulong? FixedDirSize { get; set; }
    }

    /// <summary>
    /// Performs a comprehensive 7-dimension pure-managed offline integrity check of the Btrfs filesystem
    /// without depending on Linux btrfs-progs, with optional safe in-place <paramref name="repair"/> and
    /// full data replica checksum verification (<paramref name="checkData"/>).
    /// </summary>
    public CheckReport Check(bool repair = false, bool checkData = false)
    {
        if (repair && ReadOnly)
            throw new BtrfsException(
                BtrfsErrorKind.ReadOnlyFs,
                ReadOnlyForced
                    ? $"btrfs: cannot run check -repair on forced read-only filesystem ({ReadOnlyReason})"
                    : "btrfs: cannot run check -repair on read-only filesystem");
        if (repair && Degraded)
            throw new BtrfsException(
                BtrfsErrorKind.InvalidPath,
                "btrfs: check -repair is not allowed on a degraded volume; run 'device remove missing' first");

        if (repair)
        {
            ThrowIfStickyWriteError();
            lock (_commitLock)
            {
                ThrowIfStickyWriteError();
                CommitStagedAndDirtyAlreadyLocked(syncToDisk: true);
                return CheckCore(_committedSnap, repair: true, checkData: checkData);
            }
        }

        if (!ReadOnly)
            Flush();
        using var lease = AcquireSnapshotLease();
        return CheckCore(lease.Snapshot, repair: false, checkData: checkData);
    }

    private CheckReport CheckCore(FsSnapshot snap, bool repair, bool checkData)
    {
        var sb = snap.Sb;
        var report = new CheckReport();

        var dirtyPhysDevs = new HashSet<ulong>();
        var staleSuperblocks = new List<(MemberDevice Member, long Offset)>();
        var devBytesUsedRepairs = new Dictionary<ulong, ulong>();
        var bgUsedRepairs = new HashSet<ulong>();
        var fstRepairs = new HashSet<ulong>();
        bool sbBytesUsedNeedsRepair = false;
        var inodeRepairs = new Dictionary<(ulong SubvolId, ulong Ino), PendingInodeRepair>();

        // =========================================================================
        // Dimension 1: Superblock mirror consistency across all valid offsets
        // =========================================================================
        byte[] sbBuf = new byte[BtrfsConstants.SuperblockSize];
        foreach (var member in Devices.Members)
        {
            if (IsZoned)
            {
                var zd = ZonedFormatting.AsZoned(member.Device);
                if (zd is null)
                {
                    report.AddFinding(1, "superblock", $"devid={member.DevId} is not an IZonedBlockDevice on zoned volume", repaired: false);
                    continue;
                }
                for (int mirror = 0; mirror < BtrfsConstants.SuperblockOffsets.Length; mirror++)
                {
                    var copy = BtrfsZoned.TryReadSuperblockMirror(member.Device, zd, mirror, out bool exists, out var err);
                    if (!exists) continue;
                    report.SuperblocksChecked++;
                    string? mismatch = null;
                    if (copy is null)
                        mismatch = err?.Message ?? "missing zoned superblock";
                    else if (!copy.Fsid.AsSpan().SequenceEqual(sb.Fsid))
                        mismatch = $"FSID mismatch ({BtrfsFormatting.FormatUuid(copy.Fsid)} != {BtrfsFormatting.FormatUuid(sb.Fsid)})";
                    else if (copy.Generation != sb.Generation)
                        mismatch = $"generation mismatch ({copy.Generation} != {sb.Generation})";
                    else if (copy.Root != sb.Root || copy.ChunkRoot != sb.ChunkRoot)
                        mismatch = $"root/chunk_root mismatch";
                    else if (copy.TotalBytes != sb.TotalBytes || copy.BytesUsed != sb.BytesUsed)
                        mismatch = $"bytes mismatch";
                    else if (copy.DevItem.DevId != member.DevId)
                        mismatch = $"devid mismatch ({copy.DevItem.DevId} != {member.DevId})";
                    if (mismatch is not null)
                        report.AddFinding(1, "superblock", $"devid={member.DevId} zoned superblock mirror {mirror}: {mismatch}", repaired: false);
                }
                continue;
            }
            long devLimit = member.Device.Size;
            if (snap.DevItems.TryGetValue(member.DevId, out var di) && di.TotalBytes > 0 && (long)di.TotalBytes < devLimit)
                devLimit = (long)di.TotalBytes;
            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
            {
                if (sbOff + BtrfsConstants.SuperblockSize > devLimit)
                    continue;
                report.SuperblocksChecked++;

                string? mismatch = null;
                try
                {
                    member.Device.ReadAt(sbBuf, sbOff);
                    var copy = Superblock.Parse(sbBuf, (ulong)sbOff);
                    if (!copy.Fsid.AsSpan().SequenceEqual(sb.Fsid))
                        mismatch = $"FSID mismatch ({BtrfsFormatting.FormatUuid(copy.Fsid)} != {BtrfsFormatting.FormatUuid(sb.Fsid)})";
                    else if (copy.Generation != sb.Generation)
                        mismatch = $"generation mismatch ({copy.Generation} != {sb.Generation})";
                    else if (copy.Root != sb.Root || copy.ChunkRoot != sb.ChunkRoot)
                        mismatch = $"root/chunk_root mismatch (root=0x{copy.Root:x}/0x{sb.Root:x}, chunk=0x{copy.ChunkRoot:x}/0x{sb.ChunkRoot:x})";
                    else if (copy.TotalBytes != sb.TotalBytes)
                        mismatch = $"total_bytes mismatch ({copy.TotalBytes} != {sb.TotalBytes})";
                    else if (copy.BytesUsed != sb.BytesUsed)
                        mismatch = $"bytes_used mismatch ({copy.BytesUsed} != {sb.BytesUsed})";
                    else if (copy.NumDevices != sb.NumDevices)
                        mismatch = $"num_devices mismatch ({copy.NumDevices} != {sb.NumDevices})";
                    else if (copy.SectorSize != sb.SectorSize || copy.NodeSize != sb.NodeSize || copy.CsumType != sb.CsumType)
                        mismatch = $"geometry/csum mismatch (ss={copy.SectorSize}/{sb.SectorSize}, ns={copy.NodeSize}/{sb.NodeSize}, csum={copy.CsumType}/{sb.CsumType})";
                    else if (copy.DevItem.DevId != member.DevId)
                        mismatch = $"devid mismatch ({copy.DevItem.DevId} != {member.DevId})";
                }
                catch (Exception ex)
                {
                    mismatch = ex.Message;
                }

                if (mismatch is not null)
                {
                    staleSuperblocks.Add((member, sbOff));
                    report.AddFinding(1, "superblock", $"devid={member.DevId} superblock at 0x{sbOff:x}: {mismatch}", repaired: repair);
                }
            }
        }

        // =========================================================================
        // Dimension 3 (run early so valid tree structure is verified across all replicas
        // before deep tree accounting in Dimensions 2, 4, 5, 6, 7!)
        // =========================================================================
        var expectedTreeBlockRefs = new Dictionary<ulong, uint>();
        var checkedTreeBlocks = new HashSet<ulong>();
        var fsLeafBytenrsVisited = new HashSet<ulong>();
        var actualLeafDataRefs = new Dictionary<(ulong Bytenr, ulong Length), uint>();
        var corruptTrees = new HashSet<ulong>();

        void CheckTreeRoot(ulong rootBytenr, byte expectedLevel, ulong expectedGen, ulong treeId, bool isFsTree)
        {
            if (rootBytenr == 0)
                return;
            expectedTreeBlockRefs[rootBytenr] = expectedTreeBlockRefs.GetValueOrDefault(rootBytenr) + 1;
            CheckTreeBlockRecursive(
                snap,
                rootBytenr,
                expectedLevel,
                expectedGen,
                expectedFirstKey: null,
                checkedTreeBlocks,
                expectedTreeBlockRefs,
                fsLeafBytenrsVisited,
                actualLeafDataRefs,
                corruptTrees,
                treeId,
                isFsTree,
                repair,
                report,
                dirtyPhysDevs);
        }

        CheckTreeRoot(sb.Root, sb.RootLevel, sb.Generation, BtrfsConstants.RootTreeObjectId, isFsTree: false);
        CheckTreeRoot(sb.ChunkRoot, sb.ChunkRootLevel, sb.ChunkRootGeneration, BtrfsConstants.ChunkTreeObjectId, isFsTree: false);
        CheckTreeRoot(snap.ExtentRoot.Bytenr, snap.ExtentRoot.Level, snap.ExtentRoot.Generation, BtrfsConstants.ExtentTreeObjectId, isFsTree: false);
        CheckTreeRoot(snap.DevRoot.Bytenr, snap.DevRoot.Level, snap.DevRoot.Generation, BtrfsConstants.DevTreeObjectId, isFsTree: false);
        CheckTreeRoot(snap.CsumRoot.Bytenr, snap.CsumRoot.Level, snap.CsumRoot.Generation, BtrfsConstants.CsumTreeObjectId, isFsTree: false);
        if (snap.HasFreeSpace) CheckTreeRoot(snap.FreeSpaceRoot.Bytenr, snap.FreeSpaceRoot.Level, snap.FreeSpaceRoot.Generation, BtrfsConstants.FreeSpaceTreeObjectId, isFsTree: false);
        if (snap.HasBlockGroup) CheckTreeRoot(snap.BlockGroupRoot.Bytenr, snap.BlockGroupRoot.Level, snap.BlockGroupRoot.Generation, BtrfsConstants.BlockGroupTreeObjectId, isFsTree: false);
        if (snap.HasUuidTree) CheckTreeRoot(snap.UuidRoot.Bytenr, snap.UuidRoot.Level, snap.UuidRoot.Generation, BtrfsConstants.UuidTreeObjectId, isFsTree: false);
        if (snap.HasQuotaTree) CheckTreeRoot(snap.QuotaRoot.Bytenr, snap.QuotaRoot.Level, snap.QuotaRoot.Generation, BtrfsConstants.QuotaTreeObjectId, isFsTree: false);
        if (snap.HasRaidStripeTree) CheckTreeRoot(snap.RaidStripeRoot.Bytenr, snap.RaidStripeRoot.Level, snap.RaidStripeRoot.Generation, BtrfsConstants.RaidStripeTreeObjectId, isFsTree: false);
        foreach (var (extraId, extraRi) in snap.ExtraRoots)
            CheckTreeRoot(extraRi.Bytenr, extraRi.Level, extraRi.Generation, extraId, isFsTree: extraId == BtrfsConstants.DataRelocTreeObjectId);
        foreach (var (svId, svRi) in snap.Subvols)
            CheckTreeRoot(svRi.Bytenr, svRi.Level, svRi.Generation, svId, isFsTree: true);

        if (repair && dirtyPhysDevs.Count > 0)
        {
            foreach (ulong id in dirtyPhysDevs)
                Devices.GetDevice(id).Sync();
            dirtyPhysDevs.Clear();
            NodeCache.Clear();
        }

        // =========================================================================
        // Dimension 2: sys_chunk_array vs CHUNK_TREE, stripes vs DEV_EXTENT, DEV_ITEM.bytes_used
        // =========================================================================
        var sysMap = new ChunkMap();
        try
        {
            sysMap.LoadSysChunkArray(sb.SysChunkArray.AsSpan(0, (int)sb.SysChunkArraySize));
        }
        catch (Exception ex)
        {
            report.AddFinding(2, "chunk", $"sys_chunk_array parse error: {ex.Message}");
        }

        var chunksByLogical = new Dictionary<ulong, ChunkItem>();
        var chunkList = snap.ChunksMap.Chunks;
        Array.Sort(chunkList, (a, b) => a.Logical.CompareTo(b.Logical));
        ulong prevChunkEnd = 0;
        foreach (var c in chunkList)
        {
            report.ChunksChecked++;
            chunksByLogical[c.Logical] = c;
            if (c.Logical < prevChunkEnd)
                report.AddFinding(2, "chunk", $"overlapping CHUNK_ITEM at logical 0x{c.Logical:x} (prev end 0x{prevChunkEnd:x})");
            prevChunkEnd = Math.Max(prevChunkEnd, c.Logical + c.Length);
        }

        var sysChunksInSb = sysMap.Chunks.ToDictionary(c => c.Logical);
        var sysChunksInTree = chunkList.Where(c => (c.Type & BtrfsConstants.BlockGroupSystem) != 0).ToDictionary(c => c.Logical);
        foreach (var (log, c) in sysChunksInTree)
        {
            if (!sysChunksInSb.TryGetValue(log, out var sc) || sc.Length != c.Length || sc.Type != c.Type || sc.NumStripes != c.NumStripes)
                report.AddFinding(2, "chunk", $"SYSTEM chunk 0x{log:x} in CHUNK_TREE mismatches superblock sys_chunk_array");
        }
        foreach (var (log, _) in sysChunksInSb)
        {
            if (!sysChunksInTree.ContainsKey(log))
                report.AddFinding(2, "chunk", $"superblock sys_chunk_array has SYSTEM chunk 0x{log:x} missing from CHUNK_TREE");
        }

        // Load all DEV_EXTENTs from DEV_TREE.
        var devExtentsByKey = new Dictionary<(ulong DevId, ulong Offset), DevExtent>();
        var devExtentsByDev = new Dictionary<ulong, List<(ulong Start, ulong End, ulong ChunkLogical)>>();
        if (!corruptTrees.Contains(BtrfsConstants.DevTreeObjectId))
        {
            ScanRangeSnap(
                snap,
                snap.DevRoot.Bytenr,
                new DiskKey(0, 0, 0),
                new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                item =>
                {
                    if (item.Key.Type != BtrfsConstants.DevExtentKey)
                        return true;
                    var de = DevExtent.Parse(item.Span);
                    devExtentsByKey[(item.Key.ObjectId, item.Key.Offset)] = de;
                    if (!devExtentsByDev.TryGetValue(item.Key.ObjectId, out var list))
                    {
                        list = [];
                        devExtentsByDev[item.Key.ObjectId] = list;
                    }
                    list.Add((item.Key.Offset, item.Key.Offset + de.Length, de.ChunkOffset));
                    return true;
                });
        }

        // Verify no overlapping or out-of-bounds DEV_EXTENTs per device, and compute actual DEV_ITEM.bytes_used.
        var expectedDevBytesUsed = new Dictionary<ulong, ulong>();
        foreach (var m in Devices.Members)
            expectedDevBytesUsed[m.DevId] = 0;

        foreach (var (devId, list) in devExtentsByDev)
        {
            list.Sort((a, b) => a.Start.CompareTo(b.Start));
            ulong prevEnd = 0;
            ulong devTotal = snap.DevItems.TryGetValue(devId, out var di) ? di.TotalBytes : (ulong)Devices.GetDevice(devId).Size;
            ulong usedSum = 0;
            foreach (var (start, end, chunkLogical) in list)
            {
                if (start < 1024UL * 1024UL)
                    report.AddFinding(2, "dev_extent", $"devid={devId} DEV_EXTENT 0x{start:x} overlaps reserved [0, 1 MiB)");
                if (end > devTotal)
                    report.AddFinding(2, "dev_extent", $"devid={devId} DEV_EXTENT [0x{start:x}, 0x{end:x}) exceeds device total_bytes 0x{devTotal:x}");
                if (start < prevEnd)
                    report.AddFinding(2, "dev_extent", $"devid={devId} overlapping DEV_EXTENT at 0x{start:x} (prev end 0x{prevEnd:x})");
                prevEnd = Math.Max(prevEnd, end);
                usedSum += end - start;

                if (!chunksByLogical.ContainsKey(chunkLogical))
                    report.AddFinding(2, "dev_extent", $"devid={devId} orphan DEV_EXTENT at 0x{start:x} references missing chunk 0x{chunkLogical:x}");
            }
            expectedDevBytesUsed[devId] = usedSum;
        }

        // Cross-check every CHUNK_ITEM stripe against DEV_EXTENT.
        foreach (var c in chunkList)
        {
            ulong stripeLen = ChunkStripePhysicalLength(c);
            foreach (var st in c.Stripes)
            {
                if (!devExtentsByKey.TryGetValue((st.DevId, st.Offset), out var de))
                {
                    report.AddFinding(2, "chunk", $"chunk 0x{c.Logical:x} stripe (dev={st.DevId}, off=0x{st.Offset:x}) missing matching DEV_EXTENT");
                }
                else if (de.ChunkOffset != c.Logical || de.Length != stripeLen)
                {
                    report.AddFinding(
                        2,
                        "chunk",
                        $"chunk 0x{c.Logical:x} stripe (dev={st.DevId}, off=0x{st.Offset:x}, len={stripeLen}) mismatches DEV_EXTENT (chunk=0x{de.ChunkOffset:x}, len={de.Length})");
                }
            }
        }

        // Reconcile DEV_ITEM.bytes_used in CHUNK_TREE.
        foreach (var (devId, actualUsed) in expectedDevBytesUsed)
        {
            if (snap.DevItems.TryGetValue(devId, out var di) && di.BytesUsed != actualUsed)
            {
                devBytesUsedRepairs[devId] = actualUsed;
                report.AddFinding(
                    2,
                    "dev_item",
                    $"devid={devId} DEV_ITEM.bytes_used mismatch (recorded={di.BytesUsed}, actual={actualUsed})",
                    repaired: repair);
            }
        }

        // =========================================================================
        // Dimension 4: EXTENT_TREE & BLOCK_GROUP_ITEM & Superblock bytes_used
        // =========================================================================
        var bgs = LoadBlockGroupsFromSnapshot(snap);
        bgs.Sort((a, b) => a.Start.CompareTo(b.Start));
        var bgByStart = new Dictionary<ulong, BlockGroupItem>(bgs.Count);
        var bgActualExtents = new Dictionary<ulong, List<ByteInterval>>(bgs.Count);
        var bgActualUsed = new Dictionary<ulong, ulong>(bgs.Count);

        foreach (var bg in bgs)
        {
            bgByStart[bg.Start] = bg;
            bgActualExtents[bg.Start] = [];
            bgActualUsed[bg.Start] = 0;

            if (!chunksByLogical.TryGetValue(bg.Start, out var c) || c.Length != bg.Length || c.Type != bg.Flags)
                report.AddFinding(4, "block_group", $"BLOCK_GROUP_ITEM [0x{bg.Start:x}, +0x{bg.Length:x}) does not match any CHUNK_ITEM");
        }
        foreach (var c in chunkList)
        {
            if (!bgByStart.ContainsKey(c.Logical))
                report.AddFinding(4, "block_group", $"CHUNK_ITEM 0x{c.Logical:x} is missing matching BLOCK_GROUP_ITEM");
        }

        var extentItems = new Dictionary<ulong, ExtentItem>();
        var keyedRefSums = new Dictionary<ulong, ulong>();
        ulong nodeSize = sb.NodeSize;
        ulong sectorSize = sb.SectorSize;

        if (!corruptTrees.Contains(BtrfsConstants.ExtentTreeObjectId))
        {
            ScanRangeSnap(
                snap,
                snap.ExtentRoot.Bytenr,
                new DiskKey(0, 0, 0),
                new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                item =>
                {
                    switch (item.Key.Type)
                    {
                        case BtrfsConstants.ExtentItemKey:
                        case BtrfsConstants.MetadataItemKey:
                        {
                            var ei = ExtentItem.Parse(item.Key, item.Span, nodeSize);
                            report.ExtentsChecked++;
                            extentItems[ei.Bytenr] = ei;
                            break;
                        }
                        case BtrfsConstants.TreeBlockRefKey:
                        case BtrfsConstants.SharedBlockRefKey:
                            keyedRefSums[item.Key.ObjectId] = keyedRefSums.GetValueOrDefault(item.Key.ObjectId) + 1;
                            break;
                        case BtrfsConstants.ExtentDataRefKey:
                        {
                            var kr = ExtentInlineRef.ParseKeyedDataRef(item.Span);
                            keyedRefSums[item.Key.ObjectId] = keyedRefSums.GetValueOrDefault(item.Key.ObjectId) + kr.DataCount;
                            break;
                        }
                        case BtrfsConstants.SharedDataRefKey:
                        {
                            uint cnt = item.Length >= 4 ? BinaryPrimitives.ReadUInt32LittleEndian(item.Span) : 1u;
                            keyedRefSums[item.Key.ObjectId] = keyedRefSums.GetValueOrDefault(item.Key.ObjectId) + cnt;
                            break;
                        }
                    }
                    return true;
                });
        }

        // Check extent alignment, BG membership/type, non-overlap, and inline+keyed ref sum.
        var sortedExtents = extentItems.Values.OrderBy(e => e.Bytenr).ToList();
        ulong prevExtEnd = 0;
        foreach (var ei in sortedExtents)
        {
            bool isData = (ei.Flags & BtrfsConstants.ExtentFlagData) != 0;
            bool isTree = (ei.Flags & BtrfsConstants.ExtentFlagTreeBlock) != 0;
            ulong reqAlign = isTree ? nodeSize : sectorSize;
            if ((ei.Bytenr % reqAlign) != 0 || (ei.Length % reqAlign) != 0 || ei.Length == 0)
                report.AddFinding(4, "extent", $"extent 0x{ei.Bytenr:x} (len={ei.Length}) misaligned for align={reqAlign}");

            if (ei.Bytenr < prevExtEnd)
                report.AddFinding(4, "extent", $"overlapping extents in EXTENT_TREE at 0x{ei.Bytenr:x} (prev end 0x{prevExtEnd:x})");
            prevExtEnd = Math.Max(prevExtEnd, ei.Bytenr + ei.Length);

            BlockGroupItem? ownerBg = null;
            foreach (var bg in bgs)
            {
                if (ei.Bytenr >= bg.Start && ei.Bytenr + ei.Length <= bg.Start + bg.Length)
                {
                    ownerBg = bg;
                    break;
                }
            }
            if (ownerBg is null)
            {
                report.AddFinding(4, "extent", $"extent [0x{ei.Bytenr:x}, +0x{ei.Length:x}) does not fall inside any BLOCK_GROUP_ITEM");
            }
            else
            {
                if (isData && (ownerBg.Flags & BtrfsConstants.BlockGroupData) == 0)
                    report.AddFinding(4, "extent", $"data extent 0x{ei.Bytenr:x} resides in non-DATA block group 0x{ownerBg.Start:x}");
                if (isTree && (ownerBg.Flags & (BtrfsConstants.BlockGroupMetadata | BtrfsConstants.BlockGroupSystem)) == 0)
                    report.AddFinding(4, "extent", $"tree block 0x{ei.Bytenr:x} resides in non-METADATA/SYSTEM block group 0x{ownerBg.Start:x}");

                SpaceAllocator.InsertIntervalInPlace(bgActualExtents[ownerBg.Start], new ByteInterval(ei.Bytenr, ei.Bytenr + ei.Length));
                bgActualUsed[ownerBg.Start] += ei.Length;
            }

            // Sum inline + keyed backrefs (excluding EXTENT_OWNER_REF which is squota metadata, not a refcount).
            ulong backrefSum = keyedRefSums.GetValueOrDefault(ei.Bytenr);
            foreach (var ir in ei.InlineRefs)
            {
                backrefSum += ir.Type switch
                {
                    BtrfsConstants.TreeBlockRefKey or BtrfsConstants.SharedBlockRefKey => 1UL,
                    BtrfsConstants.ExtentDataRefKey => ir.DataCount,
                    BtrfsConstants.SharedDataRefKey => ir.SharedCount,
                    _ => 0UL,
                };
            }
            if (ei.Refs == 0 || backrefSum != ei.Refs)
                report.AddFinding(4, "extent", $"extent 0x{ei.Bytenr:x} refcount mismatch (header refs={ei.Refs}, sum(backrefs)={backrefSum})");
        }

        // Cross-check reachable tree blocks vs EXTENT_TREE.
        foreach (var (tbBytenr, expectedRefs) in expectedTreeBlockRefs)
        {
            if (!extentItems.TryGetValue(tbBytenr, out var ei))
                report.AddFinding(4, "extent", $"reachable tree block 0x{tbBytenr:x} missing from EXTENT_TREE");
            else if ((ei.Flags & BtrfsConstants.ExtentFlagTreeBlock) == 0)
                report.AddFinding(4, "extent", $"reachable tree block 0x{tbBytenr:x} not marked EXTENT_FLAG_TREE_BLOCK");
            else if (ei.Refs != expectedRefs)
                report.AddFinding(4, "extent", $"tree block 0x{tbBytenr:x} refcount mismatch (EXTENT_TREE={ei.Refs}, reachable={expectedRefs})");
        }

        // Cross-check unique leaf data extent references vs EXTENT_TREE.
        foreach (var ((extBytenr, extLen), actualRefs) in actualLeafDataRefs)
        {
            if (!extentItems.TryGetValue(extBytenr, out var ei))
                report.AddFinding(4, "extent", $"referenced data extent [0x{extBytenr:x}, +{extLen}) missing from EXTENT_TREE");
            else if (ei.Length != extLen || ei.Refs != actualRefs)
                report.AddFinding(4, "extent", $"data extent 0x{extBytenr:x} mismatch (EXTENT_TREE len={ei.Length} refs={ei.Refs}, FS trees len={extLen} refs={actualRefs})");
        }

        // Reconcile BLOCK_GROUP_ITEM.used and Superblock.bytes_used.
        ulong actualTotalBytesUsed = 0;
        foreach (var bg in bgs)
        {
            ulong actualUsed = bgActualUsed[bg.Start];
            actualTotalBytesUsed += actualUsed;
            if (bg.Used != actualUsed)
            {
                bgUsedRepairs.Add(bg.Start);
                report.AddFinding(
                    4,
                    "block_group",
                    $"BLOCK_GROUP_ITEM 0x{bg.Start:x} used mismatch (recorded={bg.Used}, actual={actualUsed})",
                    repaired: repair);
            }
            if (IsZoned)
            {
                var ci = snap.ChunksMap.FindChunk(bg.Start, bg.Length);
                if (ci.Length % ZoneSize != 0)
                    report.AddFinding(4, "zoned", $"zoned chunk 0x{ci.Logical:x} length 0x{ci.Length:x} unaligned to zone_size 0x{ZoneSize:x}", repaired: false);
                if (!BtrfsZoned.ProfileSupported(ci.Type, snap.HasRaidStripeTree))
                    report.AddFinding(4, "zoned", $"zoned chunk 0x{ci.Logical:x} unsupported profile {BtrfsFormatting.BlockGroupFlagsString(ci.Type)}", repaired: false);
                if ((ci.Type & BtrfsConstants.BlockGroupDup) != 0 && ci.Stripes.Length >= 2 &&
                    ci.Stripes[0].DevId == ci.Stripes[1].DevId && ci.Stripes[0].Offset == ci.Stripes[1].Offset)
                {
                    report.AddFinding(4, "zoned", $"zoned DUP chunk 0x{ci.Logical:x} shares physical zone 0x{ci.Stripes[0].Offset:x}", repaired: false);
                }
                var extList = bgActualExtents[bg.Start];
                ulong maxAllocRel = extList.Count > 0 ? extList[^1].End - bg.Start : 0;
                for (int si = 0; si < ci.Stripes.Length; si++)
                {
                    var st = ci.Stripes[si];
                    if (st.Offset % ZoneSize != 0)
                    {
                        report.AddFinding(4, "zoned", $"zoned chunk 0x{ci.Logical:x} stripe[{si}] offset 0x{st.Offset:x} unaligned", repaired: false);
                        continue;
                    }
                    var zd = ZonedFormatting.AsZoned(Devices.GetDevice(st.DevId));
                    if (zd is null)
                    {
                        report.AddFinding(4, "zoned", $"zoned chunk 0x{ci.Logical:x} devid={st.DevId} is not a zoned device", repaired: false);
                        continue;
                    }
                    var zones = zd.ReportZones(st.Offset, 1);
                    if (zones.Length == 0)
                    {
                        report.AddFinding(4, "zoned", $"zoned chunk 0x{ci.Logical:x} stripe[{si}] zone 0x{st.Offset:x} missing", repaired: false);
                        continue;
                    }
                    var z = zones[0];
                    if (z.Condition is ZoneCondition.Offline or ZoneCondition.ReadOnly)
                        report.AddFinding(4, "zoned", $"zoned BG 0x{bg.Start:x} stripe[{si}] zone 0x{st.Offset:x} is {z.Condition}", repaired: false);
                    if (z.IsSequential && (ci.Type & (BtrfsConstants.BlockGroupRaid0 | BtrfsConstants.BlockGroupRaid10)) == 0)
                    {
                        ulong wpRel = z.Condition == ZoneCondition.Full ? z.Capacity : (z.WritePointer > z.Start ? z.WritePointer - z.Start : 0);
                        if (maxAllocRel > wpRel)
                            report.AddFinding(4, "zoned", $"zoned BG 0x{bg.Start:x} stripe[{si}] highest allocated offset 0x{maxAllocRel:x} > physical wp 0x{wpRel:x}", repaired: false);
                        if (maxAllocRel > z.Capacity)
                            report.AddFinding(4, "zoned", $"zoned BG 0x{bg.Start:x} stripe[{si}] highest allocated offset 0x{maxAllocRel:x} > zone capacity 0x{z.Capacity:x}", repaired: false);
                    }
                }
            }
        }
        if (sb.BytesUsed != actualTotalBytesUsed)
        {
            sbBytesUsedNeedsRepair = true;
            report.AddFinding(
                4,
                "superblock",
                $"superblock bytes_used mismatch (recorded={sb.BytesUsed}, actual={actualTotalBytesUsed})",
                repaired: repair);
        }

        // =========================================================================
        // Dimension 5: FREE_SPACE_TREE reconciliation (if CompatRoFreeSpaceTreeValid)
        // =========================================================================
        bool hasValidFst = (sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTree) != 0 &&
                           (sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTreeValid) != 0 &&
                           snap.HasFreeSpace &&
                           !corruptTrees.Contains(BtrfsConstants.FreeSpaceTreeObjectId);
        if (hasValidFst)
        {
            foreach (var bg in bgs)
            {
                var tmpBgState = new BlockGroupState(bg) { Allocated = bgActualExtents[bg.Start] };
                var expectedFree = SpaceAllocator.FreeSpaceIntervals(tmpBgState);

                bool foundInfo = false;
                uint recordedCount = 0;
                uint recordedFlags = 0;
                var recordedFree = new List<ByteInterval>();

                ScanRangeSnap(
                    snap,
                    snap.FreeSpaceRoot.Bytenr,
                    new DiskKey(bg.Start, 0, 0),
                    new DiskKey(bg.Start + bg.Length - 1, byte.MaxValue, ulong.MaxValue),
                    item =>
                    {
                        switch (item.Key.Type)
                        {
                            case BtrfsConstants.FreeSpaceInfoKey:
                                if (item.Key.ObjectId == bg.Start && item.Key.Offset == bg.Length && item.Length >= BtrfsConstants.FreeSpaceInfoSize)
                                {
                                    foundInfo = true;
                                    recordedCount = BinaryPrimitives.ReadUInt32LittleEndian(item.Span[0..4]);
                                    recordedFlags = BinaryPrimitives.ReadUInt32LittleEndian(item.Span[4..8]);
                                }
                                break;
                            case BtrfsConstants.FreeSpaceExtentKey:
                                SpaceAllocator.InsertIntervalInPlace(recordedFree, new ByteInterval(item.Key.ObjectId, item.Key.ObjectId + item.Key.Offset));
                                break;
                            case BtrfsConstants.FreeSpaceBitmapKey:
                                DecodeFreeSpaceBitmap(item.Key.ObjectId, item.Key.Offset, item.Span, sectorSize, recordedFree);
                                break;
                        }
                        return true;
                    });

                bool matches = foundInfo &&
                               recordedCount == (uint)expectedFree.Count &&
                               IntervalsEqual(expectedFree, recordedFree);
                if (!matches)
                {
                    fstRepairs.Add(bg.Start);
                    report.AddFinding(
                        5,
                        "free_space_tree",
                        $"FREE_SPACE_TREE mismatch for BG 0x{bg.Start:x} (infoFound={foundInfo} count={recordedCount}/{expectedFree.Count} flags=0x{recordedFlags:x} intervals={recordedFree.Count}/{expectedFree.Count})",
                        repaired: repair);
                }
            }
        }

        // =========================================================================
        // Dimension 7: All FS Trees (subvols/snapshots) metadata & ROOT_REF/BACKREF
        // (run before Dimension 6 so we know which data extents belong to NODATASUM inodes!)
        // =========================================================================
        // 7a. ROOT_REF <-> ROOT_BACKREF symmetry in ROOT_TREE.
        var rootRefs = new Dictionary<(ulong ParentId, ulong ChildId), RootRef>();
        var rootBackrefs = new Dictionary<(ulong ParentId, ulong ChildId), RootRef>();
        if (!corruptTrees.Contains(BtrfsConstants.RootTreeObjectId))
        {
            ScanRangeSnap(
                snap,
                sb.Root,
                new DiskKey(0, 0, 0),
                new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                item =>
                {
                    if (item.Key.Type == BtrfsConstants.RootRefKey)
                        rootRefs[(item.Key.ObjectId, item.Key.Offset)] = RootRef.Parse(item.Span);
                    else if (item.Key.Type == BtrfsConstants.RootBackrefKey)
                        rootBackrefs[(item.Key.Offset, item.Key.ObjectId)] = RootRef.Parse(item.Span);
                    return true;
                });

            foreach (var (pair, rr) in rootRefs)
            {
                if (!rootBackrefs.TryGetValue(pair, out var br) || br.DirId != rr.DirId || br.Sequence != rr.Sequence || br.Name != rr.Name)
                    report.AddFinding(7, "root_ref", $"ROOT_REF ({pair.ParentId}->{pair.ChildId} '{rr.Name}') missing or mismatched ROOT_BACKREF");
            }
            foreach (var (pair, br) in rootBackrefs)
            {
                if (!rootRefs.ContainsKey(pair))
                    report.AddFinding(7, "root_ref", $"ROOT_BACKREF ({pair.ChildId}->{pair.ParentId} '{br.Name}') missing matching ROOT_REF");
            }
        }

        var csummedRanges = new List<ByteInterval>(); // merged sorted ranges of non-NODATASUM FileExtentReg data on disk

        foreach (var (svId, svRi) in snap.Subvols.OrderBy(kv => kv.Key))
        {
            report.SubvolsChecked++;
            if (corruptTrees.Contains(svId))
                continue;

            var inodes = new Dictionary<ulong, FsInodeCheckState>();
            FsInodeCheckState GetOrAdd(ulong ino)
            {
                if (!inodes.TryGetValue(ino, out var st))
                {
                    st = new FsInodeCheckState();
                    inodes[ino] = st;
                }
                return st;
            }

            ScanRangeSnap(
                snap,
                svRi.Bytenr,
                new DiskKey(0, 0, 0),
                new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                item =>
                {
                    switch (item.Key.Type)
                    {
                        case BtrfsConstants.InodeItemKey:
                            GetOrAdd(item.Key.ObjectId).Item = InodeItem.Parse(item.Span);
                            break;
                        case BtrfsConstants.InodeRefKey:
                            GetOrAdd(item.Key.ObjectId).RefCount += (uint)InodeRef.ParseAll(item.Span).Count;
                            break;
                        case BtrfsConstants.InodeExtRefKey:
                            GetOrAdd(item.Key.ObjectId).RefCount += (uint)InodeExtRef.ParseAll(item.Span).Count;
                            break;
                        case BtrfsConstants.DirItemKey:
                        {
                            var st = GetOrAdd(item.Key.ObjectId);
                            foreach (var di in DirItem.ParseAll(item.Span))
                            {
                                ulong expectedHash = Checksums.NameHash(Encoding.UTF8.GetBytes(di.Name));
                                if (expectedHash != item.Key.Offset)
                                    report.AddFinding(7, "dir_item", $"subvol {svId} dir {item.Key.ObjectId} DIR_ITEM '{di.Name}' hash mismatch");
                                st.DirItems[di.Name] = new DirRefEntry(di.Name, di.Location, di.Type);
                            }
                            break;
                        }
                        case BtrfsConstants.DirIndexKey:
                        {
                            var st = GetOrAdd(item.Key.ObjectId);
                            foreach (var di in DirItem.ParseAll(item.Span))
                                st.DirIndexes[item.Key.Offset] = new DirRefEntry(di.Name, di.Location, di.Type);
                            break;
                        }
                        case BtrfsConstants.ExtentDataKey:
                            GetOrAdd(item.Key.ObjectId).Extents.Add(FileExtent.Parse(item.Key.Offset, item.Span));
                            break;
                    }
                    return true;
                });

            foreach (var (ino, st) in inodes.OrderBy(kv => kv.Key))
            {
                if (st.Item is null)
                {
                    if (ino >= BtrfsConstants.FirstFreeObjectId && ino <= BtrfsConstants.LastFreeObjectId)
                        report.AddFinding(7, "inode", $"subvol {svId} inode {ino} has items without INODE_ITEM");
                    continue;
                }

                var inode = st.Item;
                bool isNoDataSum = (inode.Flags & BtrfsConstants.InodeNoDataSum) != 0;

                // 7b. Verify inode.nlink.
                if (inode.NLink != st.RefCount)
                {
                    GetOrAddRepair(inodeRepairs, svId, ino).FixedNLink = st.RefCount;
                    report.AddFinding(
                        7,
                        "inode_nlink",
                        $"subvol {svId} inode {ino} nlink mismatch (recorded={inode.NLink}, actual={st.RefCount})",
                        repaired: repair);
                }

                // 7c. Directories: DIR_ITEM <-> DIR_INDEX symmetry + dir inode.size == sum(2 * utf8_len(name)).
                if (inode.IsDir)
                {
                    var idxByName = new Dictionary<string, DirRefEntry>(StringComparer.Ordinal);
                    foreach (var (_, entry) in st.DirIndexes)
                    {
                        if (!idxByName.TryAdd(entry.Name, entry))
                            report.AddFinding(7, "dir_index", $"subvol {svId} dir {ino} duplicate DIR_INDEX name '{entry.Name}'");
                        if (!st.DirItems.TryGetValue(entry.Name, out var diEntry) ||
                            diEntry.Location != entry.Location || diEntry.FileType != entry.FileType)
                        {
                            report.AddFinding(7, "dir_index", $"subvol {svId} dir {ino} DIR_INDEX '{entry.Name}' missing or mismatched in DIR_ITEM");
                        }
                    }

                    ulong expectedDirSize = 0;
                    foreach (var (name, diEntry) in st.DirItems)
                    {
                        expectedDirSize += (ulong)(2 * Encoding.UTF8.GetByteCount(name));
                        if (!idxByName.ContainsKey(name))
                            report.AddFinding(7, "dir_item", $"subvol {svId} dir {ino} DIR_ITEM '{name}' missing in DIR_INDEX");
                        if (diEntry.Location.Type == BtrfsConstants.InodeItemKey &&
                            (!inodes.TryGetValue(diEntry.Location.ObjectId, out var childSt) || childSt.Item is null))
                        {
                            report.AddFinding(7, "dir_item", $"subvol {svId} dir {ino} entry '{name}' points to missing inode {diEntry.Location.ObjectId}");
                        }
                    }

                    if (inode.Size != expectedDirSize)
                    {
                        GetOrAddRepair(inodeRepairs, svId, ino).FixedDirSize = expectedDirSize;
                        report.AddFinding(
                            7,
                            "dir_size",
                            $"subvol {svId} dir {ino} size mismatch (recorded={inode.Size}, expected={expectedDirSize})",
                            repaired: repair);
                    }
                }

                // 7d. Regular files & symlinks: non-overlapping extents & inode.nbytes reconciliation.
                if (inode.IsRegular || inode.IsSymlink)
                {
                    st.Extents.Sort((a, b) => a.FileOffset.CompareTo(b.FileOffset));
                    ulong prevFileEnd = 0;
                    ulong expectedNBytes = 0;
                    foreach (var fe in st.Extents)
                    {
                        ulong spanLen = fe.Type == BtrfsConstants.FileExtentInline ? fe.RamBytes : fe.NumBytes;
                        if (fe.FileOffset < prevFileEnd)
                            report.AddFinding(7, "extent_data", $"subvol {svId} inode {ino} overlapping EXTENT_DATA at offset {fe.FileOffset} (prev end {prevFileEnd})");
                        prevFileEnd = Math.Max(prevFileEnd, fe.FileOffset + spanLen);

                        if (fe.Type == BtrfsConstants.FileExtentInline)
                        {
                            expectedNBytes += fe.RamBytes;
                            if (fe.FileOffset != 0)
                                report.AddFinding(7, "extent_data", $"subvol {svId} inode {ino} inline extent at non-zero offset {fe.FileOffset}");
                            if (fe.RamBytes == 0)
                                report.AddFinding(7, "extent_data", $"subvol {svId} inode {ino} inline extent has zero ram_bytes");
                            else if (fe.RamBytes > snap.Sb.SectorSize)
                                report.AddFinding(7, "extent_data", $"subvol {svId} inode {ino} inline extent ram_bytes={fe.RamBytes} exceeds sectorsize={snap.Sb.SectorSize}");
                            if (fe.Compression == BtrfsConstants.CompressNone)
                            {
                                if ((ulong)fe.InlineData.Length != fe.RamBytes)
                                    report.AddFinding(7, "extent_data", $"subvol {svId} inode {ino} uncompressed inline extent len={fe.InlineData.Length} != ram_bytes={fe.RamBytes}");
                            }
                            else
                            {
                                if (fe.Compression == BtrfsConstants.CompressZstd && (snap.Sb.IncompatFlags & BtrfsConstants.IncompatCompressZstd) == 0)
                                    report.AddFinding(7, "extent_data", $"subvol {svId} inode {ino} zstd inline extent missing INCOMPAT_COMPRESS_ZSTD");
                                if (fe.Compression == BtrfsConstants.CompressLzo && (snap.Sb.IncompatFlags & BtrfsConstants.IncompatCompressLzo) == 0)
                                    report.AddFinding(7, "extent_data", $"subvol {svId} inode {ino} lzo inline extent missing INCOMPAT_COMPRESS_LZO");
                                if (checkData && fe.RamBytes > 0 && fe.RamBytes <= snap.Sb.SectorSize)
                                {
                                    try
                                    {
                                        byte[] dec = Compression.DecompressExtent(fe.Compression, fe.InlineData, checked((int)fe.RamBytes), (int)snap.Sb.SectorSize);
                                        if ((ulong)dec.Length != fe.RamBytes)
                                            report.AddFinding(6, "data_csum", $"subvol {svId} inode {ino} compressed inline extent decoded {dec.Length} != ram_bytes {fe.RamBytes}");
                                    }
                                    catch (Exception ex)
                                    {
                                        report.AddFinding(6, "data_csum", $"subvol {svId} inode {ino} corrupt compressed inline extent: {ex.Message}");
                                    }
                                }
                            }
                        }
                        else if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                        {
                            expectedNBytes += fe.NumBytes;
                            // Prealloc extents and NODATASUM inodes do not have entries in CSUM_TREE.
                            if (fe.Type == BtrfsConstants.FileExtentReg && !isNoDataSum)
                            {
                                ulong rStart = fe.Compression != BtrfsConstants.CompressNone
                                    ? fe.DiskBytenr
                                    : fe.DiskBytenr + fe.Offset;
                                ulong rLen = fe.Compression != BtrfsConstants.CompressNone
                                    ? fe.DiskNumBytes
                                    : fe.NumBytes;
                                if (rLen > 0)
                                    SpaceAllocator.InsertIntervalInPlace(csummedRanges, new ByteInterval(rStart, rStart + rLen));
                            }
                        }
                    }

                    if (inode.NBytes != expectedNBytes)
                    {
                        GetOrAddRepair(inodeRepairs, svId, ino).FixedNBytes = expectedNBytes;
                        report.AddFinding(
                            7,
                            "inode_nbytes",
                            $"subvol {svId} inode {ino} nbytes mismatch (recorded={inode.NBytes}, actual={expectedNBytes})",
                            repaired: repair);
                    }
                }
            }
        }

        // =========================================================================
        // Dimension 6: CSUM_TREE coverage & optional `-data` full data replica verification
        // =========================================================================
        if (!corruptTrees.Contains(BtrfsConstants.CsumTreeObjectId))
        {
            int sectorSizeInt = (int)sectorSize;
            ushort csumType = sb.CsumType;
            int csumSz = Checksums.CsumSize(csumType);
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];

            foreach (var range in csummedRanges)
            {
                ulong extStart = range.Start;
                ulong extLen = range.End - range.Start;
                int numSectors = checked((int)(extLen / sectorSize));
                if (numSectors <= 0)
                    continue;

                int csumBytesLen = numSectors * csumSz;
                byte[] csumRented = ArrayPool<byte>.Shared.Rent(csumBytesLen);
                try
                {
                    Span<byte> expectedCsums = csumRented.AsSpan(0, csumBytesLen);
                    bool hasCsums = TryLookupDataCsumsSnap(snap, extStart, numSectors, csumSz, expectedCsums);
                    if (!hasCsums)
                    {
                        report.AddFinding(6, "csum", $"CSUM_TREE missing checksums for data range [0x{extStart:x}, +{extLen})");
                        continue;
                    }

                    if (!checkData)
                        continue;

                    report.DataExtentsChecked++;
                    ulong pos = 0;

                    while (pos < extLen)
                    {
                        var chunk = snap.ChunksMap.FindChunk(extStart + pos, sectorSize);
                        ulong maxInChunk = Math.Min(extLen - pos, (chunk.Logical + chunk.Length) - (extStart + pos));

                        if (Raid56.IsRaid56Profile(chunk.Type))
                        {
                            var r56Slices = Raid56.SplitSlices(chunk, extStart + pos, maxInChunk);
                            foreach (var sl in r56Slices)
                            {
                                int slLen = checked((int)sl.Length);
                                int slSectors = slLen / sectorSizeInt;
                                int slStartSec = (int)((pos + sl.BufOff) / sectorSize);
                                report.DataSectorsChecked += slSectors;
                                ReadOnlySpan<byte> slExp = expectedCsums.Slice(slStartSec * csumSz, slSectors * csumSz);

                                if (!Devices.TryGetDevice(sl.Target.DevId, out var dDev) || dDev is null)
                                {
                                    if (Degraded)
                                    {
                                        byte[] recBuf = ArrayPool<byte>.Shared.Rent(slLen);
                                        try
                                        {
                                            Raid56.ReadDataVerified(Devices, chunk, sl.Logical, recBuf.AsSpan(0, slLen), csumType, slExp, csumSz, sectorSizeInt, heal: false, metrics: null, extraLogicalVerify: null);
                                        }
                                        catch (Exception ex)
                                        {
                                            report.AddFinding(6, "data_csum", $"degraded RAID56 data slice logical 0x{sl.Logical:x} recovery failed: {ex.Message}");
                                        }
                                        finally { ArrayPool<byte>.Shared.Return(recBuf); }
                                        continue;
                                    }
                                    for (int s = 0; s < slSectors; s++)
                                        report.AddFinding(6, "data_csum", $"missing device devid={sl.Target.DevId} for RAID56 data sector 0x{sl.Logical + (ulong)(s * sectorSizeInt):x}");
                                    continue;
                                }

                                byte[] slBuf = ArrayPool<byte>.Shared.Rent(slLen);
                                try
                                {
                                    bool readOk = true;
                                    try { dDev.ReadAt(slBuf.AsSpan(0, slLen), sl.Target.PhysOffset); }
                                    catch { readOk = false; }
                                    if (readOk && Checksums.VerifySectorsFirstBad(csumType, slBuf.AsSpan(0, slLen), slExp, sectorSizeInt, csumSz) < 0)
                                        continue;

                                    for (int s = 0; s < slSectors; s++)
                                    {
                                        int sOff = s * sectorSizeInt;
                                        ReadOnlySpan<byte> sExp = slExp.Slice(s * csumSz, csumSz);
                                        if (readOk && Checksums.TryVerifySectorCsum(csumType, slBuf.AsSpan(sOff, sectorSizeInt), sExp))
                                            continue;
                                        bool healed = false;
                                        if (repair)
                                        {
                                            byte[] recSec = ArrayPool<byte>.Shared.Rent(sectorSizeInt);
                                            try
                                            {
                                                Raid56.ReadDataVerified(Devices, chunk, sl.Logical + (ulong)sOff, recSec.AsSpan(0, sectorSizeInt), csumType, sExp, csumSz, sectorSizeInt, heal: true, metrics: null, extraLogicalVerify: null);
                                                dirtyPhysDevs.Add(sl.Target.DevId);
                                                healed = true;
                                            }
                                            catch { }
                                            finally { ArrayPool<byte>.Shared.Return(recSec); }
                                        }
                                        report.AddFinding(6, "data_csum", $"RAID56 data checksum mismatch at logical 0x{sl.Logical + (ulong)sOff:x} (devid={sl.Target.DevId})", repaired: healed);
                                    }
                                }
                                finally { ArrayPool<byte>.Shared.Return(slBuf); }
                            }
                            pos += maxInChunk;
                            continue;
                        }

                        int repCount = ResolveDataSegmentSnap(snap, chunk, extStart + pos, maxInChunk, reps, out ulong segLen);
                        int segLenInt = checked((int)segLen);
                        int startSec = (int)(pos / sectorSize);
                        int segSectors = segLenInt / sectorSizeInt;
                        report.DataSectorsChecked += segSectors;

                        var repBufs = new byte[repCount][];
                        var repIoOk = new bool[repCount];
                        var repMissing = new bool[repCount];
                        for (int r = 0; r < repCount; r++)
                        {
                            repBufs[r] = ArrayPool<byte>.Shared.Rent(segLenInt);
                            if (Degraded && !Devices.HasDevice(reps[r].DevId))
                            {
                                repMissing[r] = true;
                                repIoOk[r] = false;
                                continue;
                            }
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
                            int minParallelSectors = (csumType is BtrfsConstants.CsumTypeBlake2 or BtrfsConstants.CsumTypeSha256) ? 64 : 512;
                            int maxDop = Math.Min(Environment.ProcessorCount, 16);
                            if (maxDop > 1 && segSectors >= minParallelSectors)
                            {
                                // Pack per-sector status in 1 byte: low 4 bits = badMask, high 4 bits = goodIdx + 1 (0 = none).
                                byte[] secStatus = ArrayPool<byte>.Shared.Rent(segSectors);
                                int anyBad = 0;
                                try
                                {
                                    const int sectorsPerTask = 64;
                                    int numTasks = (segSectors + sectorsPerTask - 1) / sectorsPerTask;
                                    int segStartSec = startSec;
                                    Parallel.For(0, numTasks, new ParallelOptions { MaxDegreeOfParallelism = maxDop }, t =>
                                    {
                                        int sStart = t * sectorsPerTask;
                                        int sCount = Math.Min(sectorsPerTask, segSectors - sStart);
                                        int sEnd = sStart + sCount;
                                        ReadOnlySpan<byte> taskExpected = csumRented.AsSpan((segStartSec + sStart) * csumSz, sCount * csumSz);

                                        if (repCount == 1)
                                        {
                                            if (!repIoOk[0])
                                            {
                                                secStatus.AsSpan(sStart, sCount).Fill(1);
                                                Volatile.Write(ref anyBad, 1);
                                                return;
                                            }
                                            ReadOnlySpan<byte> rep0Span = repBufs[0].AsSpan(sStart * sectorSizeInt, sCount * sectorSizeInt);
                                            int firstBadLocal = Checksums.VerifySectorRangeFirstBad(csumType, rep0Span, taskExpected, 0, sCount, sectorSizeInt, csumSz);
                                            if (firstBadLocal < 0)
                                            {
                                                secStatus.AsSpan(sStart, sCount).Clear();
                                                return;
                                            }
                                            if (firstBadLocal > 0)
                                                secStatus.AsSpan(sStart, firstBadLocal).Clear();
                                            secStatus[sStart + firstBadLocal] = 1;
                                            for (int k = firstBadLocal + 1; k < sCount; k++)
                                            {
                                                bool valid = Checksums.TryVerifySectorCsum(
                                                    csumType,
                                                    rep0Span.Slice(k * sectorSizeInt, sectorSizeInt),
                                                    taskExpected.Slice(k * csumSz, csumSz));
                                                secStatus[sStart + k] = valid ? (byte)0 : (byte)1;
                                            }
                                            Volatile.Write(ref anyBad, 1);
                                            return;
                                        }

                                        // Multi-replica SIMD batch fast path: verify every replica's 64-sector chunk first;
                                        // when all replicas are intact (common case), skip per-sector scalar checks completely.
                                        bool allReplicasGood = true;
                                        for (int r = 0; r < repCount; r++)
                                        {
                                            if (!repIoOk[r] ||
                                                Checksums.VerifySectorRangeFirstBad(
                                                    csumType,
                                                    repBufs[r].AsSpan(sStart * sectorSizeInt, sCount * sectorSizeInt),
                                                    taskExpected,
                                                    0,
                                                    sCount,
                                                    sectorSizeInt,
                                                    csumSz) >= 0)
                                            {
                                                allReplicasGood = false;
                                                break;
                                            }
                                        }
                                        if (allReplicasGood)
                                        {
                                            secStatus.AsSpan(sStart, sCount).Clear();
                                            return;
                                        }

                                        bool multiBad = false;
                                        for (int s = sStart; s < sEnd; s++)
                                        {
                                            int secOff = s * sectorSizeInt;
                                            ReadOnlySpan<byte> exp = csumRented.AsSpan((segStartSec + s) * csumSz, csumSz);
                                            int goodIdx = -1;
                                            int badMask = 0;
                                            for (int r = 0; r < repCount; r++)
                                            {
                                                bool valid = repIoOk[r] && Checksums.TryVerifySectorCsum(
                                                    csumType,
                                                    repBufs[r].AsSpan(secOff, sectorSizeInt),
                                                    exp);
                                                if (valid)
                                                {
                                                    if (goodIdx < 0) goodIdx = r;
                                                }
                                                else
                                                {
                                                    badMask |= 1 << r;
                                                }
                                            }
                                            if (badMask == 0)
                                            {
                                                secStatus[s] = 0;
                                            }
                                            else
                                            {
                                                secStatus[s] = (byte)(badMask | ((goodIdx + 1) << 4));
                                                multiBad = true;
                                            }
                                        }
                                        if (multiBad)
                                            Volatile.Write(ref anyBad, 1);
                                    });

                                    if (Volatile.Read(ref anyBad) != 0)
                                    {
                                        for (int s = 0; s < segSectors; s++)
                                        {
                                            byte packed = secStatus[s];
                                            int badMask = packed & 0x0F;
                                            if (badMask == 0) continue;
                                            int goodIdx = (packed >> 4) - 1;
                                            int secOff = s * sectorSizeInt;
                                            ulong badLogical = extStart + pos + (ulong)secOff;
                                            for (int r = 0; r < repCount; r++)
                                            {
                                                if ((badMask & (1 << r)) == 0) continue;
                                                if (repMissing[r] && goodIdx >= 0) continue;
                                                bool canHeal = repair && goodIdx >= 0;
                                                if (canHeal)
                                                {
                                                    Devices.GetDevice(reps[r].DevId).WriteAt(
                                                        repBufs[goodIdx].AsSpan(secOff, sectorSizeInt),
                                                        reps[r].PhysOffset + secOff);
                                                    dirtyPhysDevs.Add(reps[r].DevId);
                                                }
                                                report.AddFinding(
                                                    6,
                                                    "data_csum",
                                                    $"data checksum mismatch at logical 0x{badLogical:x} replica#{r} (devid={reps[r].DevId})",
                                                    repaired: canHeal);
                                            }
                                        }
                                    }
                                }
                                finally
                                {
                                    ArrayPool<byte>.Shared.Return(secStatus);
                                }
                            }
                            else
                            {
                                for (int s = 0; s < segSectors; s++)
                                {
                                    int secOff = s * sectorSizeInt;
                                    ReadOnlySpan<byte> exp = expectedCsums.Slice((startSec + s) * csumSz, csumSz);

                                    int goodIdx = -1;
                                    int badMask = 0;
                                    for (int r = 0; r < repCount; r++)
                                    {
                                        bool valid = repIoOk[r] && Checksums.TryVerifySectorCsum(
                                            csumType,
                                            repBufs[r].AsSpan(secOff, sectorSizeInt),
                                            exp);
                                        if (valid)
                                        {
                                            if (goodIdx < 0) goodIdx = r;
                                        }
                                        else
                                        {
                                            badMask |= 1 << r;
                                        }
                                    }

                                    if (badMask != 0)
                                    {
                                        ulong badLogical = extStart + pos + (ulong)secOff;
                                        for (int r = 0; r < repCount; r++)
                                        {
                                            if ((badMask & (1 << r)) == 0) continue;
                                            if (repMissing[r] && goodIdx >= 0) continue;
                                            bool canHeal = repair && goodIdx >= 0;
                                            if (canHeal)
                                            {
                                                Devices.GetDevice(reps[r].DevId).WriteAt(
                                                    repBufs[goodIdx].AsSpan(secOff, sectorSizeInt),
                                                    reps[r].PhysOffset + secOff);
                                                dirtyPhysDevs.Add(reps[r].DevId);
                                            }
                                            report.AddFinding(
                                                6,
                                                "data_csum",
                                                $"data checksum mismatch at logical 0x{badLogical:x} replica#{r} (devid={reps[r].DevId})",
                                                repaired: canHeal);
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
            }

            // Dimension 6b: RAID5/6 P & Q parity consistency verification across allocated Full Stripes.
            if (checkData && !Degraded)
            {
                foreach (var ch in snap.ChunksMap.Chunks)
                {
                    if (!Raid56.IsRaid56Profile(ch.Type)) continue;
                    int nrData = Raid56.DataStripes(ch);
                    int nrParity = Raid56.ParityCount(ch.Type);
                    ulong sl = ch.StripeLen > 0 ? ch.StripeLen : Raid56.DefaultStripeLen;
                    int slInt = checked((int)sl);
                    ulong fullLen = (ulong)nrData * sl;
                    ulong uSize = (ch.Type & BtrfsConstants.BlockGroupData) != 0 ? sectorSize : nodeSize;
                    if (uSize == 0 || sl % uSize != 0) uSize = sectorSize;
                    int uSizeInt = checked((int)uSize);
                    int unitsPerStripe = (int)(sl / uSize);

                    if (!bgActualExtents.TryGetValue(ch.Logical, out var allocList) || allocList.Count == 0)
                        continue;

                    var activeUnits = new Dictionary<ulong, bool[]>();
                    foreach (var iv in allocList)
                    {
                        ulong st = Math.Max(iv.Start, ch.Logical);
                        ulong en = Math.Min(iv.End, ch.Logical + ch.Length);
                        for (ulong addr = st; addr < en; addr += uSize)
                        {
                            ulong rel = addr - ch.Logical;
                            ulong sn = rel / fullLen;
                            int uIdx = (int)(((rel % fullLen) % sl) / uSize);
                            if (!activeUnits.TryGetValue(sn, out var mask))
                            {
                                mask = new bool[unitsPerStripe];
                                activeUnits[sn] = mask;
                            }
                            mask[uIdx] = true;
                        }
                    }
                    if (activeUnits.Count == 0) continue;

                    var dBufs = new byte[nrData][];
                    var uBufs = new byte[nrData][];
                    for (int j = 0; j < nrData; j++)
                    {
                        dBufs[j] = new byte[slInt];
                        uBufs[j] = new byte[uSizeInt];
                    }
                    byte[] pBuf = new byte[slInt];
                    byte[]? qBuf = nrParity == 2 ? new byte[slInt] : null;
                    byte[] expP = new byte[uSizeInt];
                    byte[] expQ = new byte[uSizeInt];

                    foreach (ulong sn in activeUnits.Keys.Order())
                    {
                        var rfs = Raid56.MapFullStripe(ch, sn);
                        bool dataReadOk = true;
                        for (int j = 0; j < nrData; j++)
                        {
                            if (!Devices.TryGetDevice(rfs.Data[j].DevId, out var d) || d is null) { dataReadOk = false; break; }
                            try { d.ReadAt(dBufs[j], rfs.Data[j].PhysOff); }
                            catch { dataReadOk = false; break; }
                        }
                        if (!dataReadOk) continue;

                        bool pReadOk = false;
                        if (Devices.TryGetDevice(rfs.P.DevId, out var pd) && pd is not null)
                        {
                            try { pd.ReadAt(pBuf, rfs.P.PhysOff); pReadOk = true; }
                            catch { }
                        }
                        bool qReadOk = nrParity < 2;
                        if (nrParity == 2 && Devices.TryGetDevice(rfs.Q.DevId, out var qd) && qd is not null)
                        {
                            try { qd.ReadAt(qBuf!, rfs.Q.PhysOff); qReadOk = true; }
                            catch { }
                        }

                        var mask = activeUnits[sn];
                        for (int uIdx = 0; uIdx < unitsPerStripe; uIdx++)
                        {
                            if (!mask[uIdx]) continue;
                            int off = uIdx * uSizeInt;
                            for (int j = 0; j < nrData; j++)
                                Buffer.BlockCopy(dBufs[j], off, uBufs[j], 0, uSizeInt);
                            if (nrParity == 1)
                                Raid56.GenRaid5Parity(uBufs, uSizeInt, expP);
                            else
                                Raid56.GenRaid6Parity(uBufs, uSizeInt, expP, expQ);

                            if (!pReadOk || !pBuf.AsSpan(off, uSizeInt).SequenceEqual(expP))
                            {
                                bool healed = false;
                                if (repair && report.Remaining == 0 && Devices.TryGetDevice(rfs.P.DevId, out var hp) && hp is not null && !hp.ReadOnly)
                                {
                                    hp.WriteAt(expP, rfs.P.PhysOff + off);
                                    dirtyPhysDevs.Add(rfs.P.DevId);
                                    healed = true;
                                }
                                report.AddFinding(6, "data_csum", $"RAID56 parity P mismatch chunk=0x{ch.Logical:x} stripe={sn} off=0x{off:x} devid={rfs.P.DevId}", repaired: healed);
                            }
                            if (nrParity == 2 && (!qReadOk || !qBuf.AsSpan(off, uSizeInt).SequenceEqual(expQ)))
                            {
                                bool healed = false;
                                if (repair && report.Remaining == 0 && Devices.TryGetDevice(rfs.Q.DevId, out var hq) && hq is not null && !hq.ReadOnly)
                                {
                                    hq.WriteAt(expQ, rfs.Q.PhysOff + off);
                                    dirtyPhysDevs.Add(rfs.Q.DevId);
                                    healed = true;
                                }
                                report.AddFinding(6, "data_csum", $"RAID56 parity Q mismatch chunk=0x{ch.Logical:x} stripe={sn} off=0x{off:x} devid={rfs.Q.DevId}", repaired: healed);
                            }
                        }
                    }
                }
            }

            if (repair && dirtyPhysDevs.Count > 0)
            {
                foreach (ulong id in dirtyPhysDevs)
                    Devices.GetDevice(id).Sync();
                dirtyPhysDevs.Clear();
            }
        }

        // =========================================================================
        // Apply lightweight metadata repairs via a single atomic COW transaction
        // (and/or backup superblock sync) when repair == true
        // =========================================================================
        if (repair)
        {
            bool needsCowRepair = devBytesUsedRepairs.Count > 0 ||
                                  bgUsedRepairs.Count > 0 ||
                                  fstRepairs.Count > 0 ||
                                  sbBytesUsedNeedsRepair ||
                                  inodeRepairs.Count > 0;

            if (needsCowRepair)
            {
                // Force SpaceAllocator to rebuild clean exact BG used/allocated state from EXTENT_TREE
                // while preserving any active-reader or unsynced pinned extents.
                lock (_metaLock)
                    ResetAllocatorPreservingPinsLocked();

                RunTxAlreadyLocked(tx =>
                {
                    foreach (var (devId, expectedUsed) in devBytesUsedRepairs)
                        tx.RepairDevItemBytesUsed(devId, expectedUsed);

                    foreach (ulong bgStart in bgUsedRepairs.Union(fstRepairs))
                    {
                        var bgState = tx.Alloc.FindBg(bgStart);
                        if (bgState is not null)
                            bgState.Dirty = true;
                    }

                    foreach (var ((svId, ino), patch) in inodeRepairs)
                    {
                        var fsTree = tx.Tree(svId, allowReadOnlySubvol: true);
                        var inode = GetInodeTx(fsTree, ino);
                        if (patch.FixedNLink.HasValue) inode.NLink = (uint)patch.FixedNLink.Value;
                        if (patch.FixedNBytes.HasValue) inode.NBytes = patch.FixedNBytes.Value;
                        if (patch.FixedDirSize.HasValue) inode.Size = patch.FixedDirSize.Value;
                        inode.TransId = tx.Gen;
                        inode.Sequence++;
                        fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
                    }
                }, syncToDisk: true);
            }
            else if (staleSuperblocks.Count > 0)
            {
                // No metadata COW tx needed: directly synchronize stale/corrupt backup superblock copies.
                foreach (var (member, sbOff) in staleSuperblocks)
                {
                    var devSb = sb.Clone();
                    if (snap.DevItems.TryGetValue(member.DevId, out var di))
                        devSb.DevItem = di.Clone();
                    byte[] rawSb = devSb.Marshal((ulong)sbOff);
                    member.Device.WriteAt(rawSb, sbOff);
                }
                Devices.SyncAll();
            }
        }

        return report;
    }

    private void CheckTreeBlockRecursive(
        FsSnapshot snap,
        ulong bytenr,
        byte expectedLevel,
        ulong expectedGen,
        DiskKey? expectedFirstKey,
        HashSet<ulong> visited,
        Dictionary<ulong, uint> expectedTreeBlockRefs,
        HashSet<ulong> fsLeafBytenrsVisited,
        Dictionary<(ulong Bytenr, ulong Length), uint> actualLeafDataRefs,
        HashSet<ulong> corruptTrees,
        ulong treeId,
        bool isFsTree,
        bool repair,
        CheckReport report,
        HashSet<ulong> dirtyPhysDevs)
    {
        if (!visited.Add(bytenr))
            return;

        report.TreeBlocksChecked++;
        int nodeSize = checked((int)snap.Sb.NodeSize);
        ushort csumType = snap.Sb.CsumType;
        byte[] expectedUuid = snap.Sb.EffectiveMetadataUuid;

        ChunkItem chunk;
        try
        {
            chunk = snap.ChunksMap.FindChunk(bytenr, (ulong)nodeSize);
        }
        catch (Exception ex)
        {
            corruptTrees.Add(treeId);
            report.AddFinding(3, "tree_block", $"tree {treeId} block 0x{bytenr:x} unmapped: {ex.Message}");
            return;
        }

        if (Raid56.IsRaid56Profile(chunk.Type))
        {
            var r56Slices = Raid56.SplitSlices(chunk, bytenr, (ulong)nodeSize);
            if (r56Slices.Count != 1)
            {
                corruptTrees.Add(treeId);
                report.AddFinding(3, "tree_block", $"tree {treeId} RAID56 block 0x{bytenr:x} slice map invalid");
                return;
            }
            var sl = r56Slices[0];
            TreeNode? r56Node = null;
            byte[]? r56Raw = null;
            bool directMissing = false;
            string? directErr = null;
            if (!Devices.TryGetDevice(sl.Target.DevId, out var dDev) || dDev is null)
            {
                directMissing = true;
            }
            else
            {
                var buf = new byte[nodeSize];
                try
                {
                    dDev.ReadAt(buf, sl.Target.PhysOffset);
                    var parsed = TreeNode.ParseOwned(buf, csumType, expectedUuid, bytenr);
                    if (parsed.Header.Level != expectedLevel)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"level mismatch (got {parsed.Header.Level}, want {expectedLevel})");
                    if (expectedGen != 0 && parsed.Header.Generation != expectedGen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"generation mismatch (got {parsed.Header.Generation}, want {expectedGen})");
                    if (expectedFirstKey.HasValue && parsed.FirstKey() != expectedFirstKey.Value)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"first_key mismatch ({parsed.FirstKey()} != {expectedFirstKey.Value})");
                    ValidateTreeNodeKeyOrderAndLayout(parsed, nodeSize);
                    r56Node = parsed;
                    r56Raw = buf;
                }
                catch (Exception ex)
                {
                    directErr = ex.Message;
                }
            }

            if (r56Node is null)
            {
                var recBuf = new byte[nodeSize];
                TreeNode? recParsed = null;
                try
                {
                    Raid56.ReadBlock(Devices, chunk, bytenr, recBuf, cand =>
                    {
                        try
                        {
                            var n = TreeNode.ParseOwned(cand.ToArray(), csumType, expectedUuid, bytenr);
                            if (n.Header.Level != expectedLevel) return false;
                            if (expectedGen != 0 && n.Header.Generation != expectedGen) return false;
                            if (expectedFirstKey.HasValue && n.FirstKey() != expectedFirstKey.Value) return false;
                            ValidateTreeNodeKeyOrderAndLayout(n, nodeSize);
                            recParsed = n;
                            return true;
                        }
                        catch { return false; }
                    });
                }
                catch (Exception ex)
                {
                    corruptTrees.Add(treeId);
                    report.AddFinding(3, "tree_block", $"tree {treeId} RAID56 block 0x{bytenr:x} unrecoverable: {ex.Message}");
                    return;
                }
                if (recParsed is null)
                {
                    corruptTrees.Add(treeId);
                    report.AddFinding(3, "tree_block", $"tree {treeId} RAID56 block 0x{bytenr:x} unrecoverable");
                    return;
                }
                r56Node = recParsed;
                r56Raw = recBuf;
                if (!(directMissing && Degraded))
                {
                    bool healed = false;
                    if (repair && !directMissing && Devices.TryGetDevice(sl.Target.DevId, out var hDev) && hDev is not null && !hDev.ReadOnly)
                    {
                        hDev.WriteAt(r56Raw, sl.Target.PhysOffset);
                        dirtyPhysDevs.Add(sl.Target.DevId);
                        healed = true;
                    }
                    report.AddFinding(3, "tree_block", $"tree {treeId} RAID56 block 0x{bytenr:x} (devid={sl.Target.DevId}) corrupt: {directErr ?? "missing"}", repaired: healed);
                }
            }

            if (r56Node.Header.Level == 0)
            {
                if (isFsTree && fsLeafBytenrsVisited.Add(bytenr))
                {
                    foreach (var item in r56Node.Items)
                    {
                        if (item.Key.Type != BtrfsConstants.ExtentDataKey) continue;
                        var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                        if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                        {
                            var extKey = (fe.DiskBytenr, fe.DiskNumBytes);
                            actualLeafDataRefs[extKey] = actualLeafDataRefs.GetValueOrDefault(extKey) + 1;
                        }
                    }
                }
                return;
            }

            byte r56ChildLvl = (byte)(r56Node.Header.Level - 1);
            foreach (var kp in r56Node.KeyPtrs)
            {
                expectedTreeBlockRefs[kp.BlockPtr] = expectedTreeBlockRefs.GetValueOrDefault(kp.BlockPtr) + 1;
                CheckTreeBlockRecursive(snap, kp.BlockPtr, r56ChildLvl, kp.Generation, kp.Key, visited,
                    expectedTreeBlockRefs, fsLeafBytenrsVisited, actualLeafDataRefs, corruptTrees, treeId, isFsTree, repair, report, dirtyPhysDevs);
            }
            return;
        }

        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        int repCount = ChunkMap.MapStripeSegment(chunk, bytenr, (ulong)nodeSize, reps, out ulong segLen);
        if (segLen != (ulong)nodeSize)
        {
            corruptTrees.Add(treeId);
            report.AddFinding(3, "tree_block", $"tree {treeId} block 0x{bytenr:x} crosses stripe boundary (segLen={segLen} != nodeSize={nodeSize})");
            return;
        }

        var repRaw = new byte[repCount][];
        var repNodes = new TreeNode?[repCount];
        var repErrors = new string?[repCount];
        var repMissing = new bool[repCount];
        int goodIdx = -1;

        for (int r = 0; r < repCount; r++)
        {
            if (Degraded && !Devices.HasDevice(reps[r].DevId))
            {
                repMissing[r] = true;
                continue;
            }
            repRaw[r] = new byte[nodeSize];
            try
            {
                Devices.GetDevice(reps[r].DevId).ReadAt(repRaw[r], reps[r].PhysOffset);
                var parsed = TreeNode.ParseOwned(repRaw[r], csumType, expectedUuid, bytenr);
                if (parsed.Header.Level != expectedLevel)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"level mismatch (got {parsed.Header.Level}, want {expectedLevel})");
                if (expectedGen != 0 && parsed.Header.Generation != expectedGen)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"generation mismatch (got {parsed.Header.Generation}, want {expectedGen})");
                if (expectedFirstKey.HasValue && parsed.FirstKey() != expectedFirstKey.Value)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"first_key mismatch ({parsed.FirstKey()} != {expectedFirstKey.Value})");
                ValidateTreeNodeKeyOrderAndLayout(parsed, nodeSize);
                repNodes[r] = parsed;
                if (goodIdx < 0) goodIdx = r;
            }
            catch (Exception ex)
            {
                repErrors[r] = ex.Message;
            }
        }

        for (int r = 0; r < repCount; r++)
        {
            if (repNodes[r] is not null)
                continue;
            if (repMissing[r] && goodIdx >= 0)
                continue;
            bool canHeal = repair && goodIdx >= 0;
            if (canHeal)
            {
                Devices.GetDevice(reps[r].DevId).WriteAt(repRaw[goodIdx], reps[r].PhysOffset);
                dirtyPhysDevs.Add(reps[r].DevId);
            }
            report.AddFinding(
                3,
                "tree_block",
                $"tree {treeId} block 0x{bytenr:x} replica#{r} (devid={reps[r].DevId}) corrupt: {repErrors[r]}",
                repaired: canHeal);
        }

        if (goodIdx < 0)
        {
            corruptTrees.Add(treeId);
            return;
        }

        var node = repNodes[goodIdx]!;
        if (node.Header.Level == 0)
        {
            if (isFsTree && fsLeafBytenrsVisited.Add(bytenr))
            {
                foreach (var item in node.Items)
                {
                    if (item.Key.Type != BtrfsConstants.ExtentDataKey)
                        continue;
                    var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                    if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                    {
                        var extKey = (fe.DiskBytenr, fe.DiskNumBytes);
                        actualLeafDataRefs[extKey] = actualLeafDataRefs.GetValueOrDefault(extKey) + 1;
                    }
                }
            }
            return;
        }

        byte childLevel = (byte)(node.Header.Level - 1);
        foreach (var kp in node.KeyPtrs)
        {
            expectedTreeBlockRefs[kp.BlockPtr] = expectedTreeBlockRefs.GetValueOrDefault(kp.BlockPtr) + 1;
            CheckTreeBlockRecursive(
                snap,
                kp.BlockPtr,
                childLevel,
                kp.Generation,
                kp.Key,
                visited,
                expectedTreeBlockRefs,
                fsLeafBytenrsVisited,
                actualLeafDataRefs,
                corruptTrees,
                treeId,
                isFsTree,
                repair,
                report,
                dirtyPhysDevs);
        }
    }

    private static void ValidateTreeNodeKeyOrderAndLayout(TreeNode node, int nodeSize)
    {
        if (node.Header.Level == 0)
        {
            for (int i = 1; i < node.Items.Count; i++)
            {
                int cmp = node.Items[i - 1].Key.CompareTo(node.Items[i].Key);
                if (cmp >= 0)
                {
                    throw new BtrfsException(
                        BtrfsErrorKind.CorruptData,
                        $"leaf 0x{node.Header.Bytenr:x} non-ascending/duplicate keys at slot {i}: {node.Items[i - 1].Key} >= {node.Items[i].Key}");
                }
            }

            // Validate item payload byte ranges do not overlap each other (TreeNode.ParseOwned already verified header/nodeSize bounds).
            if (node.RawBlock is not null && node.Items.Count > 1)
            {
                ReadOnlySpan<byte> raw = node.RawBlock;
                int expectedEnd = nodeSize;
                for (int i = 0; i < node.Items.Count; i++)
                {
                    var ih = ItemHeader.Parse(raw.Slice(BtrfsConstants.HeaderSize + i * BtrfsConstants.ItemSize, BtrfsConstants.ItemSize));
                    int start = BtrfsConstants.HeaderSize + checked((int)ih.Offset);
                    int end = start + checked((int)ih.Size);
                    if (end > expectedEnd)
                    {
                        throw new BtrfsException(
                            BtrfsErrorKind.CorruptData,
                            $"leaf 0x{node.Header.Bytenr:x} overlapping/out-of-order item payload at slot {i}: [{start},{end}) exceeds previous start {expectedEnd}");
                    }
                    expectedEnd = start;
                }
            }
        }
        else
        {
            for (int i = 1; i < node.KeyPtrs.Count; i++)
            {
                int cmp = node.KeyPtrs[i - 1].Key.CompareTo(node.KeyPtrs[i].Key);
                if (cmp >= 0)
                {
                    throw new BtrfsException(
                        BtrfsErrorKind.CorruptData,
                        $"internal node 0x{node.Header.Bytenr:x} non-ascending/duplicate keys at slot {i}: {node.KeyPtrs[i - 1].Key} >= {node.KeyPtrs[i].Key}");
                }
            }
        }
    }

    private static ulong ChunkStripePhysicalLength(ChunkItem c)
    {
        ulong profile = c.Type & BtrfsConstants.BlockGroupProfileMask;
        return profile switch
        {
            BtrfsConstants.BlockGroupRaid0 when c.NumStripes > 0 => c.Length / c.NumStripes,
            BtrfsConstants.BlockGroupRaid10 when c.NumStripes > 0 && c.SubStripes > 0 => c.Length / (uint)(c.NumStripes / c.SubStripes),
            BtrfsConstants.BlockGroupRaid5 when c.NumStripes >= 2 => c.Length / (ulong)(c.NumStripes - 1),
            BtrfsConstants.BlockGroupRaid6 when c.NumStripes >= 3 => c.Length / (ulong)(c.NumStripes - 2),
            _ => c.Length,
        };
    }

    private static void DecodeFreeSpaceBitmap(ulong rangeStart, ulong rangeLen, ReadOnlySpan<byte> bitmap, ulong sectorSize, List<ByteInterval> dest)
    {
        ulong totalSectors = rangeLen / sectorSize;
        ulong maxBits = Math.Min(totalSectors, (ulong)bitmap.Length * 8UL);
        bool inRun = false;
        ulong runStart = 0;

        for (ulong bit = 0; bit < maxBits; bit++)
        {
            bool isFree = (bitmap[(int)(bit >> 3)] & (1 << (int)(bit & 7))) != 0;
            if (isFree && !inRun)
            {
                runStart = rangeStart + bit * sectorSize;
                inRun = true;
            }
            else if (!isFree && inRun)
            {
                SpaceAllocator.InsertIntervalInPlace(dest, new ByteInterval(runStart, rangeStart + bit * sectorSize));
                inRun = false;
            }
        }
        if (inRun)
            SpaceAllocator.InsertIntervalInPlace(dest, new ByteInterval(runStart, rangeStart + maxBits * sectorSize));
    }

    private static bool IntervalsEqual(List<ByteInterval> a, List<ByteInterval> b)
    {
        if (a.Count != b.Count)
            return false;
        for (int i = 0; i < a.Count; i++)
        {
            if (a[i].Start != b[i].Start || a[i].End != b[i].End)
                return false;
        }
        return true;
    }

    private static PendingInodeRepair GetOrAddRepair(Dictionary<(ulong, ulong), PendingInodeRepair> map, ulong svId, ulong ino)
    {
        var key = (svId, ino);
        if (!map.TryGetValue(key, out var r))
        {
            r = new PendingInodeRepair();
            map[key] = r;
        }
        return r;
    }
}
