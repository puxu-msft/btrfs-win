using System.Runtime.CompilerServices;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// High-concurrency sharded LRU cache with a lock-free direct-mapped L1 hot table
/// (eliminating cross-core lock contention on hot root/leaf tree blocks) backed by
/// 32 zero-allocation array-backed LRU shards.
/// </summary>
internal sealed class ShardedLruCache<TKey, TValue> where TKey : notnull
{
    private const int ShardCount = 32;
    private const int ShardMask = ShardCount - 1;
    private const int HotTableSize = 256;
    private const int HotTableMask = HotTableSize - 1;

    private sealed class HotEntry(TKey key, TValue value)
    {
        public readonly TKey Key = key;
        public readonly TValue Value = value;
    }

    private readonly Shard[] _shards;
    private readonly HotEntry?[] _hotTable = new HotEntry?[HotTableSize];
    private long _hits;
    private long _misses;
    private long _evictions;

    public long Hits => Volatile.Read(ref _hits);
    public long Misses => Volatile.Read(ref _misses);
    public long Evictions => Volatile.Read(ref _evictions);

    public ShardedLruCache(long maxTotalCost, int maxEntriesPerShard = 256)
    {
        long costPerShard = Math.Max(1, (maxTotalCost + ShardCount - 1) / ShardCount);
        int capPerShard = Math.Max(4, maxEntriesPerShard);
        _shards = new Shard[ShardCount];
        for (int i = 0; i < ShardCount; i++)
            _shards[i] = new Shard(this, costPerShard, capPerShard);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ulong MixHash(TKey key)
    {
        ulong h = (uint)EqualityComparer<TKey>.Default.GetHashCode(key);
        return h * 11400714819323198485UL;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public bool TryGet(TKey key, out TValue value)
    {
        ulong mixed = MixHash(key);
        int hotIdx = (int)(mixed >> (64 - 8)) & HotTableMask;
        var hot = Volatile.Read(ref _hotTable[hotIdx]);
        if (hot is not null && EqualityComparer<TKey>.Default.Equals(hot.Key, key))
        {
            Interlocked.Increment(ref _hits);
            value = hot.Value;
            return true;
        }

        int shardIdx = (int)(mixed >> (64 - 5)) & ShardMask;
        if (_shards[shardIdx].TryGet(key, out value))
        {
            Interlocked.Increment(ref _hits);
            Volatile.Write(ref _hotTable[hotIdx], new HotEntry(key, value));
            return true;
        }
        Interlocked.Increment(ref _misses);
        return false;
    }

    public void Put(TKey key, TValue value, long cost = 1)
    {
        ulong mixed = MixHash(key);
        int shardIdx = (int)(mixed >> (64 - 5)) & ShardMask;
        int hotIdx = (int)(mixed >> (64 - 8)) & HotTableMask;
        _shards[shardIdx].Put(key, value, Math.Max(1, cost));
        Volatile.Write(ref _hotTable[hotIdx], new HotEntry(key, value));
    }

    public void Remove(TKey key)
    {
        ulong mixed = MixHash(key);
        int shardIdx = (int)(mixed >> (64 - 5)) & ShardMask;
        int hotIdx = (int)(mixed >> (64 - 8)) & HotTableMask;
        _shards[shardIdx].Remove(key);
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

    private sealed class Shard
    {
        private struct Entry
        {
            public TKey Key;
            public TValue Value;
            public long Cost;
            public int Prev;
            public int Next;
        }

        private readonly ShardedLruCache<TKey, TValue> _owner;
        private readonly Lock _lock = new();
        private readonly Dictionary<TKey, int> _map;
        private readonly Entry[] _entries;
        private readonly long _maxCost;
        private long _currentCost;
        private int _head = -1;
        private int _tail = -1;
        private int _allocatedCount;
        private int _freeHead = -1;

        public Shard(ShardedLruCache<TKey, TValue> owner, long maxCost, int capacity)
        {
            _owner = owner;
            _maxCost = maxCost;
            _entries = new Entry[capacity];
            _map = new Dictionary<TKey, int>(Math.Min(capacity, 64));
        }

        public bool TryGet(TKey key, out TValue value)
        {
            lock (_lock)
            {
                if (_map.TryGetValue(key, out int idx))
                {
                    if (idx != _head)
                        MoveToHead(idx);
                    value = _entries[idx].Value;
                    return true;
                }
                value = default!;
                return false;
            }
        }

        public void Put(TKey key, TValue value, long cost)
        {
            if (cost > _maxCost)
                return;

            lock (_lock)
            {
                if (_map.TryGetValue(key, out int existingIdx))
                {
                    _currentCost -= _entries[existingIdx].Cost;
                    _entries[existingIdx].Value = value;
                    _entries[existingIdx].Cost = cost;
                    _currentCost += cost;
                    if (existingIdx != _head)
                        MoveToHead(existingIdx);
                    EvictToBudget();
                    return;
                }

                // Make room if cost budget or slot capacity would be exceeded.
                while (_tail != -1 && (_currentCost + cost > _maxCost || (_freeHead == -1 && _allocatedCount >= _entries.Length)))
                {
                    EvictTail();
                }

                int slot = AllocSlot();
                if (slot < 0)
                    return;

                ref var e = ref _entries[slot];
                e.Key = key;
                e.Value = value;
                e.Cost = cost;
                e.Prev = -1;
                e.Next = _head;

                if (_head != -1)
                    _entries[_head].Prev = slot;
                else
                    _tail = slot;
                _head = slot;

                _map[key] = slot;
                _currentCost += cost;
            }
        }

        public void Remove(TKey key)
        {
            lock (_lock)
            {
                if (!_map.Remove(key, out int idx))
                    return;
                Unlink(idx);
                _currentCost -= _entries[idx].Cost;
                FreeSlot(idx);
            }
        }

        public void Clear()
        {
            lock (_lock)
            {
                _map.Clear();
                Array.Clear(_entries, 0, _allocatedCount);
                _head = -1;
                _tail = -1;
                _allocatedCount = 0;
                _freeHead = -1;
                _currentCost = 0;
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void MoveToHead(int idx)
        {
            Unlink(idx);
            ref var e = ref _entries[idx];
            e.Prev = -1;
            e.Next = _head;
            if (_head != -1)
                _entries[_head].Prev = idx;
            else
                _tail = idx;
            _head = idx;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void Unlink(int idx)
        {
            ref var e = ref _entries[idx];
            int prev = e.Prev;
            int next = e.Next;
            if (prev != -1) _entries[prev].Next = next;
            else _head = next;
            if (next != -1) _entries[next].Prev = prev;
            else _tail = prev;
            e.Prev = -1;
            e.Next = -1;
        }

        private void EvictToBudget()
        {
            while (_tail != -1 && _currentCost > _maxCost)
                EvictTail();
        }

        private void EvictTail()
        {
            int idx = _tail;
            if (idx == -1) return;
            _map.Remove(_entries[idx].Key);
            _currentCost -= _entries[idx].Cost;
            Unlink(idx);
            FreeSlot(idx);
            Interlocked.Increment(ref _owner._evictions);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private int AllocSlot()
        {
            if (_freeHead != -1)
            {
                int slot = _freeHead;
                _freeHead = _entries[slot].Next;
                return slot;
            }
            if (_allocatedCount < _entries.Length)
                return _allocatedCount++;
            return -1;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void FreeSlot(int idx)
        {
            ref var e = ref _entries[idx];
            e.Key = default!;
            e.Value = default!;
            e.Cost = 0;
            e.Prev = -1;
            e.Next = _freeHead;
            _freeHead = idx;
        }
    }
}
