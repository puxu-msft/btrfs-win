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
    public ulong RootLastSnapshot { get; set; }
    public bool Dirty { get; set; }

    public CowTree(BtrfsTransaction tx, ulong owner, ulong root, byte level, ulong bytesUsed, ulong rootLastSnapshot = 0)
    {
        Tx = tx;
        Owner = owner;
        Root = root;
        Level = level;
        BytesUsed = bytesUsed;
        RootLastSnapshot = rootLastSnapshot;
    }

    private bool IsSubvolTree => Owner == BtrfsConstants.FsTreeObjectId || Owner >= BtrfsConstants.FirstFreeObjectId;

    private bool MightNodeBeShared(TreeNode node) =>
        IsSubvolTree && node.Header.Generation != Tx.Gen &&
        (node.Header.Owner != Owner || node.Header.Generation <= RootLastSnapshot);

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
    internal TreeNode ReadNode(ulong bytenr, ulong expectedGen = 0)
    {
        if (Tx.DirtyNodes.TryGetValue(bytenr, out var dirty))
        {
            if (expectedGen != 0 && dirty.Header.Generation != expectedGen)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: dirty node 0x{bytenr:x} generation mismatch (got {dirty.Header.Generation}, want {expectedGen})");
            return dirty;
        }
        return Tx.Fs.ReadNodeSnap(Tx.BaseSnap, bytenr, expectedGen);
    }

    /// <summary>
    /// Verifies that the entire root-to-leaf path for <paramref name="target"/> in this subvolume tree is
    /// exclusively owned (not shared with any snapshot at any level) before permitting in-place NOCOW overwrite.
    /// </summary>
    public bool IsLeafPathExclusive(DiskKey target)
    {
        ulong cur = Root;
        ulong expectedGen = 0;
        while (true)
        {
            var node = ReadNode(cur, expectedGen);
            if (node.Header.Owner != Owner)
                return false;

            if (node.Header.Generation != Tx.Gen)
            {
                if (node.Header.Generation <= RootLastSnapshot)
                    return false;
                var (refs, fullBackref, _) = Tx.InspectTreeExtent(node.Header.Bytenr);
                if (refs != 1 || fullBackref)
                    return false;
            }

            if (node.Header.Level == 0)
                return true;

            var ptrs = CollectionsMarshal.AsSpan(node.KeyPtrs);
            if (ptrs.Length == 0)
                return false;
            int childIdx = BtrfsFileSystem.UpperBoundKeyPtrs(ptrs, target) - 1;
            if (childIdx < 0)
                return false;
            cur = ptrs[childIdx].BlockPtr;
            expectedGen = ptrs[childIdx].Generation;
        }
    }

    public void ForceCowRoot()
    {
        if (Root == 0) return;
        var rn = CowNode(Root);
        Root = rn.Header.Bytenr;
    }

    private TreeNode CowNode(ulong bytenr)
    {
        var orig = ReadNode(bytenr);
        if (orig.Header.Generation == Tx.Gen)
        {
            Tx.DirtyNodes[bytenr] = orig;
            Tx.LastOpTouchedNodes.Add(bytenr);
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
        Tx.LastOpTouchedNodes.Add(newBytenr);
        Tx.QueueTreeAlloc(newBytenr, Owner, cloned.Header.Level, cloned.FirstKey());

        if (!MightNodeBeShared(orig))
        {
            // Fast path: 100% exclusive normal node owned by Owner (zero EXTENT_TREE overhead!).
            Tx.QueueTreeFree(bytenr, Owner, orig.Header.Level, orig.Header.Generation);
            Dirty = true;
            return cloned;
        }

        var (origRefs, origFullBackref, _) = Tx.InspectTreeExtent(bytenr);
        if (origRefs <= 1 && !origFullBackref && orig.Header.Owner == Owner)
        {
            Tx.QueueTreeFree(bytenr, Owner, orig.Header.Level, orig.Header.Generation);
        }
        else if (origRefs > 1 && !origFullBackref && orig.Header.Owner == Owner)
        {
            // Original owner leaves a shared block: cloned inherits Owner's normal child/data refs,
            // while orig converts to FULL_BACKREF so remaining snapshots share via SHARED_*_REF(orig).
            AddChildSharedRefs(orig, bytenr);
            Tx.QueueTreeMarkFullBackref(bytenr);
            Tx.QueueTreeFree(bytenr, Owner, orig.Header.Level, orig.Header.Generation);
        }
        else
        {
            // Foreign-owned or FULL_BACKREF node: cloned receives Owner's normal child/data refs.
            AddChildNormalRefs(cloned, Owner);
            Tx.QueueTreeFree(bytenr, Owner, orig.Header.Level, orig.Header.Generation);
            if (origRefs <= 1)
            {
                // orig reached Refs == 0; release its own child/data refs.
                if (origFullBackref)
                    RemoveChildSharedRefs(orig, bytenr);
                else
                    RemoveChildNormalRefs(orig, orig.Header.Owner);
            }
        }

        Dirty = true;
        return cloned;
    }

    private void AddChildNormalRefs(TreeNode node, ulong owner)
    {
        if (node.Header.Level == 0)
        {
            foreach (var it in node.Items)
            {
                if (it.Key.Type != BtrfsConstants.ExtentDataKey) continue;
                var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                    Tx.QueueDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, owner, it.Key.ObjectId, unchecked(fe.FileOffset - fe.Offset));
            }
        }
        else
        {
            byte childLvl = (byte)(node.Header.Level - 1);
            foreach (var kp in node.KeyPtrs)
                Tx.QueueTreeRefAdd(kp.BlockPtr, owner, childLvl);
        }
    }

    private void RemoveChildNormalRefs(TreeNode node, ulong owner)
    {
        if (node.Header.Level == 0)
        {
            foreach (var it in node.Items)
            {
                if (it.Key.Type != BtrfsConstants.ExtentDataKey) continue;
                var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                    Tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, owner, it.Key.ObjectId, unchecked(fe.FileOffset - fe.Offset));
            }
        }
        else
        {
            byte childLvl = (byte)(node.Header.Level - 1);
            foreach (var kp in node.KeyPtrs)
                Tx.QueueTreeFree(kp.BlockPtr, owner, childLvl, kp.Generation);
        }
    }

    private void AddChildSharedRefs(TreeNode node, ulong parentBytenr)
    {
        if (node.Header.Level == 0)
        {
            foreach (var it in node.Items)
            {
                if (it.Key.Type != BtrfsConstants.ExtentDataKey) continue;
                var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                    Tx.QueueSharedDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, parentBytenr);
            }
        }
        else
        {
            byte childLvl = (byte)(node.Header.Level - 1);
            foreach (var kp in node.KeyPtrs)
                Tx.QueueSharedBlockRefAdd(kp.BlockPtr, parentBytenr, childLvl);
        }
    }

    private void RemoveChildSharedRefs(TreeNode node, ulong parentBytenr)
    {
        if (node.Header.Level == 0)
        {
            foreach (var it in node.Items)
            {
                if (it.Key.Type != BtrfsConstants.ExtentDataKey) continue;
                var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                    Tx.QueueSharedDataRefFree(fe.DiskBytenr, fe.DiskNumBytes, parentBytenr);
            }
        }
        else
        {
            byte childLvl = (byte)(node.Header.Level - 1);
            foreach (var kp in node.KeyPtrs)
                Tx.QueueSharedBlockRefFree(kp.BlockPtr, parentBytenr, childLvl, kp.Generation);
        }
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
        Tx.LastOpTouchedNodes.Add(bytenr);
        BytesUsed += Tx.BaseSnap.Sb.NodeSize;
        Dirty = true;
        return node;
    }

    private void FreeNode(TreeNode node)
    {
        ulong bytenr = node.Header.Bytenr;
        if (Tx.DirtyNodes.Remove(bytenr))
            Tx.LastOpFreedNodes.Add(bytenr);
        Tx.LastOpTouchedNodes.Remove(bytenr);
        Tx.QueueTreeFree(bytenr, Owner, node.Header.Level, node.Header.Generation);
        ulong nodeSize = Tx.BaseSnap.Sb.NodeSize;
        if (BytesUsed >= nodeSize)
            BytesUsed -= nodeSize;
        Dirty = true;
    }

    public bool TryGet(DiskKey target, out LeafItem result)
    {
        ulong cur = Root;
        ulong expectedGen = 0;
        while (true)
        {
            var node = ReadNode(cur, expectedGen);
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
            expectedGen = ptrs[childIdx].Generation;
        }
    }

    public bool TrySearchLower(DiskKey target, out LeafItem result)
    {
        return SearchLowerNode(Root, 0, target, out result);
    }

    private bool SearchLowerNode(ulong bytenr, ulong expectedGen, DiskKey target, out LeafItem result)
    {
        var node = ReadNode(bytenr, expectedGen);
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
            if (SearchLowerNode(ptrs[i].BlockPtr, ptrs[i].Generation, target, out result))
                return true;
        }
        result = default;
        return false;
    }

    public void ScanRange(DiskKey minKey, DiskKey maxKey, Func<LeafItem, bool> visitor)
    {
        ScanRangeNode(Root, 0, minKey, maxKey, visitor);
    }

    private bool ScanRangeNode(ulong bytenr, ulong expectedGen, DiskKey minKey, DiskKey maxKey, Func<LeafItem, bool> visitor)
    {
        var node = ReadNode(bytenr, expectedGen);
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
            if (!ScanRangeNode(ptrs[i].BlockPtr, ptrs[i].Generation, minKey, maxKey, visitor))
                return false;
        }
        return true;
    }

    public void Put(DiskKey key, byte[] data) => Put(key, (ReadOnlyMemory<byte>)data);

    public void Put(DiskKey key, ReadOnlyMemory<byte> data)
    {
        if (BtrfsConstants.ItemSize + data.Length > MaxLeafPayload)
            throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: item {key} size {data.Length} exceeds max leaf payload {MaxLeafPayload}");
        if (Owner is BtrfsConstants.DevTreeObjectId or BtrfsConstants.ChunkTreeObjectId)
            Tx.EnsureTreeChunkHeadroom(Owner);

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
        // Fast read-only existence check so DeleteRec always COWs parents top-down before children!
        if (!TryGet(key, out _))
            return false;
        if (Owner is BtrfsConstants.DevTreeObjectId or BtrfsConstants.ChunkTreeObjectId)
            Tx.EnsureTreeChunkHeadroom(Owner);

        var (rootNode, deleted) = DeleteRec(Root, key);
        if (!deleted)
            return false;

        while (rootNode.Header.Level > 0 && rootNode.KeyPtrs.Count == 1)
        {
            ulong childBytenr = rootNode.KeyPtrs[0].BlockPtr;
            var childNode = ReadNode(childBytenr, rootNode.KeyPtrs[0].Generation);
            // Promoted root MUST match Tx.Gen (COW-ROOT-GENERATION) and be exclusively owned.
            if (childNode.Header.Generation != Tx.Gen || MightNodeBeShared(childNode))
                childNode = CowNode(childBytenr);
            FreeNode(rootNode);
            rootNode = childNode;
        }

        Root = rootNode.Header.Bytenr;
        Level = rootNode.Header.Level;
        return true;
    }

    private (TreeNode Node, bool Deleted) DeleteRec(ulong bytenr, DiskKey key)
    {
        // Top-down COW ensures parent is always converted from FULL_BACKREF before descending to child.
        var node = CowNode(bytenr);
        if (node.Header.Level == 0)
        {
            int idx = BtrfsFileSystem.LowerBoundItems(CollectionsMarshal.AsSpan(node.Items), key);
            if (idx >= node.Items.Count || node.Items[idx].Key != key)
                return (node, false);
            node.Items.RemoveAt(idx);
            return (node, true);
        }

        if (node.KeyPtrs.Count == 0)
            return (node, false);

        int childIdx = BtrfsFileSystem.UpperBoundKeyPtrs(CollectionsMarshal.AsSpan(node.KeyPtrs), key) - 1;
        if (childIdx < 0)
            return (node, false);

        var (child, deleted) = DeleteRec(node.KeyPtrs[childIdx].BlockPtr, key);
        if (!deleted)
            return (node, false);

        bool childEmpty = (child.Header.Level == 0 && child.Items.Count == 0) ||
                          (child.Header.Level > 0 && child.KeyPtrs.Count == 0);
        if (childEmpty)
        {
            FreeNode(child);
            node.KeyPtrs.RemoveAt(childIdx);
            return (node, true);
        }

        node.KeyPtrs[childIdx] = new KeyPtr(child.FirstKey(), child.Header.Bytenr, child.Header.Generation);
        if (!Tx.SuppressNonEmptyLeafMerge)
            TryMergeSiblings(node, childIdx);
        return (node, true);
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
                if (!MightNodeBeShared(leftSib) && LeafBytes(leftSib.Items) + childB <= (maxB * 3) / 4)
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
                if (!MightNodeBeShared(rightSib) && childB + LeafBytes(rightSib.Items) <= (maxB * 3) / 4)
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
            if (!MightNodeBeShared(leftSib) && leftSib.KeyPtrs.Count + child.KeyPtrs.Count <= (maxP * 3) / 4)
            {
                var leftW = CowNode(leftSib.Header.Bytenr);
                leftW.KeyPtrs.AddRange(child.KeyPtrs);
                FreeNode(child);
                parent.KeyPtrs[idx - 1] = new KeyPtr(leftW.FirstKey(), leftW.Header.Bytenr, leftW.Header.Generation);
                parent.KeyPtrs.RemoveAt(idx);
            }
        }
    }

    /// <summary>
    /// Relocates every node in this B-tree whose logical bytenr lies inside any excluded block group
    /// by forcing a COW copy into the transaction's target block group profile (used by online balance).
    /// Returns the number of tree blocks relocated.
    /// </summary>
    public int ForceRelocateNodesInExcludedBgs(HashSet<ulong> excludedBgStarts)
    {
        if (Owner is BtrfsConstants.DevTreeObjectId or BtrfsConstants.ChunkTreeObjectId)
            Tx.EnsureTreeChunkHeadroom(Owner);
        int relocated = 0;
        var newRoot = RelocateNodeRec(Root, excludedBgStarts, ref relocated);
        if (relocated > 0)
        {
            Root = newRoot.Header.Bytenr;
            Level = newRoot.Header.Level;
            Dirty = true;
        }
        return relocated;
    }

    private TreeNode RelocateNodeRec(ulong bytenr, HashSet<ulong> excludedBgStarts, ref int relocated)
    {
        var orig = ReadNode(bytenr);
        bool selfExcluded = IsNodeInExcludedBg(bytenr, excludedBgStarts);

        if (orig.Header.Level == 0)
        {
            if (!selfExcluded)
                return orig;
            var cowed = CowNode(bytenr);
            relocated++;
            return cowed;
        }

        // First inspect children to see if any descendant needs relocation.
        TreeNode? cowParent = null;
        if (selfExcluded)
        {
            cowParent = CowNode(bytenr);
            relocated++;
        }

        int ptrCount = (cowParent ?? orig).KeyPtrs.Count;
        for (int i = 0; i < ptrCount; i++)
        {
            var curParent = cowParent ?? orig;
            ulong childPtr = curParent.KeyPtrs[i].BlockPtr;
            int before = relocated;
            var newChild = RelocateNodeRec(childPtr, excludedBgStarts, ref relocated);
            if (relocated != before || newChild.Header.Bytenr != childPtr)
            {
                if (cowParent is null)
                {
                    cowParent = CowNode(bytenr);
                    relocated++;
                }
                cowParent.KeyPtrs[i] = new KeyPtr(newChild.FirstKey(), newChild.Header.Bytenr, newChild.Header.Generation);
            }
        }

        return cowParent ?? orig;
    }

    private bool IsNodeInExcludedBg(ulong bytenr, HashSet<ulong> excludedBgStarts)
    {
        var bg = Tx.Alloc.FindBg(bytenr);
        return bg is not null && excludedBgStarts.Contains(bg.Item.Start);
    }

    /// <summary>
    /// Returns the leaf node holding <paramref name="target"/> without mutating the tree (used by NOCOW exclusivity check).
    /// </summary>
    public bool TryGetLeafNode(DiskKey target, out TreeNode leaf)
    {
        ulong cur = Root;
        while (true)
        {
            var node = ReadNode(cur);
            if (node.Header.Level == 0)
            {
                leaf = node;
                return true;
            }
            var ptrs = CollectionsMarshal.AsSpan(node.KeyPtrs);
            if (ptrs.Length == 0)
            {
                leaf = default!;
                return false;
            }
            int childIdx = BtrfsFileSystem.UpperBoundKeyPtrs(ptrs, target) - 1;
            if (childIdx < 0)
            {
                leaf = default!;
                return false;
            }
            cur = ptrs[childIdx].BlockPtr;
        }
    }
}
