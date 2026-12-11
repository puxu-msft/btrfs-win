using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.CompilerServices;

namespace BtrfsWin.Core.Btrfs;

internal readonly record struct ByteInterval(ulong Start, ulong End);

internal readonly record struct PinnedExtent(ulong FreedAtGen, ByteInterval Interval);

internal sealed class BlockGroupState
{
    public BlockGroupItem Item { get; }
    public List<ByteInterval> Allocated { get; set; } = [];
    public List<ByteInterval> Pinned { get; set; } = [];
    public List<PinnedExtent> PinnedByGen { get; set; } = [];
    public ulong HintCursor { get; set; }
    public bool Dirty { get; set; }
    public bool IsSequential { get; set; }
    public ulong AllocOffset { get; set; }
    public ulong ZoneCapacity { get; set; }

    public BlockGroupState(BlockGroupItem item)
    {
        Item = item;
        HintCursor = item.Start;
        ZoneCapacity = item.Length;
    }

    public BlockGroupStateSnapshot CreateSnapshot() => new(
        Item.Start,
        Item.Length,
        Item.Used,
        Item.ChunkObjectId,
        Item.Flags,
        [.. Allocated],
        [.. Pinned],
        [.. PinnedByGen],
        HintCursor,
        Dirty,
        IsSequential,
        AllocOffset,
        ZoneCapacity);
}

internal readonly record struct BlockGroupStateSnapshot(
    ulong Start,
    ulong Length,
    ulong Used,
    ulong ChunkObjectId,
    ulong Flags,
    List<ByteInterval> Allocated,
    List<ByteInterval> Pinned,
    List<PinnedExtent> PinnedByGen,
    ulong HintCursor,
    bool Dirty,
    bool IsSequential,
    ulong AllocOffset,
    ulong ZoneCapacity);

internal sealed class SpaceAllocatorSnapshot
{
    public required List<BlockGroupStateSnapshot> Groups { get; init; }
}

/// <summary>
/// Persistent incremental space allocator held on BtrfsFileSystem across transactions.
/// Eliminates per-transaction full EXTENT_TREE scans and supports O(1) tail-append allocation via HintCursor.
/// </summary>
[SkipLocalsInit]
internal sealed class SpaceAllocator
{
    private readonly BtrfsFileSystem _fs;
    public List<BlockGroupState> Groups { get; }

    private readonly struct AllocUndoEntry(BlockGroupState bg, ulong start, ulong length, ulong oldUsed, ulong oldHintCursor, ulong oldAllocOffset, bool oldDirty)
    {
        public readonly BlockGroupState Bg = bg;
        public readonly ulong Start = start;
        public readonly ulong Length = length;
        public readonly ulong OldUsed = oldUsed;
        public readonly ulong OldHintCursor = oldHintCursor;
        public readonly ulong OldAllocOffset = oldAllocOffset;
        public readonly bool OldDirty = oldDirty;
    }

    private bool _opUndoActive;
    private readonly List<AllocUndoEntry> _opAllocUndo = [];
    private SpaceAllocatorSnapshot? _opFallbackSnap;

    private SpaceAllocator(BtrfsFileSystem fs, List<BlockGroupState> groups)
    {
        _fs = fs;
        Groups = groups;
    }

    public void BeginOpUndo()
    {
        _opUndoActive = true;
        _opAllocUndo.Clear();
        _opFallbackSnap = null;
    }

    public void CommitOpUndo()
    {
        _opUndoActive = false;
        _opAllocUndo.Clear();
        _opFallbackSnap = null;
    }

    public void RollbackOpUndo()
    {
        if (!_opUndoActive)
            return;
        _opUndoActive = false;
        if (_opFallbackSnap is not null)
        {
            var snap = _opFallbackSnap;
            _opFallbackSnap = null;
            _opAllocUndo.Clear();
            RestoreSnapshot(snap);
            return;
        }
        for (int i = _opAllocUndo.Count - 1; i >= 0; i--)
        {
            var e = _opAllocUndo[i];
            RemoveIntervalInPlace(e.Bg.Allocated, new ByteInterval(e.Start, e.Start + e.Length));
            e.Bg.Item.Used = e.OldUsed;
            e.Bg.HintCursor = e.OldHintCursor;
            e.Bg.AllocOffset = e.OldAllocOffset;
            e.Bg.Dirty = e.OldDirty;
        }
        _opAllocUndo.Clear();
    }

    private void CaptureFallbackSnapshotIfTracking()
    {
        if (_opUndoActive && _opFallbackSnap is null)
            _opFallbackSnap = CreateSnapshot();
    }

    public static SpaceAllocator Create(BtrfsFileSystem fs, FsSnapshot snap)
    {
        long t0 = Stopwatch.GetTimestamp();
        var bgs = fs.LoadBlockGroupsFromSnapshot(snap);
        bgs.Sort((a, b) => a.Start.CompareTo(b.Start));
        var groups = new List<BlockGroupState>(bgs.Count);
        foreach (var bg in bgs)
            groups.Add(new BlockGroupState(bg));

        var alloc = new SpaceAllocator(fs, groups);

        bool canUseFst = snap.HasFreeSpace &&
                         (snap.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTree) != 0 &&
                         (snap.Sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTreeValid) != 0 &&
                         snap.FreeSpaceRoot.Bytenr != 0;

        string source;
        long nodesRead;
        bool fallback = false;
        string? fallbackReason = null;

        if (canUseFst)
        {
            if (TryInitFromFreeSpaceTree(fs, snap, alloc, out nodesRead, out fallbackReason))
            {
                source = "free_space_tree";
            }
            else
            {
                // Reset any partial state populated during the failed FST pass and fall back cleanly to EXTENT_TREE.
                foreach (var bg in alloc.Groups)
                {
                    bg.Allocated.Clear();
                    bg.HintCursor = bg.Item.Start;
                }
                InitFromExtentTree(fs, snap, alloc, out long extNodesRead);
                nodesRead += extNodesRead;
                source = "extent_tree_fallback";
                fallback = true;
            }
        }
        else
        {
            InitFromExtentTree(fs, snap, alloc, out nodesRead);
            source = "extent_tree";
        }

        if (fs.IsZoned)
        {
            foreach (var bg in alloc.Groups)
                BtrfsZoned.InitBlockGroupState(fs, snap.ChunksMap, bg);
        }

        long elapsedTicks = Stopwatch.GetTimestamp() - t0;
        Volatile.Write(ref fs.Metrics.SpaceAllocInitTicks, elapsedTicks);
        Volatile.Write(ref fs.Metrics.SpaceAllocSource, source);
        Volatile.Write(ref fs.Metrics.SpaceAllocNodesRead, nodesRead);
        Volatile.Write(ref fs.Metrics.SpaceAllocBgCount, alloc.Groups.Count);
        fs.Options.EventLog?.LogSpaceAllocatorInitialized(
            source,
            alloc.Groups.Count,
            nodesRead,
            BtrfsMetrics.ToMilliseconds(elapsedTicks),
            fallback,
            fallbackReason);

        return alloc;
    }

    internal static SpaceAllocator CreateFromExtentTree(BtrfsFileSystem fs, FsSnapshot snap, out long nodesRead)
    {
        var bgs = fs.LoadBlockGroupsFromSnapshot(snap);
        bgs.Sort((a, b) => a.Start.CompareTo(b.Start));
        var groups = new List<BlockGroupState>(bgs.Count);
        foreach (var bg in bgs)
            groups.Add(new BlockGroupState(bg));

        var alloc = new SpaceAllocator(fs, groups);
        InitFromExtentTree(fs, snap, alloc, out nodesRead);
        return alloc;
    }

    private static void InitFromExtentTree(BtrfsFileSystem fs, FsSnapshot snap, SpaceAllocator alloc, out long nodesRead)
    {
        ulong nodeSize = snap.Sb.NodeSize;
        var minKey = new DiskKey(0, 0, 0);
        var maxKey = new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue);
        fs.ScanRangeSnapCounted(snap, snap.ExtentRoot.Bytenr, minKey, maxKey, item =>
        {
            ulong length;
            if (item.Key.Type == BtrfsConstants.ExtentItemKey)
                length = item.Key.Offset;
            else if (item.Key.Type == BtrfsConstants.MetadataItemKey)
                length = nodeSize;
            else
                return true;

            var bg = alloc.FindBg(item.Key.ObjectId)
                ?? throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: extent at 0x{item.Key.ObjectId:x} (len {length}) has no matching block group");
            InsertIntervalInPlace(bg.Allocated, new ByteInterval(item.Key.ObjectId, item.Key.ObjectId + length));
            return true;
        }, out nodesRead);

        foreach (var bg in alloc.Groups)
        {
            ulong sum = 0;
            foreach (var iv in bg.Allocated)
                sum += iv.End - iv.Start;
            bg.Item.Used = sum;
            bg.HintCursor = bg.Allocated.Count > 0 ? bg.Allocated[^1].End : bg.Item.Start;
        }
    }

    private struct FstBgAccum
    {
        public bool InfoFound;
        public uint RecordedExtentCount;
        public uint RecordedFlags;
        public List<ByteInterval> FreeIntervals;
    }

    private static bool TryInitFromFreeSpaceTree(
        BtrfsFileSystem fs,
        FsSnapshot snap,
        SpaceAllocator alloc,
        out long nodesRead,
        out string? failureReason)
    {
        nodesRead = 0;
        failureReason = null;

        ulong sectorSize = snap.Sb.SectorSize;
        if (sectorSize == 0)
        {
            failureReason = "invalid superblock sectorSize=0";
            return false;
        }

        int bgCount = alloc.Groups.Count;
        var accums = new FstBgAccum[bgCount];
        for (int i = 0; i < bgCount; i++)
            accums[i].FreeIntervals = [];

        string? scanError = null;
        int hintBgIdx = 0;

        int LocateBgIndex(ulong addr)
        {
            if (bgCount == 0) return -1;
            if (hintBgIdx < bgCount)
            {
                var h = alloc.Groups[hintBgIdx];
                if (addr >= h.Item.Start && addr < h.Item.Start + h.Item.Length)
                    return hintBgIdx;
                if (hintBgIdx + 1 < bgCount)
                {
                    var next = alloc.Groups[hintBgIdx + 1];
                    if (addr >= next.Item.Start && addr < next.Item.Start + next.Item.Length)
                    {
                        hintBgIdx++;
                        return hintBgIdx;
                    }
                }
            }

            int lo = 0, hi = bgCount;
            while (lo < hi)
            {
                int mid = lo + ((hi - lo) >> 1);
                if (alloc.Groups[mid].Item.Start <= addr) lo = mid + 1;
                else hi = mid;
            }
            int idx = lo - 1;
            if (idx < 0) return -1;
            var bg = alloc.Groups[idx];
            if (addr >= bg.Item.Start && addr < bg.Item.Start + bg.Item.Length)
            {
                hintBgIdx = idx;
                return idx;
            }
            return -1;
        }

        try
        {
            var minKey = new DiskKey(0, 0, 0);
            var maxKey = new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue);
            fs.ScanRangeSnapCounted(snap, snap.FreeSpaceRoot.Bytenr, minKey, maxKey, item =>
            {
                switch (item.Key.Type)
                {
                    case BtrfsConstants.FreeSpaceInfoKey:
                    {
                        int bgIdx = LocateBgIndex(item.Key.ObjectId);
                        if (bgIdx < 0)
                        {
                            scanError = $"FREE_SPACE_INFO at 0x{item.Key.ObjectId:x} has no matching block group";
                            return false;
                        }
                        var bg = alloc.Groups[bgIdx];
                        if (item.Key.ObjectId != bg.Item.Start || item.Key.Offset != bg.Item.Length)
                        {
                            scanError = $"FREE_SPACE_INFO [0x{item.Key.ObjectId:x}, +0x{item.Key.Offset:x}) mismatches BG [0x{bg.Item.Start:x}, +0x{bg.Item.Length:x})";
                            return false;
                        }
                        if (item.Length < BtrfsConstants.FreeSpaceInfoSize)
                        {
                            scanError = $"FREE_SPACE_INFO for BG 0x{bg.Item.Start:x} truncated (len={item.Length})";
                            return false;
                        }
                        if (accums[bgIdx].InfoFound)
                        {
                            scanError = $"duplicate FREE_SPACE_INFO for BG 0x{bg.Item.Start:x}";
                            return false;
                        }
                        accums[bgIdx].InfoFound = true;
                        accums[bgIdx].RecordedExtentCount = BinaryPrimitives.ReadUInt32LittleEndian(item.Span[0..4]);
                        accums[bgIdx].RecordedFlags = BinaryPrimitives.ReadUInt32LittleEndian(item.Span[4..8]);
                        return true;
                    }
                    case BtrfsConstants.FreeSpaceExtentKey:
                    {
                        ulong start = item.Key.ObjectId;
                        ulong len = item.Key.Offset;
                        if (len == 0 || (start % sectorSize) != 0 || (len % sectorSize) != 0 || start > ulong.MaxValue - len)
                        {
                            scanError = $"FREE_SPACE_EXTENT [0x{start:x}, +0x{len:x}) misaligned or invalid";
                            return false;
                        }
                        int bgIdx = LocateBgIndex(start);
                        if (bgIdx < 0)
                        {
                            scanError = $"FREE_SPACE_EXTENT 0x{start:x} has no matching block group";
                            return false;
                        }
                        var bg = alloc.Groups[bgIdx];
                        ulong bgEnd = bg.Item.Start + bg.Item.Length;
                        ulong end = start + len;
                        if (end > bgEnd)
                        {
                            scanError = $"FREE_SPACE_EXTENT [0x{start:x}, 0x{end:x}) exceeds BG end 0x{bgEnd:x}";
                            return false;
                        }
                        var freeList = accums[bgIdx].FreeIntervals;
                        if (freeList.Count > 0 && freeList[^1].End > start)
                        {
                            scanError = $"overlapping FREE_SPACE_EXTENT at 0x{start:x} in BG 0x{bg.Item.Start:x}";
                            return false;
                        }
                        InsertIntervalInPlace(freeList, new ByteInterval(start, end));
                        return true;
                    }
                    case BtrfsConstants.FreeSpaceBitmapKey:
                    {
                        ulong rangeStart = item.Key.ObjectId;
                        ulong rangeLen = item.Key.Offset;
                        if (rangeLen == 0 || (rangeStart % sectorSize) != 0 || (rangeLen % sectorSize) != 0 || rangeStart > ulong.MaxValue - rangeLen)
                        {
                            scanError = $"FREE_SPACE_BITMAP [0x{rangeStart:x}, +0x{rangeLen:x}) misaligned or invalid";
                            return false;
                        }
                        int bgIdx = LocateBgIndex(rangeStart);
                        if (bgIdx < 0)
                        {
                            scanError = $"FREE_SPACE_BITMAP 0x{rangeStart:x} has no matching block group";
                            return false;
                        }
                        var bg = alloc.Groups[bgIdx];
                        ulong bgEnd = bg.Item.Start + bg.Item.Length;
                        ulong rangeEnd = rangeStart + rangeLen;
                        if (rangeEnd > bgEnd)
                        {
                            scanError = $"FREE_SPACE_BITMAP [0x{rangeStart:x}, 0x{rangeEnd:x}) exceeds BG end 0x{bgEnd:x}";
                            return false;
                        }
                        ulong requiredBits = rangeLen / sectorSize;
                        if ((ulong)item.Span.Length * 8UL < requiredBits)
                        {
                            scanError = $"FREE_SPACE_BITMAP [0x{rangeStart:x}, +0x{rangeLen:x}) truncated ({item.Span.Length} bytes for {requiredBits} bits)";
                            return false;
                        }
                        var freeList = accums[bgIdx].FreeIntervals;
                        if (freeList.Count > 0 && freeList[^1].End > rangeStart)
                        {
                            scanError = $"overlapping FREE_SPACE_BITMAP at 0x{rangeStart:x} in BG 0x{bg.Item.Start:x}";
                            return false;
                        }
                        DecodeFreeSpaceBitmap(rangeStart, rangeLen, item.Span, sectorSize, freeList);
                        return true;
                    }
                    default:
                        scanError = $"unexpected FREE_SPACE_TREE key type {item.Key.Type} at 0x{item.Key.ObjectId:x}";
                        return false;
                }
            }, out nodesRead);
        }
        catch (Exception ex)
        {
            failureReason = $"FREE_SPACE_TREE read failed: {ex.Message}";
            return false;
        }

        if (scanError is not null)
        {
            failureReason = scanError;
            return false;
        }

        // Complement free intervals -> Allocated intervals for every BG and strictly reconcile
        // FREE_SPACE_INFO.ExtentCount AND sum(Allocated) == bg.Item.Used!
        for (int i = 0; i < bgCount; i++)
        {
            var bg = alloc.Groups[i];
            ref readonly var acc = ref accums[i];
            if (!acc.InfoFound)
            {
                failureReason = $"missing FREE_SPACE_INFO for BG 0x{bg.Item.Start:x}";
                return false;
            }

            var freeIvs = acc.FreeIntervals;
            if ((uint)freeIvs.Count != acc.RecordedExtentCount)
            {
                failureReason = $"FREE_SPACE_INFO extent_count mismatch for BG 0x{bg.Item.Start:x} (recorded={acc.RecordedExtentCount}, decoded={freeIvs.Count})";
                return false;
            }

            ulong bgStart = bg.Item.Start;
            ulong bgEnd = bgStart + bg.Item.Length;
            ulong cur = bgStart;
            ulong allocSum = 0;

            for (int f = 0; f < freeIvs.Count; f++)
            {
                var fv = freeIvs[f];
                if (fv.Start < cur || fv.End > bgEnd || fv.End <= fv.Start)
                {
                    failureReason = $"invalid free interval [0x{fv.Start:x}, 0x{fv.End:x}) in BG 0x{bgStart:x}";
                    return false;
                }
                if (fv.Start > cur)
                {
                    bg.Allocated.Add(new ByteInterval(cur, fv.Start));
                    allocSum += fv.Start - cur;
                }
                cur = fv.End;
            }
            if (cur < bgEnd)
            {
                bg.Allocated.Add(new ByteInterval(cur, bgEnd));
                allocSum += bgEnd - cur;
            }

            if (allocSum != bg.Item.Used)
            {
                failureReason = $"BG 0x{bgStart:x} allocated sum mismatch (fst_complement={allocSum}, bg_used={bg.Item.Used})";
                return false;
            }

            bg.HintCursor = bg.Allocated.Count > 0 ? bg.Allocated[^1].End : bgStart;
        }

        return true;
    }

    internal static void DecodeFreeSpaceBitmap(ulong rangeStart, ulong rangeLen, ReadOnlySpan<byte> bitmap, ulong sectorSize, List<ByteInterval> dest)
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
                InsertIntervalInPlace(dest, new ByteInterval(runStart, rangeStart + bit * sectorSize));
                inRun = false;
            }
        }
        if (inRun)
            InsertIntervalInPlace(dest, new ByteInterval(runStart, rangeStart + maxBits * sectorSize));
    }

    public SpaceAllocatorSnapshot CreateSnapshot()
    {
        var list = new List<BlockGroupStateSnapshot>(Groups.Count);
        foreach (var bg in Groups)
            list.Add(bg.CreateSnapshot());
        return new SpaceAllocatorSnapshot { Groups = list };
    }

    public void RestoreSnapshot(SpaceAllocatorSnapshot snap)
    {
        Groups.Clear();
        foreach (var g in snap.Groups)
        {
            var bg = new BlockGroupState(new BlockGroupItem
            {
                Start = g.Start,
                Length = g.Length,
                Used = g.Used,
                ChunkObjectId = g.ChunkObjectId,
                Flags = g.Flags,
            })
            {
                Allocated = [.. g.Allocated],
                Pinned = [.. g.Pinned],
                PinnedByGen = [.. g.PinnedByGen],
                HintCursor = g.HintCursor,
                Dirty = g.Dirty,
                IsSequential = g.IsSequential,
                AllocOffset = g.AllocOffset,
                ZoneCapacity = g.ZoneCapacity,
            };
            Groups.Add(bg);
        }
    }

    /// <summary>
    /// Releases pinned extents ONLY after both superblock barriers have completed AND no active reader
    /// holds a snapshot lease at or below the generation in which the extent was freed.
    /// </summary>
    public void OnCommitSucceeded(ulong minActiveReaderGen = ulong.MaxValue)
    {
        foreach (var bg in Groups)
        {
            if (bg.PinnedByGen.Count > 0)
            {
                bool anyReleased = false;
                var kept = new List<PinnedExtent>();
                ulong earliestFreed = ulong.MaxValue;

                foreach (var pe in bg.PinnedByGen)
                {
                    if (pe.FreedAtGen < minActiveReaderGen)
                    {
                        anyReleased = true;
                        if (pe.Interval.Start < earliestFreed)
                            earliestFreed = pe.Interval.Start;
                    }
                    else
                    {
                        kept.Add(pe);
                    }
                }

                if (anyReleased)
                {
                    bg.PinnedByGen = kept;
                    bg.Pinned.Clear();
                    foreach (var pe in kept)
                        InsertIntervalInPlace(bg.Pinned, pe.Interval);
                    if (earliestFreed < bg.HintCursor)
                        bg.HintCursor = earliestFreed;
                }
            }
            else if (bg.Pinned.Count > 0 && minActiveReaderGen == ulong.MaxValue)
            {
                ulong firstFreed = bg.Pinned[0].Start;
                if (firstFreed < bg.HintCursor)
                    bg.HintCursor = firstFreed;
                bg.Pinned.Clear();
            }
            bg.Dirty = false;
        }
    }

    /// <summary>
    /// Clears only the Dirty flags on all block groups once in-memory BGT/FST convergence finishes,
    /// keeping all Pinned extents strictly protected until post-superblock disk barriers complete.
    /// </summary>
    public void ClearDirtyFlags()
    {
        foreach (var bg in Groups)
            bg.Dirty = false;
    }

    public void ReleasePinnedForReaders(ulong minActiveReaderGen, ulong maxFreedAtGen = ulong.MaxValue)
    {
        foreach (var bg in Groups)
        {
            if (bg.PinnedByGen.Count == 0)
                continue;
            bool anyReleased = false;
            var kept = new List<PinnedExtent>();
            ulong earliestFreed = ulong.MaxValue;
            foreach (var pe in bg.PinnedByGen)
            {
                if (pe.FreedAtGen <= maxFreedAtGen && pe.FreedAtGen < minActiveReaderGen)
                {
                    anyReleased = true;
                    if (pe.Interval.Start < earliestFreed)
                        earliestFreed = pe.Interval.Start;
                }
                else
                {
                    kept.Add(pe);
                }
            }
            if (anyReleased)
            {
                bg.PinnedByGen = kept;
                bg.Pinned.Clear();
                foreach (var pe in kept)
                    InsertIntervalInPlace(bg.Pinned, pe.Interval);
                if (earliestFreed < bg.HintCursor)
                    bg.HintCursor = earliestFreed;
            }
        }
    }

    /// <summary>
    /// Collects all pinned extents whose FreedAtGen is at or below <paramref name="maxGenInclusive"/>
    /// (covering both unsynced pins and active-reader pins).
    /// </summary>
    public List<PinnedExtent> CollectPinnedUpToGen(ulong maxGenInclusive)
    {
        var result = new List<PinnedExtent>();
        foreach (var bg in Groups)
        {
            foreach (var pe in bg.PinnedByGen)
            {
                if (pe.FreedAtGen <= maxGenInclusive)
                    result.Add(pe);
            }
        }
        return result;
    }

    /// <summary>
    /// Re-applies preserved pinned extents onto a freshly rebuilt SpaceAllocator so extents protected by
    /// either an unsynced superblock generation or an active reader lease can never be reallocated.
    /// </summary>
    public void RestorePinnedExtents(IEnumerable<PinnedExtent> pinnedExtents)
    {
        foreach (var pe in pinnedExtents)
        {
            var bg = FindBg(pe.Interval.Start);
            if (bg is null)
                continue;
            InsertIntervalInPlace(bg.Pinned, pe.Interval);
            bg.PinnedByGen.Add(pe);
        }
    }

    /// <summary>
    /// Computes free intervals inside <paramref name="bg"/> excluding BOTH Allocated AND Pinned ranges
    /// (used by explicit DiscardFreeSpace so unsynced or reader-pinned ranges are never trimmed).
    /// </summary>
    public static List<ByteInterval> FreeSpaceIntervalsExcludingPinned(BlockGroupState bg)
    {
        ulong bgStart = bg.Item.Start;
        ulong bgEnd = bg.Item.Start + bg.Item.Length;
        List<ByteInterval> busy = bg.Pinned.Count == 0
            ? bg.Allocated
            : UnionIntervals(bg.Allocated, bg.Pinned);

        var free = new List<ByteInterval>(busy.Count + 1);
        ulong cur = bgStart;
        foreach (var iv in busy)
        {
            if (iv.Start > cur)
                free.Add(new ByteInterval(cur, iv.Start));
            if (iv.End > cur)
                cur = iv.End;
        }
        if (cur < bgEnd)
            free.Add(new ByteInterval(cur, bgEnd));
        return free;
    }

    /// <summary>
    /// Intersects a candidate logical range [logicalStart, logicalStart + length) against the live
    /// BlockGroupState's free space (excluding BOTH Allocated AND Pinned intervals).
    /// Returns only sub-ranges that are provably unallocated AND unprotected by any pin.
    /// Returns empty if the owning block group was removed or the range falls outside it.
    /// </summary>
    public List<ByteInterval> ClipRangeToFreeExcludingPinned(ulong logicalStart, ulong length)
    {
        var result = new List<ByteInterval>();
        if (length == 0)
            return result;

        var bg = FindBg(logicalStart);
        if (bg is null)
            return result;

        ulong bgEnd = bg.Item.Start + bg.Item.Length;
        ulong rangeEnd = logicalStart <= ulong.MaxValue - length ? logicalStart + length : ulong.MaxValue;
        if (rangeEnd > bgEnd)
            rangeEnd = bgEnd;
        if (rangeEnd <= logicalStart)
            return result;

        List<ByteInterval> busy = bg.Pinned.Count == 0
            ? bg.Allocated
            : UnionIntervals(bg.Allocated, bg.Pinned);

        ulong cur = logicalStart;
        // Binary search for first busy interval with End > cur.
        int lo = 0, hi = busy.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (busy[mid].End <= cur) lo = mid + 1;
            else hi = mid;
        }

        for (int i = lo; i < busy.Count && cur < rangeEnd; i++)
        {
            var iv = busy[i];
            if (iv.Start >= rangeEnd)
                break;
            if (iv.Start > cur)
                result.Add(new ByteInterval(cur, iv.Start));
            if (iv.End > cur)
                cur = iv.End;
        }
        if (cur < rangeEnd)
            result.Add(new ByteInterval(cur, rangeEnd));

        return result;
    }

    public ulong TotalPinnedBytes()
    {
        ulong sum = 0;
        foreach (var bg in Groups)
        {
            foreach (var iv in bg.Pinned)
                sum += iv.End - iv.Start;
        }
        return sum;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public BlockGroupState? FindBg(ulong addr)
    {
        int lo = 0, hi = Groups.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (Groups[mid].Item.Start <= addr) lo = mid + 1;
            else hi = mid;
        }
        int idx = lo - 1;
        if (idx < 0) return null;
        var bg = Groups[idx];
        return addr >= bg.Item.Start && addr < bg.Item.Start + bg.Item.Length ? bg : null;
    }

    public BlockGroupState AddBg(BlockGroupItem item, ChunkMap? chunks = null)
    {
        CaptureFallbackSnapshotIfTracking();
        var bg = new BlockGroupState(item) { Dirty = true };
        if (_fs.IsZoned && chunks is not null)
            BtrfsZoned.InitBlockGroupState(_fs, chunks, bg);
        int lo = 0, hi = Groups.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (Groups[mid].Item.Start < item.Start) lo = mid + 1;
            else hi = mid;
        }
        Groups.Insert(lo, bg);
        return bg;
    }

    public bool RemoveBg(ulong start)
    {
        for (int i = 0; i < Groups.Count; i++)
        {
            if (Groups[i].Item.Start == start)
            {
                CaptureFallbackSnapshotIfTracking();
                Groups.RemoveAt(i);
                return true;
            }
        }
        return false;
    }

    public ulong TotalUsedBytes()
    {
        ulong total = 0;
        foreach (var bg in Groups)
            total += bg.Item.Used;
        return total;
    }

    private static bool OverlapsSuperblock(ChunkMap chunks, ulong logical, ulong length) =>
        chunks.OverlapsSuperblock(logical, length);

    public bool HasSpaceFor(ulong requiredType, ulong minBytes, HashSet<ulong>? excludedBgs = null, ulong? requiredProfile = null)
    {
        foreach (var bg in Groups)
        {
            if ((bg.Item.Flags & requiredType) == 0) continue;
            if (excludedBgs is not null && excludedBgs.Contains(bg.Item.Start)) continue;
            if (requiredProfile.HasValue && (bg.Item.Flags & BtrfsConstants.BlockGroupProfileMask) != requiredProfile.Value) continue;
            if (_fs.IsZoned)
            {
                ulong capLen = bg.ZoneCapacity > 0 ? bg.ZoneCapacity : bg.Item.Length;
                if (bg.AllocOffset <= capLen && capLen - bg.AllocOffset >= minBytes)
                    return true;
            }
            else if (bg.Item.Length >= bg.Item.Used && bg.Item.Length - bg.Item.Used >= minBytes)
            {
                return true;
            }
        }
        return false;
    }

    public ulong AllocRange(
        ChunkMap chunks,
        ulong requiredType,
        ulong length,
        ulong align,
        uint sectorSize,
        HashSet<ulong>? excludedBgs = null,
        ulong? requiredProfile = null)
    {
        if (align == 0) align = sectorSize;
        foreach (var bg in Groups)
        {
            if ((bg.Item.Flags & requiredType) == 0)
                continue;
            if (excludedBgs is not null && excludedBgs.Contains(bg.Item.Start))
                continue;
            if (requiredProfile.HasValue && (bg.Item.Flags & BtrfsConstants.BlockGroupProfileMask) != requiredProfile.Value)
                continue;
            if (_fs.IsZoned)
            {
                ulong capLen = bg.ZoneCapacity > 0 ? bg.ZoneCapacity : bg.Item.Length;
                ulong zBgStart = bg.Item.Start;
                ulong cursor = AlignUp(zBgStart + bg.AllocOffset, align);
                if (cursor < zBgStart || cursor + length > zBgStart + capLen)
                    continue;
                if (_opUndoActive && _opFallbackSnap is null)
                    _opAllocUndo.Add(new AllocUndoEntry(bg, cursor, length, bg.Item.Used, bg.HintCursor, bg.AllocOffset, bg.Dirty));
                InsertIntervalInPlace(bg.Allocated, new ByteInterval(cursor, cursor + length));
                bg.Item.Used += length;
                bg.AllocOffset = (cursor + length) - zBgStart;
                bg.HintCursor = cursor + length;
                bg.Dirty = true;
                return cursor;
            }
            if (bg.Item.Length - bg.Item.Used < length)
                continue;

            ulong bgStart = bg.Item.Start;
            ulong bgEnd = bg.Item.Start + bg.Item.Length;

            // Try starting from HintCursor first (O(1) tail fast-path), then wrap around from bgStart.
            ulong hint = Math.Clamp(bg.HintCursor, bgStart, bgEnd);
            if (TryFindFreeGap(bg, chunks, hint, bgEnd, length, align, out ulong found) ||
                (hint > bgStart && TryFindFreeGap(bg, chunks, bgStart, Math.Min(bgEnd, hint + length), length, align, out found)))
            {
                if (_opUndoActive && _opFallbackSnap is null)
                    _opAllocUndo.Add(new AllocUndoEntry(bg, found, length, bg.Item.Used, bg.HintCursor, bg.AllocOffset, bg.Dirty));
                InsertIntervalInPlace(bg.Allocated, new ByteInterval(found, found + length));
                bg.Item.Used += length;
                bg.HintCursor = found + length;
                bg.Dirty = true;
                return found;
            }
        }
        throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: no space to allocate {length} bytes for {BtrfsFormatting.BlockGroupFlagsString(requiredType)}");
    }

    private bool TryFindFreeGap(BlockGroupState bg, ChunkMap chunks, ulong scanStart, ulong scanEnd, ulong length, ulong align, out ulong result)
    {
        ulong cursor = AlignUp(scanStart, align);
        if (cursor + length > scanEnd)
        {
            result = 0;
            return false;
        }

        // Fast path when Pinned is empty (common for DATA allocations).
        List<ByteInterval> busy = bg.Pinned.Count == 0
            ? bg.Allocated
            : UnionIntervals(bg.Allocated, bg.Pinned);

        // Binary search to first busy interval whose End > cursor.
        int lo = 0, hi = busy.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (busy[mid].End <= cursor) lo = mid + 1;
            else hi = mid;
        }

        int busyIdx = lo;
        while (cursor + length <= scanEnd)
        {
            while (busyIdx < busy.Count && busy[busyIdx].End <= cursor)
                busyIdx++;
            if (busyIdx < busy.Count && busy[busyIdx].Start < cursor + length)
            {
                cursor = AlignUp(busy[busyIdx].End, align);
                continue;
            }
            if (OverlapsSuperblock(chunks, cursor, length))
            {
                cursor = AlignUp(cursor + BtrfsConstants.SuperblockSize, align);
                continue;
            }
            result = cursor;
            return true;
        }

        result = 0;
        return false;
    }

    public void FreeRange(ulong addr, ulong length, bool pin, ulong freedAtGen = 0)
    {
        var bg = FindBg(addr)
            ?? throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: freeRange 0x{addr:x} len {length}: no owning block group");
        CaptureFallbackSnapshotIfTracking();
        var iv = new ByteInterval(addr, addr + length);
        ulong removed = RemoveIntervalInPlace(bg.Allocated, iv);
        if (removed > 0)
        {
            bg.Item.Used = bg.Item.Used >= removed ? bg.Item.Used - removed : 0;
            bg.Dirty = true;
        }
        if (pin)
        {
            InsertIntervalInPlace(bg.Pinned, iv);
            bg.PinnedByGen.Add(new PinnedExtent(freedAtGen, iv));
        }
        else if (addr < bg.HintCursor)
        {
            bg.HintCursor = addr;
        }
    }

    public bool TryReserveExactRange(ulong addr, ulong length)
    {
        var bg = FindBg(addr);
        if (bg is null || addr + length > bg.Item.Start + bg.Item.Length)
            return false;
        ulong end = addr + length;
        foreach (var iv in bg.Allocated)
        {
            if (iv.Start < end && iv.End > addr)
                return false;
        }
        foreach (var iv in bg.Pinned)
        {
            if (iv.Start < end && iv.End > addr)
                return false;
        }
        CaptureFallbackSnapshotIfTracking();
        InsertIntervalInPlace(bg.Allocated, new ByteInterval(addr, end));
        bg.Item.Used += length;
        bg.Dirty = true;
        return true;
    }

    public static List<ByteInterval> FreeSpaceIntervals(BlockGroupState bg)
    {
        ulong bgStart = bg.Item.Start;
        ulong bgEnd = bg.Item.Start + bg.Item.Length;
        var free = new List<ByteInterval>(bg.Allocated.Count + 1);
        ulong cur = bgStart;
        foreach (var iv in bg.Allocated)
        {
            if (iv.Start > cur)
                free.Add(new ByteInterval(cur, iv.Start));
            if (iv.End > cur)
                cur = iv.End;
        }
        if (cur < bgEnd)
            free.Add(new ByteInterval(cur, bgEnd));
        return free;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static ulong AlignUp(ulong v, ulong align)
    {
        if (align <= 1) return v;
        return ((v + align - 1) / align) * align;
    }

    /// <summary>
    /// In-place interval insert with O(1) tail-append/merge fast path and binary search for interior inserts.
    /// </summary>
    public static void InsertIntervalInPlace(List<ByteInterval> list, ByteInterval iv)
    {
        if (iv.End <= iv.Start) return;
        int n = list.Count;
        if (n == 0)
        {
            list.Add(iv);
            return;
        }

        // O(1) fast path: sequential allocation at the end of the block group.
        var last = list[n - 1];
        if (iv.Start > last.End)
        {
            list.Add(iv);
            return;
        }
        if (iv.Start >= last.Start)
        {
            if (iv.End > last.End)
                list[n - 1] = new ByteInterval(last.Start, iv.End);
            return;
        }

        // Binary search for first interval with End >= iv.Start.
        int lo = 0, hi = n;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (list[mid].End < iv.Start) lo = mid + 1;
            else hi = mid;
        }

        int mergeStart = lo;
        int mergeEnd = lo;
        ulong newStart = iv.Start;
        ulong newEnd = iv.End;
        while (mergeEnd < n && list[mergeEnd].Start <= newEnd)
        {
            if (list[mergeEnd].Start < newStart) newStart = list[mergeEnd].Start;
            if (list[mergeEnd].End > newEnd) newEnd = list[mergeEnd].End;
            mergeEnd++;
        }

        var merged = new ByteInterval(newStart, newEnd);
        if (mergeStart == mergeEnd)
        {
            list.Insert(mergeStart, merged);
        }
        else
        {
            list[mergeStart] = merged;
            int extra = mergeEnd - mergeStart - 1;
            if (extra > 0)
                list.RemoveRange(mergeStart + 1, extra);
        }
    }

    /// <summary>
    /// In-place interval subtraction using binary search; returns total bytes removed.
    /// </summary>
    public static ulong RemoveIntervalInPlace(List<ByteInterval> list, ByteInterval iv)
    {
        if (iv.End <= iv.Start || list.Count == 0) return 0;

        int lo = 0, hi = list.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (list[mid].End <= iv.Start) lo = mid + 1;
            else hi = mid;
        }

        ulong removed = 0;
        int i = lo;
        while (i < list.Count && list[i].Start < iv.End)
        {
            var cur = list[i];
            ulong ovStart = Math.Max(cur.Start, iv.Start);
            ulong ovEnd = Math.Min(cur.End, iv.End);
            removed += ovEnd - ovStart;

            bool hasLeft = cur.Start < iv.Start;
            bool hasRight = cur.End > iv.End;

            if (hasLeft && hasRight)
            {
                list[i] = new ByteInterval(cur.Start, iv.Start);
                list.Insert(i + 1, new ByteInterval(iv.End, cur.End));
                return removed;
            }
            if (hasLeft)
            {
                list[i] = new ByteInterval(cur.Start, iv.Start);
                i++;
            }
            else if (hasRight)
            {
                list[i] = new ByteInterval(iv.End, cur.End);
                i++;
            }
            else
            {
                list.RemoveAt(i);
            }
        }
        return removed;
    }

    public static List<ByteInterval> InsertInterval(List<ByteInterval> list, ByteInterval iv)
    {
        InsertIntervalInPlace(list, iv);
        return list;
    }

    public static List<ByteInterval> UnionIntervals(List<ByteInterval> a, List<ByteInterval> b)
    {
        if (b.Count == 0) return a;
        if (a.Count == 0) return b;
        var merged = new List<ByteInterval>(a.Count + b.Count);
        int ia = 0, ib = 0;
        while (ia < a.Count || ib < b.Count)
        {
            ByteInterval next;
            if (ib >= b.Count || (ia < a.Count && a[ia].Start <= b[ib].Start))
                next = a[ia++];
            else
                next = b[ib++];

            if (merged.Count == 0 || merged[^1].End < next.Start)
                merged.Add(next);
            else if (next.End > merged[^1].End)
                merged[^1] = new ByteInterval(merged[^1].Start, next.End);
        }
        return merged;
    }
}
