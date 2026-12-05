using System.Buffers.Binary;

namespace BtrfsWin.Core.Btrfs;

internal enum DelayedRefKind : byte
{
    TreeAlloc,
    TreeFree,
    DataAlloc,
    DataFree,
}

internal readonly record struct DelayedRef(
    DelayedRefKind Kind,
    ulong Bytenr,
    ulong Length,
    ulong Owner,
    byte Level = 0,
    DiskKey FirstKey = default,
    ulong OrigGen = 0,
    ulong DataObjId = 0,
    ulong DataOffset = 0);

internal readonly record struct CsumWrite(ulong Logical, byte[] Csums);
internal readonly record struct DataWrite(ulong Logical, byte[] Data);

internal sealed class BtrfsTransaction
{
    public BtrfsFileSystem Fs { get; }
    public ulong Gen { get; }
    public SpaceAllocator Alloc { get; }
    public Dictionary<ulong, TreeNode> DirtyNodes { get; } = [];
    public Dictionary<ulong, CowTree> Trees { get; } = [];
    public List<DelayedRef> DelayedRefs { get; } = [];
    public List<CsumWrite> CsumWrites { get; } = [];
    public List<ByteInterval> CsumRemoves { get; } = [];
    public List<DataWrite> PendingDataIo { get; } = [];
    public bool ChunkTreeDirty { get; set; }

    private ulong _devBytesUsed;

    public BtrfsTransaction(BtrfsFileSystem fs)
    {
        if (fs.ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Fs = fs;
        Gen = fs.Sb.Generation + 1;
        Alloc = SpaceAllocator.Create(fs);
        _devBytesUsed = fs.Sb.DevItem.BytesUsed;
    }

    public CowTree Tree(ulong owner)
    {
        if (Trees.TryGetValue(owner, out var existing))
            return existing;

        ulong root;
        byte level;
        ulong bytesUsed;

        switch (owner)
        {
            case BtrfsConstants.RootTreeObjectId:
                root = Fs.Sb.Root;
                level = Fs.Sb.RootLevel;
                bytesUsed = 0;
                break;
            case BtrfsConstants.ChunkTreeObjectId:
                root = Fs.Sb.ChunkRoot;
                level = Fs.Sb.ChunkRootLevel;
                bytesUsed = 0;
                break;
            case BtrfsConstants.ExtentTreeObjectId:
                root = Fs.ExtentRoot.Bytenr;
                level = Fs.ExtentRoot.Level;
                bytesUsed = Fs.ExtentRoot.BytesUsed;
                break;
            case BtrfsConstants.DevTreeObjectId:
                root = Fs.DevRoot.Bytenr;
                level = Fs.DevRoot.Level;
                bytesUsed = Fs.DevRoot.BytesUsed;
                break;
            case BtrfsConstants.CsumTreeObjectId:
                root = Fs.CsumRoot.Bytenr;
                level = Fs.CsumRoot.Level;
                bytesUsed = Fs.CsumRoot.BytesUsed;
                break;
            case BtrfsConstants.FreeSpaceTreeObjectId:
                if (!Fs.HasFreeSpace)
                    throw new BtrfsException(BtrfsErrorKind.Internal, "btrfs: filesystem has no FREE_SPACE_TREE");
                root = Fs.FreeSpaceRoot.Bytenr;
                level = Fs.FreeSpaceRoot.Level;
                bytesUsed = Fs.FreeSpaceRoot.BytesUsed;
                break;
            case BtrfsConstants.BlockGroupTreeObjectId:
                if (!Fs.HasBlockGroup)
                    throw new BtrfsException(BtrfsErrorKind.Internal, "btrfs: filesystem has no BLOCK_GROUP_TREE");
                root = Fs.BlockGroupRoot.Bytenr;
                level = Fs.BlockGroupRoot.Level;
                bytesUsed = Fs.BlockGroupRoot.BytesUsed;
                break;
            default:
                if (!Fs.Subvols.TryGetValue(owner, out var ri))
                    throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {owner} not found");
                if ((ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: subvolume {owner} is read-only");
                root = ri.Bytenr;
                level = ri.Level;
                bytesUsed = ri.BytesUsed;
                break;
        }

        var ct = new CowTree(this, owner, root, level, bytesUsed);
        Trees[owner] = ct;
        return ct;
    }

    public ulong AllocTreeBlock(ulong owner)
    {
        ulong nodeSize = Fs.Sb.NodeSize;
        ulong reqType = owner == BtrfsConstants.ChunkTreeObjectId
            ? BtrfsConstants.BlockGroupSystem
            : BtrfsConstants.BlockGroupMetadata;
        try
        {
            return Alloc.AllocRange(reqType, nodeSize, nodeSize);
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace && reqType == BtrfsConstants.BlockGroupMetadata)
        {
            AllocateNewChunk(BtrfsConstants.BlockGroupMetadata);
            return Alloc.AllocRange(reqType, nodeSize, nodeSize);
        }
    }

    public ulong AllocDataExtent(ReadOnlySpan<byte> data, ulong owner, ulong ino, ulong origOffset, bool withCsum)
    {
        ulong sectorSize = Fs.Sb.SectorSize;
        ulong length = SpaceAllocator.AlignUp((ulong)data.Length, sectorSize);
        ulong addr;
        try
        {
            addr = Alloc.AllocRange(BtrfsConstants.BlockGroupData, length, sectorSize);
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace)
        {
            AllocateNewChunk(BtrfsConstants.BlockGroupData);
            addr = Alloc.AllocRange(BtrfsConstants.BlockGroupData, length, sectorSize);
        }

        var padded = new byte[checked((int)length)];
        data.CopyTo(padded);
        PendingDataIo.Add(new DataWrite(addr, padded));
        DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataAlloc, addr, length, owner, DataObjId: ino, DataOffset: origOffset));

        if (withCsum)
        {
            int csumSz = Checksums.CsumSize(Fs.Sb.CsumType);
            int numSectors = checked((int)(length / sectorSize));
            var csums = new byte[numSectors * csumSz];
            Span<byte> tmp = stackalloc byte[32];
            for (int i = 0; i < numSectors; i++)
            {
                Checksums.ComputeCsum(Fs.Sb.CsumType, padded.AsSpan(i * (int)sectorSize, (int)sectorSize), tmp);
                tmp[..csumSz].CopyTo(csums.AsSpan(i * csumSz, csumSz));
            }
            CsumWrites.Add(new CsumWrite(addr, csums));
        }
        return addr;
    }

    public void QueueDataFree(ulong bytenr, ulong length, ulong owner, ulong ino, ulong origOffset)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataFree, bytenr, length, owner, DataObjId: ino, DataOffset: origOffset));

    public void QueueDataRefAdd(ulong bytenr, ulong length, ulong owner, ulong ino, ulong origOffset)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataAlloc, bytenr, length, owner, DataObjId: ino, DataOffset: origOffset));

    public void QueueTreeAlloc(ulong bytenr, ulong owner, byte level, DiskKey firstKey)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.TreeAlloc, bytenr, Fs.Sb.NodeSize, owner, Level: level, FirstKey: firstKey));

    public void QueueTreeFree(ulong bytenr, ulong owner, byte level, ulong origGen)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.TreeFree, bytenr, Fs.Sb.NodeSize, owner, Level: level, OrigGen: origGen));

    private void AllocateNewChunk(ulong kind)
    {
        var devTree = Tree(BtrfsConstants.DevTreeObjectId);
        var chunkTree = Tree(BtrfsConstants.ChunkTreeObjectId);

        ulong devId = Fs.Sb.DevItem.DevId;
        var usedPhys = new List<ByteInterval>();
        devTree.ScanRange(
            new DiskKey(devId, BtrfsConstants.DevExtentKey, 0),
            new DiskKey(devId, BtrfsConstants.DevExtentKey, ulong.MaxValue),
            item =>
            {
                var de = DevExtent.Parse(item.Data);
                usedPhys = SpaceAllocator.InsertInterval(usedPhys, new ByteInterval(item.Key.Offset, item.Key.Offset + de.Length));
                return true;
            });

        int numStripes = 1;
        ulong chunkType = kind;
        if (kind == BtrfsConstants.BlockGroupMetadata)
        {
            foreach (var c in Fs.ChunksMap.Chunks)
            {
                if ((c.Type & BtrfsConstants.BlockGroupMetadata) != 0 && (c.Type & BtrfsConstants.BlockGroupDup) != 0)
                {
                    numStripes = 2;
                    chunkType = BtrfsConstants.BlockGroupMetadata | BtrfsConstants.BlockGroupDup;
                    break;
                }
            }
        }

        const ulong oneMiB = 1024 * 1024;
        const ulong desiredLen = 16 * oneMiB;
        const ulong minLen = 4 * oneMiB;
        ulong devTotal = Fs.Sb.DevItem.TotalBytes;

        usedPhys = SpaceAllocator.InsertInterval(usedPhys, new ByteInterval(0, oneMiB));

        bool FindPhysStripe(ulong targetLen, out ulong bestOff, out ulong bestLen)
        {
            ulong cur = oneMiB;
            bestOff = 0;
            bestLen = 0;
            foreach (var iv in usedPhys)
            {
                if (iv.Start > cur)
                {
                    ulong gapStart = SpaceAllocator.AlignUp(cur, oneMiB);
                    if (iv.Start > gapStart)
                    {
                        ulong gapLen = ((iv.Start - gapStart) / oneMiB) * oneMiB;
                        if (gapLen >= targetLen)
                        {
                            bestOff = gapStart;
                            bestLen = targetLen;
                            return true;
                        }
                        if (gapLen > bestLen)
                        {
                            bestOff = gapStart;
                            bestLen = gapLen;
                        }
                    }
                }
                if (iv.End > cur) cur = iv.End;
            }
            {
                ulong gapStart = SpaceAllocator.AlignUp(cur, oneMiB);
                if (devTotal > gapStart)
                {
                    ulong gapLen = ((devTotal - gapStart) / oneMiB) * oneMiB;
                    if (gapLen >= targetLen)
                    {
                        bestOff = gapStart;
                        bestLen = targetLen;
                        return true;
                    }
                    if (gapLen > bestLen)
                    {
                        bestOff = gapStart;
                        bestLen = gapLen;
                    }
                }
            }
            return bestLen >= minLen;
        }

        Stripe[] stripes;
        ulong chunkLen;
        if (numStripes == 1)
        {
            if (!FindPhysStripe(desiredLen, out ulong off, out ulong len))
                throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: no free device space for new chunk");
            chunkLen = len;
            stripes = [new Stripe { DevId = devId, Offset = off, DevUuid = (byte[])Fs.Sb.DevItem.Uuid.Clone() }];
        }
        else
        {
            if (!FindPhysStripe(desiredLen, out ulong off1, out ulong l1))
                throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: no free device space for DUP stripe 0");
            usedPhys = SpaceAllocator.InsertInterval(usedPhys, new ByteInterval(off1, off1 + l1));
            if (!FindPhysStripe(l1, out ulong off2, out ulong l2))
                throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: no free device space for DUP stripe 1");
            chunkLen = Math.Min(l1, l2);
            stripes =
            [
                new Stripe { DevId = devId, Offset = off1, DevUuid = (byte[])Fs.Sb.DevItem.Uuid.Clone() },
                new Stripe { DevId = devId, Offset = off2, DevUuid = (byte[])Fs.Sb.DevItem.Uuid.Clone() },
            ];
        }

        ulong newLogical = oneMiB;
        foreach (var c in Fs.ChunksMap.Chunks)
        {
            ulong end = c.Logical + c.Length;
            if (end > newLogical)
                newLogical = SpaceAllocator.AlignUp(end, oneMiB);
        }

        var newChunk = new ChunkItem
        {
            Logical = newLogical,
            Length = chunkLen,
            Owner = BtrfsConstants.ExtentTreeObjectId,
            StripeLen = 65536,
            Type = chunkType,
            IoAlign = 65536,
            IoWidth = 65536,
            SectorSize = Fs.Sb.SectorSize,
            NumStripes = (ushort)stripes.Length,
            SubStripes = 1,
            Stripes = stripes,
        };

        chunkTree.Put(new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, newLogical), newChunk.Marshal());

        _devBytesUsed += chunkLen * (ulong)stripes.Length;
        var devItem = Fs.Sb.DevItem.Clone();
        devItem.BytesUsed = _devBytesUsed;
        var devBuf = new byte[BtrfsConstants.DevItemSize];
        devItem.WriteTo(devBuf);
        chunkTree.Put(new DiskKey(BtrfsConstants.DevItemsObjectId, BtrfsConstants.DevItemKey, devId), devBuf);

        foreach (var s in stripes)
        {
            var de = new DevExtent
            {
                ChunkTree = BtrfsConstants.ChunkTreeObjectId,
                ChunkObjectId = BtrfsConstants.FirstChunkTreeObjectId,
                ChunkOffset = newLogical,
                Length = chunkLen,
                ChunkTreeUuid = (byte[])Fs.ChunkTreeUuid.Clone(),
            };
            devTree.Put(new DiskKey(devId, BtrfsConstants.DevExtentKey, s.Offset), de.Marshal());
        }

        Fs.ChunksMap.Add(newChunk);
        ChunkTreeDirty = true;
        Alloc.AddBg(new BlockGroupItem
        {
            Start = newLogical,
            Length = chunkLen,
            Used = 0,
            ChunkObjectId = BtrfsConstants.FirstChunkTreeObjectId,
            Flags = chunkType,
        });
    }

    public void Commit()
    {
        // 1. Write all new file data blocks to uncommitted disk blocks.
        foreach (var dw in PendingDataIo)
            Fs.ChunksMap.WriteLogical(Fs.Dev, dw.Logical, dw.Data);

        // 2. Apply pending CSUM_TREE additions.
        FlushCsumWrites();

        // 3. Convergence loop across EXTENT_TREE -> CSUM_TREE removals -> BGT -> FST -> ROOT_TREE.
        const int maxIters = 16;
        bool isSkinny = (Fs.Sb.IncompatFlags & BtrfsConstants.IncompatSkinnyMetadata) != 0;
        bool hasFst = (Fs.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTree) != 0 &&
                      (Fs.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTreeValid) != 0 &&
                      Fs.HasFreeSpace;
        bool hasBgt = (Fs.Sb.CompatRoFlags & BtrfsConstants.CompatRoBlockGroupTree) != 0 &&
                      Fs.HasBlockGroup;

        var writtenRoots = new Dictionary<ulong, (ulong Bytenr, byte Level, ulong BytesUsed)>();
        var writtenBgUsed = new Dictionary<ulong, ulong>();
        var writtenNonSkinnyFirstKey = new Dictionary<ulong, DiskKey>();
        var writtenFst = new Dictionary<ulong, string>();

        for (int iter = 0; iter < maxIters; iter++)
        {
            bool changed = false;

            if (DelayedRefs.Count > 0)
            {
                var refs = DelayedRefs.ToArray();
                DelayedRefs.Clear();
                ApplyDelayedRefs(refs, isSkinny, writtenNonSkinnyFirstKey);
                changed = true;
            }

            if (CsumRemoves.Count > 0)
            {
                var rems = CsumRemoves.ToArray();
                CsumRemoves.Clear();
                ApplyCsumRemoves(rems);
                changed = true;
            }

            if (!isSkinny)
            {
                var extTree = Tree(BtrfsConstants.ExtentTreeObjectId);
                ulong nodeSize = Fs.Sb.NodeSize;
                // Snapshot keys since extTree.Put may add to DirtyNodes.
                foreach (ulong bytenr in DirtyNodes.Keys.ToArray())
                {
                    if (!DirtyNodes.TryGetValue(bytenr, out var node)) continue;
                    DiskKey fk = node.FirstKey();
                    if (writtenNonSkinnyFirstKey.TryGetValue(bytenr, out var prevFk) && prevFk != fk)
                    {
                        var key = new DiskKey(bytenr, BtrfsConstants.ExtentItemKey, nodeSize);
                        if (extTree.TryGet(key, out var item))
                        {
                            var ei = ExtentItem.Parse(key, item.Data, nodeSize);
                            ei.FirstKey = fk;
                            var (k2, raw) = ei.Marshal();
                            extTree.Put(k2, raw);
                            writtenNonSkinnyFirstKey[bytenr] = fk;
                            changed = true;
                        }
                    }
                }
            }

            ulong bgTreeId = hasBgt ? BtrfsConstants.BlockGroupTreeObjectId : BtrfsConstants.ExtentTreeObjectId;
            foreach (var bg in Alloc.Groups)
            {
                if (!bg.Dirty) continue;
                if (writtenBgUsed.TryGetValue(bg.Item.Start, out ulong prevUsed) && prevUsed == bg.Item.Used)
                    continue;
                var bgTree = Tree(bgTreeId);
                bgTree.Put(new DiskKey(bg.Item.Start, BtrfsConstants.BlockGroupItemKey, bg.Item.Length), bg.Item.Marshal());
                writtenBgUsed[bg.Item.Start] = bg.Item.Used;
                changed = true;
            }

            if (hasFst)
            {
                foreach (var bg in Alloc.Groups)
                {
                    if (!bg.Dirty) continue;
                    var freeIvs = SpaceAllocator.FreeSpaceIntervals(bg);
                    string fp = IntervalsFingerprint(freeIvs);
                    if (writtenFst.TryGetValue(bg.Item.Start, out string? prevFp) && prevFp == fp)
                        continue;
                    SyncFreeSpaceTreeForBg(bg, freeIvs);
                    writtenFst[bg.Item.Start] = fp;
                    changed = true;
                }
            }

            var dirtyOwners = Trees
                .Where(kv => kv.Value.Dirty && kv.Key != BtrfsConstants.RootTreeObjectId && kv.Key != BtrfsConstants.ChunkTreeObjectId)
                .Select(kv => kv.Key)
                .Order()
                .ToList();

            foreach (ulong owner in dirtyOwners)
            {
                var ct = Trees[owner];
                var snap = (ct.Root, ct.Level, ct.BytesUsed);
                if (writtenRoots.TryGetValue(owner, out var prev) && prev == snap)
                    continue;
                UpdateRootItem(owner, ct);
                writtenRoots[owner] = snap;
                changed = true;
            }

            if (!changed && DelayedRefs.Count == 0 && CsumRemoves.Count == 0)
                break;
            if (iter == maxIters - 1)
                throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: transaction commit failed to converge after {maxIters} iterations");
        }

        // 4. Serialize and write all dirty tree blocks (to all DUP stripes).
        int nodeSizeInt = (int)Fs.Sb.NodeSize;
        ushort csumType = Fs.Sb.CsumType;
        foreach (var (bytenr, node) in DirtyNodes)
        {
            byte[] raw = node.Marshal(nodeSizeInt, csumType);
            Fs.ChunksMap.WriteLogical(Fs.Dev, bytenr, raw);
        }

        // 5. Barrier sync before superblock write.
        Fs.Dev.Sync();

        // 6. Prepare and write updated superblock mirrors.
        var newSb = Fs.Sb.Clone();
        newSb.Generation = Gen;
        newSb.BytesUsed = Alloc.TotalUsedBytes();
        newSb.DevItem.BytesUsed = _devBytesUsed;
        if (Trees.TryGetValue(BtrfsConstants.RootTreeObjectId, out var rt) && rt.Dirty)
        {
            newSb.Root = rt.Root;
            newSb.RootLevel = rt.Level;
        }
        if (Trees.TryGetValue(BtrfsConstants.ChunkTreeObjectId, out var chkt) && chkt.Dirty)
        {
            newSb.ChunkRoot = chkt.Root;
            newSb.ChunkRootLevel = chkt.Level;
            newSb.ChunkRootGeneration = Gen;
        }
        if (!hasFst)
            newSb.CacheGeneration = 0;

        UpdateSuperRoots(newSb);

        foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
        {
            if (sbOff + BtrfsConstants.SuperblockSize > Fs.Dev.Size)
                continue;
            byte[] rawSb = newSb.Marshal((ulong)sbOff);
            Fs.Dev.WriteAt(rawSb, sbOff);
        }

        // 7. Final barrier sync.
        Fs.Dev.Sync();

        // 8. Commit in-memory FS state.
        newSb.Bytenr = BtrfsConstants.SuperblockOffset0;
        Fs.Sb = newSb;
        foreach (var (bytenr, node) in DirtyNodes)
            Fs.NodeCache[bytenr] = node;
        Fs.LoadRootTree();
    }

    private void UpdateSuperRoots(Superblock sb)
    {
        int bestSlot = 0;
        for (int i = 1; i < 4; i++)
        {
            if (sb.SuperRoots[i].TreeRootGen >= sb.SuperRoots[bestSlot].TreeRootGen)
                bestSlot = i;
        }
        int nextSlot = (bestSlot + 1) % 4;

        (ulong extRoot, ulong extGen, byte extLvl) = Trees.TryGetValue(BtrfsConstants.ExtentTreeObjectId, out var ec) && ec.Dirty
            ? (ec.Root, Gen, ec.Level)
            : (Fs.ExtentRoot.Bytenr, Fs.ExtentRoot.Generation, Fs.ExtentRoot.Level);

        var fsRi = Fs.Subvols[BtrfsConstants.FsTreeObjectId];
        (ulong fsRoot, ulong fsGen, byte fsLvl) = Trees.TryGetValue(BtrfsConstants.FsTreeObjectId, out var fc) && fc.Dirty
            ? (fc.Root, Gen, fc.Level)
            : (fsRi.Bytenr, fsRi.Generation, fsRi.Level);

        (ulong devRoot, ulong devGen, byte devLvl) = Trees.TryGetValue(BtrfsConstants.DevTreeObjectId, out var dc) && dc.Dirty
            ? (dc.Root, Gen, dc.Level)
            : (Fs.DevRoot.Bytenr, Fs.DevRoot.Generation, Fs.DevRoot.Level);

        (ulong csumRoot, ulong csumGen, byte csumLvl) = Trees.TryGetValue(BtrfsConstants.CsumTreeObjectId, out var cc) && cc.Dirty
            ? (cc.Root, Gen, cc.Level)
            : (Fs.CsumRoot.Bytenr, Fs.CsumRoot.Generation, Fs.CsumRoot.Level);

        sb.SuperRoots[nextSlot] = new RootBackup
        {
            TreeRoot = sb.Root,
            TreeRootGen = sb.Generation,
            ChunkRoot = sb.ChunkRoot,
            ChunkRootGen = sb.ChunkRootGeneration,
            ExtentRoot = extRoot,
            ExtentRootGen = extGen,
            FsRoot = fsRoot,
            FsRootGen = fsGen,
            DevRoot = devRoot,
            DevRootGen = devGen,
            CsumRoot = csumRoot,
            CsumRootGen = csumGen,
            TotalBytes = sb.TotalBytes,
            BytesUsed = sb.BytesUsed,
            NumDevices = sb.NumDevices,
            TreeRootLevel = sb.RootLevel,
            ChunkRootLevel = sb.ChunkRootLevel,
            ExtentRootLevel = extLvl,
            FsRootLevel = fsLvl,
            DevRootLevel = devLvl,
            CsumRootLevel = csumLvl,
        };
    }

    private void UpdateRootItem(ulong owner, CowTree ct)
    {
        var rootTree = Tree(BtrfsConstants.RootTreeObjectId);
        DiskKey targetKey = default;
        byte[]? rawItem = null;
        rootTree.ScanRange(
            new DiskKey(owner, BtrfsConstants.RootItemKey, 0),
            new DiskKey(owner, BtrfsConstants.RootItemKey, ulong.MaxValue),
            item =>
            {
                targetKey = item.Key;
                rawItem = item.Data;
                return true;
            });
        if (rawItem is null)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: ROOT_ITEM for owner {owner} not found in ROOT_TREE");

        var ri = RootItem.Parse(rawItem);
        ri.Generation = Gen;
        if (ri.IsV2)
        {
            ri.GenerationV2 = Gen;
            if (owner == BtrfsConstants.FsTreeObjectId || owner >= BtrfsConstants.FirstFreeObjectId)
                ri.CTransId = Gen;
        }
        ri.Bytenr = ct.Root;
        ri.Level = ct.Level;
        ri.BytesUsed = ct.BytesUsed;
        rootTree.Put(targetKey, ri.Marshal());
    }

    private void ApplyDelayedRefs(DelayedRef[] refs, bool isSkinny, Dictionary<ulong, DiskKey> writtenFirstKey)
    {
        var extTree = Tree(BtrfsConstants.ExtentTreeObjectId);
        ulong nodeSize = Fs.Sb.NodeSize;

        foreach (var r in refs)
        {
            switch (r.Kind)
            {
                case DelayedRefKind.TreeAlloc:
                {
                    DiskKey fk = DirtyNodes.TryGetValue(r.Bytenr, out var live) ? live.FirstKey() : r.FirstKey;
                    var ei = new ExtentItem
                    {
                        Bytenr = r.Bytenr,
                        Length = nodeSize,
                        IsSkinny = isSkinny,
                        Refs = 1,
                        Generation = Gen,
                        Flags = BtrfsConstants.ExtentFlagTreeBlock,
                        HasTreeBlockInfo = !isSkinny,
                        FirstKey = fk,
                        TreeLevel = r.Level,
                        InlineRefs = [new ExtentInlineRef { Type = BtrfsConstants.TreeBlockRefKey, Offset = r.Owner }],
                    };
                    var (k, b) = ei.Marshal();
                    extTree.Put(k, b);
                    if (!isSkinny)
                        writtenFirstKey[r.Bytenr] = fk;
                    break;
                }

                case DelayedRefKind.TreeFree:
                {
                    if (!TryFindExtentItem(extTree, r.Bytenr, nodeSize, out var ei, out var key))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block 0x{r.Bytenr:x} not found in EXTENT_TREE during free");

                    bool removedRef = false;
                    for (int i = 0; i < ei.InlineRefs.Count; i++)
                    {
                        if (ei.InlineRefs[i].Type == BtrfsConstants.TreeBlockRefKey && ei.InlineRefs[i].Offset == r.Owner)
                        {
                            ei.InlineRefs.RemoveAt(i);
                            removedRef = true;
                            break;
                        }
                    }
                    if (!removedRef)
                    {
                        var kRef = new DiskKey(r.Bytenr, BtrfsConstants.TreeBlockRefKey, r.Owner);
                        removedRef = extTree.Delete(kRef);
                    }
                    if (!removedRef)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: missing TREE_BLOCK_REF owner={r.Owner} for tree block 0x{r.Bytenr:x}");

                    if (ei.Refs > 1)
                    {
                        ei.Refs--;
                        var (k2, b2) = ei.Marshal();
                        extTree.Put(k2, b2);
                    }
                    else
                    {
                        extTree.Delete(key);
                        writtenFirstKey.Remove(r.Bytenr);
                        Alloc.FreeRange(r.Bytenr, nodeSize, pin: r.OrigGen < Gen);
                    }
                    break;
                }

                case DelayedRefKind.DataAlloc:
                {
                    var key = new DiskKey(r.Bytenr, BtrfsConstants.ExtentItemKey, r.Length);
                    if (!extTree.TryGet(key, out var item))
                    {
                        var ei = new ExtentItem
                        {
                            Bytenr = r.Bytenr,
                            Length = r.Length,
                            IsSkinny = false,
                            Refs = 1,
                            Generation = Gen,
                            Flags = BtrfsConstants.ExtentFlagData,
                            InlineRefs =
                            [
                                new ExtentInlineRef
                                {
                                    Type = BtrfsConstants.ExtentDataRefKey,
                                    DataRoot = r.Owner,
                                    DataObjectId = r.DataObjId,
                                    DataOffset = r.DataOffset,
                                    DataCount = 1,
                                }
                            ],
                        };
                        var (k2, b2) = ei.Marshal();
                        extTree.Put(k2, b2);
                    }
                    else
                    {
                        var ei = ExtentItem.Parse(key, item.Data, nodeSize);
                        ei.Refs++;
                        bool merged = false;
                        foreach (var ir in ei.InlineRefs)
                        {
                            if (ir.Type == BtrfsConstants.ExtentDataRefKey &&
                                ir.DataRoot == r.Owner &&
                                ir.DataObjectId == r.DataObjId &&
                                ir.DataOffset == r.DataOffset)
                            {
                                ir.DataCount++;
                                merged = true;
                                break;
                            }
                        }
                        if (!merged)
                        {
                            ei.InlineRefs.Add(new ExtentInlineRef
                            {
                                Type = BtrfsConstants.ExtentDataRefKey,
                                DataRoot = r.Owner,
                                DataObjectId = r.DataObjId,
                                DataOffset = r.DataOffset,
                                DataCount = 1,
                            });
                        }
                        var (k2, b2) = ei.Marshal();
                        extTree.Put(k2, b2);
                    }
                    break;
                }

                case DelayedRefKind.DataFree:
                {
                    var key = new DiskKey(r.Bytenr, BtrfsConstants.ExtentItemKey, r.Length);
                    if (!extTree.TryGet(key, out var item))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: data extent 0x{r.Bytenr:x} (len {r.Length}) not found in EXTENT_TREE");
                    var ei = ExtentItem.Parse(key, item.Data, nodeSize);

                    bool removedRef = false;
                    for (int i = 0; i < ei.InlineRefs.Count; i++)
                    {
                        var ir = ei.InlineRefs[i];
                        if (ir.Type == BtrfsConstants.ExtentDataRefKey &&
                            ir.DataRoot == r.Owner &&
                            ir.DataObjectId == r.DataObjId &&
                            ir.DataOffset == r.DataOffset)
                        {
                            if (ir.DataCount > 1) ir.DataCount--;
                            else ei.InlineRefs.RemoveAt(i);
                            removedRef = true;
                            break;
                        }
                    }
                    if (!removedRef)
                    {
                        ulong h = Checksums.ExtentDataRefHash(r.Owner, r.DataObjId, r.DataOffset);
                        var kRef = new DiskKey(r.Bytenr, BtrfsConstants.ExtentDataRefKey, h);
                        if (extTree.TryGet(kRef, out var krItem))
                        {
                            var kr = ExtentInlineRef.ParseKeyedDataRef(krItem.Data);
                            if (kr.DataCount > 1)
                            {
                                kr.DataCount--;
                                extTree.Put(kRef, kr.MarshalKeyedDataRef());
                            }
                            else
                            {
                                extTree.Delete(kRef);
                            }
                            removedRef = true;
                        }
                    }
                    if (!removedRef)
                        throw new BtrfsException(
                            BtrfsErrorKind.CorruptData,
                            $"btrfs: missing EXTENT_DATA_REF (root={r.Owner} ino={r.DataObjId} off={r.DataOffset}) for extent 0x{r.Bytenr:x}");

                    if (ei.Refs > 1)
                    {
                        ei.Refs--;
                        var (k2, b2) = ei.Marshal();
                        extTree.Put(k2, b2);
                    }
                    else
                    {
                        extTree.Delete(key);
                        Alloc.FreeRange(r.Bytenr, r.Length, pin: ei.Generation < Gen);
                        CsumRemoves.Add(new ByteInterval(r.Bytenr, r.Bytenr + r.Length));
                    }
                    break;
                }
            }
        }
    }

    private static bool TryFindExtentItem(CowTree extTree, ulong bytenr, ulong nodeSize, out ExtentItem result, out DiskKey key)
    {
        ExtentItem? foundEi = null;
        DiskKey foundKey = default;
        extTree.ScanRange(
            new DiskKey(bytenr, BtrfsConstants.ExtentItemKey, 0),
            new DiskKey(bytenr, BtrfsConstants.MetadataItemKey, ulong.MaxValue),
            item =>
            {
                if (item.Key.Type != BtrfsConstants.ExtentItemKey && item.Key.Type != BtrfsConstants.MetadataItemKey)
                    return true;
                foundEi = ExtentItem.Parse(item.Key, item.Data, nodeSize);
                foundKey = item.Key;
                return false;
            });
        if (foundEi is not null)
        {
            result = foundEi;
            key = foundKey;
            return true;
        }
        result = default!;
        key = default;
        return false;
    }

    private void FlushCsumWrites()
    {
        if (CsumWrites.Count == 0) return;
        var csumTree = Tree(BtrfsConstants.CsumTreeObjectId);
        ulong sectorSize = Fs.Sb.SectorSize;
        int csumSz = Checksums.CsumSize(Fs.Sb.CsumType);
        int maxSectorsPerItem = Math.Max(1, 4096 / csumSz);

        foreach (var cw in CsumWrites)
        {
            int totalSectors = cw.Csums.Length / csumSz;
            for (int sec = 0; sec < totalSectors; sec += maxSectorsPerItem)
            {
                int n = Math.Min(maxSectorsPerItem, totalSectors - sec);
                ulong addr = cw.Logical + (ulong)sec * sectorSize;
                byte[] slice = cw.Csums.AsSpan(sec * csumSz, n * csumSz).ToArray();
                csumTree.Put(new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, addr), slice);
            }
        }
        CsumWrites.Clear();
    }

    private void ApplyCsumRemoves(ByteInterval[] rems)
    {
        var csumTree = Tree(BtrfsConstants.CsumTreeObjectId);
        ulong sectorSize = Fs.Sb.SectorSize;
        int csumSz = Checksums.CsumSize(Fs.Sb.CsumType);

        foreach (var rem in rems)
        {
            var overlapping = new List<LeafItem>();
            if (csumTree.TrySearchLower(new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, rem.Start), out var prev) &&
                prev.Key.ObjectId == BtrfsConstants.ExtentCsumObjectId &&
                prev.Key.Type == BtrfsConstants.ExtentCsumKey)
            {
                ulong itemEnd = prev.Key.Offset + (ulong)(prev.Data.Length / csumSz) * sectorSize;
                if (itemEnd > rem.Start)
                    overlapping.Add(prev);
            }

            ulong minOff = overlapping.Count == 0 ? rem.Start : rem.Start + 1;
            if (rem.End > minOff)
            {
                csumTree.ScanRange(
                    new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, minOff),
                    new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, rem.End - 1),
                    item =>
                    {
                        overlapping.Add(item);
                        return true;
                    });
            }

            foreach (var it in overlapping)
            {
                ulong itemStart = it.Key.Offset;
                ulong itemSectors = (ulong)(it.Data.Length / csumSz);
                ulong itemEnd = itemStart + itemSectors * sectorSize;
                if (itemEnd <= rem.Start || itemStart >= rem.End)
                    continue;

                csumTree.Delete(it.Key);
                if (itemStart < rem.Start)
                {
                    int leftSectors = checked((int)((rem.Start - itemStart) / sectorSize));
                    byte[] leftData = it.Data.AsSpan(0, leftSectors * csumSz).ToArray();
                    csumTree.Put(new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, itemStart), leftData);
                }
                if (itemEnd > rem.End)
                {
                    int skipSectors = checked((int)((rem.End - itemStart) / sectorSize));
                    byte[] rightData = it.Data.AsSpan(skipSectors * csumSz).ToArray();
                    csumTree.Put(new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, rem.End), rightData);
                }
            }
        }
    }

    private void SyncFreeSpaceTreeForBg(BlockGroupState bg, List<ByteInterval> freeIvs)
    {
        var fst = Tree(BtrfsConstants.FreeSpaceTreeObjectId);
        ulong bgStart = bg.Item.Start;
        ulong bgEnd = bg.Item.Start + bg.Item.Length;

        var toDelete = new List<DiskKey>();
        fst.ScanRange(
            new DiskKey(bgStart, 0, 0),
            new DiskKey(bgEnd - 1, byte.MaxValue, ulong.MaxValue),
            item =>
            {
                if (item.Key.Type is BtrfsConstants.FreeSpaceInfoKey or BtrfsConstants.FreeSpaceExtentKey or BtrfsConstants.FreeSpaceBitmapKey)
                    toDelete.Add(item.Key);
                return true;
            });
        foreach (var k in toDelete)
            fst.Delete(k);

        var info = new FreeSpaceInfo((uint)freeIvs.Count, 0);
        fst.Put(new DiskKey(bgStart, BtrfsConstants.FreeSpaceInfoKey, bg.Item.Length), info.Marshal());
        foreach (var iv in freeIvs)
            fst.Put(new DiskKey(iv.Start, BtrfsConstants.FreeSpaceExtentKey, iv.End - iv.Start), []);
    }

    private static string IntervalsFingerprint(List<ByteInterval> ivs)
    {
        var buf = new byte[ivs.Count * 16];
        for (int i = 0; i < ivs.Count; i++)
        {
            BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(i * 16, 8), ivs[i].Start);
            BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(i * 16 + 8, 8), ivs[i].End);
        }
        return Convert.ToBase64String(buf);
    }
}
