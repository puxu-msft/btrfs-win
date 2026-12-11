using System.Buffers;
using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using BtrfsWin.Core.BlockDev;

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
internal readonly record struct PendingDataWrite(ulong Logical, byte[] Buffer, int Offset, int Length, bool ReturnToPool);

/// <summary>
/// Tracks whether Phase-3 deferred data writes referenced by an <see cref="FsSnapshot"/> (and any subsequent
/// <c>with</c>-derived staged snapshots) reached the OS page cache or failed prior to disk persistence.
/// Prevents readers of a failed or indeterminate snapshot from ever falling back to unwritten disk bytes
/// after <see cref="InFlightDataState"/> is retired.
/// </summary>
internal sealed class CommitDataFence
{
    private int _state; // 0 = pending, 1 = flushed, 2 = failed
    private Exception? _error;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void MarkFlushed() => Volatile.Write(ref _state, 1);

    public void MarkFailed(Exception ex)
    {
        Volatile.Write(ref _error, ex);
        Interlocked.CompareExchange(ref _state, 2, 0);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void ThrowIfFailed()
    {
        if (Volatile.Read(ref _state) == 2)
            ThrowFailedSlow();
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private void ThrowFailedSlow()
    {
        var err = Volatile.Read(ref _error);
        throw new BtrfsException(
            BtrfsErrorKind.Internal,
            $"btrfs: cannot read uncommitted snapshot after Phase-3 data write failure: {err?.Message}",
            err);
    }
}

internal sealed class InFlightDataState(ulong generation, PendingDataWrite[] entries)
{
    public readonly ulong Generation = generation;
    public readonly PendingDataWrite[] Entries = entries;
    private int _refCount = 1; // 1 held by the committing thread until RetireAndWaitForReaders()
    private int _retired;
    private readonly object _waitLock = new();

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public bool TryAcquire()
    {
        while (true)
        {
            int c = Volatile.Read(ref _refCount);
            if (c <= 0)
                return false;
            if (Interlocked.CompareExchange(ref _refCount, c + 1, c) == c)
                return true;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void Release()
    {
        if (Interlocked.Decrement(ref _refCount) == 0)
            SignalZeroSlow();
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private void SignalZeroSlow()
    {
        lock (_waitLock)
            Monitor.PulseAll(_waitLock);
    }

    /// <summary>
    /// Idempotently releases the committing thread's reference and waits for any active lock-free
    /// readers copying from <see cref="Entries"/> to finish before returning pooled buffers.
    /// Readers never acquire any filesystem lock while holding a ref, so waiting cannot deadlock.
    /// </summary>
    public void RetireAndWaitForReaders()
    {
        if (Interlocked.Exchange(ref _retired, 1) != 0)
            return;
        if (Interlocked.Decrement(ref _refCount) == 0)
            return;
        lock (_waitLock)
        {
            while (Volatile.Read(ref _refCount) > 0)
                Monitor.Wait(_waitLock);
        }
    }

    /// <summary>
    /// Attempts to satisfy a read of <c>[logical, logical + dst.Length)</c> entirely from uncommitted
    /// in-flight Phase-3 data buffers. Returns true when every requested byte was covered and copied.
    /// </summary>
    public bool TryReadFull(ulong logical, Span<byte> dst)
    {
        if (dst.Length == 0 || Entries.Length == 0)
            return false;

        ulong reqEnd = logical + (ulong)dst.Length;
        // Entries are sorted by Logical ascending and non-overlapping.
        int lo = 0, hi = Entries.Length;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            ref readonly var e = ref Entries[mid];
            if (e.Logical + (ulong)e.Length <= logical)
                lo = mid + 1;
            else
                hi = mid;
        }
        if (lo >= Entries.Length || Entries[lo].Logical > logical)
            return false;

        // First verify full contiguous coverage before copying into dst.
        ulong cursor = logical;
        int idx = lo;
        while (cursor < reqEnd && idx < Entries.Length)
        {
            ref readonly var e = ref Entries[idx];
            if (e.Logical > cursor)
                return false;
            ulong eEnd = e.Logical + (ulong)e.Length;
            if (eEnd > cursor)
                cursor = Math.Min(eEnd, reqEnd);
            idx++;
        }
        if (cursor < reqEnd)
            return false;

        cursor = logical;
        idx = lo;
        while (cursor < reqEnd)
        {
            ref readonly var e = ref Entries[idx++];
            ulong eEnd = e.Logical + (ulong)e.Length;
            ulong takeEnd = Math.Min(eEnd, reqEnd);
            int copyLen = (int)(takeEnd - cursor);
            int srcOff = e.Offset + (int)(cursor - e.Logical);
            int dstOff = (int)(cursor - logical);
            e.Buffer.AsSpan(srcOff, copyLen).CopyTo(dst.Slice(dstOff, copyLen));
            cursor = takeEnd;
        }
        return true;
    }

    /// <summary>
    /// Returns true if <c>[logical, logical + length)</c> has any overlap with <see cref="Entries"/>.
    /// </summary>
    public bool Intersects(ulong logical, ulong length)
    {
        if (length == 0 || Entries.Length == 0)
            return false;
        ulong reqEnd = logical + length;
        int lo = 0, hi = Entries.Length;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            ref readonly var e = ref Entries[mid];
            if (e.Logical + (ulong)e.Length <= logical)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo < Entries.Length && Entries[lo].Logical < reqEnd;
    }
}

internal sealed class TxSavepoint
{
    public required ChunkMap ActiveChunks { get; init; }
    public required Dictionary<ulong, TreeNode> DirtyNodes { get; init; }
    public required Dictionary<ulong, (ulong Root, byte Level, ulong BytesUsed, ulong LastSnap, bool Dirty)> TreeStates { get; init; }
    public required DelayedRef[] DelayedRefsSnapshot { get; init; }
    public required CsumWrite[] CsumWritesSnapshot { get; init; }
    public required ByteInterval[] CsumRemovesSnapshot { get; init; }
    public required RstWrite[] RstWritesSnapshot { get; init; }
    public required ByteInterval[] RstRemovesSnapshot { get; init; }
    public required (ulong Logical, ulong Length)[] FreedDiscardSnapshot { get; init; }
    public required int PendingDataIoCount { get; init; }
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
    public HashSet<ulong> LastOpFreedNodes { get; } = [];
    public Dictionary<ulong, CowTree> Trees { get; } = [];
    public List<DelayedRef> DelayedRefs { get; } = [];
    public List<CsumWrite> CsumWrites { get; } = [];
    public List<ByteInterval> CsumRemoves { get; } = [];
    public List<RstWrite> RstWrites { get; } = [];
    public List<ByteInterval> RstRemoves { get; } = [];
    public List<(ulong Logical, ulong Length)> FreedDataForDiscard { get; } = [];
    public List<PendingDataWrite> PendingDataIo { get; } = [];
    public bool DeferDataWrites { get; set; }
    public bool ChunkTreeDirty { get; set; }
    public ulong ExtraIncompatFlags { get; set; }
    public ulong ExtraCompatRoFlags { get; set; }
    public ulong? UpdatedDefaultSubvol { get; set; }
    public bool ClearLogRoot { get; set; }
    public bool UuidTreeDirty { get; set; }
    public bool SkipQuotaEnforcement { get; set; }
    /// <summary>
    /// Set during later iterations of Commit() convergence to pause opportunistic non-empty leaf merges
    /// (TryMergeSiblings) and mathematically prevent merge&lt;-&gt;split oscillations across EXTENT_TREE and FREE_SPACE_TREE.
    /// Empty leaves are still freed normally.
    /// </summary>
    public bool SuppressNonEmptyLeafMerge { get; set; }
    internal readonly record struct CommitTimingStats(
        int Iterations,
        int DirtyNodes,
        long DelayedRefs,
        long TotalTicks,
        long ConvergeTicks,
        long TreeWriteTicks,
        long PreSbSyncTicks,
        long SbWriteTicks,
        long PostSbSyncTicks);

    internal int LastCommitIterations { get; private set; }
    internal CommitTimingStats LastCommitStats { get; private set; }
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

    // Balance & offline lifecycle policy knobs (null during normal operations).
    public HashSet<ulong>? ExcludedBgs { get; set; }
    public ulong? PreferredDataProfile { get; set; }
    public ulong? PreferredMetadataProfile { get; set; }
    public ulong? PreferredSystemProfile { get; set; }
    public HashSet<ulong>? RelocateTreeExcludedBgs { get; set; }
    public HashSet<ulong>? ExcludedDevIds { get; set; }
    public Dictionary<ulong, ulong>? DevMaxTotalBytes { get; set; }
    public ulong? OverrideNumDevices { get; set; }
    public ulong? OverrideTotalBytes { get; set; }
    public ulong PriorityFirstSbDevId { get; set; }
    public bool ForceCommit { get; set; }

    public void SetDevItem(DevItem di)
    {
        CaptureChunkAndDevUndoIfNeeded();
        _devItems[di.DevId] = di.Clone();
        var buf = new byte[BtrfsConstants.DevItemSize];
        di.WriteTo(buf);
        Tree(BtrfsConstants.ChunkTreeObjectId).Put(
            new DiskKey(BtrfsConstants.DevItemsObjectId, BtrfsConstants.DevItemKey, di.DevId),
            buf);
        ChunkTreeDirty = true;
    }

    public void RemoveDevItem(ulong devId)
    {
        CaptureChunkAndDevUndoIfNeeded();
        _devItems.Remove(devId);
        Tree(BtrfsConstants.ChunkTreeObjectId).Delete(
            new DiskKey(BtrfsConstants.DevItemsObjectId, BtrfsConstants.DevItemKey, devId));
        ChunkTreeDirty = true;
    }

    private readonly Dictionary<ulong, DevItem> _devItems;
    private readonly Dictionary<ulong, RootItem> _updatedRoots = [];
    private readonly HashSet<ulong> _removedSubvols = [];
    private readonly List<(BtrfsFileSystem.SubvolLinkKey Key, ulong SubvolId)> _addedSubvolLinks = [];
    private readonly List<BtrfsFileSystem.SubvolLinkKey> _removedSubvolLinks = [];

    // Lightweight O(touched) per-operation undo state for RunMetadataTx (avoids O(K^2) full DirtyNodes/Alloc clones).
    private bool _opUndoActive;
    private readonly List<(ulong Owner, ulong Root, byte Level, ulong BytesUsed, ulong LastSnap, bool Dirty)> _opUndoTreeStates = [];
    private int _opUndoDelayedRefsCount;
    private int _opUndoCsumWritesCount;
    private int _opUndoCsumRemovesCount;
    private int _opUndoRstWritesCount;
    private int _opUndoRstRemovesCount;
    private int _opUndoFreedDiscardCount;
    private int _opUndoPendingDataIoCount;
    private int _opUndoAddedSubvolLinksCount;
    private int _opUndoRemovedSubvolLinksCount;
    private bool _opUndoChunkTreeDirty;
    private ulong _opUndoExtraIncompatFlags;
    private ulong _opUndoExtraCompatRoFlags;
    private ulong? _opUndoUpdatedDefaultSubvol;
    private bool _opUndoClearLogRoot;
    private bool _opUndoUuidTreeDirty;
    private Dictionary<ulong, long>? _opUndoQuotaDeltas;
    private Dictionary<ulong, RootItem>? _opUndoUpdatedRoots;
    private HashSet<ulong>? _opUndoRemovedSubvols;
    private ChunkMap? _opUndoActiveChunksSaved;
    private Dictionary<ulong, DevItem>? _opUndoDevItemsSaved;

    public void BeginOpUndo()
    {
        LastOpTouchedNodes.Clear();
        LastOpFreedNodes.Clear();
        _opUndoActive = true;
        _opUndoTreeStates.Clear();
        foreach (var (owner, ct) in Trees)
            _opUndoTreeStates.Add((owner, ct.Root, ct.Level, ct.BytesUsed, ct.RootLastSnapshot, ct.Dirty));

        _opUndoDelayedRefsCount = DelayedRefs.Count;
        _opUndoCsumWritesCount = CsumWrites.Count;
        _opUndoCsumRemovesCount = CsumRemoves.Count;
        _opUndoRstWritesCount = RstWrites.Count;
        _opUndoRstRemovesCount = RstRemoves.Count;
        _opUndoFreedDiscardCount = FreedDataForDiscard.Count;
        _opUndoPendingDataIoCount = PendingDataIo.Count;
        _opUndoAddedSubvolLinksCount = _addedSubvolLinks.Count;
        _opUndoRemovedSubvolLinksCount = _removedSubvolLinks.Count;
        _opUndoChunkTreeDirty = ChunkTreeDirty;
        _opUndoExtraIncompatFlags = ExtraIncompatFlags;
        _opUndoExtraCompatRoFlags = ExtraCompatRoFlags;
        _opUndoUpdatedDefaultSubvol = UpdatedDefaultSubvol;
        _opUndoClearLogRoot = ClearLogRoot;
        _opUndoUuidTreeDirty = UuidTreeDirty;
        _opUndoQuotaDeltas = QuotaDeltas is not null ? new Dictionary<ulong, long>(QuotaDeltas) : null;
        _opUndoUpdatedRoots = _updatedRoots.Count > 0 ? new Dictionary<ulong, RootItem>(_updatedRoots) : null;
        _opUndoRemovedSubvols = _removedSubvols.Count > 0 ? [.. _removedSubvols] : null;
        _opUndoActiveChunksSaved = null;
        _opUndoDevItemsSaved = null;
        Alloc.BeginOpUndo();
    }

    public void CommitOpUndo()
    {
        _opUndoActive = false;
        _opUndoTreeStates.Clear();
        _opUndoQuotaDeltas = null;
        _opUndoUpdatedRoots = null;
        _opUndoRemovedSubvols = null;
        _opUndoActiveChunksSaved = null;
        _opUndoDevItemsSaved = null;
        Alloc.CommitOpUndo();
    }

    public void RollbackOpUndo(StagedNodeMap? prevPublished)
    {
        if (!_opUndoActive)
            return;
        _opUndoActive = false;

        foreach (ulong b in LastOpTouchedNodes)
        {
            if (prevPublished is not null && prevPublished.TryGetValue(b, out var prevClone))
                DirtyNodes[b] = prevClone.Clone();
            else
                DirtyNodes.Remove(b);
        }
        foreach (ulong b in LastOpFreedNodes)
        {
            if (prevPublished is not null && prevPublished.TryGetValue(b, out var prevClone))
                DirtyNodes[b] = prevClone.Clone();
            else
                DirtyNodes.Remove(b);
        }
        LastOpTouchedNodes.Clear();
        LastOpFreedNodes.Clear();

        if (_opUndoTreeStates.Count == 0)
        {
            Trees.Clear();
        }
        else
        {
            if (Trees.Count != _opUndoTreeStates.Count)
            {
                var savedOwners = new HashSet<ulong>(_opUndoTreeStates.Count);
                for (int i = 0; i < _opUndoTreeStates.Count; i++)
                    savedOwners.Add(_opUndoTreeStates[i].Owner);
                foreach (ulong owner in Trees.Keys.ToArray())
                {
                    if (!savedOwners.Contains(owner))
                        Trees.Remove(owner);
                }
            }
            for (int i = 0; i < _opUndoTreeStates.Count; i++)
            {
                var st = _opUndoTreeStates[i];
                if (Trees.TryGetValue(st.Owner, out var ct))
                {
                    ct.Root = st.Root;
                    ct.Level = st.Level;
                    ct.BytesUsed = st.BytesUsed;
                    ct.RootLastSnapshot = st.LastSnap;
                    ct.Dirty = st.Dirty;
                }
                else
                {
                    Trees[st.Owner] = new CowTree(this, st.Owner, st.Root, st.Level, st.BytesUsed, st.LastSnap) { Dirty = st.Dirty };
                }
            }
        }
        _opUndoTreeStates.Clear();

        if (DelayedRefs.Count > _opUndoDelayedRefsCount)
            DelayedRefs.RemoveRange(_opUndoDelayedRefsCount, DelayedRefs.Count - _opUndoDelayedRefsCount);
        if (CsumWrites.Count > _opUndoCsumWritesCount)
            CsumWrites.RemoveRange(_opUndoCsumWritesCount, CsumWrites.Count - _opUndoCsumWritesCount);
        if (CsumRemoves.Count > _opUndoCsumRemovesCount)
            CsumRemoves.RemoveRange(_opUndoCsumRemovesCount, CsumRemoves.Count - _opUndoCsumRemovesCount);
        if (RstWrites.Count > _opUndoRstWritesCount)
            RstWrites.RemoveRange(_opUndoRstWritesCount, RstWrites.Count - _opUndoRstWritesCount);
        if (RstRemoves.Count > _opUndoRstRemovesCount)
            RstRemoves.RemoveRange(_opUndoRstRemovesCount, RstRemoves.Count - _opUndoRstRemovesCount);
        if (FreedDataForDiscard.Count > _opUndoFreedDiscardCount)
            FreedDataForDiscard.RemoveRange(_opUndoFreedDiscardCount, FreedDataForDiscard.Count - _opUndoFreedDiscardCount);
        DiscardPendingDataIoFrom(_opUndoPendingDataIoCount);

        ChunkTreeDirty = _opUndoChunkTreeDirty;
        ExtraIncompatFlags = _opUndoExtraIncompatFlags;
        ExtraCompatRoFlags = _opUndoExtraCompatRoFlags;
        UpdatedDefaultSubvol = _opUndoUpdatedDefaultSubvol;
        ClearLogRoot = _opUndoClearLogRoot;
        UuidTreeDirty = _opUndoUuidTreeDirty;
        QuotaDeltas = _opUndoQuotaDeltas;
        _opUndoQuotaDeltas = null;

        _updatedRoots.Clear();
        if (_opUndoUpdatedRoots is not null)
        {
            foreach (var (id, ri) in _opUndoUpdatedRoots)
                _updatedRoots[id] = ri;
            _opUndoUpdatedRoots = null;
        }
        _removedSubvols.Clear();
        if (_opUndoRemovedSubvols is not null)
        {
            foreach (ulong id in _opUndoRemovedSubvols)
                _removedSubvols.Add(id);
            _opUndoRemovedSubvols = null;
        }
        if (_addedSubvolLinks.Count > _opUndoAddedSubvolLinksCount)
            _addedSubvolLinks.RemoveRange(_opUndoAddedSubvolLinksCount, _addedSubvolLinks.Count - _opUndoAddedSubvolLinksCount);
        if (_removedSubvolLinks.Count > _opUndoRemovedSubvolLinksCount)
            _removedSubvolLinks.RemoveRange(_opUndoRemovedSubvolLinksCount, _removedSubvolLinks.Count - _opUndoRemovedSubvolLinksCount);

        if (_opUndoActiveChunksSaved is not null)
        {
            ActiveChunks = _opUndoActiveChunksSaved;
            _opUndoActiveChunksSaved = null;
        }
        if (_opUndoDevItemsSaved is not null)
        {
            _devItems.Clear();
            foreach (var (id, di) in _opUndoDevItemsSaved)
                _devItems[id] = di;
            _opUndoDevItemsSaved = null;
        }

        Alloc.RollbackOpUndo();
    }

    private void CaptureChunkAndDevUndoIfNeeded()
    {
        if (!_opUndoActive)
            return;
        if (_opUndoActiveChunksSaved is null)
            _opUndoActiveChunksSaved = ReferenceEquals(ActiveChunks, BaseSnap.ChunksMap) ? ActiveChunks : ActiveChunks.Clone();
        if (_opUndoDevItemsSaved is null)
        {
            var devCopy = new Dictionary<ulong, DevItem>(_devItems.Count);
            foreach (var (id, di) in _devItems)
                devCopy[id] = di.Clone();
            _opUndoDevItemsSaved = devCopy;
        }
    }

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
            DelayedRefsSnapshot = DelayedRefs.Count > 0 ? DelayedRefs.ToArray() : [],
            CsumWritesSnapshot = CsumWrites.Count > 0 ? CsumWrites.ToArray() : [],
            CsumRemovesSnapshot = CsumRemoves.Count > 0 ? CsumRemoves.ToArray() : [],
            RstWritesSnapshot = RstWrites.Count > 0 ? RstWrites.ToArray() : [],
            RstRemovesSnapshot = RstRemoves.Count > 0 ? RstRemoves.ToArray() : [],
            FreedDiscardSnapshot = FreedDataForDiscard.Count > 0 ? FreedDataForDiscard.ToArray() : [],
            PendingDataIoCount = PendingDataIo.Count,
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
        LastOpFreedNodes.Clear();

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

        DelayedRefs.Clear();
        if (sp.DelayedRefsSnapshot.Length > 0)
            DelayedRefs.AddRange(sp.DelayedRefsSnapshot);
        CsumWrites.Clear();
        if (sp.CsumWritesSnapshot.Length > 0)
            CsumWrites.AddRange(sp.CsumWritesSnapshot);
        CsumRemoves.Clear();
        if (sp.CsumRemovesSnapshot.Length > 0)
            CsumRemoves.AddRange(sp.CsumRemovesSnapshot);
        RstWrites.Clear();
        if (sp.RstWritesSnapshot.Length > 0)
            RstWrites.AddRange(sp.RstWritesSnapshot);
        RstRemoves.Clear();
        if (sp.RstRemovesSnapshot.Length > 0)
            RstRemoves.AddRange(sp.RstRemovesSnapshot);
        FreedDataForDiscard.Clear();
        if (sp.FreedDiscardSnapshot.Length > 0)
            FreedDataForDiscard.AddRange(sp.FreedDiscardSnapshot);
        DiscardPendingDataIoFrom(sp.PendingDataIoCount);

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

    public void EnsureTreeChunkHeadroom(ulong owner)
    {
        ulong need = 8UL * BaseSnap.Sb.NodeSize;
        if (owner == BtrfsConstants.ChunkTreeObjectId)
        {
            if (!Alloc.HasSpaceFor(BtrfsConstants.BlockGroupSystem, need, ExcludedBgs, PreferredSystemProfile))
                AllocateNewChunk(BtrfsConstants.BlockGroupSystem, PreferredSystemProfile);
        }
        else
        {
            if (!Alloc.HasSpaceFor(BtrfsConstants.BlockGroupMetadata, need, ExcludedBgs, PreferredMetadataProfile))
                AllocateNewChunk(BtrfsConstants.BlockGroupMetadata, PreferredMetadataProfile);
        }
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

    internal ulong AllocDataRange(ulong length)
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

    internal void WriteDataLogicalWithMetrics(ulong logical, ReadOnlySpan<byte> data, ChunkMap? chunks = null)
    {
        long t0 = Stopwatch.GetTimestamp();
        if (Fs.IsZoned)
            BtrfsZoned.WriteLogical(Fs, chunks ?? ActiveChunks, logical, data);
        else
            (chunks ?? ActiveChunks).WriteLogical(Fs.Devices, logical, data, Fs.Metrics);
        long dt = Stopwatch.GetTimestamp() - t0;
        Interlocked.Add(ref Fs.Metrics.DataWriteTicks, dt);
        Interlocked.Increment(ref Fs.Metrics.DataWriteCalls);
        Interlocked.Add(ref Fs.Metrics.DataWriteBytes, data.Length);
    }

    internal void EnqueueOrWriteData(ulong logical, byte[] buffer, int offset, int length, bool bufferLivesUntilPhase3)
    {
        if (!DeferDataWrites)
        {
            WriteDataLogicalWithMetrics(logical, buffer.AsSpan(offset, length));
            return;
        }
        if (bufferLivesUntilPhase3)
        {
            PendingDataIo.Add(new PendingDataWrite(logical, buffer, offset, length, ReturnToPool: false));
            return;
        }
        byte[] owned = ArrayPool<byte>.Shared.Rent(length);
        Buffer.BlockCopy(buffer, offset, owned, 0, length);
        PendingDataIo.Add(new PendingDataWrite(logical, owned, 0, length, ReturnToPool: true));
    }

    internal void EnqueueOrWriteOwnedPooledData(ulong logical, byte[] rentedBuffer, int length)
    {
        if (!DeferDataWrites)
        {
            try
            {
                WriteDataLogicalWithMetrics(logical, rentedBuffer.AsSpan(0, length));
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(rentedBuffer);
            }
            return;
        }
        PendingDataIo.Add(new PendingDataWrite(logical, rentedBuffer, 0, length, ReturnToPool: true));
    }

    internal void EnqueueOrWriteSpan(ulong logical, ReadOnlySpan<byte> data)
    {
        if (!DeferDataWrites)
        {
            WriteDataLogicalWithMetrics(logical, data);
            return;
        }
        byte[] owned = ArrayPool<byte>.Shared.Rent(data.Length);
        data.CopyTo(owned);
        PendingDataIo.Add(new PendingDataWrite(logical, owned, 0, data.Length, ReturnToPool: true));
    }

    internal bool TryReadPendingData(ulong logical, Span<byte> dst)
    {
        if (PendingDataIo.Count == 0 || dst.Length == 0)
            return false;

        ulong reqEnd = logical + (ulong)dst.Length;
        // Fast single-entry reverse scan (handles same-tx PromoteInlineToRegularTx & single-extent RMW).
        for (int i = PendingDataIo.Count - 1; i >= 0; i--)
        {
            var e = PendingDataIo[i];
            ulong eEnd = e.Logical + (ulong)e.Length;
            if (e.Logical <= logical && eEnd >= reqEnd)
            {
                e.Buffer.AsSpan(e.Offset + (int)(logical - e.Logical), dst.Length).CopyTo(dst);
                return true;
            }
        }

        // Multi-segment fallback: walk matching segments to see if [logical, reqEnd) is fully covered.
        ulong cursor = logical;
        while (cursor < reqEnd)
        {
            bool advanced = false;
            for (int i = PendingDataIo.Count - 1; i >= 0; i--)
            {
                var e = PendingDataIo[i];
                ulong eEnd = e.Logical + (ulong)e.Length;
                if (e.Logical <= cursor && eEnd > cursor)
                {
                    ulong takeEnd = Math.Min(eEnd, reqEnd);
                    int copyLen = (int)(takeEnd - cursor);
                    e.Buffer.AsSpan(e.Offset + (int)(cursor - e.Logical), copyLen).CopyTo(dst.Slice((int)(cursor - logical), copyLen));
                    cursor = takeEnd;
                    advanced = true;
                    break;
                }
            }
            if (!advanced)
                return false;
        }
        return true;
    }

    internal void DiscardPendingDataIoFrom(int keepCount)
    {
        if (PendingDataIo.Count <= keepCount)
            return;
        for (int i = PendingDataIo.Count - 1; i >= keepCount; i--)
        {
            var e = PendingDataIo[i];
            if (e.ReturnToPool)
                ArrayPool<byte>.Shared.Return(e.Buffer);
        }
        PendingDataIo.RemoveRange(keepCount, PendingDataIo.Count - keepCount);
    }

    internal void DisposePendingDataIo() => DiscardPendingDataIoFrom(0);

    /// <summary>
    /// Allocates a new uncommitted COW data extent from a sector-aligned managed byte array using optional
    /// precomputed sector checksums (computed off-lock during writeback commit preparation).
    /// </summary>
    public ulong AllocDataExtentFromArray(
        byte[] buffer,
        int offset,
        int length,
        ulong owner,
        ulong ino,
        ulong origOffset,
        bool withCsum,
        byte[]? precomputedCsums = null,
        bool bufferLivesUntilPhase3 = false)
    {
        uint sectorSize = BaseSnap.Sb.SectorSize;
        ulong alignedLen = SpaceAllocator.AlignUp((ulong)length, sectorSize);
        if (alignedLen != (ulong)length)
            return AllocDataExtent(buffer.AsSpan(offset, length), owner, ino, origOffset, withCsum);

        ulong addr = AllocDataRange(alignedLen);
        if (withCsum)
        {
            if (precomputedCsums is not null)
                CsumWrites.Add(new CsumWrite(addr, precomputedCsums));
            else
                QueueCsumsParallel(addr, buffer, offset, length, (int)sectorSize);
        }

        EnqueueOrWriteData(addr, buffer, offset, length, bufferLivesUntilPhase3);
        QueueRstWriteIfNeeded(addr, alignedLen);
        DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataAlloc, addr, alignedLen, owner, DataObjId: ino, DataOffset: origOffset));
        return addr;
    }

    internal ulong RegisterPreparedCompressedExtent(
        ulong diskNumBytes,
        byte algo,
        byte[]? precomputedCsums,
        ulong owner,
        ulong ino,
        ulong origOffset)
    {
        ulong addr = AllocDataRange(diskNumBytes);
        if (precomputedCsums is not null)
            CsumWrites.Add(new CsumWrite(addr, precomputedCsums));
        QueueRstWriteIfNeeded(addr, diskNumBytes);
        DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataAlloc, addr, diskNumBytes, owner, DataObjId: ino, DataOffset: origOffset));
        if (algo == BtrfsConstants.CompressZstd)
            ExtraIncompatFlags |= BtrfsConstants.IncompatCompressZstd;
        else if (algo == BtrfsConstants.CompressLzo)
            ExtraIncompatFlags |= BtrfsConstants.IncompatCompressLzo;
        return addr;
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
            // Zero-copy direct write (or deferred Phase-3 write when DeferDataWrites is active).
            if (withCsum)
                QueueCsums(addr, data, (int)sectorSize);
            EnqueueOrWriteSpan(addr, data);
        }
        else
        {
            byte[]? padded = ArrayPool<byte>.Shared.Rent(lenInt);
            try
            {
                Span<byte> padSpan = padded.AsSpan(0, lenInt);
                data.CopyTo(padSpan);
                padSpan[data.Length..].Clear();
                if (withCsum)
                    QueueCsumsParallel(addr, padded, 0, lenInt, (int)sectorSize);
                if (DeferDataWrites)
                {
                    PendingDataIo.Add(new PendingDataWrite(addr, padded, 0, lenInt, ReturnToPool: true));
                    padded = null;
                }
                else
                {
                    WriteDataLogicalWithMetrics(addr, padSpan);
                }
            }
            finally
            {
                if (padded is not null)
                    ArrayPool<byte>.Shared.Return(padded);
            }
        }

        QueueRstWriteIfNeeded(addr, length);
        DelayedRefs.Add(new DelayedRef(DelayedRefKind.DataAlloc, addr, length, owner, DataObjId: ino, DataOffset: origOffset));
        return addr;
    }

    /// <summary>
    /// Zero-copy multi-segment extent allocation: allocates ONE contiguous extent up to 8 MiB on disk,
    /// computes sector checksums in parallel directly from each 1 MiB segment (when not already precomputed),
    /// and streams each 1 MiB segment directly to contiguous logical offsets without renting an 8 MiB LOH
    /// staging buffer or performing a redundant 256 MiB Buffer.BlockCopy!
    /// </summary>
    public ulong AllocMultiSegmentDataExtent(
        List<DirtySegment> segments,
        int startIdx,
        int endIdx,
        ulong totalLength,
        ulong owner,
        ulong ino,
        ulong origOffset,
        bool withCsum,
        byte[]? precomputedCsums = null,
        bool bufferLivesUntilPhase3 = false)
    {
        uint sectorSize = BaseSnap.Sb.SectorSize;
        int sectorSizeInt = (int)sectorSize;
        if (endIdx - startIdx == 1)
        {
            var only = segments[startIdx];
            return AllocDataExtentFromArray(only.Buffer, 0, only.Length, owner, ino, origOffset, withCsum, precomputedCsums, bufferLivesUntilPhase3);
        }

        ulong addr = AllocDataRange(totalLength);

        if (withCsum)
        {
            if (precomputedCsums is not null)
            {
                CsumWrites.Add(new CsumWrite(addr, precomputedCsums));
            }
            else
            {
                long cT0 = Stopwatch.GetTimestamp();
                ushort csumType = BaseSnap.Sb.CsumType;
                int csumSz = Checksums.CsumSize(csumType);
                int totalSectors = checked((int)(totalLength / sectorSize));
                byte[] csums = new byte[totalSectors * csumSz];
                Checksums.ComputeSectorCsumsSegmentsParallel(csumType, segments, startIdx, endIdx, sectorSizeInt, csums, 0);
                Interlocked.Add(ref Fs.Metrics.CsumTicks, Stopwatch.GetTimestamp() - cT0);
                Interlocked.Add(ref Fs.Metrics.CsumBytes, checked((long)totalLength));
                CsumWrites.Add(new CsumWrite(addr, csums));
            }
        }

        ulong curLogical = addr;
        for (int i = startIdx; i < endIdx; i++)
        {
            var seg = segments[i];
            EnqueueOrWriteData(curLogical, seg.Buffer, 0, seg.Length, bufferLivesUntilPhase3);
            curLogical += (ulong)seg.Length;
        }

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
            if (!Compression.IsLikelyCompressible(uncompAligned))
            {
                Interlocked.Increment(ref Fs.Metrics.CompressHeuristicSkips);
            }
            else
            {
                byte[]? compBuf = ArrayPool<byte>.Shared.Rent(uncompAligned.Length);
                try
                {
                    long t0 = Stopwatch.GetTimestamp();
                    bool ok = Compression.TryCompressExtent(algo, uncompAligned, (int)sectorSize, compBuf.AsSpan(0, uncompAligned.Length), out int compDiskLen);
                    Interlocked.Add(ref Fs.Metrics.CompressTicks, Stopwatch.GetTimestamp() - t0);
                    Interlocked.Increment(ref Fs.Metrics.CompressAttempts);
                    Interlocked.Add(ref Fs.Metrics.CompressInBytes, uncompAligned.Length);
                    if (ok)
                    {
                        Interlocked.Increment(ref Fs.Metrics.CompressHits);
                        Interlocked.Add(ref Fs.Metrics.CompressOutBytes, compDiskLen);
                        ulong cLen = (ulong)compDiskLen;
                        ulong addr = AllocDataRange(cLen);

                        ReadOnlySpan<byte> compSpan = compBuf.AsSpan(0, compDiskLen);
                        if (withCsum)
                            QueueCsums(addr, compSpan, (int)sectorSize);
                        if (DeferDataWrites)
                        {
                            PendingDataIo.Add(new PendingDataWrite(addr, compBuf, 0, compDiskLen, ReturnToPool: true));
                            compBuf = null;
                        }
                        else
                        {
                            WriteDataLogicalWithMetrics(addr, compSpan);
                        }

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
                    Interlocked.Increment(ref Fs.Metrics.CompressMisses);
                }
                finally
                {
                    if (compBuf is not null)
                        ArrayPool<byte>.Shared.Return(compBuf);
                }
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
        long t0 = Stopwatch.GetTimestamp();
        int csumSz = Checksums.CsumSize(BaseSnap.Sb.CsumType);
        int numSectors = alignedData.Length / sectorSize;
        var csums = new byte[numSectors * csumSz];
        Checksums.ComputeSectorCsums(BaseSnap.Sb.CsumType, alignedData, sectorSize, csums);
        Interlocked.Add(ref Fs.Metrics.CsumTicks, Stopwatch.GetTimestamp() - t0);
        Interlocked.Add(ref Fs.Metrics.CsumBytes, alignedData.Length);
        CsumWrites.Add(new CsumWrite(addr, csums));
    }

    internal void QueueCsumsParallel(ulong addr, byte[] buffer, int offset, int length, int sectorSize)
    {
        long t0 = Stopwatch.GetTimestamp();
        int csumSz = Checksums.CsumSize(BaseSnap.Sb.CsumType);
        int numSectors = length / sectorSize;
        var csums = new byte[numSectors * csumSz];
        Checksums.ComputeSectorCsumsParallel(BaseSnap.Sb.CsumType, buffer, offset, length, sectorSize, csums, 0);
        Interlocked.Add(ref Fs.Metrics.CsumTicks, Stopwatch.GetTimestamp() - t0);
        Interlocked.Add(ref Fs.Metrics.CsumBytes, length);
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

    internal readonly List<(ulong DevId, ulong Offset)> RemovedZonedStripes = [];

    public ChunkItem AllocateNewChunk(ulong kind, ulong? requestedProfile = null)
    {
        if (Fs.IsZoned)
            return AllocateNewZonedChunk(kind, requestedProfile);
        CaptureChunkAndDevUndoIfNeeded();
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
        if (Raid56.IsRaid56Profile(profile))
        {
            if (BaseSnap.HasRaidStripeTree || (BaseSnap.Sb.IncompatFlags & BtrfsConstants.IncompatRaidStripeTree) != 0)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: RAID5/6 cannot be combined with RAID_STRIPE_TREE");
            ExtraIncompatFlags |= BtrfsConstants.IncompatRaid56;
        }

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

        ulong maxDevTotal = 0;
        foreach (var di in _devItems.Values)
        {
            if (di.TotalBytes > maxDevTotal)
                maxDevTotal = di.TotalBytes;
        }
        ulong desiredStripeLen;
        if (kind == BtrfsConstants.BlockGroupSystem)
        {
            desiredStripeLen = 8 * oneMiB;
        }
        else if ((kind & BtrfsConstants.BlockGroupMetadata) != 0 && (kind & BtrfsConstants.BlockGroupData) == 0)
        {
            ulong scaled = ((maxDevTotal / 128) / oneMiB) * oneMiB;
            desiredStripeLen = Math.Clamp(scaled, 16 * oneMiB, 64 * oneMiB);
        }
        else
        {
            ulong scaled = ((maxDevTotal / 32) / oneMiB) * oneMiB;
            desiredStripeLen = Math.Clamp(scaled, 16 * oneMiB, 256 * oneMiB);
        }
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

        // Rank all present, non-excluded member devices by largest available free space.
        var candidates = new List<(ulong DevId, ulong FreeTotal, ulong GapOff, ulong GapLen, ulong EffectiveTotal)>(_devItems.Count);
        foreach (var (devId, di) in _devItems)
        {
            if (ExcludedDevIds is not null && ExcludedDevIds.Contains(devId))
                continue;
            if (!Fs.Devices.TryGetDevice(devId, out var physDev) || physDev is null)
                continue;
            ulong effTotal = Math.Min(di.TotalBytes, (ulong)physDev.Size);
            if (DevMaxTotalBytes is not null && DevMaxTotalBytes.TryGetValue(devId, out ulong maxLim) && maxLim < effTotal)
                effTotal = maxLim;
            ulong freeTotal = effTotal > di.BytesUsed ? effTotal - di.BytesUsed : 0;
            if (FindLargestPhysGap(usedByDev[devId], effTotal, desiredStripeLen, minStripeLen, out ulong gOff, out ulong gLen))
                candidates.Add((devId, freeTotal, gOff, gLen, effTotal));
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
                    if (FindLargestPhysGap(usedCopy, c0.EffectiveTotal, c0.GapLen, minStripeLen, out ulong off2, out ulong l2))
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
            case BtrfsConstants.BlockGroupRaid5:
            case BtrfsConstants.BlockGroupRaid6:
            {
                int nrParity = Raid56.ParityCount(profile);
                int minDevs = nrParity + 1;
                if (candidates.Count < minDevs)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: {BtrfsOptions.ProfileName(profile)} requires at least {minDevs} devices with free space (available: {candidates.Count})");
                int n = candidates.Count;
                if (nrParity == 2 && n - nrParity > Raid56.Raid6MaxData)
                    n = Raid56.Raid6MaxData + nrParity;
                subStripes = 1;
                stripeSize = ulong.MaxValue;
                for (int i = 0; i < n; i++)
                    stripeSize = Math.Min(stripeSize, candidates[i].GapLen);
                stripeSize = (stripeSize / 65536UL) * 65536UL;
                if (stripeSize < 65536UL)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: insufficient aligned space for {BtrfsOptions.ProfileName(profile)}");
                chunkLen = stripeSize * (ulong)(n - nrParity);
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
        // Register the new chunk and block group BEFORE mutating CHUNK_TREE / DEV_TREE so COWing DEV_TREE
        // (which lives in METADATA) can allocate immediately from the new chunk without recursing on NoSpace!
        if (ReferenceEquals(ActiveChunks, BaseSnap.ChunksMap))
            ActiveChunks = BaseSnap.ChunksMap.Clone();
        ActiveChunks.Add(newChunk);
        ChunkTreeDirty = true;
        Alloc.AddBg(new BlockGroupItem
        {
            Start = newLogical,
            Length = chunkLen,
            Used = 0,
            ChunkObjectId = BtrfsConstants.FirstChunkTreeObjectId,
            Flags = chunkType,
        });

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
        CaptureChunkAndDevUndoIfNeeded();
        var bg = Alloc.FindBg(logical)
            ?? throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: block group 0x{logical:x} not found during removal");
        if (bg.Item.Used != 0 || bg.Allocated.Count != 0 || bg.Pinned.Count != 0 || bg.PinnedByGen.Count != 0)
            throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: cannot remove block group 0x{logical:x} with live or pinned extents (used={bg.Item.Used}, pinned={bg.Pinned.Count})");

        var chunk = ActiveChunks.FindChunk(logical, bg.Item.Length);
        var bgStart = bg.Item.Start;
        var bgLen = bg.Item.Length;
        bool hasBgt = (BaseSnap.Sb.CompatRoFlags & BtrfsConstants.CompatRoBlockGroupTree) != 0 && BaseSnap.HasBlockGroup;
        bool hasFst = (BaseSnap.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTree) != 0 &&
                      (BaseSnap.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTreeValid) != 0 &&
                      BaseSnap.HasFreeSpace;

        // Remove from Alloc FIRST so COWing EXTENT/BGT/FST/DEV/CHUNK trees below never allocates back into this chunk!
        Alloc.RemoveBg(bgStart);

        // 1. Delete BLOCK_GROUP_ITEM.
        var bgTree = Tree(hasBgt ? BtrfsConstants.BlockGroupTreeObjectId : BtrfsConstants.ExtentTreeObjectId);
        bgTree.Delete(new DiskKey(bgStart, BtrfsConstants.BlockGroupItemKey, bgLen));

        // 2. Delete FREE_SPACE_TREE items for this BG.
        if (hasFst)
        {
            var fst = Tree(BtrfsConstants.FreeSpaceTreeObjectId);
            var toDel = new List<DiskKey>();
            fst.ScanRange(
                new DiskKey(bgStart, 0, 0),
                new DiskKey(bgStart + bgLen - 1, byte.MaxValue, ulong.MaxValue),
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

        // 4. Delete CHUNK_ITEM and remove from ActiveChunks.
        chunkTree.Delete(new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, chunk.Logical));
        if (ReferenceEquals(ActiveChunks, BaseSnap.ChunksMap))
            ActiveChunks = BaseSnap.ChunksMap.Clone();
        ActiveChunks.Remove(chunk.Logical);
        ChunkTreeDirty = true;
        if (Fs.IsZoned)
        {
            foreach (var s in chunk.Stripes)
                RemovedZonedStripes.Add((s.DevId, s.Offset));
        }
    }

    private ChunkItem AllocateNewZonedChunk(ulong kind, ulong? requestedProfile)
    {
        // Prevent CowNode re-entrancy when updating DEV_TREE/CHUNK_TREE for a new chunk:
        // ensure METADATA (and SYSTEM when allocating DATA/METADATA) has headroom BEFORE opening/mutating devTree/chunkTree!
        ulong headroom = 8UL * BaseSnap.Sb.NodeSize;
        if ((kind & BtrfsConstants.BlockGroupMetadata) == 0 &&
            !Alloc.HasSpaceFor(BtrfsConstants.BlockGroupMetadata, headroom, ExcludedBgs, PreferredMetadataProfile))
        {
            AllocateNewZonedChunk(BtrfsConstants.BlockGroupMetadata, PreferredMetadataProfile);
        }
        if (kind != BtrfsConstants.BlockGroupSystem &&
            !Alloc.HasSpaceFor(BtrfsConstants.BlockGroupSystem, headroom, ExcludedBgs, PreferredSystemProfile))
        {
            AllocateNewZonedChunk(BtrfsConstants.BlockGroupSystem, PreferredSystemProfile);
        }

        CaptureChunkAndDevUndoIfNeeded();
        ulong profile = requestedProfile.HasValue
            ? (requestedProfile.Value & BtrfsConstants.BlockGroupProfileMask)
            : InferProfileForKind(kind);

        ulong chunkType = kind | profile;
        if (!BtrfsZoned.ProfileSupported(chunkType, BaseSnap.HasRaidStripeTree))
            throw new BtrfsException(BtrfsErrorKind.Unsupported,
                $"btrfs zoned: unsupported chunk profile {BtrfsFormatting.BlockGroupFlagsString(chunkType)} (non-SINGLE data requires RAID_STRIPE_TREE)");
        if (profile is BtrfsConstants.BlockGroupRaid1C3 or BtrfsConstants.BlockGroupRaid1C4)
            ExtraIncompatFlags |= BtrfsConstants.IncompatRaid1C34;

        var devTree = Tree(BtrfsConstants.DevTreeObjectId);
        var chunkTree = Tree(BtrfsConstants.ChunkTreeObjectId);
        ulong zoneSize = Fs.ZoneSize;

        var usedZonesByDev = new Dictionary<ulong, HashSet<ulong>>(_devItems.Count);
        foreach (ulong devId in _devItems.Keys)
            usedZonesByDev[devId] = [];

        devTree.ScanRange(
            new DiskKey(0, BtrfsConstants.DevExtentKey, 0),
            new DiskKey(ulong.MaxValue, BtrfsConstants.DevExtentKey, ulong.MaxValue),
            item =>
            {
                if (item.Key.Type != BtrfsConstants.DevExtentKey) return true;
                var de = DevExtent.Parse(item.Span);
                if (!usedZonesByDev.TryGetValue(item.Key.ObjectId, out var set))
                {
                    set = [];
                    usedZonesByDev[item.Key.ObjectId] = set;
                }
                for (ulong off = item.Key.Offset; off < item.Key.Offset + de.Length; off += zoneSize)
                    set.Add((off / zoneSize) * zoneSize);
                return true;
            });

        var candidates = new List<(ulong DevId, List<ZoneInfo> FreeZones)>(_devItems.Count);
        foreach (var member in Fs.Devices.Members)
        {
            var zd = ZonedFormatting.AsZoned(member.Device)
                ?? throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs zoned: devid={member.DevId} is not an IZonedBlockDevice");
            var usedSet = usedZonesByDev[member.DevId];
            var allZones = zd.ReportZones(0, zd.ZonedInfo.NumZones);
            var free = new List<ZoneInfo>();
            foreach (var z in allZones)
            {
                if (z.Length != zoneSize || z.Start % zoneSize != 0) continue;
                if (BtrfsZoned.IsReservedZone(z.Start, zoneSize) || usedSet.Contains(z.Start)) continue;
                if (z.Condition is ZoneCondition.ReadOnly or ZoneCondition.Offline) continue;
                if (z.IsSequential && (z.Condition != ZoneCondition.Empty || z.WritePointer != z.Start)) continue;
                free.Add(z);
            }
            candidates.Add((member.DevId, free));
        }

        candidates.Sort((a, b) =>
        {
            int cmp = b.FreeZones.Count.CompareTo(a.FreeZones.Count);
            return cmp != 0 ? cmp : a.DevId.CompareTo(b.DevId);
        });

        var stripes = new List<Stripe>();
        ulong stripeSize = zoneSize;
        ulong logicalLen;
        ushort subStripes = 1;

        switch (profile)
        {
            case 0: // SINGLE
                if (candidates.Count < 1 || candidates[0].FreeZones.Count < 1)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs zoned: no empty zone available for SINGLE chunk");
                logicalLen = zoneSize;
                stripes.Add(new Stripe
                {
                    DevId = candidates[0].DevId,
                    Offset = candidates[0].FreeZones[0].Start,
                    DevUuid = (byte[])_devItems[candidates[0].DevId].Uuid.Clone(),
                });
                break;

            case BtrfsConstants.BlockGroupDup:
            {
                int chosenIdx = -1;
                for (int i = 0; i < candidates.Count; i++)
                {
                    if (candidates[i].FreeZones.Count >= 2)
                    {
                        chosenIdx = i;
                        break;
                    }
                }
                if (chosenIdx < 0)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs zoned: need 2 empty zones on one device for DUP chunk");
                var c = candidates[chosenIdx];
                logicalLen = zoneSize;
                stripes.Add(new Stripe { DevId = c.DevId, Offset = c.FreeZones[0].Start, DevUuid = (byte[])_devItems[c.DevId].Uuid.Clone() });
                stripes.Add(new Stripe { DevId = c.DevId, Offset = c.FreeZones[1].Start, DevUuid = (byte[])_devItems[c.DevId].Uuid.Clone() });
                break;
            }

            case BtrfsConstants.BlockGroupRaid0:
            {
                var usable = candidates.Where(c => c.FreeZones.Count >= 1).ToList();
                if (usable.Count < 2)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs zoned: RAID0 requires at least 2 devices with empty zones");
                logicalLen = zoneSize * (ulong)usable.Count;
                foreach (var c in usable)
                    stripes.Add(new Stripe { DevId = c.DevId, Offset = c.FreeZones[0].Start, DevUuid = (byte[])_devItems[c.DevId].Uuid.Clone() });
                break;
            }

            case BtrfsConstants.BlockGroupRaid1:
            case BtrfsConstants.BlockGroupRaid1C3:
            case BtrfsConstants.BlockGroupRaid1C4:
            {
                int need = profile == BtrfsConstants.BlockGroupRaid1C3 ? 3 : profile == BtrfsConstants.BlockGroupRaid1C4 ? 4 : 2;
                var usable = candidates.Where(c => c.FreeZones.Count >= 1).ToList();
                if (usable.Count < need)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs zoned: {BtrfsOptions.ProfileName(profile)} requires {need} devices with empty zones");
                logicalLen = zoneSize;
                for (int i = 0; i < need; i++)
                {
                    var c = usable[i];
                    stripes.Add(new Stripe { DevId = c.DevId, Offset = c.FreeZones[0].Start, DevUuid = (byte[])_devItems[c.DevId].Uuid.Clone() });
                }
                break;
            }

            case BtrfsConstants.BlockGroupRaid10:
            {
                var usable = candidates.Where(c => c.FreeZones.Count >= 1).ToList();
                if (usable.Count < 4)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs zoned: RAID10 requires at least 4 devices with empty zones");
                int cnt = usable.Count - (usable.Count % 2);
                subStripes = 2;
                logicalLen = zoneSize * (ulong)(cnt / 2);
                for (int i = 0; i < cnt; i++)
                {
                    var c = usable[i];
                    stripes.Add(new Stripe { DevId = c.DevId, Offset = c.FreeZones[0].Start, DevUuid = (byte[])_devItems[c.DevId].Uuid.Clone() });
                }
                break;
            }

            default:
                throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs zoned: unsupported profile {BtrfsOptions.ProfileName(profile)}");
        }

        ulong newLogical = Math.Max(2 * zoneSize, Fs.HighWaterLogical);
        foreach (var existing in ActiveChunks.Chunks)
        {
            ulong end = existing.Logical + existing.Length;
            if (end > newLogical)
                newLogical = SpaceAllocator.AlignUp(end, zoneSize);
        }
        newLogical = SpaceAllocator.AlignUp(newLogical, zoneSize);
        Fs.HighWaterLogical = newLogical + logicalLen;

        var newChunk = new ChunkItem
        {
            Logical = newLogical,
            Length = logicalLen,
            Owner = BtrfsConstants.ExtentTreeObjectId,
            StripeLen = 65536,
            Type = chunkType,
            IoAlign = 65536,
            IoWidth = 65536,
            SectorSize = BaseSnap.Sb.SectorSize,
            NumStripes = (ushort)stripes.Count,
            SubStripes = subStripes,
            Stripes = stripes.ToArray(),
        };

        if (ReferenceEquals(ActiveChunks, BaseSnap.ChunksMap))
            ActiveChunks = BaseSnap.ChunksMap.Clone();
        ActiveChunks.Add(newChunk);
        ChunkTreeDirty = true;

        Alloc.AddBg(new BlockGroupItem
        {
            Start = newLogical,
            Length = logicalLen,
            Used = 0,
            ChunkObjectId = BtrfsConstants.FirstChunkTreeObjectId,
            Flags = chunkType,
        }, ActiveChunks);

        chunkTree.Put(new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, newLogical), newChunk.Marshal());
        foreach (var s in newChunk.Stripes)
        {
            var di = _devItems[s.DevId];
            di.BytesUsed += stripeSize;
            var devBuf = new byte[BtrfsConstants.DevItemSize];
            di.WriteTo(devBuf);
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

        return newChunk;
    }

    /// <summary>
    /// Commits the COW transaction and publishes a new immutable FsSnapshot with ZERO ROOT_TREE rescan.
    /// When <paramref name="syncToDisk"/> is true, executes both pre-superblock and post-superblock Dev.Sync barriers.
    /// </summary>
    internal sealed class PreparedCommitPlan
    {
        public required long CommitT0 { get; init; }
        public required long ConvergeDt { get; init; }
        public required long TotalDelayedRefs { get; init; }
        public required PendingDataWrite[] PendingDataWrites { get; init; }
        public required InFlightDataState? InFlightData { get; init; }
        public required CommitDataFence? DataFence { get; init; }
        public required (ulong Bytenr, TreeNode Node)[] SortedNodes { get; init; }
        public required StagedNodeMap InFlightNodes { get; init; }
        public required Superblock NewSb { get; init; }
        public required Dictionary<ulong, DevItem> DevItemsSnapshot { get; init; }
        public required FsSnapshot NextSnap { get; init; }
        public List<(ulong DevId, ulong Offset)>? RemovedZonedStripes { get; init; }
        private int _buffersReturned;

        /// <summary>
        /// Idempotently returns all pooled buffers owned by <see cref="PendingDataWrites"/>.
        /// Caller MUST have already cleared <c>_inFlightData</c> and awaited <see cref="InFlightDataState.RetireAndWaitForReaders"/>.
        /// </summary>
        public void ReturnOwnedDataBuffers()
        {
            if (Interlocked.Exchange(ref _buffersReturned, 1) != 0)
                return;
            var writes = PendingDataWrites;
            for (int i = 0; i < writes.Length; i++)
            {
                if (writes[i].ReturnToPool && writes[i].Buffer is { } buf)
                {
                    writes[i] = default;
                    ArrayPool<byte>.Shared.Return(buf);
                }
            }
        }
    }

    /// <summary>
    /// Standalone transaction commit helper for internal offline/unit-test transaction drivers.
    /// Does not mutate the parent <see cref="BtrfsFileSystem"/>'s live committed snapshot, synced-generation
    /// watermark, or deferred discard queue; production commits always run through <see cref="BtrfsFileSystem"/>.
    /// </summary>
    internal FsSnapshot Commit(bool syncToDisk)
    {
        PreparedCommitPlan? plan = null;
        try
        {
            plan = CommitPhase1PrepareInMemory();
            CommitPhase2PersistToDisk(
                plan,
                onTreeNodesCached: null,
                syncToDisk: syncToDisk,
                onPreSbSynced: null,
                onDataIoFlushed: () => plan.DataFence?.MarkFlushed());
        }
        catch (Exception ex)
        {
            plan?.DataFence?.MarkFailed(ex);
            throw;
        }
        finally
        {
            if (plan is not null)
            {
                plan.InFlightData?.RetireAndWaitForReaders();
                plan.ReturnOwnedDataBuffers();
            }
            else
            {
                DisposePendingDataIo();
            }
        }
        if (syncToDisk)
            Alloc.ReleasePinnedForReaders(ulong.MaxValue, maxFreedAtGen: Gen);
        return plan.NextSnap;
    }

    /// <summary>
    /// Phase 1 (short in-memory _metaLock): drains csums/delayed-refs, converges all metadata B-trees,
    /// snapshots dirty tree blocks for concurrent lock-free reading, builds the immutable next FsSnapshot,
    /// and clears BG dirty flags while preserving all Pinned extents until Phase 3.
    /// </summary>
    internal PreparedCommitPlan CommitPhase1PrepareInMemory()
    {
        long commitT0 = Stopwatch.GetTimestamp();
        long convergeT0 = commitT0;
        long totalDelayedRefs = 0;

        // 1. Apply pending CSUM_TREE & RAID_STRIPE_TREE additions (data extents were already written directly to uncommitted blocks).
        FlushCsumWrites();
        FlushRstWrites();

        // Ensure ROOT_TREE is COWed whenever ForceCommit is requested (e.g. device add/remove/resize)
        // so sb.Root's header.generation matches the newly published sb.Generation.
        if (ForceCommit)
        {
            var rtForce = Tree(BtrfsConstants.RootTreeObjectId);
            rtForce.ForceCowRoot();
        }

        // 2. Phased convergence loop across:
        //    Phase A: EXTENT_TREE (DelayedRefs) + CSUM_TREE/RST removals + Quota + non-skinny first-key fixes
        //    Phase B: BLOCK_GROUP_TREE / EXTENT_TREE BG items + incremental-diff FREE_SPACE_TREE sync
        //    Phase C: ROOT_TREE updates (only once Phase A & B are quiesced)
        //    Hysteresis: after iter >= 4, pause opportunistic non-empty leaf merges (TryMergeSiblings)
        //    so boundary merge<->split cycles across EXTENT_TREE and FREE_SPACE_TREE cannot oscillate.
        const int maxIters = 64;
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
        var iterTrace = new List<string>(16);

        bool prevSuppressMerge = SuppressNonEmptyLeafMerge;
        try
        {
            for (int iter = 0; iter < maxIters; iter++)
            {
                if (iter >= 4)
                    SuppressNonEmptyLeafMerge = true;

                bool changed = false;
                int iterRefs = 0;
                int iterCsumRems = 0;
                int iterRstRems = 0;
                int iterQuota = 0;
                int iterBgtUpd = 0;
                int iterFstUpd = 0;
                int iterFstPuts = 0;
                int iterFstDels = 0;
                int iterRootUpd = 0;

                // Phase A: drain DelayedRefs / CsumRemoves / RstRemoves / Relocate / non-skinny / Quota first
                // so BG Used and FreeSpaceIntervals reflect a settled extent state before touching BGT/FST/ROOT_TREE.
                if (DelayedRefs.Count > 0)
                {
                    var refs = DelayedRefs.ToArray();
                    DelayedRefs.Clear();
                    iterRefs = refs.Length;
                    totalDelayedRefs += refs.Length;
                    ApplyDelayedRefs(refs, isSkinny, writtenNonSkinnyFirstKey);
                    changed = true;
                }

                if (CsumRemoves.Count > 0)
                {
                    var rems = CsumRemoves.ToArray();
                    CsumRemoves.Clear();
                    iterCsumRems = rems.Length;
                    ApplyCsumRemoves(rems);
                    changed = true;
                }

                if (RstRemoves.Count > 0)
                {
                    var rRems = RstRemoves.ToArray();
                    RstRemoves.Clear();
                    iterRstRems = rRems.Length;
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

                if (HasActiveSimpleQuota && QuotaDeltas is { Count: > 0 })
                {
                    var deltas = new Dictionary<ulong, long>(QuotaDeltas);
                    QuotaDeltas.Clear();
                    iterQuota = deltas.Count;
                    ApplySimpleQuotaDeltas(deltas);
                    changed = true;
                }

                // If Phase A generated new delayed refs / removals, drain them BEFORE mutating BGT / FST / ROOT_TREE.
                if (DelayedRefs.Count > 0 || CsumRemoves.Count > 0 || RstRemoves.Count > 0 || (HasActiveSimpleQuota && QuotaDeltas is { Count: > 0 }))
                {
                    iterTrace.Add($"i{iter}[A]:refs={iterRefs}->+{DelayedRefs.Count},csumR={iterCsumRems},rstR={iterRstRems},q={iterQuota},dirty={DirtyNodes.Count},bgs={Alloc.Groups.Count}");
                    if (iter == maxIters - 1)
                        throw new BtrfsException(BtrfsErrorKind.Internal, BuildConvergenceFailureMessage(maxIters, iterTrace));
                    continue;
                }

                // Phase B: sync BLOCK_GROUP_ITEMs and incremental-diff FREE_SPACE_TREE once extent refs are settled.
                ulong bgTreeId = hasBgt ? BtrfsConstants.BlockGroupTreeObjectId : BtrfsConstants.ExtentTreeObjectId;
                foreach (var bg in Alloc.Groups.ToArray())
                {
                    if (!bg.Dirty) continue;
                    if (writtenBgUsed.TryGetValue(bg.Item.Start, out ulong prevUsed) && prevUsed == bg.Item.Used)
                        continue;
                    var bgTree = Tree(bgTreeId);
                    bgTree.Put(new DiskKey(bg.Item.Start, BtrfsConstants.BlockGroupItemKey, bg.Item.Length), bg.Item.Marshal());
                    writtenBgUsed[bg.Item.Start] = bg.Item.Used;
                    iterBgtUpd++;
                    changed = true;
                }

                if (hasFst)
                {
                    foreach (var bg in Alloc.Groups.ToArray())
                    {
                        if (!bg.Dirty) continue;
                        var freeIvs = SpaceAllocator.FreeSpaceIntervals(bg);
                        string fp = IntervalsFingerprint(freeIvs);
                        if (writtenFst.TryGetValue(bg.Item.Start, out string? prevFp) && prevFp == fp)
                            continue;
                        SyncFreeSpaceTreeForBg(bg, freeIvs, out int puts, out int dels);
                        writtenFst[bg.Item.Start] = fp;
                        iterFstUpd++;
                        iterFstPuts += puts;
                        iterFstDels += dels;
                        changed = true;
                    }
                }

                // If Phase B generated new delayed refs (e.g., BGT/FST COW or split), drain them before updating ROOT_TREE.
                if (DelayedRefs.Count > 0 || CsumRemoves.Count > 0 || RstRemoves.Count > 0)
                {
                    iterTrace.Add($"i{iter}[B]:refs={iterRefs},bgt={iterBgtUpd},fst={iterFstUpd}(+{iterFstPuts}/-{iterFstDels})->+{DelayedRefs.Count},dirty={DirtyNodes.Count},bgs={Alloc.Groups.Count}");
                    if (iter == maxIters - 1)
                        throw new BtrfsException(BtrfsErrorKind.Internal, BuildConvergenceFailureMessage(maxIters, iterTrace));
                    continue;
                }

                // Phase C: update ROOT_TREE items once all child trees and space trees are quiescent.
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
                    iterRootUpd++;
                    changed = true;
                }

                iterTrace.Add($"i{iter}[C]:refs={iterRefs},bgt={iterBgtUpd},fst={iterFstUpd}(+{iterFstPuts}/-{iterFstDels}),roots={iterRootUpd}->+{DelayedRefs.Count},dirty={DirtyNodes.Count},bgs={Alloc.Groups.Count}");

                if (!changed && DelayedRefs.Count == 0 && CsumRemoves.Count == 0 && RstRemoves.Count == 0)
                {
                    LastCommitIterations = iter + 1;
                    break;
                }
                if (iter == maxIters - 1)
                    throw new BtrfsException(BtrfsErrorKind.Internal, BuildConvergenceFailureMessage(maxIters, iterTrace));
            }
        }
        finally
        {
            SuppressNonEmptyLeafMerge = prevSuppressMerge;
        }
        long convergeDt = Stopwatch.GetTimestamp() - convergeT0;
        Interlocked.Add(ref Fs.Metrics.BtreeConvergeTicks, convergeDt);
        Interlocked.Add(ref Fs.Metrics.BtreeDelayedRefsTotal, totalDelayedRefs);
        Interlocked.Add(ref Fs.Metrics.BtreeDirtyNodesTotal, DirtyNodes.Count);
        Fs.Options.EventLog?.LogConvergenceHighItersIfExceeded(
            LastCommitIterations,
            DirtyNodes.Count,
            totalDelayedRefs,
            Alloc.Groups.Count,
            iterTrace);

        // Snapshot sorted dirty tree nodes & immutable lookup table BEFORE releasing _metaLock.
        var sortedNodes = DirtyNodes.Count > 0 ? new (ulong Bytenr, TreeNode Node)[DirtyNodes.Count] : [];
        if (sortedNodes.Length > 0)
        {
            int idx = 0;
            foreach (var kv in DirtyNodes)
                sortedNodes[idx++] = (kv.Key, kv.Value);
            if (sortedNodes.Length > 1)
                Array.Sort(sortedNodes, static (a, b) => a.Bytenr.CompareTo(b.Bytenr));
        }
        var inFlightNodes = StagedNodeMap.FromDirtyNodes(DirtyNodes);

        // Prepare updated superblock state & immutable next FsSnapshot while still holding _metaLock.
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
        if (OverrideNumDevices.HasValue)
            newSb.NumDevices = OverrideNumDevices.Value;
        if (OverrideTotalBytes.HasValue)
            newSb.TotalBytes = OverrideTotalBytes.Value;
        if (ChunkTreeDirty)
            newSb.SysChunkArraySize = ActiveChunks.RebuildSysChunkArray(newSb.SysChunkArray);
        if (!hasFst)
            newSb.CacheGeneration = 0;

        UpdateSuperRoots(newSb);

        var devItemsSnapshot = new Dictionary<ulong, DevItem>(_devItems.Count);
        foreach (var (id, di) in _devItems)
            devItemsSnapshot[id] = di.Clone();

        var snapSb = newSb.Clone();
        snapSb.Bytenr = BtrfsConstants.SuperblockOffset0;
        if (devItemsSnapshot.TryGetValue(snapSb.DevItem.DevId, out var primaryDi))
            snapSb.DevItem = primaryDi.Clone();
        else if (Fs.Devices.Count > 0 && devItemsSnapshot.TryGetValue(Fs.Devices.Members[0].DevId, out var fallbackDi))
            snapSb.DevItem = fallbackDi.Clone();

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

        // Transfer ownership of deferred Phase-3 data writes into the immutable commit plan, sorted by logical offset.
        PendingDataWrite[] pendingDataWrites = PendingDataIo.Count > 0 ? PendingDataIo.ToArray() : [];
        if (pendingDataWrites.Length > 1)
            Array.Sort(pendingDataWrites, static (a, b) => a.Logical.CompareTo(b.Logical));
        PendingDataIo.Clear();
        InFlightDataState? inFlightData = pendingDataWrites.Length > 0 ? new InFlightDataState(Gen, pendingDataWrites) : null;
        CommitDataFence? dataFence = inFlightData is not null ? new CommitDataFence() : null;

        var nextSnap = new FsSnapshot
        {
            Sb = snapSb,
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
            HasSimpleQuota = nextHasQuota && (snapSb.IncompatFlags & BtrfsConstants.IncompatSimpleQuota) != 0,
            RaidStripeRoot = nextRst,
            HasRaidStripeTree = nextHasRst,
            ExtraRoots = nextExtraRoots,
            DevItems = devItemsSnapshot,
            Subvols = nextSubvols,
            SubvolLinks = nextSubvolLinks,
            DefaultSubvol = UpdatedDefaultSubvol ?? BaseSnap.DefaultSubvol,
            UnflushedDataFence = dataFence,
        };

        // Clear BG Dirty flags now that this generation's BGT/FST updates are converged,
        // while keeping ALL Pinned extents locked until Phase 3 (post-superblock durability barrier)!
        Alloc.ClearDirtyFlags();

        return new PreparedCommitPlan
        {
            CommitT0 = commitT0,
            ConvergeDt = convergeDt,
            TotalDelayedRefs = totalDelayedRefs,
            PendingDataWrites = pendingDataWrites,
            InFlightData = inFlightData,
            DataFence = dataFence,
            SortedNodes = sortedNodes,
            InFlightNodes = inFlightNodes,
            NewSb = newSb,
            DevItemsSnapshot = devItemsSnapshot,
            NextSnap = nextSnap,
            RemovedZonedStripes = RemovedZonedStripes.Count > 0 ? [.. RemovedZonedStripes] : null,
        };
    }

    /// <summary>
    /// Phase 2 (runs COMPLETELY OUTSIDE _metaLock under _commitLock):
    /// flushes deferred data extents (zero-copy for large segments, coalesced for adjacent small writes),
    /// parallel non-mutating tree serialization, coalesced tree writes + NodeCache warming,
    /// mandatory pre-superblock SyncAll (never skipped!), superblock mirror writes, and
    /// optional post-superblock SyncAll (controlled by <paramref name="syncToDisk"/>).
    /// Concurrent RunMetadataTx operations can stage Gen+1 in memory while data/tree/sync I/O runs!
    /// </summary>
    internal void CommitPhase2PersistToDisk(
        PreparedCommitPlan plan,
        Action? onTreeNodesCached,
        bool syncToDisk = true,
        Action? onPreSbSynced = null,
        Action? onDataIoFlushed = null)
    {
        // 2.5. Flush deferred file data writes outside _metaLock BEFORE tree writes & pre_sb_sync.
        // Large segments (>= 256 KiB, e.g. 1 MiB DirtySegments) stream directly with ZERO extra copy;
        // adjacent small writes (< 256 KiB) within the same chunk coalesce up to 1 MiB to minimize syscalls.
        FlushPendingDataIo(plan.PendingDataWrites, plan.NextSnap.ChunksMap);
        onDataIoFlushed?.Invoke();

        // 3. Serialize (non-mutating), write all dirty tree blocks in sorted coalesced runs, and warm NodeCache.
        long treeWriteT0 = Stopwatch.GetTimestamp();
        int nodeSizeInt = (int)BaseSnap.Sb.NodeSize;
        ushort csumType = BaseSnap.Sb.CsumType;
        var sortedNodes = plan.SortedNodes;
        if (sortedNodes.Length > 0)
        {
            var rawNodes = new byte[sortedNodes.Length][];
            var frozenNodes = new TreeNode[sortedNodes.Length];
            if (sortedNodes.Length >= 8 && Environment.ProcessorCount > 1)
            {
                Parallel.For(0, sortedNodes.Length, new ParallelOptions { MaxDegreeOfParallelism = Math.Min(Environment.ProcessorCount, 16) }, i =>
                {
                    frozenNodes[i] = sortedNodes[i].Node.MarshalToFrozenCopy(nodeSizeInt, csumType, out rawNodes[i]);
                });
            }
            else
            {
                for (int i = 0; i < sortedNodes.Length; i++)
                    frozenNodes[i] = sortedNodes[i].Node.MarshalToFrozenCopy(nodeSizeInt, csumType, out rawNodes[i]);
            }

            // Coalesce contiguous tree blocks within the SAME chunk (up to 1 MiB per run) into single sequential WriteLogical calls.
            // RAID5/6 tree blocks are grouped per Full Stripe via Raid56.WriteBatch so multiple nodes in a 64 KiB stripe coalesce!
            const int maxCoalesceBytes = 1024 * 1024;
            int maxNodesPerRun = Math.Max(1, maxCoalesceBytes / nodeSizeInt);
            List<Raid56WriteItem>? raid56TreeItems = null;
            int iNode = 0;
            while (iNode < sortedNodes.Length)
            {
                ulong runStart = sortedNodes[iNode].Bytenr;
                var runChunk = ActiveChunks.FindChunk(runStart, (ulong)nodeSizeInt);
                if (Raid56.IsRaid56Profile(runChunk.Type))
                {
                    raid56TreeItems ??= [];
                    raid56TreeItems.Add(new Raid56WriteItem(runStart, rawNodes[iNode], 0, rawNodes[iNode].Length));
                    Fs.NodeCache.Put(runStart, frozenNodes[iNode], 1);
                    iNode++;
                    continue;
                }
                ulong runChunkEnd = runChunk.Logical + runChunk.Length;
                int runCount = 1;
                while (iNode + runCount < sortedNodes.Length &&
                       runCount < maxNodesPerRun &&
                       sortedNodes[iNode + runCount].Bytenr == runStart + (ulong)runCount * (ulong)nodeSizeInt &&
                       runStart + (ulong)(runCount + 1) * (ulong)nodeSizeInt <= runChunkEnd)
                {
                    runCount++;
                }

                if (runCount == 1)
                {
                    BtrfsZoned.WriteLogical(Fs, ActiveChunks, runStart, rawNodes[iNode]);
                }
                else
                {
                    int runBytes = runCount * nodeSizeInt;
                    byte[] coalesced = ArrayPool<byte>.Shared.Rent(runBytes);
                    try
                    {
                        for (int k = 0; k < runCount; k++)
                            Buffer.BlockCopy(rawNodes[iNode + k], 0, coalesced, k * nodeSizeInt, nodeSizeInt);
                        BtrfsZoned.WriteLogical(Fs, ActiveChunks, runStart, coalesced.AsSpan(0, runBytes));
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(coalesced);
                    }
                }

                for (int k = 0; k < runCount; k++)
                    Fs.NodeCache.Put(sortedNodes[iNode + k].Bytenr, frozenNodes[iNode + k], 1);
                iNode += runCount;
            }
            if (raid56TreeItems is not null)
            {
                Raid56.WriteBatch(Fs.Devices, ActiveChunks, raid56TreeItems, new Raid56WriteOptions(FullZeroInit: false, Metrics: Fs.Metrics));
            }
        }
        // All tree blocks are now written to the OS page cache and populated into NodeCache; safe to drop _inFlightNodes.
        onTreeNodesCached?.Invoke();
        long treeWriteDt = Stopwatch.GetTimestamp() - treeWriteT0;
        Interlocked.Add(ref Fs.Metrics.TreeWriteTicks, treeWriteDt);

        // 4. Mandatory COW pre-superblock durability barrier across ALL member devices.
        // Never publish superblock roots before all referenced data extents and tree blocks are durable.
        // This barrier also durably flushes any prior superblocks (<= BaseSnap.Sb.Generation) whose post_sb_sync was deferred.
        long preSbT0 = Stopwatch.GetTimestamp();
        Fs.Devices.SyncAll();
        long preSbDt = Stopwatch.GetTimestamp() - preSbT0;
        Interlocked.Add(ref Fs.Metrics.PreSbSyncTicks, preSbDt);
        Fs.Metrics.PreSbSyncLatency.RecordTicks(preSbDt);
        onPreSbSynced?.Invoke();

        // 5. Write updated superblock mirrors for EVERY member device (each with its own DevItem!).
        long sbWriteT0 = Stopwatch.GetTimestamp();
        SuperblockPublishStarted = true;
        Fs.WriteSuperblockMirrors(plan.NewSb, plan.DevItemsSnapshot, PriorityFirstSbDevId);
        long sbWriteDt = Stopwatch.GetTimestamp() - sbWriteT0;
        Interlocked.Add(ref Fs.Metrics.SbWriteTicks, sbWriteDt);

        // 6. Post-superblock durability barrier across ALL member devices:
        //    - When syncToDisk == true (Flush/WinFspFlush/Unmount/LiveUpgrade/SyncMode/PostSbSync=Always):
        //      immediately sync superblocks so this generation's freed extents & discards can be released now.
        //    - When syncToDisk == false (intermediate writeback with PostSbSync=OnFlush):
        //      skip post_sb_sync; freed extents remain pinned_awaiting_sync and discards remain gated until
        //      the next commit's pre_sb_sync or an explicit Flush/Unmount calls Devices.SyncAll()!
        long postSbDt = 0;
        if (syncToDisk)
        {
            long postSbT0 = Stopwatch.GetTimestamp();
            Fs.Devices.SyncAll();
            postSbDt = Stopwatch.GetTimestamp() - postSbT0;
            Interlocked.Add(ref Fs.Metrics.PostSbSyncTicks, postSbDt);
            if (Fs.IsZoned && plan.RemovedZonedStripes is { Count: > 0 })
            {
                Fs.ClearAllCachesForChunkRemoval();
                BtrfsZoned.ResetFreedStripes(Fs, plan.RemovedZonedStripes, "bg_reclaim");
            }
        }
        else
        {
            Interlocked.Increment(ref Fs.Metrics.PostSbSyncSkipped);
        }

        long totalCommitDt = Stopwatch.GetTimestamp() - plan.CommitT0;
        Fs.Metrics.CommitTotalLatency.RecordTicks(totalCommitDt);
        LastCommitStats = new CommitTimingStats(
            LastCommitIterations,
            sortedNodes.Length,
            plan.TotalDelayedRefs,
            totalCommitDt,
            plan.ConvergeDt,
            treeWriteDt,
            preSbDt,
            sbWriteDt,
            postSbDt);
    }

    private void FlushPendingDataIo(PendingDataWrite[] writes, ChunkMap chunks)
    {
        if (writes.Length == 0)
            return;

        // Test hook to deterministically observe/synchronize concurrent reads while Phase-3 data I/O is in flight.
        Fs.OnBeforePhase3DataWriteForTest?.Invoke();

        const int smallWriteThreshold = 256 * 1024;
        const int maxCoalesceBytes = 1024 * 1024;
        List<Raid56WriteItem>? raid56Items = null;
        long raid56Bytes = 0;
        int i = 0;
        while (i < writes.Length)
        {
            ref readonly var first = ref writes[i];
            var firstChunk = chunks.FindChunk(first.Logical, (ulong)first.Length);
            if (Raid56.IsRaid56Profile(firstChunk.Type))
            {
                raid56Items ??= [];
                raid56Items.Add(new Raid56WriteItem(first.Logical, first.Buffer, first.Offset, first.Length));
                raid56Bytes += first.Length;
                i++;
                continue;
            }
            if (first.Length >= smallWriteThreshold || i + 1 >= writes.Length)
            {
                WriteDataLogicalWithMetrics(first.Logical, first.Buffer.AsSpan(first.Offset, first.Length), chunks);
                i++;
                continue;
            }

            // Coalesce contiguous small data writes (< 256 KiB) inside the same chunk up to 1 MiB.
            ulong runStart = first.Logical;
            ulong runChunkEnd = firstChunk.Logical + firstChunk.Length;
            ulong runEnd = runStart + (ulong)first.Length;
            int runBytes = first.Length;
            int j = i + 1;
            while (j < writes.Length)
            {
                ref readonly var next = ref writes[j];
                if (next.Length >= smallWriteThreshold ||
                    next.Logical != runEnd ||
                    runEnd + (ulong)next.Length > runChunkEnd ||
                    runBytes + next.Length > maxCoalesceBytes)
                {
                    break;
                }
                runEnd += (ulong)next.Length;
                runBytes += next.Length;
                j++;
            }

            if (j == i + 1)
            {
                WriteDataLogicalWithMetrics(first.Logical, first.Buffer.AsSpan(first.Offset, first.Length), chunks);
            }
            else
            {
                byte[] coalesced = ArrayPool<byte>.Shared.Rent(runBytes);
                try
                {
                    int dst = 0;
                    for (int k = i; k < j; k++)
                    {
                        ref readonly var w = ref writes[k];
                        Buffer.BlockCopy(w.Buffer, w.Offset, coalesced, dst, w.Length);
                        dst += w.Length;
                    }
                    WriteDataLogicalWithMetrics(runStart, coalesced.AsSpan(0, runBytes), chunks);
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(coalesced);
                }
            }
            i = j;
        }
        if (raid56Items is not null)
        {
            long t0 = Stopwatch.GetTimestamp();
            Raid56.WriteBatch(Fs.Devices, chunks, raid56Items, new Raid56WriteOptions(FullZeroInit: false, Metrics: Fs.Metrics));
            Interlocked.Add(ref Fs.Metrics.DataWriteTicks, Stopwatch.GetTimestamp() - t0);
            Interlocked.Add(ref Fs.Metrics.DataWriteCalls, raid56Items.Count);
            Interlocked.Add(ref Fs.Metrics.DataWriteBytes, raid56Bytes);
        }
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
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block 0x{r.Bytenr:x} (owner={r.Owner} origGen={r.OrigGen} txGen={Gen} lvl={r.Level}) not found in EXTENT_TREE during free");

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
        int maxChunkBytes = maxSectorsPerItem * csumSz;

        if (CsumWrites.Count > 1)
            CsumWrites.Sort(static (a, b) => a.Logical.CompareTo(b.Logical));

        long itemsWritten = 0;
        int idx = 0;
        while (idx < CsumWrites.Count)
        {
            ulong runStart = CsumWrites[idx].Logical;
            ulong runEnd = runStart + (ulong)(CsumWrites[idx].Csums.Length / csumSz) * sectorSize;
            int runCount = 1;
            int runBytes = CsumWrites[idx].Csums.Length;

            while (idx + runCount < CsumWrites.Count)
            {
                var next = CsumWrites[idx + runCount];
                if (next.Logical != runEnd)
                    break;
                runEnd += (ulong)(next.Csums.Length / csumSz) * sectorSize;
                runBytes += next.Csums.Length;
                runCount++;
            }

            if (runCount == 1 && runBytes <= maxChunkBytes)
            {
                csumTree.Put(new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, runStart), CsumWrites[idx].Csums);
                itemsWritten++;
                idx++;
                continue;
            }

            // Stream the coalesced logical run into exact <= maxChunkBytes per-item arrays
            // so NodeCache never pins oversized temporary arrays.
            int srcItem = idx;
            int srcByteOff = 0;
            int remaining = runBytes;
            ulong curAddr = runStart;
            while (remaining > 0)
            {
                int take = Math.Min(maxChunkBytes, remaining);
                byte[] chunk = new byte[take];
                int dstOff = 0;
                while (dstOff < take)
                {
                    byte[] srcArr = CsumWrites[srcItem].Csums;
                    int avail = srcArr.Length - srcByteOff;
                    int copy = Math.Min(take - dstOff, avail);
                    Buffer.BlockCopy(srcArr, srcByteOff, chunk, dstOff, copy);
                    dstOff += copy;
                    srcByteOff += copy;
                    if (srcByteOff == srcArr.Length)
                    {
                        srcItem++;
                        srcByteOff = 0;
                    }
                }
                csumTree.Put(new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, curAddr), chunk);
                itemsWritten++;
                curAddr += (ulong)(take / csumSz) * sectorSize;
                remaining -= take;
            }

            idx += runCount;
        }
        Interlocked.Add(ref Fs.Metrics.BtreeCsumItemsTotal, itemsWritten);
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

    private string BuildConvergenceFailureMessage(int maxIters, List<string> iterTrace)
    {
        int start = Math.Max(0, iterTrace.Count - 12);
        string tail = string.Join(" | ", iterTrace.Skip(start));
        int dirtyBgCount = 0;
        foreach (var bg in Alloc.Groups)
            if (bg.Dirty) dirtyBgCount++;
        return $"btrfs: transaction commit failed to converge after {maxIters} iterations (gen={Gen}, pendingRefs={DelayedRefs.Count}, csumRem={CsumRemoves.Count}, rstRem={RstRemoves.Count}, dirtyBgs={dirtyBgCount}/{Alloc.Groups.Count}, dirtyNodes={DirtyNodes.Count}; lastIters: {tail})";
    }

    /// <summary>
    /// Incrementally synchronizes FREE_SPACE_TREE items for <paramref name="bg"/>:
    /// computes the exact diff against existing FREE_SPACE_INFO / FREE_SPACE_EXTENT / FREE_SPACE_BITMAP items,
    /// inserts/updates new entries BEFORE deleting obsolete ones, and avoids whole-BG delete-then-reinsert
    /// churn that previously caused leaf-merge &lt;-&gt; leaf-split oscillations in multi-leaf FSTs.
    /// </summary>
    private void SyncFreeSpaceTreeForBg(BlockGroupState bg, List<ByteInterval> freeIvs, out int puts, out int deletes)
    {
        var fst = Tree(BtrfsConstants.FreeSpaceTreeObjectId);
        ulong bgStart = bg.Item.Start;
        ulong bgEnd = bg.Item.Start + bg.Item.Length;

        var existingExtents = new HashSet<DiskKey>();
        var staleNonExtents = new List<DiskKey>();
        bool hasMatchingInfo = false;
        var infoKey = new DiskKey(bgStart, BtrfsConstants.FreeSpaceInfoKey, bg.Item.Length);

        fst.ScanRange(
            new DiskKey(bgStart, 0, 0),
            new DiskKey(bgEnd - 1, byte.MaxValue, ulong.MaxValue),
            item =>
            {
                if (item.Key.Type == BtrfsConstants.FreeSpaceExtentKey)
                {
                    existingExtents.Add(item.Key);
                }
                else if (item.Key.Type == BtrfsConstants.FreeSpaceInfoKey)
                {
                    if (item.Key == infoKey && item.Length >= BtrfsConstants.FreeSpaceInfoSize)
                    {
                        uint cnt = BinaryPrimitives.ReadUInt32LittleEndian(item.Span[0..4]);
                        uint flags = BinaryPrimitives.ReadUInt32LittleEndian(item.Span[4..8]);
                        if (cnt == (uint)freeIvs.Count && flags == 0)
                            hasMatchingInfo = true;
                    }
                    else
                    {
                        staleNonExtents.Add(item.Key);
                    }
                }
                else if (item.Key.Type == BtrfsConstants.FreeSpaceBitmapKey)
                {
                    staleNonExtents.Add(item.Key);
                }
                return true;
            });

        puts = 0;
        deletes = 0;

        // 1. Update FREE_SPACE_INFO only if missing, stale, or count/flags changed.
        if (!hasMatchingInfo)
        {
            var info = new FreeSpaceInfo((uint)freeIvs.Count, 0);
            fst.Put(infoKey, info.Marshal());
            puts++;
        }

        // 2. Insert ONLY newly appearing FREE_SPACE_EXTENT keys BEFORE deleting removed ones
        //    so FST leaves do not transiently empty out and bounce between merge and split.
        var desiredExtents = new HashSet<DiskKey>(freeIvs.Count);
        foreach (var iv in freeIvs)
        {
            var k = new DiskKey(iv.Start, BtrfsConstants.FreeSpaceExtentKey, iv.End - iv.Start);
            desiredExtents.Add(k);
            if (!existingExtents.Contains(k))
            {
                fst.Put(k, ReadOnlyMemory<byte>.Empty);
                puts++;
            }
        }

        // 3. Delete ONLY obsolete FREE_SPACE_EXTENT / FREE_SPACE_BITMAP / stale INFO keys.
        foreach (var k in existingExtents)
        {
            if (!desiredExtents.Contains(k))
            {
                fst.Delete(k);
                deletes++;
            }
        }
        foreach (var k in staleNonExtents)
        {
            fst.Delete(k);
            deletes++;
        }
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
