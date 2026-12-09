using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Extreme-concurrency 64-shard CLOCK/LRU cache with:
/// - Zero-allocation lock-free L1 direct-mapped hot table (1024 slots reusing immutable CacheNode references)
/// - Lock-free L2 per-shard chained hash reads (GC-safe immutable nodes; no lock acquisition on TryGet!)
/// - Dirty-only atomic CLOCK reference bit (avoids MESI write-invalidate on already-hot entries)
/// - 64-byte cache-line padded per-shard hit/miss/eviction counters (eliminates cross-core ping-pong)
/// </summary>
[SkipLocalsInit]
internal sealed class ShardedLruCache<TKey, TValue> where TKey : notnull
{
    private const int ShardCount = 64;
    private const int ShardMask = ShardCount - 1;
    private const int HotTableSize = 1024;
    private const int HotTableMask = HotTableSize - 1;

    private sealed class CacheNode
    {
        public readonly TKey Key;
        public readonly TValue Value;
        public readonly long Cost;
        public readonly int HotIdx;
        public CacheNode? HashNext; // Never cleared on unlink so concurrent lock-free readers finish traversal safely.
        public int Referenced;
        public int SlotIndex;

        public CacheNode(TKey key, TValue value, long cost, int hotIdx)
        {
            Key = key;
            Value = value;
            Cost = cost;
            HotIdx = hotIdx;
            Referenced = 1;
            SlotIndex = -1;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PaddedCounters
    {
        private long _p0, _p1, _p2, _p3, _p4, _p5, _p6, _p7;
        public long Hits;
        public long Misses;
        public long Evictions;
        private long _q3, _q4, _q5, _q6, _q7;
    }

    private readonly Shard[] _shards;
    private readonly CacheNode?[] _hotTable = new CacheNode?[HotTableSize];
    private readonly PaddedCounters[] _counters = new PaddedCounters[ShardCount];

    public long Hits
    {
        get
        {
            long sum = 0;
            for (int i = 0; i < ShardCount; i++)
                sum += Volatile.Read(ref _counters[i].Hits);
            return sum;
        }
    }

    public long Misses
    {
        get
        {
            long sum = 0;
            for (int i = 0; i < ShardCount; i++)
                sum += Volatile.Read(ref _counters[i].Misses);
            return sum;
        }
    }

    public long Evictions
    {
        get
        {
            long sum = 0;
            for (int i = 0; i < ShardCount; i++)
                sum += Volatile.Read(ref _counters[i].Evictions);
            return sum;
        }
    }

    public ShardedLruCache(long maxTotalCost, int maxEntriesPerShard = 256)
    {
        long costPerShard = Math.Max(1, (maxTotalCost + ShardCount - 1) / ShardCount);
        int capPerShard = Math.Max(4, maxEntriesPerShard);
        _shards = new Shard[ShardCount];
        for (int i = 0; i < ShardCount; i++)
            _shards[i] = new Shard(this, i, costPerShard, capPerShard);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ulong MixHash(TKey key)
    {
        ulong h = (uint)EqualityComparer<TKey>.Default.GetHashCode(key);
        return h * 11400714819323198485UL;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private int CounterSlot() => Environment.CurrentManagedThreadId & ShardMask;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public bool TryGet(TKey key, out TValue value)
    {
        ulong mixed = MixHash(key);
        int hotIdx = (int)(mixed >> (64 - 10)) & HotTableMask;
        var hot = Volatile.Read(ref _hotTable[hotIdx]);
        if (hot is not null && EqualityComparer<TKey>.Default.Equals(hot.Key, key))
        {
            if (Volatile.Read(ref hot.Referenced) == 0)
                Volatile.Write(ref hot.Referenced, 1);
            Interlocked.Increment(ref _counters[CounterSlot()].Hits);
            value = hot.Value;
            return true;
        }

        int shardIdx = (int)(mixed >> (64 - 6)) & ShardMask;
        var node = _shards[shardIdx].TryGetLockFree(key, mixed);
        if (node is not null)
        {
            Interlocked.Increment(ref _counters[CounterSlot()].Hits);
            if (!ReferenceEquals(hot, node))
                Volatile.Write(ref _hotTable[hotIdx], node);
            value = node.Value;
            return true;
        }

        Interlocked.Increment(ref _counters[CounterSlot()].Misses);
        value = default!;
        return false;
    }

    public void Put(TKey key, TValue value, long cost = 1)
    {
        ulong mixed = MixHash(key);
        int shardIdx = (int)(mixed >> (64 - 6)) & ShardMask;
        int hotIdx = (int)(mixed >> (64 - 10)) & HotTableMask;
        var node = _shards[shardIdx].Put(key, value, Math.Max(1, cost), mixed, hotIdx);
        if (node is not null)
            Volatile.Write(ref _hotTable[hotIdx], node);
    }

    public void Remove(TKey key)
    {
        ulong mixed = MixHash(key);
        int shardIdx = (int)(mixed >> (64 - 6)) & ShardMask;
        int hotIdx = (int)(mixed >> (64 - 10)) & HotTableMask;
        _shards[shardIdx].Remove(key, mixed);
        var hot = Volatile.Read(ref _hotTable[hotIdx]);
        if (hot is not null && EqualityComparer<TKey>.Default.Equals(hot.Key, key))
            Volatile.Write(ref _hotTable[hotIdx], null);
    }

    public void Clear()
    {
        Array.Clear(_hotTable);
        for (int i = 0; i < ShardCount; i++)
            _shards[i].Clear();
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void ClearHotSlotIfMatch(CacheNode evicted)
    {
        int idx = evicted.HotIdx;
        if (ReferenceEquals(Volatile.Read(ref _hotTable[idx]), evicted))
            Volatile.Write(ref _hotTable[idx], null);
    }

    [StructLayout(LayoutKind.Sequential)]
    private sealed class Shard
    {
        private long _padA0, _padA1, _padA2, _padA3, _padA4, _padA5, _padA6, _padA7;

        private readonly ShardedLruCache<TKey, TValue> _owner;
        private readonly int _shardIdx;
        private readonly Lock _lock = new();
        private readonly CacheNode?[] _buckets;
        private readonly int _bucketMask;
        private readonly CacheNode?[] _slots;
        private readonly long _maxCost;
        private long _currentCost;
        private int _count;
        private int _clockHand;

        private long _padB0, _padB1, _padB2, _padB3, _padB4, _padB5, _padB6, _padB7;

        public Shard(ShardedLruCache<TKey, TValue> owner, int shardIdx, long maxCost, int capacity)
        {
            _owner = owner;
            _shardIdx = shardIdx;
            _maxCost = maxCost;
            _slots = new CacheNode?[capacity];
            int bucketCount = (int)BitOperations.RoundUpToPowerOf2((uint)Math.Max(8, capacity * 2));
            _buckets = new CacheNode?[bucketCount];
            _bucketMask = bucketCount - 1;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private int BucketIndex(ulong mixed) => (int)(mixed >> 20) & _bucketMask;

        /// <summary>
        /// Completely lock-free read against the chained bucket list.
        /// Safe under concurrent Put/Remove/Evict because nodes are immutable and HashNext is never cleared on unlink.
        /// </summary>
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public CacheNode? TryGetLockFree(TKey key, ulong mixed)
        {
            var cur = Volatile.Read(ref _buckets[BucketIndex(mixed)]);
            while (cur is not null)
            {
                if (EqualityComparer<TKey>.Default.Equals(cur.Key, key))
                {
                    if (Volatile.Read(ref cur.Referenced) == 0)
                        Volatile.Write(ref cur.Referenced, 1);
                    return cur;
                }
                cur = Volatile.Read(ref cur.HashNext);
            }
            return null;
        }

        public CacheNode? Put(TKey key, TValue value, long cost, ulong mixed, int hotIdx)
        {
            if (cost > _maxCost)
                return null;

            int bIdx = BucketIndex(mixed);
            var newNode = new CacheNode(key, value, cost, hotIdx);

            lock (_lock)
            {
                // Check if key already exists in this bucket.
                CacheNode? prev = null;
                CacheNode? cur = _buckets[bIdx];
                while (cur is not null)
                {
                    if (EqualityComparer<TKey>.Default.Equals(cur.Key, key))
                    {
                        // Insert new immutable node at bucket head FIRST, then unlink old node so concurrent readers
                        // always observe either old or new without missing the key.
                        int existingSlot = cur.SlotIndex;
                        newNode.SlotIndex = existingSlot;
                        newNode.HashNext = _buckets[bIdx];
                        Volatile.Write(ref _buckets[bIdx], newNode);

                        if (prev is null)
                            Volatile.Write(ref newNode.HashNext, cur.HashNext);
                        else
                            Volatile.Write(ref prev.HashNext, cur.HashNext);

                        _slots[existingSlot] = newNode;
                        _currentCost = _currentCost - cur.Cost + cost;
                        EvictToBudgetLocked(protectSlot: existingSlot);
                        return newNode;
                    }
                    prev = cur;
                    cur = cur.HashNext;
                }

                // Make room if cost budget or slot capacity would be exceeded.
                while (_count > 0 && (_currentCost + cost > _maxCost || _count >= _slots.Length))
                {
                    if (!EvictClockLocked(protectSlot: -1))
                        break;
                }

                int slot = FindFreeSlotLocked();
                if (slot < 0)
                    return null;

                newNode.SlotIndex = slot;
                _slots[slot] = newNode;
                _count++;
                _currentCost += cost;

                newNode.HashNext = _buckets[bIdx];
                Volatile.Write(ref _buckets[bIdx], newNode);
                return newNode;
            }
        }

        public void Remove(TKey key, ulong mixed)
        {
            int bIdx = BucketIndex(mixed);
            lock (_lock)
            {
                CacheNode? prev = null;
                CacheNode? cur = _buckets[bIdx];
                while (cur is not null)
                {
                    if (EqualityComparer<TKey>.Default.Equals(cur.Key, key))
                    {
                        if (prev is null)
                            Volatile.Write(ref _buckets[bIdx], cur.HashNext);
                        else
                            Volatile.Write(ref prev.HashNext, cur.HashNext);

                        int slot = cur.SlotIndex;
                        if (slot >= 0 && slot < _slots.Length && ReferenceEquals(_slots[slot], cur))
                        {
                            _slots[slot] = null;
                            _count--;
                            _currentCost -= cur.Cost;
                        }
                        return;
                    }
                    prev = cur;
                    cur = cur.HashNext;
                }
            }
        }

        public void Clear()
        {
            lock (_lock)
            {
                for (int i = 0; i < _buckets.Length; i++)
                    Volatile.Write(ref _buckets[i], null);
                Array.Clear(_slots);
                _count = 0;
                _currentCost = 0;
                _clockHand = 0;
            }
        }

        private int FindFreeSlotLocked()
        {
            int len = _slots.Length;
            int start = _clockHand;
            for (int i = 0; i < len; i++)
            {
                int idx = (start + i) % len;
                if (_slots[idx] is null)
                {
                    _clockHand = (idx + 1) % len;
                    return idx;
                }
            }
            return -1;
        }

        private void EvictToBudgetLocked(int protectSlot)
        {
            while (_count > 1 && _currentCost > _maxCost)
            {
                if (!EvictClockLocked(protectSlot))
                    break;
            }
        }

        private bool EvictClockLocked(int protectSlot)
        {
            int len = _slots.Length;
            // At most 2 full sweeps: first clears Referenced=1, second guaranteed to find a victim.
            for (int step = 0; step < len * 2; step++)
            {
                int idx = _clockHand;
                _clockHand = (idx + 1) % len;
                if (idx == protectSlot)
                    continue;
                var candidate = _slots[idx];
                if (candidate is null)
                    continue;
                if (Volatile.Read(ref candidate.Referenced) != 0)
                {
                    Volatile.Write(ref candidate.Referenced, 0);
                    continue;
                }

                UnlinkFromBucketLocked(candidate);
                _slots[idx] = null;
                _count--;
                _currentCost -= candidate.Cost;
                _owner.ClearHotSlotIfMatch(candidate);
                Interlocked.Increment(ref _owner._counters[_shardIdx].Evictions);
                return true;
            }

            // Fallback under extreme concurrent read storms where hot threads continuously re-set Referenced=1
            // between CLOCK sweeps: force-evict the first eligible slot at _clockHand so budget/capacity stays strictly bounded.
            for (int step = 0; step < len; step++)
            {
                int idx = _clockHand;
                _clockHand = (idx + 1) % len;
                if (idx == protectSlot)
                    continue;
                var victim = _slots[idx];
                if (victim is null)
                    continue;

                UnlinkFromBucketLocked(victim);
                _slots[idx] = null;
                _count--;
                _currentCost -= victim.Cost;
                _owner.ClearHotSlotIfMatch(victim);
                Interlocked.Increment(ref _owner._counters[_shardIdx].Evictions);
                return true;
            }
            return false;
        }

        private void UnlinkFromBucketLocked(CacheNode target)
        {
            int bIdx = BucketIndex(MixHash(target.Key));
            CacheNode? prev = null;
            CacheNode? cur = _buckets[bIdx];
            while (cur is not null)
            {
                if (ReferenceEquals(cur, target))
                {
                    if (prev is null)
                        Volatile.Write(ref _buckets[bIdx], cur.HashNext);
                    else
                        Volatile.Write(ref prev.HashNext, cur.HashNext);
                    return;
                }
                prev = cur;
                cur = cur.HashNext;
            }
        }
    }
}
