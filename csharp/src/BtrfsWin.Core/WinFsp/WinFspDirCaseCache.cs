using System.Runtime.CompilerServices;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.WinFsp;

/// <summary>
/// Bounded LRU directory case-folding index cache for WinFsp case-insensitive path resolution.
/// Eliminates O(M^2) full-directory scans during bulk small-file creation and lookup while guaranteeing
/// strict consistency via incremental mutation sync and per-directory <see cref="DirStamp"/> validation.
/// </summary>
[SkipLocalsInit]
internal sealed class WinFspDirCaseCache
{
    public const int DefaultMaxDirs = 1024;
    public const int DefaultMaxTotalEntries = 262_144;

    private struct CaseBucket
    {
        public string Primary;
        public List<string>? Collisions;

        public CaseBucket(string primary)
        {
            Primary = primary;
            Collisions = null;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public readonly string Match(string requested)
        {
            if (Collisions is null || string.Equals(Primary, requested, StringComparison.Ordinal))
                return Primary;
            for (int i = 0; i < Collisions.Count; i++)
            {
                if (string.Equals(Collisions[i], requested, StringComparison.Ordinal))
                    return Collisions[i];
            }
            return Primary;
        }
    }

    private sealed class DirCacheEntry
    {
        public readonly (ulong SubvolId, ulong DirIno) Key;
        public DirStamp Stamp;
        public readonly Dictionary<string, CaseBucket> Map;
        public int EntryCount;
        public DirCacheEntry? Prev;
        public DirCacheEntry? Next;

        public DirCacheEntry((ulong SubvolId, ulong DirIno) key, DirStamp stamp, Dictionary<string, CaseBucket> map, int entryCount)
        {
            Key = key;
            Stamp = stamp;
            Map = map;
            EntryCount = entryCount;
        }
    }

    private readonly Lock _lock = new();
    private readonly Dictionary<(ulong SubvolId, ulong DirIno), DirCacheEntry> _dirs = [];
    private readonly WinFspMetrics _metrics;
    private readonly int _maxDirs;
    private readonly int _maxTotalEntries;
    private DirCacheEntry? _head;
    private DirCacheEntry? _tail;
    private long _totalEntries;

    public WinFspDirCaseCache(WinFspMetrics metrics, int maxDirs = DefaultMaxDirs, int maxTotalEntries = DefaultMaxTotalEntries)
    {
        _metrics = metrics;
        _maxDirs = Math.Max(1, maxDirs);
        _maxTotalEntries = Math.Max(1, maxTotalEntries);
    }

    public int CachedDirCount
    {
        get { lock (_lock) return _dirs.Count; }
    }

    public long TotalEntryCount => Volatile.Read(ref _totalEntries);

    public bool LookupOrLoad(
        ulong subvolId,
        ulong dirIno,
        DirStamp currentStamp,
        string requestedName,
        Func<List<string>> scanDirNames,
        out string? matchedName)
    {
        var key = (subvolId, dirIno);

        lock (_lock)
        {
            if (_dirs.TryGetValue(key, out var existing))
            {
                if (existing.Stamp == currentStamp)
                {
                    MoveToHeadLocked(existing);
                    matchedName = existing.Map.TryGetValue(requestedName, out var bucket)
                        ? bucket.Match(requestedName)
                        : null;
                    Interlocked.Increment(ref _metrics.CaseCacheHits);
                    return true;
                }

                // Stamp changed externally (e.g., direct BtrfsFileSystem/subvol mutation): evict stale entry.
                RemoveEntryLocked(existing);
                Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
            }
        }

        Interlocked.Increment(ref _metrics.CaseCacheMisses);
        Interlocked.Increment(ref _metrics.CaseCacheDirScans);

        // Perform the B-tree directory scan and map construction completely outside _lock.
        List<string> names = scanDirNames();
        var map = new Dictionary<string, CaseBucket>(Math.Max(names.Count, 8), StringComparer.OrdinalIgnoreCase);
        int entryCount = 0;
        for (int i = 0; i < names.Count; i++)
        {
            if (AddNameToMap(map, names[i]))
                entryCount++;
        }

        matchedName = map.TryGetValue(requestedName, out var builtBucket)
            ? builtBucket.Match(requestedName)
            : null;

        if (entryCount > _maxTotalEntries)
            return true;

        lock (_lock)
        {
            if (_dirs.TryGetValue(key, out var raceEntry))
            {
                if (raceEntry.Stamp == currentStamp)
                {
                    MoveToHeadLocked(raceEntry);
                    return true;
                }
                if (raceEntry.Stamp.InodeGen == currentStamp.InodeGen && raceEntry.Stamp.Sequence > currentStamp.Sequence)
                {
                    // Another thread already published a strictly newer stamp; keep the newer entry.
                    return true;
                }
                RemoveEntryLocked(raceEntry);
            }

            var newEntry = new DirCacheEntry(key, currentStamp, map, entryCount);
            _dirs[key] = newEntry;
            AddToHeadLocked(newEntry);
            _totalEntries += entryCount;
            EvictIfOverBudgetLocked(protect: newEntry);
            Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
        }

        return true;
    }

    public void OnEntryAdded(DirMutationStamp mut, string exactName)
    {
        if (string.IsNullOrEmpty(exactName))
            return;
        var key = (mut.SubvolId, mut.DirIno);
        lock (_lock)
        {
            if (!_dirs.TryGetValue(key, out var entry))
                return;
            if (entry.Stamp.InodeGen != mut.NewStamp.InodeGen || entry.Stamp.Sequence != mut.PrevSeq)
            {
                RemoveEntryLocked(entry);
                Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
                return;
            }

            if (AddNameToMap(entry.Map, exactName))
            {
                entry.EntryCount++;
                _totalEntries++;
            }
            entry.Stamp = mut.NewStamp;
            MoveToHeadLocked(entry);

            if (entry.EntryCount > _maxTotalEntries)
                RemoveEntryLocked(entry);
            else
                EvictIfOverBudgetLocked(protect: entry);

            Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
        }
    }

    public void OnEntryRemoved(DirMutationStamp mut, string exactName)
    {
        if (string.IsNullOrEmpty(exactName))
            return;
        var key = (mut.SubvolId, mut.DirIno);
        lock (_lock)
        {
            if (!_dirs.TryGetValue(key, out var entry))
                return;
            if (entry.Stamp.InodeGen != mut.NewStamp.InodeGen || entry.Stamp.Sequence != mut.PrevSeq)
            {
                RemoveEntryLocked(entry);
                Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
                return;
            }

            if (RemoveNameFromMap(entry.Map, exactName))
            {
                entry.EntryCount--;
                _totalEntries--;
            }
            entry.Stamp = mut.NewStamp;
            MoveToHeadLocked(entry);
            Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
        }
    }

    public void OnEntryRenamedSameDir(DirMutationStamp mut, string oldExactName, string newExactName)
    {
        var key = (mut.SubvolId, mut.DirIno);
        lock (_lock)
        {
            if (!_dirs.TryGetValue(key, out var entry))
                return;
            if (entry.Stamp.InodeGen != mut.NewStamp.InodeGen || entry.Stamp.Sequence != mut.PrevSeq)
            {
                RemoveEntryLocked(entry);
                Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
                return;
            }

            if (!string.IsNullOrEmpty(oldExactName) && RemoveNameFromMap(entry.Map, oldExactName))
            {
                entry.EntryCount--;
                _totalEntries--;
            }
            if (!string.IsNullOrEmpty(newExactName) && AddNameToMap(entry.Map, newExactName))
            {
                entry.EntryCount++;
                _totalEntries++;
            }
            entry.Stamp = mut.NewStamp;
            MoveToHeadLocked(entry);
            if (entry.EntryCount > _maxTotalEntries)
                RemoveEntryLocked(entry);
            else
                EvictIfOverBudgetLocked(protect: entry);
            Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
        }
    }

    public void OnEntryReplacedSameName(DirMutationStamp mut)
    {
        var key = (mut.SubvolId, mut.DirIno);
        lock (_lock)
        {
            if (!_dirs.TryGetValue(key, out var entry))
                return;
            if (entry.Stamp.InodeGen != mut.NewStamp.InodeGen || entry.Stamp.Sequence != mut.PrevSeq)
            {
                RemoveEntryLocked(entry);
                Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
                return;
            }

            entry.Stamp = mut.NewStamp;
            MoveToHeadLocked(entry);
        }
    }

    public void InvalidateDir(ulong subvolId, ulong dirIno)
    {
        lock (_lock)
        {
            if (_dirs.TryGetValue((subvolId, dirIno), out var entry))
            {
                RemoveEntryLocked(entry);
                Volatile.Write(ref _metrics.CaseCacheEntries, _totalEntries);
            }
        }
    }

    public void Clear()
    {
        lock (_lock)
        {
            _dirs.Clear();
            _head = null;
            _tail = null;
            _totalEntries = 0;
            Volatile.Write(ref _metrics.CaseCacheEntries, 0);
        }
    }

    private static bool AddNameToMap(Dictionary<string, CaseBucket> map, string exactName)
    {
        if (!map.TryGetValue(exactName, out var bucket))
        {
            map[exactName] = new CaseBucket(exactName);
            return true;
        }

        if (string.Equals(bucket.Primary, exactName, StringComparison.Ordinal))
            return false;

        if (bucket.Collisions is not null)
        {
            for (int i = 0; i < bucket.Collisions.Count; i++)
            {
                if (string.Equals(bucket.Collisions[i], exactName, StringComparison.Ordinal))
                    return false;
            }
        }
        else
        {
            bucket.Collisions = new List<string>(2);
        }

        bucket.Collisions.Add(exactName);
        map[bucket.Primary] = bucket;
        return true;
    }

    private static bool RemoveNameFromMap(Dictionary<string, CaseBucket> map, string exactName)
    {
        if (!map.TryGetValue(exactName, out var bucket))
            return false;

        if (string.Equals(bucket.Primary, exactName, StringComparison.Ordinal))
        {
            if (bucket.Collisions is { Count: > 0 })
            {
                string nextPrimary = bucket.Collisions[0];
                bucket.Collisions.RemoveAt(0);
                var promoted = new CaseBucket(nextPrimary)
                {
                    Collisions = bucket.Collisions.Count > 0 ? bucket.Collisions : null,
                };
                map.Remove(exactName);
                map[nextPrimary] = promoted;
                return true;
            }

            map.Remove(exactName);
            return true;
        }

        if (bucket.Collisions is not null)
        {
            for (int i = 0; i < bucket.Collisions.Count; i++)
            {
                if (string.Equals(bucket.Collisions[i], exactName, StringComparison.Ordinal))
                {
                    bucket.Collisions.RemoveAt(i);
                    if (bucket.Collisions.Count == 0)
                        bucket.Collisions = null;
                    map[bucket.Primary] = bucket;
                    return true;
                }
            }
        }

        return false;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void AddToHeadLocked(DirCacheEntry entry)
    {
        entry.Prev = null;
        entry.Next = _head;
        if (_head is not null)
            _head.Prev = entry;
        else
            _tail = entry;
        _head = entry;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void MoveToHeadLocked(DirCacheEntry entry)
    {
        if (ReferenceEquals(_head, entry))
            return;
        UnlinkLocked(entry);
        AddToHeadLocked(entry);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void UnlinkLocked(DirCacheEntry entry)
    {
        if (entry.Prev is not null)
            entry.Prev.Next = entry.Next;
        else
            _head = entry.Next;

        if (entry.Next is not null)
            entry.Next.Prev = entry.Prev;
        else
            _tail = entry.Prev;

        entry.Prev = null;
        entry.Next = null;
    }

    private void RemoveEntryLocked(DirCacheEntry entry)
    {
        _dirs.Remove(entry.Key);
        UnlinkLocked(entry);
        _totalEntries -= entry.EntryCount;
        if (_totalEntries < 0)
            _totalEntries = 0;
    }

    private void EvictIfOverBudgetLocked(DirCacheEntry? protect)
    {
        while ((_dirs.Count > _maxDirs || _totalEntries > _maxTotalEntries) && _tail is not null)
        {
            var victim = _tail;
            if (ReferenceEquals(victim, protect))
            {
                victim = victim.Prev;
                if (victim is null)
                    break;
            }
            RemoveEntryLocked(victim);
        }
    }
}
