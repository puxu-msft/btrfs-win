using System.Runtime.CompilerServices;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Immutable, lock-free 64-shard copy-on-write map for staged B-tree nodes published on <see cref="FsSnapshot"/>.
/// Updating <c>t</c> touched nodes copies only the <c>t</c> affected shards rather than the entire dirty-node table,
/// keeping per-operation staging cost O(t) while allowing concurrent lock-free O(1) shard + binary-search reads.
/// </summary>
[SkipLocalsInit]
internal sealed class StagedNodeMap
{
    private const int ShardCount = 64;
    private const int ShardMask = ShardCount - 1;

    private readonly struct Entry(ulong key, TreeNode value)
    {
        public readonly ulong Key = key;
        public readonly TreeNode Value = value;
    }

    public static readonly StagedNodeMap Empty = new(new Entry[]?[ShardCount]);

    private readonly Entry[]?[] _shards;

    private StagedNodeMap(Entry[]?[] shards)
    {
        _shards = shards;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static int ShardIndex(ulong logical)
    {
        // Node addresses are typically aligned to 4 KiB / 16 KiB; mix with Knuth multiplicative hash.
        ulong h = (logical >> 12) * 11400714819323198485UL;
        return (int)(h >> 58) & ShardMask;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public bool TryGetValue(ulong logical, out TreeNode node)
    {
        var shard = _shards[ShardIndex(logical)];
        if (shard is null)
        {
            node = null!;
            return false;
        }

        int lo = 0;
        int hi = shard.Length - 1;
        while (lo <= hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            ulong k = shard[mid].Key;
            if (k == logical)
            {
                node = shard[mid].Value;
                return true;
            }
            if (k < logical) lo = mid + 1;
            else hi = mid - 1;
        }

        node = null!;
        return false;
    }

    /// <summary>
    /// Publishes a new immutable <see cref="StagedNodeMap"/> by cloning only nodes in <paramref name="touched"/>
    /// (still present in <paramref name="liveDirtyNodes"/>) and removing any keys in <paramref name="freed"/>.
    /// Untouched shards are shared by reference with the previous snapshot.
    /// </summary>
    public StagedNodeMap WithUpdates(
        HashSet<ulong> touched,
        HashSet<ulong> freed,
        Dictionary<ulong, TreeNode> liveDirtyNodes)
    {
        if (touched.Count == 0 && freed.Count == 0)
            return this;

        ulong dirtyShardMask = 0;
        foreach (ulong b in touched)
            dirtyShardMask |= 1UL << ShardIndex(b);
        foreach (ulong b in freed)
            dirtyShardMask |= 1UL << ShardIndex(b);

        if (dirtyShardMask == 0)
            return this;

        var nextShards = (Entry[]?[])_shards.Clone();

        // Update each affected shard independently.
        ulong mask = dirtyShardMask;
        while (mask != 0)
        {
            int sIdx = System.Numerics.BitOperations.TrailingZeroCount(mask);
            mask &= mask - 1;

            var oldShard = _shards[sIdx];
            var updated = oldShard is not null ? new List<Entry>(oldShard.Length + 2) : new List<Entry>(4);
            if (oldShard is not null)
            {
                for (int i = 0; i < oldShard.Length; i++)
                {
                    ulong k = oldShard[i].Key;
                    if (freed.Contains(k) && !liveDirtyNodes.ContainsKey(k))
                        continue;
                    if (touched.Contains(k))
                        continue; // Replaced below with fresh immutable clone if still live.
                    updated.Add(oldShard[i]);
                }
            }

            foreach (ulong b in touched)
            {
                if (ShardIndex(b) != sIdx)
                    continue;
                if (liveDirtyNodes.TryGetValue(b, out var live))
                    updated.Add(new Entry(b, live.Clone()));
            }

            if (updated.Count == 0)
            {
                nextShards[sIdx] = null;
            }
            else
            {
                updated.Sort(static (a, b) => a.Key.CompareTo(b.Key));
                nextShards[sIdx] = updated.ToArray();
            }
        }

        return new StagedNodeMap(nextShards);
    }

    /// <summary>
    /// Builds an immutable 64-shard read-only lookup map directly from a finalized transaction's dirty nodes
    /// (zero TreeNode cloning when callers guarantee the dirty nodes will no longer be mutated).
    /// </summary>
    public static StagedNodeMap FromDirtyNodes(Dictionary<ulong, TreeNode> dirtyNodes)
    {
        if (dirtyNodes.Count == 0)
            return Empty;

        var buckets = new List<Entry>?[ShardCount];
        foreach (var (bytenr, node) in dirtyNodes)
        {
            int sIdx = ShardIndex(bytenr);
            var list = buckets[sIdx] ??= new List<Entry>(4);
            list.Add(new Entry(bytenr, node));
        }

        var shards = new Entry[]?[ShardCount];
        for (int i = 0; i < ShardCount; i++)
        {
            var list = buckets[i];
            if (list is null || list.Count == 0)
                continue;
            if (list.Count > 1)
                list.Sort(static (a, b) => a.Key.CompareTo(b.Key));
            shards[i] = list.ToArray();
        }
        return new StagedNodeMap(shards);
    }
}
