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

    public BlockGroupState(BlockGroupItem item)
    {
        Item = item;
        HintCursor = item.Start;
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
        Dirty);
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
    bool Dirty);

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

    private SpaceAllocator(BtrfsFileSystem fs, List<BlockGroupState> groups)
    {
        _fs = fs;
        Groups = groups;
    }

    public static SpaceAllocator Create(BtrfsFileSystem fs, FsSnapshot snap)
    {
        var bgs = fs.LoadBlockGroupsFromSnapshot(snap);
        bgs.Sort((a, b) => a.Start.CompareTo(b.Start));
        var groups = new List<BlockGroupState>(bgs.Count);
        foreach (var bg in bgs)
            groups.Add(new BlockGroupState(bg));

        var alloc = new SpaceAllocator(fs, groups);

        ulong nodeSize = snap.Sb.NodeSize;
        var minKey = new DiskKey(0, 0, 0);
        var maxKey = new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue);
        fs.ScanRangeSnap(snap, snap.ExtentRoot.Bytenr, minKey, maxKey, item =>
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
        });

        foreach (var bg in alloc.Groups)
        {
            ulong sum = 0;
            foreach (var iv in bg.Allocated)
                sum += iv.End - iv.Start;
            bg.Item.Used = sum;
            bg.HintCursor = bg.Allocated.Count > 0 ? bg.Allocated[^1].End : bg.Item.Start;
        }
        return alloc;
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

    public void ReleasePinnedForReaders(ulong minActiveReaderGen)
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

    public BlockGroupState AddBg(BlockGroupItem item)
    {
        var bg = new BlockGroupState(item) { Dirty = true };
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
            if (bg.Item.Length - bg.Item.Used < length)
                continue;

            ulong bgStart = bg.Item.Start;
            ulong bgEnd = bg.Item.Start + bg.Item.Length;

            // Try starting from HintCursor first (O(1) tail fast-path), then wrap around from bgStart.
            ulong hint = Math.Clamp(bg.HintCursor, bgStart, bgEnd);
            if (TryFindFreeGap(bg, chunks, hint, bgEnd, length, align, out ulong found) ||
                (hint > bgStart && TryFindFreeGap(bg, chunks, bgStart, Math.Min(bgEnd, hint + length), length, align, out found)))
            {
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
