using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.WinFsp;

/// <summary>
/// High-concurrency 32-shard bounded CLOCK directory case-folding index cache for WinFsp case-insensitive path resolution.
/// Uses .NET Dictionary.GetAlternateLookup&lt;ReadOnlySpan&lt;char&gt;&gt;() + per-shard ReaderWriterLockSlim to deliver
/// zero-allocation, lock-contention-free multi-core lookups while guaranteeing strict consistency via incremental
/// mutation sync and per-directory <see cref="DirStamp"/> validation.
/// </summary>
[SkipLocalsInit]
internal sealed class WinFspDirCaseCache
{
    public const int DefaultMaxDirs = 1024;
    public const int DefaultMaxTotalEntries = 262_144;
    private const int ShardCount = 32;
    private const int ShardMask = ShardCount - 1;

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
        public readonly string Match(ReadOnlySpan<char> requested)
        {
            if (Collisions is null || Primary.AsSpan().SequenceEqual(requested))
                return Primary;
            for (int i = 0; i < Collisions.Count; i++)
            {
                if (Collisions[i].AsSpan().SequenceEqual(requested))
                    return Collisions[i];
            }
            return Primary;
        }
    }

    private sealed class DirCacheEntry
    {
        public readonly (ulong SubvolId, ulong DirIno) Key;
        public DirStamp Stamp;
        public readonly bool CaseSensitive;
        public readonly Dictionary<string, CaseBucket>? Map;
        public readonly Dictionary<string, CaseBucket>.AlternateLookup<ReadOnlySpan<char>> SpanLookup;
        public int EntryCount;
        public int Referenced;
        public long TouchOrder;

        public DirCacheEntry((ulong SubvolId, ulong DirIno) key, DirStamp stamp, bool caseSensitive, Dictionary<string, CaseBucket>? map, int entryCount, long touchOrder)
        {
            Key = key;
            Stamp = stamp;
            CaseSensitive = caseSensitive;
            Map = map;
            SpanLookup = map is not null ? map.GetAlternateLookup<ReadOnlySpan<char>>() : default;
            EntryCount = entryCount;
            Referenced = 1;
            TouchOrder = touchOrder;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private sealed class Shard
    {
        private long _padA0, _padA1, _padA2, _padA3, _padA4, _padA5, _padA6, _padA7;
        public readonly ReaderWriterLockSlim RwLock = new(LockRecursionPolicy.NoRecursion);
        public readonly Dictionary<(ulong SubvolId, ulong DirIno), DirCacheEntry> Dirs = [];
        private long _padB0, _padB1, _padB2, _padB3, _padB4, _padB5, _padB6, _padB7;
    }

    private readonly Shard[] _shards;
    private readonly Lock _evictLock = new();
    private readonly WinFspMetrics _metrics;
    private readonly int _maxDirs;
    private readonly int _maxTotalEntries;
    private long _totalDirs;
    private long _totalEntries;
    private long _touchSeq;

    public WinFspDirCaseCache(WinFspMetrics metrics, int maxDirs = DefaultMaxDirs, int maxTotalEntries = DefaultMaxTotalEntries)
    {
        _metrics = metrics;
        _maxDirs = Math.Max(1, maxDirs);
        _maxTotalEntries = Math.Max(1, maxTotalEntries);
        _shards = new Shard[ShardCount];
        for (int i = 0; i < ShardCount; i++)
            _shards[i] = new Shard();
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static int ShardIndex(ulong subvolId, ulong dirIno)
    {
        ulong h = (dirIno ^ (subvolId * 0x9E3779B97F4A7C15UL)) * 11400714819323198485UL;
        return (int)(h >> (64 - 5)) & ShardMask;
    }

    public int CachedDirCount => (int)Volatile.Read(ref _totalDirs);

    public long TotalEntryCount => Volatile.Read(ref _totalEntries);

    public bool LookupOrLoad(
        ulong subvolId,
        ulong dirIno,
        DirStamp currentStamp,
        string requestedName,
        Func<List<string>> scanDirNames,
        out string? matchedName) =>
        LookupOrLoad(subvolId, dirIno, currentStamp, requestedName.AsSpan(), scanDirNames, static fn => fn(), out matchedName);

    public bool LookupOrLoadSnap(
        ulong subvolId,
        ulong dirIno,
        DirStamp currentStamp,
        ReadOnlySpan<char> requestedName,
        BtrfsFileSystem fs,
        FsSnapshot snap,
        out string? matchedName) =>
        LookupOrLoadWithCaseFlag(
            subvolId,
            dirIno,
            currentStamp,
            requestedName,
            (fs, snap, subvolId, dirIno),
            static s => s.fs.IsDirCaseSensitiveSnap(s.snap, s.subvolId, s.dirIno),
            static s => s.fs.ReadDirNamesByInoSnap(s.snap, s.subvolId, s.dirIno),
            out matchedName,
            out _);

    public bool LookupOrLoad<TState>(
        ulong subvolId,
        ulong dirIno,
        DirStamp currentStamp,
        ReadOnlySpan<char> requestedName,
        TState scanState,
        Func<TState, List<string>> scanDirNames,
        out string? matchedName) =>
        LookupOrLoadWithCaseFlag(
            subvolId,
            dirIno,
            currentStamp,
            requestedName,
            scanState,
            loadCaseSensitive: null,
            scanDirNames,
            out matchedName,
            out _);

    public bool LookupOrLoadWithCaseFlag<TState>(
        ulong subvolId,
        ulong dirIno,
        DirStamp currentStamp,
        ReadOnlySpan<char> requestedName,
        TState scanState,
        Func<TState, bool>? loadCaseSensitive,
        Func<TState, List<string>> scanDirNames,
        out string? matchedName,
        out bool dirIsCaseSensitive)
    {
        var key = (subvolId, dirIno);
        var shard = _shards[ShardIndex(subvolId, dirIno)];

        // Fast path: concurrent per-shard read lock + zero-allocation AlternateLookup<ReadOnlySpan<char>>!
        bool staleDetected = false;
        shard.RwLock.EnterReadLock();
        try
        {
            if (shard.Dirs.TryGetValue(key, out var existing))
            {
                if (existing.Stamp == currentStamp)
                {
                    if (Volatile.Read(ref existing.Referenced) == 0)
                        Volatile.Write(ref existing.Referenced, 1);
                    dirIsCaseSensitive = existing.CaseSensitive;
                    if (existing.CaseSensitive)
                    {
                        matchedName = null;
                        Interlocked.Increment(ref _metrics.CaseCacheHits);
                        return true;
                    }
                    matchedName = existing.Map is not null && existing.SpanLookup.TryGetValue(requestedName, out var bucket)
                        ? bucket.Match(requestedName)
                        : null;
                    Interlocked.Increment(ref _metrics.CaseCacheHits);
                    return true;
                }
                staleDetected = true;
            }
        }
        finally
        {
            shard.RwLock.ExitReadLock();
        }

        if (staleDetected)
        {
            shard.RwLock.EnterWriteLock();
            try
            {
                if (shard.Dirs.TryGetValue(key, out var existing))
                {
                    if (existing.Stamp == currentStamp)
                    {
                        if (Volatile.Read(ref existing.Referenced) == 0)
                            Volatile.Write(ref existing.Referenced, 1);
                        dirIsCaseSensitive = existing.CaseSensitive;
                        if (existing.CaseSensitive)
                        {
                            matchedName = null;
                            Interlocked.Increment(ref _metrics.CaseCacheHits);
                            return true;
                        }
                        matchedName = existing.Map is not null && existing.SpanLookup.TryGetValue(requestedName, out var bucket)
                            ? bucket.Match(requestedName)
                            : null;
                        Interlocked.Increment(ref _metrics.CaseCacheHits);
                        return true;
                    }
                    RemoveEntryFromShardLocked(shard, existing);
                }
            }
            finally
            {
                shard.RwLock.ExitWriteLock();
            }
        }

        Interlocked.Increment(ref _metrics.CaseCacheMisses);

        dirIsCaseSensitive = loadCaseSensitive is not null && loadCaseSensitive(scanState);
        if (dirIsCaseSensitive)
        {
            matchedName = null;
            bool needEvictCs;
            shard.RwLock.EnterWriteLock();
            try
            {
                if (shard.Dirs.TryGetValue(key, out var raceEntry))
                {
                    if (raceEntry.Stamp == currentStamp)
                    {
                        Volatile.Write(ref raceEntry.Referenced, 1);
                        dirIsCaseSensitive = raceEntry.CaseSensitive;
                        return true;
                    }
                    if (raceEntry.Stamp.InodeGen == currentStamp.InodeGen && raceEntry.Stamp.Sequence > currentStamp.Sequence)
                        return true;
                    RemoveEntryFromShardLocked(shard, raceEntry);
                }
                long order = Interlocked.Increment(ref _touchSeq);
                var newEntry = new DirCacheEntry(key, currentStamp, caseSensitive: true, map: null, entryCount: 0, order);
                shard.Dirs[key] = newEntry;
                long dirsNow = Interlocked.Increment(ref _totalDirs);
                needEvictCs = dirsNow > _maxDirs;
            }
            finally
            {
                shard.RwLock.ExitWriteLock();
            }
            if (needEvictCs)
                EvictIfOverBudget(protectKey: key);
            return true;
        }

        Interlocked.Increment(ref _metrics.CaseCacheDirScans);

        // Perform the B-tree directory scan and map construction completely outside any cache lock.
        List<string> names = scanDirNames(scanState);
        var map = new Dictionary<string, CaseBucket>(Math.Max(names.Count, 8), StringComparer.OrdinalIgnoreCase);
        int entryCount = 0;
        for (int i = 0; i < names.Count; i++)
        {
            if (AddNameToMap(map, names[i]))
                entryCount++;
        }

        var spanLookup = map.GetAlternateLookup<ReadOnlySpan<char>>();
        matchedName = spanLookup.TryGetValue(requestedName, out var builtBucket)
            ? builtBucket.Match(requestedName)
            : null;

        if (entryCount > _maxTotalEntries)
            return true;

        bool needEvict;
        shard.RwLock.EnterWriteLock();
        try
        {
            if (shard.Dirs.TryGetValue(key, out var raceEntry))
            {
                if (raceEntry.Stamp == currentStamp)
                {
                    Volatile.Write(ref raceEntry.Referenced, 1);
                    return true;
                }
                if (raceEntry.Stamp.InodeGen == currentStamp.InodeGen && raceEntry.Stamp.Sequence > currentStamp.Sequence)
                {
                    // Another thread already published a strictly newer stamp; keep the newer entry.
                    return true;
                }
                RemoveEntryFromShardLocked(shard, raceEntry);
            }

            long order = Interlocked.Increment(ref _touchSeq);
            var newEntry = new DirCacheEntry(key, currentStamp, caseSensitive: false, map, entryCount, order);
            shard.Dirs[key] = newEntry;
            long dirsNow = Interlocked.Increment(ref _totalDirs);
            long entriesNow = Interlocked.Add(ref _totalEntries, entryCount);
            Volatile.Write(ref _metrics.CaseCacheEntries, Math.Max(0, entriesNow));
            needEvict = dirsNow > _maxDirs || entriesNow > _maxTotalEntries;
        }
        finally
        {
            shard.RwLock.ExitWriteLock();
        }

        if (needEvict)
            EvictIfOverBudget(protectKey: key);

        return true;
    }

    public void OnEntryAdded(DirMutationStamp mut, string exactName)
    {
        if (string.IsNullOrEmpty(exactName))
            return;
        var key = (mut.SubvolId, mut.DirIno);
        var shard = _shards[ShardIndex(mut.SubvolId, mut.DirIno)];
        bool needEvict = false;

        shard.RwLock.EnterWriteLock();
        try
        {
            if (!shard.Dirs.TryGetValue(key, out var entry))
                return;
            if (entry.Stamp.InodeGen != mut.NewStamp.InodeGen || entry.Stamp.Sequence != mut.PrevSeq)
            {
                RemoveEntryFromShardLocked(shard, entry);
                return;
            }
            if (entry.CaseSensitive || entry.Map is null)
            {
                entry.Stamp = mut.NewStamp;
                Volatile.Write(ref entry.Referenced, 1);
                entry.TouchOrder = Interlocked.Increment(ref _touchSeq);
                return;
            }

            if (AddNameToMap(entry.Map, exactName))
            {
                entry.EntryCount++;
                long entriesNow = Interlocked.Increment(ref _totalEntries);
                Volatile.Write(ref _metrics.CaseCacheEntries, Math.Max(0, entriesNow));
                needEvict = entriesNow > _maxTotalEntries;
            }
            entry.Stamp = mut.NewStamp;
            Volatile.Write(ref entry.Referenced, 1);
            entry.TouchOrder = Interlocked.Increment(ref _touchSeq);

            if (entry.EntryCount > _maxTotalEntries)
            {
                RemoveEntryFromShardLocked(shard, entry);
                needEvict = false;
            }
        }
        finally
        {
            shard.RwLock.ExitWriteLock();
        }

        if (needEvict)
            EvictIfOverBudget(protectKey: key);
    }

    public void OnEntryRemoved(DirMutationStamp mut, string exactName)
    {
        if (string.IsNullOrEmpty(exactName))
            return;
        var key = (mut.SubvolId, mut.DirIno);
        var shard = _shards[ShardIndex(mut.SubvolId, mut.DirIno)];

        shard.RwLock.EnterWriteLock();
        try
        {
            if (!shard.Dirs.TryGetValue(key, out var entry))
                return;
            if (entry.Stamp.InodeGen != mut.NewStamp.InodeGen || entry.Stamp.Sequence != mut.PrevSeq)
            {
                RemoveEntryFromShardLocked(shard, entry);
                return;
            }
            if (entry.CaseSensitive || entry.Map is null)
            {
                entry.Stamp = mut.NewStamp;
                Volatile.Write(ref entry.Referenced, 1);
                entry.TouchOrder = Interlocked.Increment(ref _touchSeq);
                return;
            }

            if (RemoveNameFromMap(entry.Map, exactName))
            {
                entry.EntryCount--;
                long entriesNow = Interlocked.Decrement(ref _totalEntries);
                Volatile.Write(ref _metrics.CaseCacheEntries, Math.Max(0, entriesNow));
            }
            entry.Stamp = mut.NewStamp;
            Volatile.Write(ref entry.Referenced, 1);
            entry.TouchOrder = Interlocked.Increment(ref _touchSeq);
        }
        finally
        {
            shard.RwLock.ExitWriteLock();
        }
    }

    public void OnEntryRenamedSameDir(DirMutationStamp mut, string oldExactName, string newExactName)
    {
        var key = (mut.SubvolId, mut.DirIno);
        var shard = _shards[ShardIndex(mut.SubvolId, mut.DirIno)];
        bool needEvict = false;

        shard.RwLock.EnterWriteLock();
        try
        {
            if (!shard.Dirs.TryGetValue(key, out var entry))
                return;
            if (entry.Stamp.InodeGen != mut.NewStamp.InodeGen || entry.Stamp.Sequence != mut.PrevSeq)
            {
                RemoveEntryFromShardLocked(shard, entry);
                return;
            }
            if (entry.CaseSensitive || entry.Map is null)
            {
                entry.Stamp = mut.NewStamp;
                Volatile.Write(ref entry.Referenced, 1);
                entry.TouchOrder = Interlocked.Increment(ref _touchSeq);
                return;
            }

            long delta = 0;
            if (!string.IsNullOrEmpty(oldExactName) && RemoveNameFromMap(entry.Map, oldExactName))
            {
                entry.EntryCount--;
                delta--;
            }
            if (!string.IsNullOrEmpty(newExactName) && AddNameToMap(entry.Map, newExactName))
            {
                entry.EntryCount++;
                delta++;
            }
            if (delta != 0)
            {
                long entriesNow = Interlocked.Add(ref _totalEntries, delta);
                Volatile.Write(ref _metrics.CaseCacheEntries, Math.Max(0, entriesNow));
                needEvict = entriesNow > _maxTotalEntries;
            }
            entry.Stamp = mut.NewStamp;
            Volatile.Write(ref entry.Referenced, 1);
            entry.TouchOrder = Interlocked.Increment(ref _touchSeq);

            if (entry.EntryCount > _maxTotalEntries)
            {
                RemoveEntryFromShardLocked(shard, entry);
                needEvict = false;
            }
        }
        finally
        {
            shard.RwLock.ExitWriteLock();
        }

        if (needEvict)
            EvictIfOverBudget(protectKey: key);
    }

    public void OnEntryReplacedSameName(DirMutationStamp mut)
    {
        var key = (mut.SubvolId, mut.DirIno);
        var shard = _shards[ShardIndex(mut.SubvolId, mut.DirIno)];

        shard.RwLock.EnterWriteLock();
        try
        {
            if (!shard.Dirs.TryGetValue(key, out var entry))
                return;
            if (entry.Stamp.InodeGen != mut.NewStamp.InodeGen || entry.Stamp.Sequence != mut.PrevSeq)
            {
                RemoveEntryFromShardLocked(shard, entry);
                return;
            }

            entry.Stamp = mut.NewStamp;
            Volatile.Write(ref entry.Referenced, 1);
            entry.TouchOrder = Interlocked.Increment(ref _touchSeq);
        }
        finally
        {
            shard.RwLock.ExitWriteLock();
        }
    }

    public void InvalidateDir(ulong subvolId, ulong dirIno)
    {
        var key = (subvolId, dirIno);
        var shard = _shards[ShardIndex(subvolId, dirIno)];
        shard.RwLock.EnterWriteLock();
        try
        {
            if (shard.Dirs.TryGetValue(key, out var entry))
                RemoveEntryFromShardLocked(shard, entry);
        }
        finally
        {
            shard.RwLock.ExitWriteLock();
        }
    }

    public void Clear()
    {
        for (int i = 0; i < ShardCount; i++)
        {
            var shard = _shards[i];
            shard.RwLock.EnterWriteLock();
            try
            {
                shard.Dirs.Clear();
            }
            finally
            {
                shard.RwLock.ExitWriteLock();
            }
        }
        Volatile.Write(ref _totalDirs, 0);
        Volatile.Write(ref _totalEntries, 0);
        Volatile.Write(ref _metrics.CaseCacheEntries, 0);
    }

    private void RemoveEntryFromShardLocked(Shard shard, DirCacheEntry entry)
    {
        if (shard.Dirs.Remove(entry.Key))
        {
            Interlocked.Decrement(ref _totalDirs);
            long entriesNow = Interlocked.Add(ref _totalEntries, -entry.EntryCount);
            Volatile.Write(ref _metrics.CaseCacheEntries, Math.Max(0, entriesNow));
        }
    }

    private void EvictIfOverBudget((ulong SubvolId, ulong DirIno) protectKey)
    {
        lock (_evictLock)
        {
            while (Volatile.Read(ref _totalDirs) > _maxDirs || Volatile.Read(ref _totalEntries) > _maxTotalEntries)
            {
                int victimShardIdx = -1;
                (ulong SubvolId, ulong DirIno) victimKey = default;
                long oldestOrder = long.MaxValue;
                bool foundUnreferenced = false;

                for (int i = 0; i < ShardCount; i++)
                {
                    var shard = _shards[i];
                    shard.RwLock.EnterReadLock();
                    try
                    {
                        foreach (var (k, e) in shard.Dirs)
                        {
                            if (k == protectKey)
                                continue;
                            bool unref = Volatile.Read(ref e.Referenced) == 0;
                            if (unref)
                            {
                                if (!foundUnreferenced || e.TouchOrder < oldestOrder)
                                {
                                    foundUnreferenced = true;
                                    oldestOrder = e.TouchOrder;
                                    victimShardIdx = i;
                                    victimKey = k;
                                }
                            }
                            else if (!foundUnreferenced && e.TouchOrder < oldestOrder)
                            {
                                oldestOrder = e.TouchOrder;
                                victimShardIdx = i;
                                victimKey = k;
                            }
                        }
                    }
                    finally
                    {
                        shard.RwLock.ExitReadLock();
                    }
                }

                if (victimShardIdx < 0)
                    break;

                var victimShard = _shards[victimShardIdx];
                victimShard.RwLock.EnterWriteLock();
                try
                {
                    if (victimShard.Dirs.TryGetValue(victimKey, out var victim))
                        RemoveEntryFromShardLocked(victimShard, victim);
                }
                finally
                {
                    victimShard.RwLock.ExitWriteLock();
                }
            }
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
}
