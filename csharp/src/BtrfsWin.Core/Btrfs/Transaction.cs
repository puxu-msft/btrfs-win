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
internal readonly record struct RstWrite(ulong Logical, ulong Length, byte[] Raw);

internal sealed class TxSavepoint
{
    public required ChunkMap ActiveChunks { get; init; }
    public required Dictionary<ulong, TreeNode> DirtyNodes { get; init; }
    public required Dictionary<ulong, (ulong Root, byte Level, ulong BytesUsed, ulong LastSnap, bool Dirty)> TreeStates { get; init; }
    public required int DelayedRefsCount { get; init; }
    public required int CsumWritesCount { get; init; }
    public required int CsumRemovesCount { get; init; }
    public required int RstWritesCount { get; init; }
    public required int RstRemovesCount { get; init; }
    public required int FreedDiscardCount { get; init; }
    public required bool ChunkTreeDirty { get; init; }
    public required ulong ExtraIncompatFlags { get; init; }
    public required ulong ExtraCompatRoFlags { get; init; }
    public required ulong? UpdatedDefaultSubvol { get; init; }
    public required bool ClearLogRoot { get; init; }
    public required bool UuidTreeDirty { get; init; }
    public required Dictionary<ulong, long>? QuotaDeltas { get; init; }
    public required Dictionary<ulong, DevItem> DevItems { get; init; }
    public required Dictionary<ulong, RootItem> UpdatedRoots { get; init; }
    public required HashSet<ulong> RemovedSubvols { get; init; }
    public required int AddedSubvolLinksCount { get; init; }
    public required int RemovedSubvolLinksCount { get; init; }
    public required SpaceAllocatorSnapshot AllocSnap { get; init; }
}

[SkipLocalsInit]
internal sealed class BtrfsTransaction
{
    public BtrfsFileSystem Fs { get; }
    public FsSnapshot BaseSnap { get; }
    public ulong Gen { get; }
    public SpaceAllocator Alloc { get; }
    public ChunkMap ActiveChunks { get; private set; }
    public bool SuperblockPublishStarted { get; private set; }
    public Dictionary<ulong, TreeNode> DirtyNodes { get; } = [];
    public HashSet<ulong> LastOpTouchedNodes { get; } = [];
    public Dictionary<ulong, CowTree> Trees { get; } = [];
    public List<DelayedRef> DelayedRefs { get; } = [];
    public List<CsumWrite> CsumWrites { get; } = [];
    public List<ByteInterval> CsumRemoves { get; } = [];
    public List<RstWrite> RstWrites { get; } = [];
    public List<ByteInterval> RstRemoves { get; } = [];
    public List<(ulong Logical, ulong Length)> FreedDataForDiscard { get; } = [];
    public bool ChunkTreeDirty { get; set; }
    public ulong ExtraIncompatFlags { get; set; }
    public ulong ExtraCompatRoFlags { get; set; }
    public ulong? UpdatedDefaultSubvol { get; set; }
    public bool ClearLogRoot { get; set; }
    public bool UuidTreeDirty { get; set; }
    public bool SkipQuotaEnforcement { get; set; }
    public Dictionary<ulong, long>? QuotaDeltas { get; private set; }

    public void RecordQuotaDelta(ulong subvolId, long deltaBytes)
    {
        if (deltaBytes == 0)
            return;
        if (!IsSubvolId(subvolId))
            return;
        QuotaDeltas ??= [];
        QuotaDeltas[subvolId] = QuotaDeltas.TryGetValue(subvolId, out long cur) ? cur + deltaBytes : deltaBytes;
    }

    internal static bool IsSubvolId(ulong id) =>
        id == BtrfsConstants.FsTreeObjectId || (id >= BtrfsConstants.FirstFreeObjectId && id <= BtrfsConstants.LastFreeObjectId);

    public bool HasActiveSimpleQuota =>
        BaseSnap.HasSimpleQuota || ((ExtraIncompatFlags & BtrfsConstants.IncompatSimpleQuota) != 0);

    public void RegisterNewQuotaTree(RootItem quotaRi)
    {
        _updatedRoots[BtrfsConstants.QuotaTreeObjectId] = quotaRi;
    }

    // Balance policy knobs (null during normal operations).
    public HashSet<ulong>? ExcludedBgs { get; set; }
    public ulong? PreferredDataProfile { get; set; }
    public ulong? PreferredMetadataProfile { get; set; }
    public ulong? PreferredSystemProfile { get; set; }
    public HashSet<ulong>? RelocateTreeExcludedBgs { get; set; }

    private readonly Dictionary<ulong, DevItem> _devItems;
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

    /// <summary>
    /// Captures a complete per-operation savepoint of this transaction and its space allocator so a failing
    /// operation can be rolled back cleanly without losing previously confirmed operations in a shared batch.
    /// </summary>
    public TxSavepoint CreateSavepoint()
    {
        var dirtyCopy = new Dictionary<ulong, TreeNode>(DirtyNodes.Count);
        foreach (var (k, v) in DirtyNodes)
            dirtyCopy[k] = v.Clone();

        var treeStates = new Dictionary<ulong, (ulong, byte, ulong, ulong, bool)>(Trees.Count);
        foreach (var (owner, ct) in Trees)
            treeStates[owner] = (ct.Root, ct.Level, ct.BytesUsed, ct.RootLastSnapshot, ct.Dirty);

        var devCopy = new Dictionary<ulong, DevItem>(_devItems.Count);
        foreach (var (id, di) in _devItems)
            devCopy[id] = di.Clone();

        return new TxSavepoint
        {
            ActiveChunks = ReferenceEquals(ActiveChunks, BaseSnap.ChunksMap) ? ActiveChunks : ActiveChunks.Clone(),
            DirtyNodes = dirtyCopy,
            TreeStates = treeStates,
            DelayedRefsCount = DelayedRefs.Count,
            CsumWritesCount = CsumWrites.Count,
            CsumRemovesCount = CsumRemoves.Count,
            RstWritesCount = RstWrites.Count,
            RstRemovesCount = RstRemoves.Count,
            FreedDiscardCount = FreedDataForDiscard.Count,
            ChunkTreeDirty = ChunkTreeDirty,
            ExtraIncompatFlags = ExtraIncompatFlags,
            ExtraCompatRoFlags = ExtraCompatRoFlags,
            UpdatedDefaultSubvol = UpdatedDefaultSubvol,
            ClearLogRoot = ClearLogRoot,
            UuidTreeDirty = UuidTreeDirty,
            QuotaDeltas = QuotaDeltas is not null ? new Dictionary<ulong, long>(QuotaDeltas) : null,
            DevItems = devCopy,
            UpdatedRoots = new Dictionary<ulong, RootItem>(_updatedRoots),
            RemovedSubvols = [.. _removedSubvols],
            AddedSubvolLinksCount = _addedSubvolLinks.Count,
            RemovedSubvolLinksCount = _removedSubvolLinks.Count,
            AllocSnap = Alloc.CreateSnapshot(),
        };
    }

    public void RestoreSavepoint(TxSavepoint sp)
    {
        ActiveChunks = sp.ActiveChunks;
        DirtyNodes.Clear();
        foreach (var (k, v) in sp.DirtyNodes)
            DirtyNodes[k] = v;
        LastOpTouchedNodes.Clear();

        foreach (ulong owner in Trees.Keys.ToArray())
        {
            if (!sp.TreeStates.ContainsKey(owner))
                Trees.Remove(owner);
        }
        foreach (var (owner, st) in sp.TreeStates)
        {
            if (Trees.TryGetValue(owner, out var ct))
            {
                ct.Root = st.Root;
                ct.Level = st.Level;
                ct.BytesUsed = st.BytesUsed;
                ct.RootLastSnapshot = st.LastSnap;
                ct.Dirty = st.Dirty;
            }
            else
            {
                Trees[owner] = new CowTree(this, owner, st.Root, st.Level, st.BytesUsed, st.LastSnap) { Dirty = st.Dirty };
            }
        }

        if (DelayedRefs.Count > sp.DelayedRefsCount)
            DelayedRefs.RemoveRange(sp.DelayedRefsCount, DelayedRefs.Count - sp.DelayedRefsCount);
        if (CsumWrites.Count > sp.CsumWritesCount)
            CsumWrites.RemoveRange(sp.CsumWritesCount, CsumWrites.Count - sp.CsumWritesCount);
        if (CsumRemoves.Count > sp.CsumRemovesCount)
            CsumRemoves.RemoveRange(sp.CsumRemovesCount, CsumRemoves.Count - sp.CsumRemovesCount);
        if (RstWrites.Count > sp.RstWritesCount)
            RstWrites.RemoveRange(sp.RstWritesCount, RstWrites.Count - sp.RstWritesCount);
        if (RstRemoves.Count > sp.RstRemovesCount)
            RstRemoves.RemoveRange(sp.RstRemovesCount, RstRemoves.Count - sp.RstRemovesCount);
        if (FreedDataForDiscard.Count > sp.FreedDiscardCount)
            FreedDataForDiscard.RemoveRange(sp.FreedDiscardCount, FreedDataForDiscard.Count - sp.FreedDiscardCount);

        ChunkTreeDirty = sp.ChunkTreeDirty;
        ExtraIncompatFlags = sp.ExtraIncompatFlags;
        ExtraCompatRoFlags = sp.ExtraCompatRoFlags;
        UpdatedDefaultSubvol = sp.UpdatedDefaultSubvol;
        ClearLogRoot = sp.ClearLogRoot;
        UuidTreeDirty = sp.UuidTreeDirty;
        QuotaDeltas = sp.QuotaDeltas is not null ? new Dictionary<ulong, long>(sp.QuotaDeltas) : null;

        _devItems.Clear();
        foreach (var (id, di) in sp.DevItems)
            _devItems[id] = di;
        _updatedRoots.Clear();
        foreach (var (id, ri) in sp.UpdatedRoots)
            _updatedRoots[id] = ri;
        _removedSubvols.Clear();
        foreach (ulong id in sp.RemovedSubvols)
            _removedSubvols.Add(id);
        if (_addedSubvolLinks.Count > sp.AddedSubvolLinksCount)
            _addedSubvolLinks.RemoveRange(sp.AddedSubvolLinksCount, _addedSubvolLinks.Count - sp.AddedSubvolLinksCount);
        if (_removedSubvolLinks.Count > sp.RemovedSubvolLinksCount)
            _removedSubvolLinks.RemoveRange(sp.RemovedSubvolLinksCount, _removedSubvolLinks.Count - sp.RemovedSubvolLinksCount);

        Alloc.RestoreSnapshot(sp.AllocSnap);
    }

    public BtrfsTransaction(BtrfsFileSystem fs, FsSnapshot baseSnap, SpaceAllocator alloc)
    {
        if (fs.ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Fs = fs;
        BaseSnap = baseSnap;
        Gen = baseSnap.Sb.Generation + 1;
        Alloc = alloc;
        ActiveChunks = baseSnap.ChunksMap;
        _devItems = new Dictionary<ulong, DevItem>(baseSnap.DevItems.Count);
        foreach (var (id, di) in baseSnap.DevItems)
            _devItems[id] = di.Clone();
    }

    public CowTree Tree(ulong owner, bool allowReadOnlySubvol = false)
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
            case BtrfsConstants.QuotaTreeObjectId:
                if (_updatedRoots.TryGetValue(BtrfsConstants.QuotaTreeObjectId, out var qNew))
                {
                    root = qNew.Bytenr;
                    level = qNew.Level;
                    bytesUsed = qNew.BytesUsed;
                }
                else if (BaseSnap.HasQuotaTree)
                {
                    root = BaseSnap.QuotaRoot.Bytenr;
                    level = BaseSnap.QuotaRoot.Level;
                    bytesUsed = BaseSnap.QuotaRoot.BytesUsed;
                }
                else
                {
                    throw new BtrfsException(BtrfsErrorKind.Internal, "btrfs: filesystem has no QUOTA_TREE");
                }
                break;
            case BtrfsConstants.RaidStripeTreeObjectId:
                if (!BaseSnap.HasRaidStripeTree)
                    throw new BtrfsException(BtrfsErrorKind.Internal, "btrfs: filesystem has no RAID_STRIPE_TREE");
                root = BaseSnap.RaidStripeRoot.Bytenr;
                level = BaseSnap.RaidStripeRoot.Level;
                bytesUsed = BaseSnap.RaidStripeRoot.BytesUsed;
                break;
            default:
                if (BaseSnap.ExtraRoots.TryGetValue(owner, out var extraRi))
                {
                    var extraCt = new CowTree(this, owner, extraRi.Bytenr, extraRi.Level, extraRi.BytesUsed);
                    Trees[owner] = extraCt;
                    return extraCt;
                }
                if (!_updatedRoots.TryGetValue(owner, out var ri) && !BaseSnap.Subvols.TryGetValue(owner, out ri))
                    throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {owner} not found");
                if (!allowReadOnlySubvol && (ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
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
        ulong? reqProfile = reqType == BtrfsConstants.BlockGroupSystem
            ? PreferredSystemProfile
            : PreferredMetadataProfile;
        try
        {
            return Alloc.AllocRange(ActiveChunks, reqType, nodeSize, nodeSize, sectorSize, ExcludedBgs, reqProfile);
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace)
        {
            AllocateNewChunk(reqType, reqProfile);
            return Alloc.AllocRange(ActiveChunks, reqType, nodeSize, nodeSize, sectorSize, ExcludedBgs, reqProfile);
        }
    }

    private ulong AllocDataRange(ulong length)
    {
        uint sectorSize = BaseSnap.Sb.SectorSize;
        try
        {
            return Alloc.AllocRange(ActiveChunks, BtrfsConstants.BlockGroupData, length, sectorSize, sectorSize, ExcludedBgs, PreferredDataProfile);
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace)
        {
            AllocateNewChunk(BtrfsConstants.BlockGroupData, PreferredDataProfile);
            return Alloc.AllocRange(ActiveChunks, BtrfsConstants.BlockGroupData, length, sectorSize, sectorSize, ExcludedBgs, PreferredDataProfile);
        }
    }

    /// <summary>
    /// Allocates raw physical space for a relocated data extent (used by online balance without adding EXTENT_TREE refs yet;
    /// callers add exact refs via QueueDataRefAdd for each updated FileExtent).
    /// </summary>
    public ulong AllocRelocatedDataExtent(ReadOnlySpan<byte> rawDiskBytes, ReadOnlySpan<byte> existingCsums)
    {
        ulong length = (ulong)rawDiskBytes.Length;
        ulong addr = AllocDataRange(length);
        ActiveChunks.WriteLogical(Fs.Devices, addr, rawDiskBytes);
        if (existingCsums.Length > 0)
            CsumWrites.Add(new CsumWrite(addr, existingCsums.ToArray()));
        QueueRstWriteIfNeeded(addr, length);
        return addr;
    }

    /// <summary>
    /// Allocates a new uncommitted COW data extent, writes it directly to disk (zero extra RAM buffering!),
    /// queues EXTENT_TREE backref, computes sector checksums, and updates RAID_STRIPE_TREE if enabled.
    /// </summary>
    public ulong AllocDataExtent(ReadOnlySpan<byte> data, ulong owner, ulong ino, ulong origOffset, bool withCsum)
    {
        uint sectorSize = BaseSnap.Sb.SectorSize;
        ulong length = SpaceAllocator.AlignUp((ulong)data.Length, sectorSize);
        ulong addr = AllocDataRange(length);

        int lenInt = checked((int)length);
        if (data.Length == lenInt)
        {
            // Zero-copy direct write to uncommitted COW logical address!
            ActiveChunks.WriteLogical(Fs.Devices, addr, data);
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
                ActiveChunks.WriteLogical(Fs.Devices, addr, padSpan);
                if (withCsum)
                    QueueCsums(addr, padSpan, (int)sectorSize);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(padded);
            }
        }

        QueueRstWriteIfNeeded(addr, length);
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
        ulong addr = AllocDataRange(totalLength);

        int csumSz = withCsum ? Checksums.CsumSize(BaseSnap.Sb.CsumType) : 0;
        byte[]? csums = withCsum ? new byte[checked((int)(totalLength / sectorSize)) * csumSz] : null;
        ulong relOff = 0;
        int csumOffset = 0;
        for (int i = startIdx; i < endIdx; i++)
        {
            var seg = segments[i];
            ReadOnlySpan<byte> segSpan = seg.Buffer.AsSpan(0, seg.Length);
            ActiveChunks.WriteLogical(Fs.Devices, addr + relOff, segSpan);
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

        QueueRstWriteIfNeeded(addr, totalLength);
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
                    ulong addr = AllocDataRange(cLen);

                    ReadOnlySpan<byte> compSpan = compBuf.AsSpan(0, compDiskLen);
                    ActiveChunks.WriteLogical(Fs.Devices, addr, compSpan);
                    if (withCsum)
                        QueueCsums(addr, compSpan, (int)sectorSize);

                    QueueRstWriteIfNeeded(addr, cLen);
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

    internal void QueueRstWriteIfNeeded(ulong logical, ulong length)
    {
        if (!BaseSnap.HasRaidStripeTree)
            return;
        var chunk = ActiveChunks.FindChunk(logical, length);
        // RST-WIRE-LAYOUT: Linux RAID_STRIPE_TREE applies only to non-mixed DATA chunks with a RAID/DUP profile.
        if ((chunk.Type & BtrfsConstants.BlockGroupData) == 0 ||
            (chunk.Type & BtrfsConstants.BlockGroupMetadata) != 0)
            return;
        ulong profile = chunk.Type & BtrfsConstants.BlockGroupProfileMask;
        if (profile == 0) // SINGLE has no RAID_STRIPE_TREE entries
            return;

        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        ulong pos = 0;
        while (pos < length)
        {
            int count = ChunkMap.MapStripeSegment(chunk, logical + pos, length - pos, reps, out ulong segLen);
            var strides = new RaidStride[count];
            for (int i = 0; i < count; i++)
                strides[i] = new RaidStride(reps[i].DevId, (ulong)reps[i].PhysOffset);
            var se = new StripeExtent { Strides = strides };
            RstWrites.Add(new RstWrite(logical + pos, segLen, se.Marshal()));
            pos += segLen;
        }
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

    public ChunkItem AllocateNewChunk(ulong kind, ulong? requestedProfile = null)
    {
        var devTree = Tree(BtrfsConstants.DevTreeObjectId);
        var chunkTree = Tree(BtrfsConstants.ChunkTreeObjectId);

        bool isMixedBg = (BaseSnap.Sb.IncompatFlags & BtrfsConstants.IncompatMixedGroups) != 0;
        if (isMixedBg && (kind == BtrfsConstants.BlockGroupData || kind == BtrfsConstants.BlockGroupMetadata))
            kind = BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata;

        // Determine target RAID profile: explicit request (e.g. balance), else inherit from existing chunks of same kind.
        ulong profile;
        if (requestedProfile.HasValue)
        {
            profile = requestedProfile.Value & BtrfsConstants.BlockGroupProfileMask;
        }
        else
        {
            profile = InferProfileForKind(kind);
        }

        if (profile is BtrfsConstants.BlockGroupRaid1C3 or BtrfsConstants.BlockGroupRaid1C4)
            ExtraIncompatFlags |= BtrfsConstants.IncompatRaid1C34;

        // Gather existing physical DEV_EXTENT intervals per member device.
        const ulong oneMiB = 1024 * 1024;
        var usedByDev = new Dictionary<ulong, List<ByteInterval>>(_devItems.Count);
        foreach (ulong devId in _devItems.Keys)
        {
            var list = new List<ByteInterval> { new(0, oneMiB) };
            usedByDev[devId] = list;
        }

        devTree.ScanRange(
            new DiskKey(0, BtrfsConstants.DevExtentKey, 0),
            new DiskKey(ulong.MaxValue, BtrfsConstants.DevExtentKey, ulong.MaxValue),
            item =>
            {
                if (item.Key.Type != BtrfsConstants.DevExtentKey) return true;
                var de = DevExtent.Parse(item.Span);
                if (!usedByDev.TryGetValue(item.Key.ObjectId, out var list))
                {
                    list = [new(0, oneMiB)];
                    usedByDev[item.Key.ObjectId] = list;
                }
                SpaceAllocator.InsertIntervalInPlace(list, new ByteInterval(item.Key.Offset, item.Key.Offset + de.Length));
                return true;
            });

        ulong desiredStripeLen = kind == BtrfsConstants.BlockGroupSystem ? 8 * oneMiB : 16 * oneMiB;
        ulong minStripeLen = 4 * oneMiB;

        static bool FindLargestPhysGap(List<ByteInterval> usedPhys, ulong devTotal, ulong targetLen, ulong minLen, out ulong bestOff, out ulong bestLen)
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

        // Rank all member devices by largest available free space (most-free-first for balanced multi-device allocation).
        var candidates = new List<(ulong DevId, ulong FreeTotal, ulong GapOff, ulong GapLen)>(_devItems.Count);
        foreach (var (devId, di) in _devItems)
        {
            ulong freeTotal = di.TotalBytes > di.BytesUsed ? di.TotalBytes - di.BytesUsed : 0;
            if (FindLargestPhysGap(usedByDev[devId], di.TotalBytes, desiredStripeLen, minStripeLen, out ulong gOff, out ulong gLen))
                candidates.Add((devId, freeTotal, gOff, gLen));
        }
        candidates.Sort((a, b) =>
        {
            int c = b.FreeTotal.CompareTo(a.FreeTotal);
            return c != 0 ? c : a.DevId.CompareTo(b.DevId);
        });

        Stripe[] stripes;
        ushort subStripes = 1;
        ulong stripeSize;
        ulong chunkLen;

        switch (profile)
        {
            case 0: // SINGLE
            {
                if (candidates.Count < 1)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: no free device space for SINGLE chunk");
                var c0 = candidates[0];
                stripeSize = c0.GapLen;
                chunkLen = stripeSize;
                stripes = [new Stripe { DevId = c0.DevId, Offset = c0.GapOff, DevUuid = (byte[])_devItems[c0.DevId].Uuid.Clone() }];
                break;
            }
            case BtrfsConstants.BlockGroupDup:
            {
                // DUP allocates 2 disjoint stripes on the same device.
                Stripe[]? dupStripes = null;
                ulong dupLen = 0;
                foreach (var c0 in candidates)
                {
                    var usedCopy = new List<ByteInterval>(usedByDev[c0.DevId]);
                    SpaceAllocator.InsertIntervalInPlace(usedCopy, new ByteInterval(c0.GapOff, c0.GapOff + c0.GapLen));
                    if (FindLargestPhysGap(usedCopy, _devItems[c0.DevId].TotalBytes, c0.GapLen, minStripeLen, out ulong off2, out ulong l2))
                    {
                        dupLen = Math.Min(c0.GapLen, l2);
                        byte[] uuid = _devItems[c0.DevId].Uuid;
                        dupStripes =
                        [
                            new Stripe { DevId = c0.DevId, Offset = c0.GapOff, DevUuid = (byte[])uuid.Clone() },
                            new Stripe { DevId = c0.DevId, Offset = off2, DevUuid = (byte[])uuid.Clone() },
                        ];
                        break;
                    }
                }
                if (dupStripes is null)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: no free device space for DUP chunk");
                stripes = dupStripes;
                stripeSize = dupLen;
                chunkLen = dupLen;
                break;
            }
            case BtrfsConstants.BlockGroupRaid1:
            case BtrfsConstants.BlockGroupRaid1C3:
            case BtrfsConstants.BlockGroupRaid1C4:
            {
                int need = profile switch
                {
                    BtrfsConstants.BlockGroupRaid1 => 2,
                    BtrfsConstants.BlockGroupRaid1C3 => 3,
                    _ => 4,
                };
                if (candidates.Count < need)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: {BtrfsOptions.ProfileName(profile)} requires {need} devices with free space (available: {candidates.Count})");

                stripeSize = ulong.MaxValue;
                for (int i = 0; i < need; i++)
                    stripeSize = Math.Min(stripeSize, candidates[i].GapLen);
                chunkLen = stripeSize;
                stripes = new Stripe[need];
                for (int i = 0; i < need; i++)
                {
                    var ci = candidates[i];
                    stripes[i] = new Stripe { DevId = ci.DevId, Offset = ci.GapOff, DevUuid = (byte[])_devItems[ci.DevId].Uuid.Clone() };
                }
                break;
            }
            case BtrfsConstants.BlockGroupRaid0:
            {
                int minDevs = _devItems.Count >= 2 ? 2 : 1;
                if (candidates.Count < minDevs)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: raid0 requires at least {minDevs} devices with free space (available: {candidates.Count})");
                int n = candidates.Count;
                stripeSize = ulong.MaxValue;
                for (int i = 0; i < n; i++)
                    stripeSize = Math.Min(stripeSize, candidates[i].GapLen);
                chunkLen = stripeSize * (ulong)n;
                stripes = new Stripe[n];
                for (int i = 0; i < n; i++)
                {
                    var ci = candidates[i];
                    stripes[i] = new Stripe { DevId = ci.DevId, Offset = ci.GapOff, DevUuid = (byte[])_devItems[ci.DevId].Uuid.Clone() };
                }
                break;
            }
            case BtrfsConstants.BlockGroupRaid10:
            {
                int n = (candidates.Count / 2) * 2;
                if (n < 4)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: raid10 requires at least 4 devices with free space (available: {candidates.Count})");
                subStripes = 2;
                stripeSize = ulong.MaxValue;
                for (int i = 0; i < n; i++)
                    stripeSize = Math.Min(stripeSize, candidates[i].GapLen);
                chunkLen = stripeSize * (ulong)(n / 2);
                stripes = new Stripe[n];
                for (int i = 0; i < n; i++)
                {
                    var ci = candidates[i];
                    stripes[i] = new Stripe { DevId = ci.DevId, Offset = ci.GapOff, DevUuid = (byte[])_devItems[ci.DevId].Uuid.Clone() };
                }
                break;
            }
            default:
                throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs: unsupported target profile {BtrfsOptions.ProfileName(profile)}");
        }

        ulong newLogical = oneMiB;
        foreach (var c in ActiveChunks.Chunks)
        {
            ulong end = c.Logical + c.Length;
            if (end > newLogical)
                newLogical = SpaceAllocator.AlignUp(end, oneMiB);
        }

        ulong chunkType = kind | profile;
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
            SubStripes = subStripes,
            Stripes = stripes,
        };

        // Copy-on-write clone ChunkMap on first chunk allocation in this tx so BaseSnap stays immutable.
        if (ReferenceEquals(ActiveChunks, BaseSnap.ChunksMap))
            ActiveChunks = BaseSnap.ChunksMap.Clone();
        ActiveChunks.Add(newChunk);
        ChunkTreeDirty = true;

        chunkTree.Put(new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, newLogical), newChunk.Marshal());

        foreach (var s in stripes)
        {
            var devItem = _devItems[s.DevId];
            devItem.BytesUsed += stripeSize;
            var devBuf = new byte[BtrfsConstants.DevItemSize];
            devItem.WriteTo(devBuf);
            chunkTree.Put(new DiskKey(BtrfsConstants.DevItemsObjectId, BtrfsConstants.DevItemKey, s.DevId), devBuf);

            var de = new DevExtent
            {
                ChunkTree = BtrfsConstants.ChunkTreeObjectId,
                ChunkObjectId = BtrfsConstants.FirstChunkTreeObjectId,
                ChunkOffset = newLogical,
                Length = stripeSize,
                ChunkTreeUuid = (byte[])BaseSnap.ChunkTreeUuid.Clone(),
            };
            devTree.Put(new DiskKey(s.DevId, BtrfsConstants.DevExtentKey, s.Offset), de.Marshal());
        }

        Alloc.AddBg(new BlockGroupItem
        {
            Start = newLogical,
            Length = chunkLen,
            Used = 0,
            ChunkObjectId = BtrfsConstants.FirstChunkTreeObjectId,
            Flags = chunkType,
        });
        return newChunk;
    }

    private ulong InferProfileForKind(ulong kind)
    {
        // Prefer the profile of the newest non-excluded chunk of the same kind.
        var chunks = ActiveChunks.Chunks;
        for (int i = chunks.Length - 1; i >= 0; i--)
        {
            var c = chunks[i];
            if ((c.Type & kind) == 0) continue;
            if (ExcludedBgs is not null && ExcludedBgs.Contains(c.Logical)) continue;
            return c.Type & BtrfsConstants.BlockGroupProfileMask;
        }
        for (int i = chunks.Length - 1; i >= 0; i--)
        {
            if ((chunks[i].Type & kind) != 0)
                return chunks[i].Type & BtrfsConstants.BlockGroupProfileMask;
        }
        if (kind == BtrfsConstants.BlockGroupMetadata)
            return _devItems.Count >= 2 ? BtrfsConstants.BlockGroupRaid1 : BtrfsConstants.BlockGroupDup;
        return 0UL;
    }

    /// <summary>
    /// Updates a member device's DEV_ITEM.BytesUsed in CHUNK_TREE (and consequently all member superblocks on commit).
    /// </summary>
    public void RepairDevItemBytesUsed(ulong devId, ulong expectedBytesUsed)
    {
        if (!_devItems.TryGetValue(devId, out var devItem))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: missing DEV_ITEM for devid={devId}");
        devItem.BytesUsed = expectedBytesUsed;
        var devBuf = new byte[BtrfsConstants.DevItemSize];
        devItem.WriteTo(devBuf);
        Tree(BtrfsConstants.ChunkTreeObjectId).Put(
            new DiskKey(BtrfsConstants.DevItemsObjectId, BtrfsConstants.DevItemKey, devId),
            devBuf);
    }

    /// <summary>
    /// Removes a completely empty block group and its underlying CHUNK_ITEM, DEV_EXTENTs, FREE_SPACE_* items,
    /// and updates every affected member device's DEV_ITEM.BytesUsed (used by online balance).
    /// </summary>
    public void RemoveEmptyChunk(ulong logical)
    {
        var bg = Alloc.FindBg(logical)
            ?? throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: block group 0x{logical:x} not found during removal");
        if (bg.Item.Used != 0 || bg.Allocated.Count != 0)
            throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: cannot remove non-empty block group 0x{logical:x} (used={bg.Item.Used})");

        var chunk = ActiveChunks.FindChunk(logical, bg.Item.Length);
        bool hasBgt = (BaseSnap.Sb.CompatRoFlags & BtrfsConstants.CompatRoBlockGroupTree) != 0 && BaseSnap.HasBlockGroup;
        bool hasFst = (BaseSnap.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTree) != 0 &&
                      (BaseSnap.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTreeValid) != 0 &&
                      BaseSnap.HasFreeSpace;

        // 1. Delete BLOCK_GROUP_ITEM.
        var bgTree = Tree(hasBgt ? BtrfsConstants.BlockGroupTreeObjectId : BtrfsConstants.ExtentTreeObjectId);
        bgTree.Delete(new DiskKey(bg.Item.Start, BtrfsConstants.BlockGroupItemKey, bg.Item.Length));

        // 2. Delete FREE_SPACE_TREE items for this BG.
        if (hasFst)
        {
            var fst = Tree(BtrfsConstants.FreeSpaceTreeObjectId);
            var toDel = new List<DiskKey>();
            fst.ScanRange(
                new DiskKey(bg.Item.Start, 0, 0),
                new DiskKey(bg.Item.Start + bg.Item.Length - 1, byte.MaxValue, ulong.MaxValue),
                item =>
                {
                    if (item.Key.Type is BtrfsConstants.FreeSpaceInfoKey or BtrfsConstants.FreeSpaceExtentKey or BtrfsConstants.FreeSpaceBitmapKey)
                        toDel.Add(item.Key);
                    return true;
                });
            foreach (var k in toDel)
                fst.Delete(k);
        }

        // 3. Delete DEV_EXTENTs & decrement DEV_ITEM.BytesUsed.
        var devTree = Tree(BtrfsConstants.DevTreeObjectId);
        var chunkTree = Tree(BtrfsConstants.ChunkTreeObjectId);
        ulong stripePhysLen = chunk.PhysicalStripeLength;
        foreach (var s in chunk.Stripes)
        {
            devTree.Delete(new DiskKey(s.DevId, BtrfsConstants.DevExtentKey, s.Offset));
            var di = _devItems[s.DevId];
            di.BytesUsed = di.BytesUsed >= stripePhysLen ? di.BytesUsed - stripePhysLen : 0;
            var devBuf = new byte[BtrfsConstants.DevItemSize];
            di.WriteTo(devBuf);
            chunkTree.Put(new DiskKey(BtrfsConstants.DevItemsObjectId, BtrfsConstants.DevItemKey, s.DevId), devBuf);
        }

        // 4. Delete CHUNK_ITEM and remove from ActiveChunks + Alloc.
        chunkTree.Delete(new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, chunk.Logical));
        if (ReferenceEquals(ActiveChunks, BaseSnap.ChunksMap))
            ActiveChunks = BaseSnap.ChunksMap.Clone();
        ActiveChunks.Remove(chunk.Logical);
        Alloc.RemoveBg(bg.Item.Start);
        ChunkTreeDirty = true;
    }

    /// <summary>
    /// Commits the COW transaction and publishes a new immutable FsSnapshot with ZERO ROOT_TREE rescan.
    /// When <paramref name="syncToDisk"/> is true, executes both pre-superblock and post-superblock Dev.Sync barriers.
    /// </summary>
    public FsSnapshot Commit(bool syncToDisk)
    {
        // 1. Apply pending CSUM_TREE & RAID_STRIPE_TREE additions (data extents were already written directly to uncommitted blocks).
        FlushCsumWrites();
        FlushRstWrites();

        // 2. Convergence loop across EXTENT_TREE -> CSUM_TREE/RST removals -> BGT -> FST -> ROOT_TREE.
        const int maxIters = 24;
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

            if (RstRemoves.Count > 0)
            {
                var rRems = RstRemoves.ToArray();
                RstRemoves.Clear();
                ApplyRstRemoves(rRems);
                changed = true;
            }

            if (RelocateTreeExcludedBgs is { Count: > 0 } relExcl)
            {
                // Ensure every metadata/system B-tree has zero remaining nodes inside excluded chunks!
                if (Tree(BtrfsConstants.ExtentTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
                if (Tree(BtrfsConstants.CsumTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
                if (Tree(BtrfsConstants.DevTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
                if (BaseSnap.HasUuidTree && Tree(BtrfsConstants.UuidTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
                if (BaseSnap.HasQuotaTree && Tree(BtrfsConstants.QuotaTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
                if (BaseSnap.HasRaidStripeTree && Tree(BtrfsConstants.RaidStripeTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
                if (hasFst && Tree(BtrfsConstants.FreeSpaceTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
                if (hasBgt && Tree(BtrfsConstants.BlockGroupTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
                if (Tree(BtrfsConstants.RootTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
                if (PreferredSystemProfile.HasValue && Tree(BtrfsConstants.ChunkTreeObjectId).ForceRelocateNodesInExcludedBgs(relExcl) > 0) changed = true;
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

            if (HasActiveSimpleQuota && QuotaDeltas is { Count: > 0 })
            {
                var deltas = new Dictionary<ulong, long>(QuotaDeltas);
                QuotaDeltas.Clear();
                ApplySimpleQuotaDeltas(deltas);
                changed = true;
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

            if (!changed && DelayedRefs.Count == 0 && CsumRemoves.Count == 0 && RstRemoves.Count == 0)
                break;
            if (iter == maxIters - 1)
                throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: transaction commit failed to converge after {maxIters} iterations");
        }

        // 3. Serialize, freeze, write all dirty tree blocks across all replicas, and warm the LRU node cache.
        int nodeSizeInt = (int)BaseSnap.Sb.NodeSize;
        ushort csumType = BaseSnap.Sb.CsumType;
        foreach (var (bytenr, node) in DirtyNodes)
        {
            byte[] raw = node.MarshalAndFreeze(nodeSizeInt, csumType);
            ActiveChunks.WriteLogical(Fs.Devices, bytenr, raw);
            Fs.NodeCache.Put(bytenr, node, 1);
        }

        // 4. Mandatory COW pre-superblock durability barrier across ALL member devices.
        // Never publish superblock roots before all referenced data extents and tree blocks are durable.
        Fs.Devices.SyncAll();

        // 5. Prepare and write updated superblock mirrors for EVERY member device (each with its own DevItem!).
        var newSb = BaseSnap.Sb.Clone();
        newSb.Generation = Gen;
        newSb.BytesUsed = Alloc.TotalUsedBytes();
        newSb.IncompatFlags |= ExtraIncompatFlags;
        newSb.CompatRoFlags |= ExtraCompatRoFlags;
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
        if (ChunkTreeDirty)
            newSb.SysChunkArraySize = ActiveChunks.RebuildSysChunkArray(newSb.SysChunkArray);
        if (!hasFst)
            newSb.CacheGeneration = 0;

        UpdateSuperRoots(newSb);

        SuperblockPublishStarted = true;
        foreach (var member in Fs.Devices.Members)
        {
            var devSb = newSb.Clone();
            if (_devItems.TryGetValue(member.DevId, out var di))
                devSb.DevItem = di.Clone();
            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
            {
                if (sbOff + BtrfsConstants.SuperblockSize > member.Device.Size)
                    continue;
                byte[] rawSb = devSb.Marshal((ulong)sbOff);
                member.Device.WriteAt(rawSb, sbOff);
            }
        }

        // 6. Mandatory post-superblock durability barrier across ALL member devices before releasing pinned ranges or discarding!
        Fs.Devices.SyncAll();

        // 6b. Enqueue freed data ranges for safe post-commit discard ONLY once no older reader holds a snapshot lease.
        if (Fs.Options.DiscardOnFree && FreedDataForDiscard.Count > 0)
        {
            Fs.EnqueueDeferredDiscards(Gen, ActiveChunks, FreedDataForDiscard);
            FreedDataForDiscard.Clear();
        }

        // 7. Build next immutable FsSnapshot incrementally (ZERO ROOT_TREE rescan!).
        newSb.Bytenr = BtrfsConstants.SuperblockOffset0;
        if (_devItems.TryGetValue(newSb.DevItem.DevId, out var primaryDi))
            newSb.DevItem = primaryDi.Clone();
        var nextSubvols = BaseSnap.Subvols;
        bool clonedSubvols = false;
        var nextExtraRoots = BaseSnap.ExtraRoots;
        bool clonedExtraRoots = false;

        RootItem nextExtent = BaseSnap.ExtentRoot;
        RootItem nextDev = BaseSnap.DevRoot;
        RootItem nextCsum = BaseSnap.CsumRoot;
        RootItem nextFst = BaseSnap.FreeSpaceRoot;
        RootItem nextBgt = BaseSnap.BlockGroupRoot;
        RootItem nextUuid = BaseSnap.UuidRoot;
        bool nextHasUuid = BaseSnap.HasUuidTree;
        RootItem nextQuota = BaseSnap.QuotaRoot;
        bool nextHasQuota = BaseSnap.HasQuotaTree;
        RootItem nextRst = BaseSnap.RaidStripeRoot;
        bool nextHasRst = BaseSnap.HasRaidStripeTree;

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
                case BtrfsConstants.QuotaTreeObjectId: nextQuota = ri; nextHasQuota = true; break;
                case BtrfsConstants.RaidStripeTreeObjectId: nextRst = ri; nextHasRst = true; break;
                default:
                    if (BaseSnap.ExtraRoots.ContainsKey(owner))
                    {
                        if (!clonedExtraRoots)
                        {
                            nextExtraRoots = new Dictionary<ulong, RootItem>(BaseSnap.ExtraRoots);
                            clonedExtraRoots = true;
                        }
                        nextExtraRoots[owner] = ri;
                    }
                    else
                    {
                        if (!clonedSubvols)
                        {
                            nextSubvols = new Dictionary<ulong, RootItem>(BaseSnap.Subvols);
                            clonedSubvols = true;
                        }
                        nextSubvols[owner] = ri;
                    }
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

        var nextDevItems = new Dictionary<ulong, DevItem>(_devItems.Count);
        foreach (var (id, di) in _devItems)
            nextDevItems[id] = di.Clone();

        ulong minReaderGen = Fs.MinActiveReaderGeneration();
        Alloc.OnCommitSucceeded(minReaderGen);
        Fs.FlushEligibleDiscardsLocked(minReaderGen);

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
            QuotaRoot = nextQuota,
            HasQuotaTree = nextHasQuota,
            HasSimpleQuota = nextHasQuota && (newSb.IncompatFlags & BtrfsConstants.IncompatSimpleQuota) != 0,
            RaidStripeRoot = nextRst,
            HasRaidStripeTree = nextHasRst,
            ExtraRoots = nextExtraRoots,
            DevItems = nextDevItems,
            Subvols = nextSubvols,
            SubvolLinks = nextSubvolLinks,
            DefaultSubvol = UpdatedDefaultSubvol ?? BaseSnap.DefaultSubvol,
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
        bool squota = HasActiveSimpleQuota;
        ulong squotaEnableGen = squota ? GetSimpleQuotaEnableGen() : 0;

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
                    if (squota && IsSubvolId(r.Owner))
                        RecordQuotaDelta(r.Owner, (long)nodeSize);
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
                        Alloc.FreeRange(r.Bytenr, nodeSize, pin: r.OrigGen < Gen, freedAtGen: Gen);
                        if (squota && ei.Generation >= squotaEnableGen)
                        {
                            ulong treeOwner = DirtyNodes.TryGetValue(r.Bytenr, out var dn)
                                ? dn.Header.Owner
                                : (r.Kind == DelayedRefKind.TreeFree ? r.Owner : 0UL);
                            if (treeOwner == 0)
                            {
                                try { treeOwner = Fs.ReadNodeSnap(BaseSnap, r.Bytenr).Header.Owner; } catch { }
                            }
                            if (IsSubvolId(treeOwner))
                                RecordQuotaDelta(treeOwner, -(long)nodeSize);
                        }
                    }
                    break;
                }

                case DelayedRefKind.DataAlloc:
                {
                    var key = new DiskKey(r.Bytenr, BtrfsConstants.ExtentItemKey, r.Length);
                    if (!extTree.TryGet(key, out var item))
                    {
                        var inlineRefs = new List<ExtentInlineRef>(2);
                        if (squota && IsSubvolId(r.Owner))
                        {
                            inlineRefs.Add(new ExtentInlineRef
                            {
                                Type = BtrfsConstants.ExtentOwnerRefKey,
                                Offset = r.Owner,
                            });
                            RecordQuotaDelta(r.Owner, (long)r.Length);
                        }
                        inlineRefs.Add(new ExtentInlineRef
                        {
                            Type = BtrfsConstants.ExtentDataRefKey,
                            DataRoot = r.Owner,
                            DataObjectId = r.DataObjId,
                            DataOffset = r.DataOffset,
                            DataCount = 1,
                        });
                        var ei = new ExtentItem
                        {
                            Bytenr = r.Bytenr,
                            Length = r.Length,
                            IsSkinny = false,
                            Refs = 1,
                            Generation = Gen,
                            Flags = BtrfsConstants.ExtentFlagData,
                            InlineRefs = inlineRefs,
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
                        Alloc.FreeRange(r.Bytenr, r.Length, pin: ei.Generation < Gen, freedAtGen: Gen);
                        CsumRemoves.Add(new ByteInterval(r.Bytenr, r.Bytenr + r.Length));
                        if (BaseSnap.HasRaidStripeTree)
                            RstRemoves.Add(new ByteInterval(r.Bytenr, r.Bytenr + r.Length));
                        if (Fs.Options.DiscardOnFree)
                            FreedDataForDiscard.Add((r.Bytenr, r.Length));
                        if (squota && ei.Generation >= squotaEnableGen)
                        {
                            ulong ownerRoot = FindExtentOwnerRef(ei);
                            if (ownerRoot != 0)
                                RecordQuotaDelta(ownerRoot, -(long)r.Length);
                        }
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
                        Alloc.FreeRange(r.Bytenr, r.Length, pin: ei.Generation < Gen, freedAtGen: Gen);
                        CsumRemoves.Add(new ByteInterval(r.Bytenr, r.Bytenr + r.Length));
                        if (BaseSnap.HasRaidStripeTree)
                            RstRemoves.Add(new ByteInterval(r.Bytenr, r.Bytenr + r.Length));
                        if (Fs.Options.DiscardOnFree)
                            FreedDataForDiscard.Add((r.Bytenr, r.Length));
                        if (squota && ei.Generation >= squotaEnableGen)
                        {
                            ulong ownerRoot = FindExtentOwnerRef(ei);
                            if (ownerRoot != 0)
                                RecordQuotaDelta(ownerRoot, -(long)r.Length);
                        }
                    }
                    break;
                }
            }
        }
    }

    private static ulong FindExtentOwnerRef(ExtentItem ei)
    {
        foreach (var ir in ei.InlineRefs)
        {
            if (ir.Type == BtrfsConstants.ExtentOwnerRefKey)
                return ir.Offset;
        }
        return 0;
    }

    private ulong GetSimpleQuotaEnableGen()
    {
        if (!BaseSnap.HasQuotaTree && !_updatedRoots.ContainsKey(BtrfsConstants.QuotaTreeObjectId))
            return 0;
        var qt = Tree(BtrfsConstants.QuotaTreeObjectId);
        if (qt.TryGet(new DiskKey(0, BtrfsConstants.QgroupStatusKey, 0), out var item))
            return QgroupStatusItem.Parse(item.Span).EnableGen;
        return 0;
    }

    private void ApplySimpleQuotaDeltas(Dictionary<ulong, long> deltas)
    {
        var qt = Tree(BtrfsConstants.QuotaTreeObjectId);
        var statusKey = new DiskKey(0, BtrfsConstants.QgroupStatusKey, 0);
        if (qt.TryGet(statusKey, out var stItem))
        {
            var st = QgroupStatusItem.Parse(stItem.Span);
            st.Generation = Gen;
            qt.Put(statusKey, st.Marshal());
        }

        foreach (var (subvolId, delta) in deltas)
        {
            if (delta == 0) continue;
            var infoKey = new DiskKey(0, BtrfsConstants.QgroupInfoKey, subvolId);
            var info = qt.TryGet(infoKey, out var infoItem)
                ? QgroupInfoItem.Parse(infoItem.Span)
                : new QgroupInfoItem();

            long nextRfer = (long)info.Referenced + delta;
            long nextExcl = (long)info.Exclusive + delta;
            if (nextRfer < 0) nextRfer = 0;
            if (nextExcl < 0) nextExcl = 0;

            if (!SkipQuotaEnforcement && delta > 0)
            {
                var limitKey = new DiskKey(0, BtrfsConstants.QgroupLimitKey, subvolId);
                if (qt.TryGet(limitKey, out var limItem))
                {
                    var lim = QgroupLimitItem.Parse(limItem.Span);
                    if ((lim.Flags & BtrfsConstants.QgroupLimitMaxRfer) != 0 && lim.MaxReferenced > 0 && (ulong)nextRfer > lim.MaxReferenced)
                        throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: quota exceeded for qgroup 0/{subvolId} (referenced {nextRfer} > max_rfer {lim.MaxReferenced})");
                    if ((lim.Flags & BtrfsConstants.QgroupLimitMaxExcl) != 0 && lim.MaxExclusive > 0 && (ulong)nextExcl > lim.MaxExclusive)
                        throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: quota exceeded for qgroup 0/{subvolId} (exclusive {nextExcl} > max_excl {lim.MaxExclusive})");
                }
            }

            info.Generation = Gen;
            info.Referenced = (ulong)nextRfer;
            info.Exclusive = (ulong)nextExcl;
            qt.Put(infoKey, info.Marshal());
        }
    }

    private void FlushRstWrites()
    {
        if (!BaseSnap.HasRaidStripeTree || RstWrites.Count == 0)
        {
            RstWrites.Clear();
            return;
        }
        var rstTree = Tree(BtrfsConstants.RaidStripeTreeObjectId);
        foreach (var w in RstWrites)
            rstTree.Put(new DiskKey(w.Logical, BtrfsConstants.RaidStripeKey, w.Length), w.Raw);
        RstWrites.Clear();
    }

    private void ApplyRstRemoves(ByteInterval[] rems)
    {
        if (!BaseSnap.HasRaidStripeTree || rems.Length == 0)
            return;
        var rstTree = Tree(BtrfsConstants.RaidStripeTreeObjectId);
        foreach (var rem in rems)
        {
            var toDel = new List<DiskKey>();
            if (rstTree.TrySearchLower(new DiskKey(rem.Start, BtrfsConstants.RaidStripeKey, ulong.MaxValue), out var prev) &&
                prev.Key.Type == BtrfsConstants.RaidStripeKey &&
                prev.Key.ObjectId + prev.Key.Offset > rem.Start)
            {
                toDel.Add(prev.Key);
            }
            if (rem.End > rem.Start)
            {
                rstTree.ScanRange(
                    new DiskKey(rem.Start, BtrfsConstants.RaidStripeKey, 0),
                    new DiskKey(rem.End - 1, BtrfsConstants.RaidStripeKey, ulong.MaxValue),
                    item =>
                    {
                        if (item.Key.Type == BtrfsConstants.RaidStripeKey)
                            toDel.Add(item.Key);
                        return true;
                    });
            }
            foreach (var k in toDel)
                rstTree.Delete(k);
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
        // Clamp to nodeSize - header - item - margin so 4 KiB mixed-bg nodes never overflow MaxLeafPayload!
        int maxItemBytes = Math.Min(4096, Math.Max(csumSz, (int)BaseSnap.Sb.NodeSize - BtrfsConstants.HeaderSize - BtrfsConstants.ItemSize - 128));
        int maxSectorsPerItem = Math.Max(1, maxItemBytes / csumSz);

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
