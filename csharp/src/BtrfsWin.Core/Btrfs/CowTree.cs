using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace BtrfsWin.Core.Btrfs;

[SkipLocalsInit]
internal sealed class CowTree
{
    public BtrfsTransaction Tx { get; }
    public ulong Owner { get; }
    public ulong Root { get; set; }
    public byte Level { get; set; }
    public ulong BytesUsed { get; set; }
    public bool Dirty { get; set; }

    public CowTree(BtrfsTransaction tx, ulong owner, ulong root, byte level, ulong bytesUsed)
    {
        Tx = tx;
        Owner = owner;
        Root = root;
        Level = level;
        BytesUsed = bytesUsed;
    }

    private int MaxLeafPayload => (int)Tx.BaseSnap.Sb.NodeSize - BtrfsConstants.HeaderSize;
    private int MaxKeyPtrs => ((int)Tx.BaseSnap.Sb.NodeSize - BtrfsConstants.HeaderSize) / BtrfsConstants.KeyPtrSize;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static int LeafBytes(List<LeafItem> items)
    {
        var span = CollectionsMarshal.AsSpan(items);
        int n = span.Length * BtrfsConstants.ItemSize;
        for (int i = 0; i < span.Length; i++)
            n += span[i].Length;
        return n;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private TreeNode ReadNode(ulong bytenr)
    {
        if (Tx.DirtyNodes.TryGetValue(bytenr, out var dirty))
            return dirty;
        return Tx.Fs.ReadNodeSnap(Tx.BaseSnap, bytenr);
    }

    private TreeNode CowNode(ulong bytenr)
    {
        var orig = ReadNode(bytenr);
        if (orig.Header.Generation == Tx.Gen)
        {
            Tx.DirtyNodes[bytenr] = orig;
            Dirty = true;
            return orig;
        }

        ulong newBytenr = Tx.AllocTreeBlock(Owner);
        var cloned = orig.Clone();
        cloned.Header.Bytenr = newBytenr;
        cloned.Header.Generation = Tx.Gen;
        cloned.Header.Owner = Owner;
        cloned.Header.Flags = BtrfsConstants.HeaderFlagWritten | BtrfsConstants.HeaderBackrefRev1;
        cloned.Header.Fsid = (byte[])Tx.BaseSnap.Sb.EffectiveMetadataUuid.Clone();
        cloned.Header.ChunkTreeUuid = (byte[])Tx.BaseSnap.ChunkTreeUuid.Clone();

        Tx.DirtyNodes[newBytenr] = cloned;
        Tx.QueueTreeAlloc(newBytenr, Owner, cloned.Header.Level, cloned.FirstKey());
        Tx.QueueTreeFree(bytenr, Owner, orig.Header.Level, orig.Header.Generation);
        Dirty = true;
        return cloned;
    }

    private TreeNode AllocNewNode(byte level)
    {
        ulong bytenr = Tx.AllocTreeBlock(Owner);
        var node = new TreeNode
        {
            Header = new TreeHeader
            {
                Fsid = (byte[])Tx.BaseSnap.Sb.EffectiveMetadataUuid.Clone(),
                Bytenr = bytenr,
                Flags = BtrfsConstants.HeaderFlagWritten | BtrfsConstants.HeaderBackrefRev1,
                ChunkTreeUuid = (byte[])Tx.BaseSnap.ChunkTreeUuid.Clone(),
                Generation = Tx.Gen,
                Owner = Owner,
                Level = level,
            },
        };
        Tx.DirtyNodes[bytenr] = node;
        BytesUsed += Tx.BaseSnap.Sb.NodeSize;
        Dirty = true;
        return node;
    }

    private void FreeNode(TreeNode node)
    {
        ulong bytenr = node.Header.Bytenr;
        Tx.DirtyNodes.Remove(bytenr);
        Tx.QueueTreeFree(bytenr, Owner, node.Header.Level, node.Header.Generation);
        ulong nodeSize = Tx.BaseSnap.Sb.NodeSize;
        if (BytesUsed >= nodeSize)
            BytesUsed -= nodeSize;
        Dirty = true;
    }

    public bool TryGet(DiskKey target, out LeafItem result)
    {
        ulong cur = Root;
        while (true)
        {
            var node = ReadNode(cur);
            if (node.Header.Level == 0)
            {
                var items = CollectionsMarshal.AsSpan(node.Items);
                int idx = BtrfsFileSystem.LowerBoundItems(items, target);
                if (idx < items.Length && items[idx].Key == target)
                {
                    result = items[idx];
                    return true;
                }
                result = default;
                return false;
            }
            var ptrs = CollectionsMarshal.AsSpan(node.KeyPtrs);
            if (ptrs.Length == 0)
            {
                result = default;
                return false;
            }
            int childIdx = BtrfsFileSystem.UpperBoundKeyPtrs(ptrs, target) - 1;
            if (childIdx < 0)
            {
                result = default;
                return false;
            }
            cur = ptrs[childIdx].BlockPtr;
        }
    }

    public bool TrySearchLower(DiskKey target, out LeafItem result)
    {
        return SearchLowerNode(Root, target, out result);
    }

    private bool SearchLowerNode(ulong bytenr, DiskKey target, out LeafItem result)
    {
        var node = ReadNode(bytenr);
        if (node.Header.Level == 0)
        {
            var items = CollectionsMarshal.AsSpan(node.Items);
            int idx = BtrfsFileSystem.UpperBoundItems(items, target) - 1;
            if (idx < 0)
            {
                result = default;
                return false;
            }
            result = items[idx];
            return true;
        }
        var ptrs = CollectionsMarshal.AsSpan(node.KeyPtrs);
        if (ptrs.Length == 0)
        {
            result = default;
            return false;
        }
        int childIdx = BtrfsFileSystem.UpperBoundKeyPtrs(ptrs, target) - 1;
        if (childIdx < 0)
        {
            result = default;
            return false;
        }
        for (int i = childIdx; i >= 0; i--)
        {
            if (SearchLowerNode(ptrs[i].BlockPtr, target, out result))
                return true;
        }
        result = default;
        return false;
    }

    public void ScanRange(DiskKey minKey, DiskKey maxKey, Func<LeafItem, bool> visitor)
    {
        ScanRangeNode(Root, minKey, maxKey, visitor);
    }

    private bool ScanRangeNode(ulong bytenr, DiskKey minKey, DiskKey maxKey, Func<LeafItem, bool> visitor)
    {
        var node = ReadNode(bytenr);
        if (node.Header.Level == 0)
        {
            var items = node.Items;
            int start = BtrfsFileSystem.LowerBoundItems(CollectionsMarshal.AsSpan(items), minKey);
            for (int i = start; i < items.Count; i++)
            {
                var it = items[i];
                if (it.Key.CompareTo(maxKey) > 0)
                    return false;
                if (!visitor(it))
                    return false;
            }
            return true;
        }
        var ptrs = node.KeyPtrs;
        if (ptrs.Count == 0)
            return true;

        int startChild = BtrfsFileSystem.UpperBoundKeyPtrs(CollectionsMarshal.AsSpan(ptrs), minKey) - 1;
        if (startChild < 0) startChild = 0;

        for (int i = startChild; i < ptrs.Count; i++)
        {
            if (ptrs[i].Key.CompareTo(maxKey) > 0)
                return false;
            if (!ScanRangeNode(ptrs[i].BlockPtr, minKey, maxKey, visitor))
                return false;
        }
        return true;
    }

    public void Put(DiskKey key, byte[] data) => Put(key, (ReadOnlyMemory<byte>)data);

    public void Put(DiskKey key, ReadOnlyMemory<byte> data)
    {
        if (BtrfsConstants.ItemSize + data.Length > MaxLeafPayload)
            throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: item {key} size {data.Length} exceeds max leaf payload {MaxLeafPayload}");

        var (rootNode, rightSib) = PutRec(Root, key, data);
        if (rightSib is not null)
        {
            var newRoot = AllocNewNode((byte)(rootNode.Header.Level + 1));
            newRoot.KeyPtrs =
            [
                new KeyPtr(rootNode.FirstKey(), rootNode.Header.Bytenr, rootNode.Header.Generation),
                new KeyPtr(rightSib.FirstKey(), rightSib.Header.Bytenr, rightSib.Header.Generation),
            ];
            Tx.QueueTreeAlloc(newRoot.Header.Bytenr, Owner, newRoot.Header.Level, newRoot.FirstKey());
            Root = newRoot.Header.Bytenr;
            Level = newRoot.Header.Level;
        }
        else
        {
            Root = rootNode.Header.Bytenr;
            Level = rootNode.Header.Level;
        }
    }

    private (TreeNode Left, TreeNode? Right) PutRec(ulong bytenr, DiskKey key, ReadOnlyMemory<byte> data)
    {
        var node = CowNode(bytenr);
        if (node.Header.Level == 0)
        {
            int idx = BtrfsFileSystem.LowerBoundItems(CollectionsMarshal.AsSpan(node.Items), key);
            if (idx < node.Items.Count && node.Items[idx].Key == key)
                node.Items[idx] = new LeafItem(key, data);
            else
                node.Items.Insert(idx, new LeafItem(key, data));

            if (LeafBytes(node.Items) <= MaxLeafPayload)
                return (node, null);

            int splitIdx = ChooseLeafSplit(node.Items, MaxLeafPayload);
            var sib = AllocNewNode(0);
            sib.Items = node.Items.GetRange(splitIdx, node.Items.Count - splitIdx);
            node.Items.RemoveRange(splitIdx, node.Items.Count - splitIdx);
            Tx.QueueTreeAlloc(sib.Header.Bytenr, Owner, 0, sib.FirstKey());
            return (node, sib);
        }

        int childIdx = BtrfsFileSystem.UpperBoundKeyPtrs(CollectionsMarshal.AsSpan(node.KeyPtrs), key) - 1;
        if (childIdx < 0) childIdx = 0;

        var (childLeft, childRight) = PutRec(node.KeyPtrs[childIdx].BlockPtr, key, data);
        node.KeyPtrs[childIdx] = new KeyPtr(childLeft.FirstKey(), childLeft.Header.Bytenr, childLeft.Header.Generation);

        if (childRight is not null)
        {
            var kp = new KeyPtr(childRight.FirstKey(), childRight.Header.Bytenr, childRight.Header.Generation);
            node.KeyPtrs.Insert(childIdx + 1, kp);

            if (node.KeyPtrs.Count > MaxKeyPtrs)
            {
                int mid = node.KeyPtrs.Count / 2;
                var sib = AllocNewNode(node.Header.Level);
                sib.KeyPtrs = node.KeyPtrs.GetRange(mid, node.KeyPtrs.Count - mid);
                node.KeyPtrs.RemoveRange(mid, node.KeyPtrs.Count - mid);
                Tx.QueueTreeAlloc(sib.Header.Bytenr, Owner, sib.Header.Level, sib.FirstKey());
                return (node, sib);
            }
        }
        return (node, null);
    }

    private static int ChooseLeafSplit(List<LeafItem> items, int maxBytes)
    {
        var span = CollectionsMarshal.AsSpan(items);
        int total = LeafBytes(items);
        int target = total / 2;
        int leftBytes = 0;
        int best = 1;
        int bestDist = total + 1;
        for (int i = 1; i < span.Length; i++)
        {
            leftBytes += BtrfsConstants.ItemSize + span[i - 1].Length;
            int rightBytes = total - leftBytes;
            if (leftBytes <= maxBytes && rightBytes <= maxBytes)
            {
                int dist = Math.Abs(leftBytes - target);
                if (dist < bestDist)
                {
                    bestDist = dist;
                    best = i;
                }
            }
        }
        return best;
    }

    public bool Delete(DiskKey key)
    {
        var (rootNode, deleted) = DeleteRec(Root, key);
        if (!deleted)
            return false;

        while (rootNode.Header.Level > 0 && rootNode.KeyPtrs.Count == 1)
        {
            ulong childBytenr = rootNode.KeyPtrs[0].BlockPtr;
            var childNode = ReadNode(childBytenr);
            FreeNode(rootNode);
            rootNode = childNode;
        }

        Root = rootNode.Header.Bytenr;
        Level = rootNode.Header.Level;
        return true;
    }

    private (TreeNode Node, bool Deleted) DeleteRec(ulong bytenr, DiskKey key)
    {
        var orig = ReadNode(bytenr);
        if (orig.Header.Level == 0)
        {
            int idx = BtrfsFileSystem.LowerBoundItems(CollectionsMarshal.AsSpan(orig.Items), key);
            if (idx >= orig.Items.Count || orig.Items[idx].Key != key)
                return (orig, false);
            var node = CowNode(bytenr);
            node.Items.RemoveAt(idx);
            return (node, true);
        }

        if (orig.KeyPtrs.Count == 0)
            return (orig, false);

        int childIdx = BtrfsFileSystem.UpperBoundKeyPtrs(CollectionsMarshal.AsSpan(orig.KeyPtrs), key) - 1;
        if (childIdx < 0)
            return (orig, false);

        var (child, deleted) = DeleteRec(orig.KeyPtrs[childIdx].BlockPtr, key);
        if (!deleted)
            return (orig, false);

        var parent = CowNode(bytenr);
        bool childEmpty = (child.Header.Level == 0 && child.Items.Count == 0) ||
                          (child.Header.Level > 0 && child.KeyPtrs.Count == 0);
        if (childEmpty)
        {
            FreeNode(child);
            parent.KeyPtrs.RemoveAt(childIdx);
            return (parent, true);
        }

        parent.KeyPtrs[childIdx] = new KeyPtr(child.FirstKey(), child.Header.Bytenr, child.Header.Generation);
        TryMergeSiblings(parent, childIdx);
        return (parent, true);
    }

    private void TryMergeSiblings(TreeNode parent, int idx)
    {
        if (parent.KeyPtrs.Count < 2)
            return;
        var child = ReadNode(parent.KeyPtrs[idx].BlockPtr);

        if (child.Header.Level == 0)
        {
            int maxB = MaxLeafPayload;
            int childB = LeafBytes(child.Items);
            if (childB > maxB / 4)
                return;

            if (idx > 0)
            {
                var leftSib = ReadNode(parent.KeyPtrs[idx - 1].BlockPtr);
                if (LeafBytes(leftSib.Items) + childB <= (maxB * 3) / 4)
                {
                    var leftW = CowNode(leftSib.Header.Bytenr);
                    leftW.Items.AddRange(child.Items);
                    FreeNode(child);
                    parent.KeyPtrs[idx - 1] = new KeyPtr(leftW.FirstKey(), leftW.Header.Bytenr, leftW.Header.Generation);
                    parent.KeyPtrs.RemoveAt(idx);
                    return;
                }
            }
            if (idx + 1 < parent.KeyPtrs.Count)
            {
                var rightSib = ReadNode(parent.KeyPtrs[idx + 1].BlockPtr);
                if (childB + LeafBytes(rightSib.Items) <= (maxB * 3) / 4)
                {
                    var childW = CowNode(child.Header.Bytenr);
                    childW.Items.AddRange(rightSib.Items);
                    FreeNode(rightSib);
                    parent.KeyPtrs[idx] = new KeyPtr(childW.FirstKey(), childW.Header.Bytenr, childW.Header.Generation);
                    parent.KeyPtrs.RemoveAt(idx + 1);
                    return;
                }
            }
            return;
        }

        int maxP = MaxKeyPtrs;
        if (child.KeyPtrs.Count > maxP / 4)
            return;
        if (idx > 0)
        {
            var leftSib = ReadNode(parent.KeyPtrs[idx - 1].BlockPtr);
            if (leftSib.KeyPtrs.Count + child.KeyPtrs.Count <= (maxP * 3) / 4)
            {
                var leftW = CowNode(leftSib.Header.Bytenr);
                leftW.KeyPtrs.AddRange(child.KeyPtrs);
                FreeNode(child);
                parent.KeyPtrs[idx - 1] = new KeyPtr(leftW.FirstKey(), leftW.Header.Bytenr, leftW.Header.Generation);
                parent.KeyPtrs.RemoveAt(idx);
            }
        }
    }
}
