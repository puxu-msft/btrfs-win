namespace BtrfsWin.Core.Btrfs;

internal readonly record struct ByteInterval(ulong Start, ulong End);

internal sealed class BlockGroupState
{
    public BlockGroupItem Item { get; }
    public List<ByteInterval> Allocated { get; set; } = [];
    public List<ByteInterval> Pinned { get; set; } = [];
    public bool Dirty { get; set; }

    public BlockGroupState(BlockGroupItem item)
    {
        Item = item;
    }
}

internal sealed class SpaceAllocator
{
    private readonly BtrfsFileSystem _fs;
    public List<BlockGroupState> Groups { get; }

    private SpaceAllocator(BtrfsFileSystem fs, List<BlockGroupState> groups)
    {
        _fs = fs;
        Groups = groups;
    }

    public static SpaceAllocator Create(BtrfsFileSystem fs)
    {
        var bgs = fs.LoadBlockGroupsLocked();
        bgs.Sort((a, b) => a.Start.CompareTo(b.Start));
        var groups = new List<BlockGroupState>(bgs.Count);
        foreach (var bg in bgs)
            groups.Add(new BlockGroupState(bg));

        var alloc = new SpaceAllocator(fs, groups);

        ulong nodeSize = fs.Sb.NodeSize;
        var minKey = new DiskKey(0, 0, 0);
        var maxKey = new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue);
        fs.ScanRange(fs.ExtentRoot.Bytenr, minKey, maxKey, item =>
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
            bg.Allocated = InsertInterval(bg.Allocated, new ByteInterval(item.Key.ObjectId, item.Key.ObjectId + length));
            return true;
        });

        foreach (var bg in alloc.Groups)
        {
            ulong sum = 0;
            foreach (var iv in bg.Allocated)
                sum += iv.End - iv.Start;
            bg.Item.Used = sum;
        }
        return alloc;
    }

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

    public ulong TotalUsedBytes()
    {
        ulong total = 0;
        foreach (var bg in Groups)
            total += bg.Item.Used;
        return total;
    }

    private bool OverlapsSuperblock(ulong logical, ulong length)
    {
        long[] offsets;
        try
        {
            offsets = _fs.ChunksMap.MapPhysical(logical, length);
        }
        catch
        {
            return true;
        }
        foreach (long phys in offsets)
        {
            long pStart = phys;
            long pEnd = phys + (long)length;
            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
            {
                long sbEnd = sbOff + BtrfsConstants.SuperblockSize;
                if (pStart < sbEnd && pEnd > sbOff)
                    return true;
            }
        }
        return false;
    }

    public ulong AllocRange(ulong requiredType, ulong length, ulong align)
    {
        if (align == 0) align = _fs.Sb.SectorSize;
        foreach (var bg in Groups)
        {
            if ((bg.Item.Flags & requiredType) == 0)
                continue;
            if (bg.Item.Length - bg.Item.Used < length)
                continue;

            var busy = UnionIntervals(bg.Allocated, bg.Pinned);
            ulong bgStart = bg.Item.Start;
            ulong bgEnd = bg.Item.Start + bg.Item.Length;

            ulong cursor = AlignUp(bgStart, align);
            int busyIdx = 0;
            while (cursor + length <= bgEnd)
            {
                while (busyIdx < busy.Count && busy[busyIdx].End <= cursor)
                    busyIdx++;
                if (busyIdx < busy.Count && busy[busyIdx].Start < cursor + length)
                {
                    cursor = AlignUp(busy[busyIdx].End, align);
                    continue;
                }
                if (OverlapsSuperblock(cursor, length))
                {
                    cursor = AlignUp(cursor + BtrfsConstants.SuperblockSize, align);
                    continue;
                }
                bg.Allocated = InsertInterval(bg.Allocated, new ByteInterval(cursor, cursor + length));
                bg.Item.Used += length;
                bg.Dirty = true;
                return cursor;
            }
        }
        throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: no space to allocate {length} bytes for {BtrfsFormatting.BlockGroupFlagsString(requiredType)}");
    }

    public void FreeRange(ulong addr, ulong length, bool pin)
    {
        var bg = FindBg(addr)
            ?? throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: freeRange 0x{addr:x} len {length}: no owning block group");
        (bg.Allocated, ulong removed) = RemoveInterval(bg.Allocated, new ByteInterval(addr, addr + length));
        if (removed > 0)
        {
            bg.Item.Used = bg.Item.Used >= removed ? bg.Item.Used - removed : 0;
            bg.Dirty = true;
        }
        if (pin)
            bg.Pinned = InsertInterval(bg.Pinned, new ByteInterval(addr, addr + length));
    }

    public static List<ByteInterval> FreeSpaceIntervals(BlockGroupState bg)
    {
        ulong bgStart = bg.Item.Start;
        ulong bgEnd = bg.Item.Start + bg.Item.Length;
        var free = new List<ByteInterval>();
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

    public static ulong AlignUp(ulong v, ulong align)
    {
        if (align <= 1) return v;
        return ((v + align - 1) / align) * align;
    }

    public static List<ByteInterval> InsertInterval(List<ByteInterval> list, ByteInterval iv)
    {
        if (iv.End <= iv.Start) return list;
        var res = new List<ByteInterval>(list.Count + 1);
        bool inserted = false;
        foreach (var cur in list)
        {
            if (cur.End < iv.Start)
            {
                res.Add(cur);
            }
            else if (iv.End < cur.Start)
            {
                if (!inserted)
                {
                    res.Add(iv);
                    inserted = true;
                }
                res.Add(cur);
            }
            else
            {
                iv = new ByteInterval(Math.Min(cur.Start, iv.Start), Math.Max(cur.End, iv.End));
            }
        }
        if (!inserted) res.Add(iv);
        return res;
    }

    public static (List<ByteInterval> List, ulong Removed) RemoveInterval(List<ByteInterval> list, ByteInterval iv)
    {
        if (iv.End <= iv.Start) return (list, 0);
        var res = new List<ByteInterval>(list.Count + 1);
        ulong removed = 0;
        foreach (var cur in list)
        {
            if (cur.End <= iv.Start || cur.Start >= iv.End)
            {
                res.Add(cur);
                continue;
            }
            ulong ovStart = Math.Max(cur.Start, iv.Start);
            ulong ovEnd = Math.Min(cur.End, iv.End);
            removed += ovEnd - ovStart;
            if (cur.Start < iv.Start) res.Add(new ByteInterval(cur.Start, iv.Start));
            if (cur.End > iv.End) res.Add(new ByteInterval(iv.End, cur.End));
        }
        return (res, removed);
    }

    public static List<ByteInterval> UnionIntervals(List<ByteInterval> a, List<ByteInterval> b)
    {
        if (b.Count == 0) return a;
        if (a.Count == 0) return b;
        var all = new List<ByteInterval>(a.Count + b.Count);
        all.AddRange(a);
        all.AddRange(b);
        all.Sort((x, y) =>
        {
            int c = x.Start.CompareTo(y.Start);
            return c != 0 ? c : x.End.CompareTo(y.End);
        });
        var merged = new List<ByteInterval>(all.Count);
        foreach (var iv in all)
        {
            if (merged.Count == 0 || merged[^1].End < iv.Start)
                merged.Add(iv);
            else if (iv.End > merged[^1].End)
                merged[^1] = new ByteInterval(merged[^1].Start, iv.End);
        }
        return merged;
    }
}
