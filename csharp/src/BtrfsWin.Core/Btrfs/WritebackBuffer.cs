using System.Buffers;
using System.Runtime.CompilerServices;

namespace BtrfsWin.Core.Btrfs;

internal readonly record struct InodeKey(ulong SubvolId, ulong Ino);

internal sealed class DirtySegment : IDisposable
{
    public ulong Offset { get; set; }
    public byte[] Buffer { get; set; }
    public int Length { get; set; }
    public ulong End => Offset + (ulong)Length;

    public DirtySegment(ulong offset, byte[] buffer, int length)
    {
        Offset = offset;
        Buffer = buffer;
        Length = length;
    }

    public void Dispose()
    {
        byte[] buf = Buffer;
        if (buf.Length > 0)
        {
            Buffer = [];
            Length = 0;
            ArrayPool<byte>.Shared.Return(buf);
        }
    }
}

/// <summary>
/// Per-inode writeback buffer holding sorted, non-overlapping coalesced dirty byte ranges (up to 1 MiB per pooled segment
/// so every buffer stays inside ArrayPool&lt;byte&gt;.Shared's pooled tier; adjacent 1 MiB segments are streamed directly
/// into single contiguous 8 MiB Btrfs extents on commit with zero 8 MiB reallocation/copy!).
/// </summary>
[SkipLocalsInit]
internal sealed class DirtyFileState : IDisposable
{
    public const int MaxSegmentBytes = 1024 * 1024;
    private const int InitialSmallMinBytes = 4 * 1024;
    private const int AppendGrowthMinBytes = 64 * 1024;

    public InodeKey Key { get; }
    public ulong LogicalSize { get; set; }
    public ulong? TruncatedTo { get; set; }
    public bool HasSizeChange { get; set; }
    public DateTime? PendingATime { get; set; }
    public DateTime? PendingMTime { get; set; }
    public DateTime? PendingCTime { get; set; }
    public bool HasExplicitMTime { get; set; }
    public byte? CompressionOverride { get; set; }
    public BtrfsFileInfo? CachedBaseFi { get; set; }
    public List<DirtySegment> Segments { get; } = [];
    public long DirtyBytes { get; private set; }
    public long AllocatedBytes { get; private set; }

    public DirtyFileState(InodeKey key, ulong initialLogicalSize)
    {
        Key = key;
        LogicalSize = initialLogicalSize;
    }

    public long AddWrite(ulong offset, ReadOnlySpan<byte> data, DateTime nowUtc)
    {
        if (data.Length == 0)
            return 0;

        long delta = 0;
        int pos = 0;
        while (pos < data.Length)
        {
            int take = Math.Min(MaxSegmentBytes, data.Length - pos);
            delta += AddWriteChunk(offset + (ulong)pos, data.Slice(pos, take));
            pos += take;
        }

        ulong writeEnd = offset + (ulong)data.Length;
        if (writeEnd > LogicalSize)
            LogicalSize = writeEnd;
        PendingMTime = nowUtc;
        PendingCTime = nowUtc;
        HasExplicitMTime = false;
        DirtyBytes += delta;
        return delta;
    }

    private long AddWriteChunk(ulong offset, ReadOnlySpan<byte> data)
    {
        int len = data.Length;
        ulong writeEnd = offset + (ulong)len;

        // Fast path 1: contiguous append to the last segment (99% of sequential file writes).
        if (Segments.Count > 0)
        {
            var last = Segments[^1];
            if (last.End == offset && last.Length + len <= MaxSegmentBytes)
            {
                int newLen = last.Length + len;
                if (last.Buffer.Length < newLen)
                {
                    int oldCap = last.Buffer.Length;
                    int newCap = Math.Min(MaxSegmentBytes, Math.Max(Math.Max(oldCap * 2, AppendGrowthMinBytes), newLen));
                    byte[] grown = ArrayPool<byte>.Shared.Rent(newCap);
                    last.Buffer.AsSpan(0, last.Length).CopyTo(grown);
                    ArrayPool<byte>.Shared.Return(last.Buffer);
                    last.Buffer = grown;
                    AllocatedBytes += grown.Length - oldCap;
                }
                data.CopyTo(last.Buffer.AsSpan(last.Length, len));
                last.Length = newLen;
                return len;
            }
            if (offset >= last.End)
            {
                int rentSize = len <= InitialSmallMinBytes ? InitialSmallMinBytes : len;
                byte[] buf = ArrayPool<byte>.Shared.Rent(rentSize);
                data.CopyTo(buf);
                Segments.Add(new DirtySegment(offset, buf, len));
                AllocatedBytes += buf.Length;
                return len;
            }
        }
        else
        {
            int rentSize = len <= InitialSmallMinBytes ? InitialSmallMinBytes : len;
            byte[] buf = ArrayPool<byte>.Shared.Rent(rentSize);
            data.CopyTo(buf);
            Segments.Add(new DirtySegment(offset, buf, len));
            AllocatedBytes += buf.Length;
            return len;
        }

        // Binary search for first segment with End >= offset.
        int lo = 0, hi = Segments.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (Segments[mid].End < offset) lo = mid + 1;
            else hi = mid;
        }

        // Fast path 2: overwrite strictly inside a single existing segment (zero allocation!).
        if (lo < Segments.Count && offset >= Segments[lo].Offset && writeEnd <= Segments[lo].End)
        {
            data.CopyTo(Segments[lo].Buffer.AsSpan((int)(offset - Segments[lo].Offset), len));
            return 0;
        }

        // Fast path 3: non-overlapping insert between segments.
        if (lo == Segments.Count || writeEnd < Segments[lo].Offset)
        {
            byte[] buf = ArrayPool<byte>.Shared.Rent(len);
            data.CopyTo(buf);
            Segments.Insert(lo, new DirtySegment(offset, buf, len));
            AllocatedBytes += buf.Length;
            return len;
        }

        // General overlap/adjacent merge path: collect all segments with seg.Offset <= writeEnd and seg.End >= offset.
        int firstOverlap = lo;
        int endOverlap = lo;
        while (endOverlap < Segments.Count && Segments[endOverlap].Offset <= writeEnd)
            endOverlap++;

        ulong mergedStart = Math.Min(offset, Segments[firstOverlap].Offset);
        ulong mergedEnd = Math.Max(writeEnd, Segments[endOverlap - 1].End);
        ulong mergedSpan = mergedEnd - mergedStart;

        long oldBytes = 0;
        long oldAlloc = 0;
        for (int i = firstOverlap; i < endOverlap; i++)
        {
            oldBytes += Segments[i].Length;
            oldAlloc += Segments[i].Buffer.Length;
        }

        if (mergedSpan <= MaxSegmentBytes)
        {
            int mergedLen = (int)mergedSpan;
            byte[] mergedBuf = ArrayPool<byte>.Shared.Rent(mergedLen);
            for (int i = firstOverlap; i < endOverlap; i++)
            {
                var seg = Segments[i];
                seg.Buffer.AsSpan(0, seg.Length).CopyTo(mergedBuf.AsSpan((int)(seg.Offset - mergedStart), seg.Length));
                seg.Dispose();
            }
            data.CopyTo(mergedBuf.AsSpan((int)(offset - mergedStart), len));

            Segments[firstOverlap] = new DirtySegment(mergedStart, mergedBuf, mergedLen);
            int removeCount = endOverlap - firstOverlap - 1;
            if (removeCount > 0)
                Segments.RemoveRange(firstOverlap + 1, removeCount);
            AllocatedBytes += mergedBuf.Length - oldAlloc;
            return mergedLen - oldBytes;
        }

        // Merged span > MaxSegmentBytes: preserve non-overlapped left/right tails separately and insert new write.
        var replacement = new List<DirtySegment>(3);
        long newBytes = 0;
        long newAlloc = 0;

        var firstSeg = Segments[firstOverlap];
        if (firstSeg.Offset < offset)
        {
            int leftLen = (int)(offset - firstSeg.Offset);
            byte[] leftBuf = ArrayPool<byte>.Shared.Rent(leftLen);
            firstSeg.Buffer.AsSpan(0, leftLen).CopyTo(leftBuf);
            replacement.Add(new DirtySegment(firstSeg.Offset, leftBuf, leftLen));
            newBytes += leftLen;
            newAlloc += leftBuf.Length;
        }

        byte[] midBuf = ArrayPool<byte>.Shared.Rent(len);
        data.CopyTo(midBuf);
        replacement.Add(new DirtySegment(offset, midBuf, len));
        newBytes += len;
        newAlloc += midBuf.Length;

        var lastSeg = Segments[endOverlap - 1];
        if (lastSeg.End > writeEnd)
        {
            int skip = (int)(writeEnd - lastSeg.Offset);
            int rightLen = lastSeg.Length - skip;
            byte[] rightBuf = ArrayPool<byte>.Shared.Rent(rightLen);
            lastSeg.Buffer.AsSpan(skip, rightLen).CopyTo(rightBuf);
            replacement.Add(new DirtySegment(writeEnd, rightBuf, rightLen));
            newBytes += rightLen;
            newAlloc += rightBuf.Length;
        }

        for (int i = firstOverlap; i < endOverlap; i++)
            Segments[i].Dispose();
        Segments.RemoveRange(firstOverlap, endOverlap - firstOverlap);
        Segments.InsertRange(firstOverlap, replacement);
        AllocatedBytes += newAlloc - oldAlloc;
        return newBytes - oldBytes;
    }

    public long ApplyTruncate(ulong newSize, ulong committedSize, DateTime nowUtc)
    {
        if (TruncatedTo.HasValue)
            TruncatedTo = Math.Min(TruncatedTo.Value, newSize);
        else if (newSize < committedSize)
            TruncatedTo = newSize;

        long removedBytes = 0;
        long removedAlloc = 0;
        for (int i = Segments.Count - 1; i >= 0; i--)
        {
            var seg = Segments[i];
            if (seg.Offset >= newSize)
            {
                removedBytes += seg.Length;
                removedAlloc += seg.Buffer.Length;
                seg.Dispose();
                Segments.RemoveAt(i);
            }
            else if (seg.End > newSize)
            {
                int newLen = (int)(newSize - seg.Offset);
                removedBytes += seg.Length - newLen;
                seg.Length = newLen;
                break;
            }
            else
            {
                break;
            }
        }

        LogicalSize = newSize;
        HasSizeChange = true;
        PendingMTime = nowUtc;
        PendingCTime = nowUtc;
        HasExplicitMTime = false;
        DirtyBytes -= removedBytes;
        AllocatedBytes -= removedAlloc;
        return -removedBytes;
    }

    public void OverlayReads(ulong off, Span<byte> dst)
    {
        if (Segments.Count == 0 || dst.Length == 0)
            return;

        ulong endOff = off + (ulong)dst.Length;
        int lo = 0, hi = Segments.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (Segments[mid].End <= off) lo = mid + 1;
            else hi = mid;
        }

        for (int i = lo; i < Segments.Count; i++)
        {
            var seg = Segments[i];
            if (seg.Offset >= endOff)
                break;
            ulong ovStart = Math.Max(seg.Offset, off);
            ulong ovEnd = Math.Min(seg.End, endOff);
            int copyLen = (int)(ovEnd - ovStart);
            seg.Buffer.AsSpan((int)(ovStart - seg.Offset), copyLen).CopyTo(dst.Slice((int)(ovStart - off), copyLen));
        }
    }

    /// <summary>
    /// Merges an older failed-flush state underneath this newer dirty state (newer bytes and newer truncates win).
    /// Used only on commit rollback so double-buffered same-inode writes never lose in-memory visibility.
    /// </summary>
    public long MergeOlderUnder(DirtyFileState older)
    {
        if (older.TruncatedTo.HasValue)
            TruncatedTo = TruncatedTo.HasValue ? Math.Min(TruncatedTo.Value, older.TruncatedTo.Value) : older.TruncatedTo;

        ulong limit = TruncatedTo ?? ulong.MaxValue;
        var savedNewer = new List<DirtySegment>(Segments);
        Segments.Clear();
        long oldNewerBytes = DirtyBytes;
        DirtyBytes = 0;
        AllocatedBytes = 0;

        ulong curLogicalSize = LogicalSize;
        var savedATime = PendingATime ?? older.PendingATime;
        var savedMTime = PendingMTime ?? older.PendingMTime;
        var savedCTime = PendingCTime ?? older.PendingCTime;
        bool savedExplicitMTime = HasExplicitMTime || (!PendingMTime.HasValue && older.HasExplicitMTime);

        foreach (var seg in older.Segments)
        {
            if (seg.Offset >= limit) continue;
            int keep = (int)Math.Min((ulong)seg.Length, limit - seg.Offset);
            if (keep > 0)
                AddWrite(seg.Offset, seg.Buffer.AsSpan(0, keep), DateTime.UtcNow);
        }
        foreach (var seg in savedNewer)
        {
            AddWrite(seg.Offset, seg.Buffer.AsSpan(0, seg.Length), DateTime.UtcNow);
            seg.Dispose();
        }

        LogicalSize = curLogicalSize;
        PendingATime = savedATime;
        PendingMTime = savedMTime;
        PendingCTime = savedCTime;
        HasExplicitMTime = savedExplicitMTime;
        return DirtyBytes - oldNewerBytes;
    }

    public void Dispose()
    {
        foreach (var seg in Segments)
            seg.Dispose();
        Segments.Clear();
        DirtyBytes = 0;
        AllocatedBytes = 0;
    }
}
