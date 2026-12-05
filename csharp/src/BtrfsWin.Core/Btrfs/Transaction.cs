using System.Buffers;
using System.Buffers.Binary;
using System.Runtime.CompilerServices;

namespace BtrfsWin.Core.Btrfs;

internal enum DelayedRefKind : byte
{
    TreeAlloc,
    TreeRefAdd,
    TreeFree,
    SharedBlockRefAdd,
    SharedBlockRefFree,
    TreeMarkFullBackref,
    DataAlloc,
    DataFree,
    SharedDataRefAdd,
    SharedDataRefFree,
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

[SkipLocalsInit]
internal sealed class BtrfsTransaction
{
    public BtrfsFileSystem Fs { get; }
    public FsSnapshot BaseSnap { get; }
    public ulong Gen { get; }
    public SpaceAllocator Alloc { get; }
    public ChunkMap ActiveChunks { get; private set; }
    public Dictionary<ulong, TreeNode> DirtyNodes { get; } = [];
    public HashSet<ulong> LastOpTouchedNodes { get; } = [];
    public Dictionary<ulong, CowTree> Trees { get; } = [];
    public List<DelayedRef> DelayedRefs { get; } = [];
    public List<CsumWrite> CsumWrites { get; } = [];
    public List<ByteInterval> CsumRemoves { get; } = [];
    public bool ChunkTreeDirty { get; set; }
    public ulong ExtraIncompatFlags { get; set; }
    public bool ClearLogRoot { get; set; }
    public bool UuidTreeDirty { get; set; }

    private ulong _devBytesUsed;
    private readonly Dictionary<ulong, RootItem> _updatedRoots = [];
    private readonly HashSet<ulong> _removedSubvols = [];
    private readonly List<(BtrfsFileSystem.SubvolLinkKey Key, ulong SubvolId)> _addedSubvolLinks = [];
    private readonly List<BtrfsFileSystem.SubvolLinkKey> _removedSubvolLinks = [];

    public void RecordSubvolAddedOrUpdated(ulong subvolId, RootItem ri)
    {
        _removedSubvols.Remove(subvolId);
        _updatedRoots[subvolId] = ri;
    }

    public void RecordSubvolRemoved(ulong subvolId)
    {
        _updatedRoots.Remove(subvolId);
        Trees.Remove(subvolId);
        _removedSubvols.Add(subvolId);
    }

    public void RecordSubvolLinkAdded(BtrfsFileSystem.SubvolLinkKey key, ulong subvolId) =>
        _addedSubvolLinks.Add((key, subvolId));

    public void RecordSubvolLinkRemoved(BtrfsFileSystem.SubvolLinkKey key) =>
        _removedSubvolLinks.Add(key);

    public BtrfsTransaction(BtrfsFileSystem fs, FsSnapshot baseSnap, SpaceAllocator alloc)
    {
        if (fs.ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Fs = fs;
        BaseSnap = baseSnap;
        Gen = baseSnap.Sb.Generation + 1;
        Alloc = alloc;
        ActiveChunks = baseSnap.ChunksMap;
        _devBytesUsed = baseSnap.Sb.DevItem.BytesUsed;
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
                root = BaseSnap.Sb.Root;
                level = BaseSnap.Sb.RootLevel;
                bytesUsed = 0;
                break;
            case BtrfsConstants.ChunkTreeObjectId:
                root = BaseSnap.Sb.ChunkRoot;
                level = BaseSnap.Sb.ChunkRootLevel;
                bytesUsed = 0;
                break;
            case BtrfsConstants.ExtentTreeObjectId:
                root = BaseSnap.ExtentRoot.Bytenr;
                level = BaseSnap.ExtentRoot.Level;
                bytesUsed = BaseSnap.ExtentRoot.BytesUsed;
                break;
            case BtrfsConstants.DevTreeObjectId:
                root = BaseSnap.DevRoot.Bytenr;
                level = BaseSnap.DevRoot.Level;
                bytesUsed = BaseSnap.DevRoot.BytesUsed;
                break;
            case BtrfsConstants.CsumTreeObjectId:
                root = BaseSnap.CsumRoot.Bytenr;
                level = BaseSnap.CsumRoot.Level;
                bytesUsed = BaseSnap.CsumRoot.BytesUsed;
                break;
            case BtrfsConstants.FreeSpaceTreeObjectId:
                if (!BaseSnap.HasFreeSpace)
                    throw new BtrfsException(BtrfsErrorKind.Internal, "btrfs: filesystem has no FREE_SPACE_TREE");
                root = BaseSnap.FreeSpaceRoot.Bytenr;
                level = BaseSnap.FreeSpaceRoot.Level;
                bytesUsed = BaseSnap.FreeSpaceRoot.BytesUsed;
                break;
            case BtrfsConstants.BlockGroupTreeObjectId:
                if (!BaseSnap.HasBlockGroup)
                    throw new BtrfsException(BtrfsErrorKind.Internal, "btrfs: filesystem has no BLOCK_GROUP_TREE");
                root = BaseSnap.BlockGroupRoot.Bytenr;
                level = BaseSnap.BlockGroupRoot.Level;
                bytesUsed = BaseSnap.BlockGroupRoot.BytesUsed;
                break;
            case BtrfsConstants.UuidTreeObjectId:
                if (!BaseSnap.HasUuidTree)
                    throw new BtrfsException(BtrfsErrorKind.Internal, "btrfs: filesystem has no UUID_TREE");
                root = BaseSnap.UuidRoot.Bytenr;
                level = BaseSnap.UuidRoot.Level;
                bytesUsed = BaseSnap.UuidRoot.BytesUsed;
                break;
            default:
                if (!_updatedRoots.TryGetValue(owner, out var ri) && !BaseSnap.Subvols.TryGetValue(owner, out ri))
                    throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {owner} not found");
                if ((ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: subvolume {owner} is read-only");
                var subCt = new CowTree(this, owner, ri.Bytenr, ri.Level, ri.BytesUsed, ri.LastSnapshot);
                Trees[owner] = subCt;
                return subCt;
        }

        var ct = new CowTree(this, owner, root, level, bytesUsed);
        Trees[owner] = ct;
        return ct;
    }

    public ulong AllocTreeBlock(ulong owner)
    {
        ulong nodeSize = BaseSnap.Sb.NodeSize;
        uint sectorSize = BaseSnap.Sb.SectorSize;
        ulong reqType = owner == BtrfsConstants.ChunkTreeObjectId
            ? BtrfsConstants.BlockGroupSystem
            : BtrfsConstants.BlockGroupMetadata;
        try
        {
            return Alloc.AllocRange(ActiveChunks, reqType, nodeSize, nodeSize, sectorSize);
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace && reqType == BtrfsConstants.BlockGroupMetadata)
        {
            AllocateNewChunk(BtrfsConstants.BlockGroupMetadata);
            return Alloc.AllocRange(ActiveChunks, reqType, nodeSize, nodeSize, sectorSize);
        }
    }

    /// <summary>
    /// Allocates a new uncommitted COW data extent, writes it directly to disk (zero extra RAM buffering!),
    /// queues EXTENT_TREE backref, and computes sector checksums using SIMD fast paths.
    /// </summary>
    public ulong AllocDataExtent(ReadOnlySpan<byte> data, ulong owner, ulong ino, ulong origOffset, bool withCsum)
    {
        uint sectorSize = BaseSnap.Sb.SectorSize;
        ulong length = SpaceAllocator.AlignUp((ulong)data.Length, sectorSize);
        ulong addr;
        try
        {
            addr = Alloc.AllocRange(ActiveChunks, BtrfsConstants.BlockGroupData, length, sectorSize, sectorSize);
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace)
        {
            AllocateNewChunk(BtrfsConstants.BlockGroupData);
            addr = Alloc.AllocRange(ActiveChunks, BtrfsConstants.BlockGroupData, length, sectorSize, sectorSize);
        }

        int lenInt = checked((int)length);
        if (data.Length == lenInt)
        {
            // Zero-copy direct write to uncommitted COW logical address!
            ActiveChunks.WriteLogical(Fs.Dev, addr, data);
            if (withCsum)
                QueueCsums(addr, data, (int)sectorSize);
        }
        else
        {
            byte[] padded = ArrayPool<byte>.Shared.Rent(lenInt);
            try
            {
                Span<byte> padSpan = padded.AsSpan(0, lenInt);
                data.CopyTo(padSpan);
                padSpan[data.Length..].Clear();
                ActiveChunks.WriteLogical(Fs.Dev, addr, padSpan);
                if (withCsum)
                    QueueCsums(addr, padSpan, (int)sectorSize);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(padded);
            }
        }

        DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataAlloc, addr, length, owner, DataObjId: ino, DataOffset: origOffset));
        return addr;
    }

    /// <summary>
    /// Zero-copy multi-segment extent allocation: allocates ONE contiguous extent up to 8 MiB on disk
    /// and streams contiguous sector-aligned 1 MiB DirtySegments directly into it without allocating an 8 MiB buffer!
    /// </summary>
    public ulong AllocMultiSegmentDataExtent(
        List<DirtySegment> segments,
        int startIdx,
        int endIdx,
        ulong totalLength,
        ulong owner,
        ulong ino,
        ulong origOffset,
        bool withCsum)
    {
        uint sectorSize = BaseSnap.Sb.SectorSize;
        ulong addr;
        try
        {
            addr = Alloc.AllocRange(ActiveChunks, BtrfsConstants.BlockGroupData, totalLength, sectorSize, sectorSize);
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace)
        {
            AllocateNewChunk(BtrfsConstants.BlockGroupData);
            addr = Alloc.AllocRange(ActiveChunks, BtrfsConstants.BlockGroupData, totalLength, sectorSize, sectorSize);
        }

        int csumSz = withCsum ? Checksums.CsumSize(BaseSnap.Sb.CsumType) : 0;
        byte[]? csums = withCsum ? new byte[checked((int)(totalLength / sectorSize)) * csumSz] : null;
        ulong relOff = 0;
        int csumOffset = 0;
        for (int i = startIdx; i < endIdx; i++)
        {
            var seg = segments[i];
            ReadOnlySpan<byte> segSpan = seg.Buffer.AsSpan(0, seg.Length);
            ActiveChunks.WriteLogical(Fs.Dev, addr + relOff, segSpan);
            if (csums is not null)
            {
                int segSectors = seg.Length / (int)sectorSize;
                Checksums.ComputeSectorCsums(BaseSnap.Sb.CsumType, segSpan, (int)sectorSize, csums.AsSpan(csumOffset, segSectors * csumSz));
                csumOffset += segSectors * csumSz;
            }
            relOff += (ulong)seg.Length;
        }
        if (csums is not null)
            CsumWrites.Add(new CsumWrite(addr, csums));

        DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataAlloc, addr, totalLength, owner, DataObjId: ino, DataOffset: origOffset));
        return addr;
    }

    /// <summary>
    /// Attempts transparent compression (zstd/zlib/lzo) on a sector-aligned uncompressed chunk (&lt;= 128 KiB).
    /// Only writes a compressed extent if it saves at least 1 sector; otherwise falls back to uncompressed.
    /// </summary>
    public ulong AllocCompressedDataExtent(
        ReadOnlySpan<byte> uncompAligned,
        byte algo,
        ulong owner,
        ulong ino,
        ulong origOffset,
        bool withCsum,
        out ulong diskNumBytes,
        out byte actualAlgo)
    {
        uint sectorSize = BaseSnap.Sb.SectorSize;
        if (algo != BtrfsConstants.CompressNone &&
            uncompAligned.Length > (int)sectorSize &&
            uncompAligned.Length <= Compression.MaxCompressedExtentBytes)
        {
            byte[] compBuf = ArrayPool<byte>.Shared.Rent(uncompAligned.Length);
            try
            {
                if (Compression.TryCompressExtent(algo, uncompAligned, (int)sectorSize, compBuf.AsSpan(0, uncompAligned.Length), out int compDiskLen))
                {
                    ulong cLen = (ulong)compDiskLen;
                    ulong addr;
                    try
                    {
                        addr = Alloc.AllocRange(ActiveChunks, BtrfsConstants.BlockGroupData, cLen, sectorSize, sectorSize);
                    }
                    catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace)
                    {
                        AllocateNewChunk(BtrfsConstants.BlockGroupData);
                        addr = Alloc.AllocRange(ActiveChunks, BtrfsConstants.BlockGroupData, cLen, sectorSize, sectorSize);
                    }

                    ReadOnlySpan<byte> compSpan = compBuf.AsSpan(0, compDiskLen);
                    ActiveChunks.WriteLogical(Fs.Dev, addr, compSpan);
                    if (withCsum)
                        QueueCsums(addr, compSpan, (int)sectorSize);

                    DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataAlloc, addr, cLen, owner, DataObjId: ino, DataOffset: origOffset));
                    if (algo == BtrfsConstants.CompressZstd)
                        ExtraIncompatFlags |= BtrfsConstants.IncompatCompressZstd;
                    else if (algo == BtrfsConstants.CompressLzo)
                        ExtraIncompatFlags |= BtrfsConstants.IncompatCompressLzo;

                    diskNumBytes = cLen;
                    actualAlgo = algo;
                    return addr;
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(compBuf);
            }
        }

        ulong plainAddr = AllocDataExtent(uncompAligned, owner, ino, origOffset, withCsum);
        diskNumBytes = SpaceAllocator.AlignUp((ulong)uncompAligned.Length, sectorSize);
        actualAlgo = BtrfsConstants.CompressNone;
        return plainAddr;
    }

    internal void QueueCsums(ulong addr, ReadOnlySpan<byte> alignedData, int sectorSize)
    {
        int csumSz = Checksums.CsumSize(BaseSnap.Sb.CsumType);
        int numSectors = alignedData.Length / sectorSize;
        var csums = new byte[numSectors * csumSz];
        Checksums.ComputeSectorCsums(BaseSnap.Sb.CsumType, alignedData, sectorSize, csums);
        CsumWrites.Add(new CsumWrite(addr, csums));
    }

    public void QueueDataFree(ulong bytenr, ulong length, ulong owner, ulong ino, ulong origOffset)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataFree, bytenr, length, owner, DataObjId: ino, DataOffset: origOffset));

    public void QueueDataRefAdd(ulong bytenr, ulong length, ulong owner, ulong ino, ulong origOffset)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataAlloc, bytenr, length, owner, DataObjId: ino, DataOffset: origOffset));

    public void QueueSharedDataRefAdd(ulong bytenr, ulong length, ulong parentBytenr)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.SharedDataRefAdd, bytenr, length, parentBytenr));

    public void QueueSharedDataRefFree(ulong bytenr, ulong length, ulong parentBytenr)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.SharedDataRefFree, bytenr, length, parentBytenr));

    public void QueueTreeAlloc(ulong bytenr, ulong owner, byte level, DiskKey firstKey)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.TreeAlloc, bytenr, BaseSnap.Sb.NodeSize, owner, Level: level, FirstKey: firstKey));

    public void QueueTreeRefAdd(ulong bytenr, ulong owner, byte level)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.TreeRefAdd, bytenr, BaseSnap.Sb.NodeSize, owner, Level: level));

    public void QueueTreeFree(ulong bytenr, ulong owner, byte level, ulong origGen)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.TreeFree, bytenr, BaseSnap.Sb.NodeSize, owner, Level: level, OrigGen: origGen));

    public void QueueSharedBlockRefAdd(ulong bytenr, ulong parentBytenr, byte level)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.SharedBlockRefAdd, bytenr, BaseSnap.Sb.NodeSize, parentBytenr, Level: level));

    public void QueueSharedBlockRefFree(ulong bytenr, ulong parentBytenr, byte level, ulong origGen)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.SharedBlockRefFree, bytenr, BaseSnap.Sb.NodeSize, parentBytenr, Level: level, OrigGen: origGen));

    public void QueueTreeMarkFullBackref(ulong bytenr)
        => DelayedRefs.Add(new DelayedRef(DelayedRefKind.TreeMarkFullBackref, bytenr, BaseSnap.Sb.NodeSize, 0));

    /// <summary>
    /// Returns the live (EXTENT_TREE + pending DelayedRefs) refcount and FULL_BACKREF flag for a tree block.
    /// </summary>
    public (ulong Refs, bool FullBackref, ulong Generation) InspectTreeExtent(ulong bytenr)
    {
        var extTree = Tree(BtrfsConstants.ExtentTreeObjectId);
        ulong refs = 0;
        bool fullBackref = false;
        ulong gen = 0;

        if (TryFindExtentItem(extTree, bytenr, BaseSnap.Sb.NodeSize, out var ei, out _))
        {
            refs = ei.Refs;
            fullBackref = (ei.Flags & BtrfsConstants.BlockFlagFullBackref) != 0;
            gen = ei.Generation;
        }

        foreach (var r in DelayedRefs)
        {
            if (r.Bytenr != bytenr) continue;
            switch (r.Kind)
            {
                case DelayedRefKind.TreeAlloc:
                    refs = 1;
                    fullBackref = false;
                    gen = Gen;
                    break;
                case DelayedRefKind.TreeRefAdd:
                case DelayedRefKind.SharedBlockRefAdd:
                    refs++;
                    break;
                case DelayedRefKind.TreeFree:
                case DelayedRefKind.SharedBlockRefFree:
                    if (refs > 0) refs--;
                    break;
                case DelayedRefKind.TreeMarkFullBackref:
                    fullBackref = true;
                    break;
            }
        }
        return (refs, fullBackref, gen);
    }

    /// <summary>
    /// Returns the live (EXTENT_TREE + pending DelayedRefs) refcount for a data extent (used by NOCOW fallback check).
    /// </summary>
    public ulong InspectDataExtentRefs(ulong bytenr, ulong length)
    {
        var extTree = Tree(BtrfsConstants.ExtentTreeObjectId);
        ulong refs = 0;
        var key = new DiskKey(bytenr, BtrfsConstants.ExtentItemKey, length);
        if (extTree.TryGet(key, out var item))
        {
            var ei = ExtentItem.Parse(key, item.Span, BaseSnap.Sb.NodeSize);
            refs = ei.Refs;
        }
        foreach (var r in DelayedRefs)
        {
            if (r.Bytenr != bytenr) continue;
            switch (r.Kind)
            {
                case DelayedRefKind.DataAlloc:
                case DelayedRefKind.SharedDataRefAdd:
                    refs++;
                    break;
                case DelayedRefKind.DataFree:
                case DelayedRefKind.SharedDataRefFree:
                    if (refs > 0) refs--;
                    break;
            }
        }
        return refs;
    }

    private void AllocateNewChunk(ulong kind)
    {
        var devTree = Tree(BtrfsConstants.DevTreeObjectId);
        var chunkTree = Tree(BtrfsConstants.ChunkTreeObjectId);

        ulong devId = BaseSnap.Sb.DevItem.DevId;
        var usedPhys = new List<ByteInterval>();
        devTree.ScanRange(
            new DiskKey(devId, BtrfsConstants.DevExtentKey, 0),
            new DiskKey(devId, BtrfsConstants.DevExtentKey, ulong.MaxValue),
            item =>
            {
                var de = DevExtent.Parse(item.Span);
                SpaceAllocator.InsertIntervalInPlace(usedPhys, new ByteInterval(item.Key.Offset, item.Key.Offset + de.Length));
                return true;
            });

        int numStripes = 1;
        ulong chunkType = kind;
        if (kind == BtrfsConstants.BlockGroupMetadata)
        {
            foreach (var c in ActiveChunks.Chunks)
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
        ulong devTotal = BaseSnap.Sb.DevItem.TotalBytes;

        SpaceAllocator.InsertIntervalInPlace(usedPhys, new ByteInterval(0, oneMiB));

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
            stripes = [new Stripe { DevId = devId, Offset = off, DevUuid = (byte[])BaseSnap.Sb.DevItem.Uuid.Clone() }];
        }
        else
        {
            if (!FindPhysStripe(desiredLen, out ulong off1, out ulong l1))
                throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: no free device space for DUP stripe 0");
            SpaceAllocator.InsertIntervalInPlace(usedPhys, new ByteInterval(off1, off1 + l1));
            if (!FindPhysStripe(l1, out ulong off2, out ulong l2))
                throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: no free device space for DUP stripe 1");
            chunkLen = Math.Min(l1, l2);
            stripes =
            [
                new Stripe { DevId = devId, Offset = off1, DevUuid = (byte[])BaseSnap.Sb.DevItem.Uuid.Clone() },
                new Stripe { DevId = devId, Offset = off2, DevUuid = (byte[])BaseSnap.Sb.DevItem.Uuid.Clone() },
            ];
        }

        ulong newLogical = oneMiB;
        foreach (var c in ActiveChunks.Chunks)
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
            SectorSize = BaseSnap.Sb.SectorSize,
            NumStripes = (ushort)stripes.Length,
            SubStripes = 1,
            Stripes = stripes,
        };

        // Copy-on-write clone ChunkMap on first chunk allocation in this tx so BaseSnap stays immutable.
        if (ReferenceEquals(ActiveChunks, BaseSnap.ChunksMap))
            ActiveChunks = BaseSnap.ChunksMap.Clone();
        ActiveChunks.Add(newChunk);
        ChunkTreeDirty = true;

        chunkTree.Put(new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, newLogical), newChunk.Marshal());

        _devBytesUsed += chunkLen * (ulong)stripes.Length;
        var devItem = BaseSnap.Sb.DevItem.Clone();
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
                ChunkTreeUuid = (byte[])BaseSnap.ChunkTreeUuid.Clone(),
            };
            devTree.Put(new DiskKey(devId, BtrfsConstants.DevExtentKey, s.Offset), de.Marshal());
        }

        Alloc.AddBg(new BlockGroupItem
        {
            Start = newLogical,
            Length = chunkLen,
            Used = 0,
            ChunkObjectId = BtrfsConstants.FirstChunkTreeObjectId,
            Flags = chunkType,
        });
    }

    /// <summary>
    /// Commits the COW transaction and publishes a new immutable FsSnapshot with ZERO ROOT_TREE rescan.
    /// When <paramref name="syncToDisk"/> is true, executes both pre-superblock and post-superblock Dev.Sync barriers.
    /// </summary>
    public FsSnapshot Commit(bool syncToDisk)
    {
        // 1. Apply pending CSUM_TREE additions (data extents were already written directly to uncommitted blocks).
        FlushCsumWrites();

        // 2. Convergence loop across EXTENT_TREE -> CSUM_TREE removals -> BGT -> FST -> ROOT_TREE.
        const int maxIters = 16;
        bool isSkinny = (BaseSnap.Sb.IncompatFlags & BtrfsConstants.IncompatSkinnyMetadata) != 0;
        bool hasFst = (BaseSnap.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTree) != 0 &&
                      (BaseSnap.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTreeValid) != 0 &&
                      BaseSnap.HasFreeSpace;
        bool hasBgt = (BaseSnap.Sb.CompatRoFlags & BtrfsConstants.CompatRoBlockGroupTree) != 0 &&
                      BaseSnap.HasBlockGroup;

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
                ulong nodeSize = BaseSnap.Sb.NodeSize;
                foreach (ulong bytenr in DirtyNodes.Keys.ToArray())
                {
                    if (!DirtyNodes.TryGetValue(bytenr, out var node)) continue;
                    DiskKey fk = node.FirstKey();
                    if (writtenNonSkinnyFirstKey.TryGetValue(bytenr, out var prevFk) && prevFk != fk)
                    {
                        var key = new DiskKey(bytenr, BtrfsConstants.ExtentItemKey, nodeSize);
                        if (extTree.TryGet(key, out var item))
                        {
                            var ei = ExtentItem.Parse(key, item.Span, nodeSize);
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

        // 3. Serialize, freeze, write all dirty tree blocks (to all DUP stripes), and warm the LRU node cache.
        int nodeSizeInt = (int)BaseSnap.Sb.NodeSize;
        ushort csumType = BaseSnap.Sb.CsumType;
        foreach (var (bytenr, node) in DirtyNodes)
        {
            byte[] raw = node.MarshalAndFreeze(nodeSizeInt, csumType);
            ActiveChunks.WriteLogical(Fs.Dev, bytenr, raw);
            Fs.NodeCache.Put(bytenr, node, 1);
        }

        // 4. Optional pre-superblock barrier sync.
        if (syncToDisk)
            Fs.Dev.Sync();

        // 5. Prepare and write updated superblock mirrors.
        var newSb = BaseSnap.Sb.Clone();
        newSb.Generation = Gen;
        newSb.BytesUsed = Alloc.TotalUsedBytes();
        newSb.DevItem.BytesUsed = _devBytesUsed;
        newSb.IncompatFlags |= ExtraIncompatFlags;
        if (ClearLogRoot)
        {
            newSb.LogRoot = 0;
            newSb.LogRootTransId = 0;
            newSb.LogRootLevel = 0;
        }
        if (UuidTreeDirty || (Trees.TryGetValue(BtrfsConstants.UuidTreeObjectId, out var ut) && ut.Dirty))
            newSb.UuidTreeGeneration = Gen;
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

        // 6. Optional post-superblock barrier sync.
        if (syncToDisk)
            Fs.Dev.Sync();

        // 7. Build next immutable FsSnapshot incrementally (ZERO ROOT_TREE rescan!).
        newSb.Bytenr = BtrfsConstants.SuperblockOffset0;
        var nextSubvols = BaseSnap.Subvols;
        bool clonedSubvols = false;

        RootItem nextExtent = BaseSnap.ExtentRoot;
        RootItem nextDev = BaseSnap.DevRoot;
        RootItem nextCsum = BaseSnap.CsumRoot;
        RootItem nextFst = BaseSnap.FreeSpaceRoot;
        RootItem nextBgt = BaseSnap.BlockGroupRoot;
        RootItem nextUuid = BaseSnap.UuidRoot;
        bool nextHasUuid = BaseSnap.HasUuidTree;

        foreach (var (owner, ri) in _updatedRoots)
        {
            switch (owner)
            {
                case BtrfsConstants.ExtentTreeObjectId: nextExtent = ri; break;
                case BtrfsConstants.DevTreeObjectId: nextDev = ri; break;
                case BtrfsConstants.CsumTreeObjectId: nextCsum = ri; break;
                case BtrfsConstants.FreeSpaceTreeObjectId: nextFst = ri; break;
                case BtrfsConstants.BlockGroupTreeObjectId: nextBgt = ri; break;
                case BtrfsConstants.UuidTreeObjectId: nextUuid = ri; nextHasUuid = true; break;
                default:
                    if (!clonedSubvols)
                    {
                        nextSubvols = new Dictionary<ulong, RootItem>(BaseSnap.Subvols);
                        clonedSubvols = true;
                    }
                    nextSubvols[owner] = ri;
                    break;
            }
        }

        if (_removedSubvols.Count > 0)
        {
            if (!clonedSubvols)
            {
                nextSubvols = new Dictionary<ulong, RootItem>(BaseSnap.Subvols);
                clonedSubvols = true;
            }
            foreach (ulong id in _removedSubvols)
                nextSubvols.Remove(id);
        }

        var nextSubvolLinks = BaseSnap.SubvolLinks;
        if (_addedSubvolLinks.Count > 0 || _removedSubvolLinks.Count > 0)
        {
            nextSubvolLinks = new Dictionary<BtrfsFileSystem.SubvolLinkKey, ulong>(BaseSnap.SubvolLinks);
            foreach (var k in _removedSubvolLinks)
                nextSubvolLinks.Remove(k);
            foreach (var (k, id) in _addedSubvolLinks)
                nextSubvolLinks[k] = id;
        }

        Alloc.OnCommitSucceeded();

        return new FsSnapshot
        {
            Sb = newSb,
            ChunksMap = ActiveChunks,
            ChunkTreeUuid = BaseSnap.ChunkTreeUuid,
            ExtentRoot = nextExtent,
            DevRoot = nextDev,
            CsumRoot = nextCsum,
            FreeSpaceRoot = nextFst,
            HasFreeSpace = BaseSnap.HasFreeSpace,
            BlockGroupRoot = nextBgt,
            HasBlockGroup = BaseSnap.HasBlockGroup,
            UuidRoot = nextUuid,
            HasUuidTree = nextHasUuid,
            Subvols = nextSubvols,
            SubvolLinks = nextSubvolLinks,
            DefaultSubvol = BaseSnap.DefaultSubvol,
        };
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
            : (BaseSnap.ExtentRoot.Bytenr, BaseSnap.ExtentRoot.Generation, BaseSnap.ExtentRoot.Level);

        var fsRi = BaseSnap.Subvols[BtrfsConstants.FsTreeObjectId];
        (ulong fsRoot, ulong fsGen, byte fsLvl) = Trees.TryGetValue(BtrfsConstants.FsTreeObjectId, out var fc) && fc.Dirty
            ? (fc.Root, Gen, fc.Level)
            : (fsRi.Bytenr, fsRi.Generation, fsRi.Level);

        (ulong devRoot, ulong devGen, byte devLvl) = Trees.TryGetValue(BtrfsConstants.DevTreeObjectId, out var dc) && dc.Dirty
            ? (dc.Root, Gen, dc.Level)
            : (BaseSnap.DevRoot.Bytenr, BaseSnap.DevRoot.Generation, BaseSnap.DevRoot.Level);

        (ulong csumRoot, ulong csumGen, byte csumLvl) = Trees.TryGetValue(BtrfsConstants.CsumTreeObjectId, out var cc) && cc.Dirty
            ? (cc.Root, Gen, cc.Level)
            : (BaseSnap.CsumRoot.Bytenr, BaseSnap.CsumRoot.Generation, BaseSnap.CsumRoot.Level);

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
        ReadOnlyMemory<byte> rawItem = default;
        bool found = false;
        rootTree.ScanRange(
            new DiskKey(owner, BtrfsConstants.RootItemKey, 0),
            new DiskKey(owner, BtrfsConstants.RootItemKey, ulong.MaxValue),
            item =>
            {
                targetKey = item.Key;
                rawItem = item.Data;
                found = true;
                return true;
            });
        if (!found)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: ROOT_ITEM for owner {owner} not found in ROOT_TREE");

        var ri = RootItem.Parse(rawItem.Span);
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
        _updatedRoots[owner] = ri;
    }

    private void ApplyDelayedRefs(DelayedRef[] refs, bool isSkinny, Dictionary<ulong, DiskKey> writtenFirstKey)
    {
        var extTree = Tree(BtrfsConstants.ExtentTreeObjectId);
        ulong nodeSize = BaseSnap.Sb.NodeSize;
        int maxInlineExtentItemBytes = Math.Min(3900, (int)nodeSize - BtrfsConstants.HeaderSize - BtrfsConstants.ItemSize - 256);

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

                case DelayedRefKind.TreeRefAdd:
                {
                    if (!TryFindExtentItem(extTree, r.Bytenr, nodeSize, out var ei, out _))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block 0x{r.Bytenr:x} not found in EXTENT_TREE during TreeRefAdd");
                    ei.Refs++;
                    var newRef = new ExtentInlineRef { Type = BtrfsConstants.TreeBlockRefKey, Offset = r.Owner };
                    ei.InlineRefs.Add(newRef);
                    var (k2, b2) = ei.Marshal();
                    if (b2.Length > maxInlineExtentItemBytes)
                    {
                        ei.InlineRefs.Remove(newRef);
                        (k2, b2) = ei.Marshal();
                        extTree.Put(new DiskKey(r.Bytenr, BtrfsConstants.TreeBlockRefKey, r.Owner), []);
                    }
                    extTree.Put(k2, b2);
                    break;
                }

                case DelayedRefKind.SharedBlockRefAdd:
                {
                    if (!TryFindExtentItem(extTree, r.Bytenr, nodeSize, out var ei, out _))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block 0x{r.Bytenr:x} not found in EXTENT_TREE during SharedBlockRefAdd");
                    ei.Refs++;
                    var newRef = new ExtentInlineRef { Type = BtrfsConstants.SharedBlockRefKey, Offset = r.Owner };
                    ei.InlineRefs.Add(newRef);
                    var (k2, b2) = ei.Marshal();
                    if (b2.Length > maxInlineExtentItemBytes)
                    {
                        ei.InlineRefs.Remove(newRef);
                        (k2, b2) = ei.Marshal();
                        extTree.Put(new DiskKey(r.Bytenr, BtrfsConstants.SharedBlockRefKey, r.Owner), []);
                    }
                    extTree.Put(k2, b2);
                    break;
                }

                case DelayedRefKind.TreeMarkFullBackref:
                {
                    if (!TryFindExtentItem(extTree, r.Bytenr, nodeSize, out var ei, out _))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block 0x{r.Bytenr:x} not found in EXTENT_TREE during TreeMarkFullBackref");
                    ei.Flags |= BtrfsConstants.BlockFlagFullBackref;
                    var (k2, b2) = ei.Marshal();
                    extTree.Put(k2, b2);
                    break;
                }

                case DelayedRefKind.TreeFree:
                case DelayedRefKind.SharedBlockRefFree:
                {
                    byte refKeyType = r.Kind == DelayedRefKind.SharedBlockRefFree
                        ? BtrfsConstants.SharedBlockRefKey
                        : BtrfsConstants.TreeBlockRefKey;

                    if (!TryFindExtentItem(extTree, r.Bytenr, nodeSize, out var ei, out var key))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block 0x{r.Bytenr:x} not found in EXTENT_TREE during free");

                    bool removedRef = false;
                    for (int i = 0; i < ei.InlineRefs.Count; i++)
                    {
                        if (ei.InlineRefs[i].Type == refKeyType && ei.InlineRefs[i].Offset == r.Owner)
                        {
                            ei.InlineRefs.RemoveAt(i);
                            removedRef = true;
                            break;
                        }
                    }
                    if (!removedRef)
                    {
                        var kRef = new DiskKey(r.Bytenr, refKeyType, r.Owner);
                        removedRef = extTree.Delete(kRef);
                    }
                    if (!removedRef)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: missing ref type={refKeyType} owner=0x{r.Owner:x} for tree block 0x{r.Bytenr:x}");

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
                        var ei = ExtentItem.Parse(key, item.Span, nodeSize);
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
                            // Also check if already stored as a keyed EXTENT_DATA_REF.
                            ulong h = Checksums.ExtentDataRefHash(r.Owner, r.DataObjId, r.DataOffset);
                            var kRef = new DiskKey(r.Bytenr, BtrfsConstants.ExtentDataRefKey, h);
                            if (extTree.TryGet(kRef, out var krItem))
                            {
                                var kr = ExtentInlineRef.ParseKeyedDataRef(krItem.Span);
                                if (kr.DataRoot == r.Owner && kr.DataObjectId == r.DataObjId && kr.DataOffset == r.DataOffset)
                                {
                                    kr.DataCount++;
                                    extTree.Put(kRef, kr.MarshalKeyedDataRef());
                                    merged = true;
                                }
                            }
                            if (!merged)
                            {
                                var newRef = new ExtentInlineRef
                                {
                                    Type = BtrfsConstants.ExtentDataRefKey,
                                    DataRoot = r.Owner,
                                    DataObjectId = r.DataObjId,
                                    DataOffset = r.DataOffset,
                                    DataCount = 1,
                                };
                                ei.InlineRefs.Add(newRef);
                                var (kCheck, bCheck) = ei.Marshal();
                                if (bCheck.Length > maxInlineExtentItemBytes)
                                {
                                    ei.InlineRefs.Remove(newRef);
                                    extTree.Put(kRef, newRef.MarshalKeyedDataRef());
                                    var (k2, b2) = ei.Marshal();
                                    extTree.Put(k2, b2);
                                }
                                else
                                {
                                    extTree.Put(kCheck, bCheck);
                                }
                                break;
                            }
                        }
                        var (kFinal, bFinal) = ei.Marshal();
                        extTree.Put(kFinal, bFinal);
                    }
                    break;
                }

                case DelayedRefKind.SharedDataRefAdd:
                {
                    var key = new DiskKey(r.Bytenr, BtrfsConstants.ExtentItemKey, r.Length);
                    if (!extTree.TryGet(key, out var item))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: data extent 0x{r.Bytenr:x} (len {r.Length}) not found in EXTENT_TREE during SharedDataRefAdd");
                    var ei = ExtentItem.Parse(key, item.Span, nodeSize);
                    ei.Refs++;
                    bool merged = false;
                    foreach (var ir in ei.InlineRefs)
                    {
                        if (ir.Type == BtrfsConstants.SharedDataRefKey && ir.Offset == r.Owner)
                        {
                            ir.SharedCount++;
                            merged = true;
                            break;
                        }
                    }
                    if (!merged)
                    {
                        var kRef = new DiskKey(r.Bytenr, BtrfsConstants.SharedDataRefKey, r.Owner);
                        if (extTree.TryGet(kRef, out var krItem) && krItem.Length >= 4)
                        {
                            uint cnt = BinaryPrimitives.ReadUInt32LittleEndian(krItem.Span) + 1;
                            var buf = new byte[4];
                            BinaryPrimitives.WriteUInt32LittleEndian(buf, cnt);
                            extTree.Put(kRef, buf);
                            merged = true;
                        }
                        if (!merged)
                        {
                            var newRef = new ExtentInlineRef
                            {
                                Type = BtrfsConstants.SharedDataRefKey,
                                Offset = r.Owner,
                                SharedCount = 1,
                            };
                            ei.InlineRefs.Add(newRef);
                            var (kCheck, bCheck) = ei.Marshal();
                            if (bCheck.Length > maxInlineExtentItemBytes)
                            {
                                ei.InlineRefs.Remove(newRef);
                                var buf = new byte[4];
                                BinaryPrimitives.WriteUInt32LittleEndian(buf, 1);
                                extTree.Put(kRef, buf);
                                var (k2, b2) = ei.Marshal();
                                extTree.Put(k2, b2);
                            }
                            else
                            {
                                extTree.Put(kCheck, bCheck);
                            }
                            break;
                        }
                    }
                    var (kFinal, bFinal) = ei.Marshal();
                    extTree.Put(kFinal, bFinal);
                    break;
                }

                case DelayedRefKind.SharedDataRefFree:
                {
                    var key = new DiskKey(r.Bytenr, BtrfsConstants.ExtentItemKey, r.Length);
                    if (!extTree.TryGet(key, out var item))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: data extent 0x{r.Bytenr:x} (len {r.Length}) not found in EXTENT_TREE during SharedDataRefFree");
                    var ei = ExtentItem.Parse(key, item.Span, nodeSize);

                    bool removedRef = false;
                    for (int i = 0; i < ei.InlineRefs.Count; i++)
                    {
                        var ir = ei.InlineRefs[i];
                        if (ir.Type == BtrfsConstants.SharedDataRefKey && ir.Offset == r.Owner)
                        {
                            if (ir.SharedCount > 1) ir.SharedCount--;
                            else ei.InlineRefs.RemoveAt(i);
                            removedRef = true;
                            break;
                        }
                    }
                    if (!removedRef)
                    {
                        var kRef = new DiskKey(r.Bytenr, BtrfsConstants.SharedDataRefKey, r.Owner);
                        if (extTree.TryGet(kRef, out var krItem) && krItem.Length >= 4)
                        {
                            uint cnt = BinaryPrimitives.ReadUInt32LittleEndian(krItem.Span);
                            if (cnt > 1)
                            {
                                var buf = new byte[4];
                                BinaryPrimitives.WriteUInt32LittleEndian(buf, cnt - 1);
                                extTree.Put(kRef, buf);
                            }
                            else
                            {
                                extTree.Delete(kRef);
                            }
                            removedRef = true;
                        }
                    }
                    if (!removedRef)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: missing SHARED_DATA_REF (parent=0x{r.Owner:x}) for extent 0x{r.Bytenr:x}");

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

                case DelayedRefKind.DataFree:
                {
                    var key = new DiskKey(r.Bytenr, BtrfsConstants.ExtentItemKey, r.Length);
                    if (!extTree.TryGet(key, out var item))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: data extent 0x{r.Bytenr:x} (len {r.Length}) not found in EXTENT_TREE");
                    var ei = ExtentItem.Parse(key, item.Span, nodeSize);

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
                            var kr = ExtentInlineRef.ParseKeyedDataRef(krItem.Span);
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
                foundEi = ExtentItem.Parse(item.Key, item.Span, nodeSize);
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
        ulong sectorSize = BaseSnap.Sb.SectorSize;
        int csumSz = Checksums.CsumSize(BaseSnap.Sb.CsumType);
        int maxSectorsPerItem = Math.Max(1, 4096 / csumSz);

        foreach (var cw in CsumWrites)
        {
            int totalSectors = cw.Csums.Length / csumSz;
            for (int sec = 0; sec < totalSectors; sec += maxSectorsPerItem)
            {
                int n = Math.Min(maxSectorsPerItem, totalSectors - sec);
                ulong addr = cw.Logical + (ulong)sec * sectorSize;
                ReadOnlyMemory<byte> slice = new(cw.Csums, sec * csumSz, n * csumSz);
                csumTree.Put(new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, addr), slice);
            }
        }
        CsumWrites.Clear();
    }

    private void ApplyCsumRemoves(ByteInterval[] rems)
    {
        var csumTree = Tree(BtrfsConstants.CsumTreeObjectId);
        ulong sectorSize = BaseSnap.Sb.SectorSize;
        int csumSz = Checksums.CsumSize(BaseSnap.Sb.CsumType);

        foreach (var rem in rems)
        {
            var overlapping = new List<LeafItem>();
            if (csumTree.TrySearchLower(new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, rem.Start), out var prev) &&
                prev.Key.ObjectId == BtrfsConstants.ExtentCsumObjectId &&
                prev.Key.Type == BtrfsConstants.ExtentCsumKey)
            {
                ulong itemEnd = prev.Key.Offset + (ulong)(prev.Length / csumSz) * sectorSize;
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
                ulong itemSectors = (ulong)(it.Length / csumSz);
                ulong itemEnd = itemStart + itemSectors * sectorSize;
                if (itemEnd <= rem.Start || itemStart >= rem.End)
                    continue;

                csumTree.Delete(it.Key);
                if (itemStart < rem.Start)
                {
                    int leftSectors = checked((int)((rem.Start - itemStart) / sectorSize));
                    ReadOnlyMemory<byte> leftData = it.Data.Slice(0, leftSectors * csumSz);
                    csumTree.Put(new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, itemStart), leftData);
                }
                if (itemEnd > rem.End)
                {
                    int skipSectors = checked((int)((rem.End - itemStart) / sectorSize));
                    ReadOnlyMemory<byte> rightData = it.Data.Slice(skipSectors * csumSz);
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
            fst.Put(new DiskKey(iv.Start, BtrfsConstants.FreeSpaceExtentKey, iv.End - iv.Start), ReadOnlyMemory<byte>.Empty);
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
