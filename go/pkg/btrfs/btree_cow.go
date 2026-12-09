package btrfs

import (
	"fmt"
	"sort"
)

// cowTree provides Copy-on-Write B-tree mutations (Put, Delete, split, merge, root collapse)
// scoped to a single transaction tx.
//
// Invariants maintained after every operation:
//   - Nodes from prior generations (Header.Generation < tx.gen) are never modified in place;
//     a fresh metadata block is allocated at tx.gen and the old block is queued for freeing.
//   - Nodes already allocated in tx.gen are modified in place (no redundant COW churn,
//     enabling fast convergence of EXTENT_TREE / FREE_SPACE_TREE / ROOT_TREE during commit).
//   - Every internal node KeyPtr[i].Key equals the exact first key of child KeyPtr[i].BlockPtr,
//     and KeyPtr[i].Generation equals child.Header.Generation.
//   - Non-leaf root nodes always have >= 2 children (collapsed down to child if 1 remains).
type cowTree struct {
	tx        *tx
	owner     uint64 // tree root objectid (e.g. FS_TREE_OBJECTID, EXTENT_TREE_OBJECTID)
	root      uint64 // current logical root bytenr
	level     uint8  // current root level
	bytesUsed uint64 // total bytes of tree blocks owned by this tree
	dirty     bool
}

func (ct *cowTree) maxLeafPayload() int {
	return int(ct.tx.fs.sb.NodeSize) - HeaderSize
}

func (ct *cowTree) maxKeyPtrs() int {
	return (int(ct.tx.fs.sb.NodeSize) - HeaderSize) / KeyPtrSize
}

func leafBytes(items []LeafItem) int {
	n := 0
	for _, it := range items {
		n += ItemSize + len(it.Data)
	}
	return n
}

func firstKeyOf(node *TreeNode) DiskKey {
	if node.Header.Level == 0 {
		if len(node.Items) == 0 {
			return DiskKey{}
		}
		return node.Items[0].Key
	}
	if len(node.KeyPtrs) == 0 {
		return DiskKey{}
	}
	return node.KeyPtrs[0].Key
}

func cloneTreeNode(src *TreeNode) *TreeNode {
	dst := &TreeNode{Header: src.Header}
	if src.Header.Level == 0 {
		dst.Items = make([]LeafItem, len(src.Items))
		for i, it := range src.Items {
			data := make([]byte, len(it.Data))
			copy(data, it.Data)
			dst.Items[i] = LeafItem{Key: it.Key, Data: data}
		}
	} else {
		dst.KeyPtrs = make([]KeyPtr, len(src.KeyPtrs))
		copy(dst.KeyPtrs, src.KeyPtrs)
	}
	return dst
}

// readNode loads a node, preferring dirty in-transaction versions over committed cache/disk.
func (ct *cowTree) readNode(bytenr uint64) (*TreeNode, error) {
	if n, ok := ct.tx.dirtyNodes[bytenr]; ok {
		return n, nil
	}
	return ct.tx.fs.readNode(bytenr)
}

// cowNode ensures the node at bytenr is writable in tx.gen and exclusively owned by ct.owner.
// If already at tx.gen and exclusively owned by ct.owner, returns it directly for in-place mutation.
// Otherwise allocates a new metadata block, handles shared-snapshot backref splitting (FULL_BACKREF /
// SHARED_BLOCK_REF / SHARED_DATA_REF), and returns the new writable *TreeNode.
func (ct *cowTree) cowNode(bytenr uint64) (*TreeNode, error) {
	orig, err := ct.readNode(bytenr)
	if err != nil {
		return nil, err
	}
	if orig.Header.Generation == ct.tx.gen && orig.Header.Owner == ct.owner {
		ct.tx.saveNodeBeforeMutate(bytenr)
		ct.tx.dirtyNodes[bytenr] = orig
		ct.dirty = true
		return orig, nil
	}

	// Only subvolume/FS trees can share blocks across snapshots.
	isSubvolTree := ct.owner == FSTreeObjectID || (ct.owner >= FirstFreeObjectID && ct.owner <= LastFreeObjectID)
	mayBeShared := isSubvolTree && (orig.Header.Owner != ct.owner || len(ct.tx.fs.subvols) > 1)

	var origRefs uint64 = 1
	var origFull bool
	if mayBeShared {
		ei, found, err := ct.tx.inspectTreeBlockExtent(bytenr)
		if err != nil {
			return nil, err
		}
		if found {
			origRefs = ei.Refs
			origFull = (ei.Flags & BlockFlagFullBackref) != 0
		}
	}

	newBytenr, err := ct.tx.allocTreeBlock(ct.owner)
	if err != nil {
		return nil, err
	}
	ct.tx.recordOpAllocBlock(newBytenr)
	cloned := cloneTreeNode(orig)
	cloned.Header.Bytenr = newBytenr
	cloned.Header.Generation = ct.tx.gen
	cloned.Header.Owner = ct.owner
	cloned.Header.Flags = HeaderFlagWritten | HeaderBackrefRev1
	cloned.Header.FSID = ct.tx.fs.sb.EffectiveMetadataUUID()
	cloned.Header.ChunkTreeUUID = ct.tx.fs.chunkTreeUUID

	ct.tx.dirtyNodes[newBytenr] = cloned
	ct.tx.queueTreeAlloc(newBytenr, ct.owner, cloned.Header.Level, firstKeyOf(cloned))

	if !mayBeShared || (origRefs <= 1 && !origFull && orig.Header.Owner == ct.owner) {
		// Fast path: exclusive non-full-backref block owned by ct.owner.
		// Children's direct backrefs (owned by ct.owner) transfer seamlessly to cloned.
		ct.tx.queueTreeFree(bytenr, ct.owner, orig.Header.Level, orig.Header.Generation, false)
	} else if orig.Header.Owner == ct.owner && !origFull && origRefs > 1 {
		// Case A: original owner is COWing a block shared with snapshot(s).
		// Upgrade old block to FULL_BACKREF so old block's children gain SHARED_*_REF(parent=bytenr),
		// while cloned inherits the existing direct backrefs owned by ct.owner.
		ct.tx.queueTreeSetFullBackref(bytenr)
		if err := ct.tx.addNodeChildrenRefs(orig, 0, true, bytenr); err != nil {
			return nil, err
		}
		ct.tx.queueTreeFree(bytenr, ct.owner, orig.Header.Level, orig.Header.Generation, true)
	} else {
		// Case B: snapshot (owner != orig.Header.Owner) or already FULL_BACKREF block.
		// Add direct backrefs owned by ct.owner for cloned's children, then drop ct.owner's ref on orig
		// (if orig's refcount reaches 0, orig's own old child refs are released automatically).
		if err := ct.tx.addNodeChildrenRefs(orig, ct.owner, false, 0); err != nil {
			return nil, err
		}
		ct.tx.queueTreeFree(bytenr, ct.owner, orig.Header.Level, orig.Header.Generation, true)
	}

	ct.dirty = true
	return cloned, nil
}

// allocNewNode creates a brand new empty tree node in tx.gen.
func (ct *cowTree) allocNewNode(level uint8) (*TreeNode, error) {
	bytenr, err := ct.tx.allocTreeBlock(ct.owner)
	if err != nil {
		return nil, err
	}
	ct.tx.recordOpAllocBlock(bytenr)
	node := &TreeNode{
		Header: Header{
			FSID:          ct.tx.fs.sb.EffectiveMetadataUUID(),
			Bytenr:        bytenr,
			Flags:         HeaderFlagWritten | HeaderBackrefRev1,
			ChunkTreeUUID: ct.tx.fs.chunkTreeUUID,
			Generation:    ct.tx.gen,
			Owner:         ct.owner,
			Level:         level,
		},
	}
	ct.tx.dirtyNodes[bytenr] = node
	ct.bytesUsed += uint64(ct.tx.fs.sb.NodeSize)
	ct.dirty = true
	return node, nil
}

// isLeafPathExclusive reports whether EVERY tree block along the path from ct.root down to
// the leaf containing target is exclusively owned by ct.owner (never shared with any snapshot).
// Required before allowing NOCOW in-place writes so shared deep-snapshot leaves are never aliased.
func (ct *cowTree) isLeafPathExclusive(target DiskKey) (bool, error) {
	hasSnapshots := len(ct.tx.fs.subvols) > 1
	cur := ct.root
	for {
		node, err := ct.readNode(cur)
		if err != nil {
			return false, err
		}
		if node.Header.Owner != ct.owner {
			return false, nil
		}
		if hasSnapshots && node.Header.Generation != ct.tx.gen {
			ei, found, err := ct.tx.inspectTreeBlockExtent(cur)
			if err != nil {
				return false, err
			}
			if !found || ei.Refs != 1 || (ei.Flags&BlockFlagFullBackref) != 0 {
				return false, nil
			}
		}
		if node.Header.Level == 0 {
			return true, nil
		}
		if len(node.KeyPtrs) == 0 {
			return false, nil
		}
		idx := sort.Search(len(node.KeyPtrs), func(i int) bool {
			return node.KeyPtrs[i].Key.Compare(target) > 0
		}) - 1
		if idx < 0 {
			return false, nil
		}
		cur = node.KeyPtrs[idx].BlockPtr
	}
}

// freeNode frees an exclusively owned tree block (used for root collapse or empty node pruning).
func (ct *cowTree) freeNode(node *TreeNode) {
	bytenr := node.Header.Bytenr
	delete(ct.tx.dirtyNodes, bytenr)
	ct.tx.queueTreeFree(bytenr, ct.owner, node.Header.Level, node.Header.Generation, false)
	nodeSize := uint64(ct.tx.fs.sb.NodeSize)
	if ct.bytesUsed >= nodeSize {
		ct.bytesUsed -= nodeSize
	}
	ct.dirty = true
}

// Get finds an exact key in the live (in-transaction) state of this tree.
func (ct *cowTree) Get(target DiskKey) (LeafItem, bool, error) {
	cur := ct.root
	for {
		node, err := ct.readNode(cur)
		if err != nil {
			return LeafItem{}, false, err
		}
		if node.Header.Level == 0 {
			idx := sort.Search(len(node.Items), func(i int) bool {
				return node.Items[i].Key.Compare(target) >= 0
			})
			if idx < len(node.Items) && node.Items[idx].Key == target {
				return node.Items[idx], true, nil
			}
			return LeafItem{}, false, nil
		}
		if len(node.KeyPtrs) == 0 {
			return LeafItem{}, false, nil
		}
		idx := sort.Search(len(node.KeyPtrs), func(i int) bool {
			return node.KeyPtrs[i].Key.Compare(target) > 0
		}) - 1
		if idx < 0 {
			return LeafItem{}, false, nil
		}
		cur = node.KeyPtrs[idx].BlockPtr
	}
}

// SearchLower finds the largest key <= target in the live (in-transaction) state of this tree.
func (ct *cowTree) SearchLower(target DiskKey) (LeafItem, bool, error) {
	return ct.searchLowerNode(ct.root, target)
}

func (ct *cowTree) searchLowerNode(bytenr uint64, target DiskKey) (LeafItem, bool, error) {
	node, err := ct.readNode(bytenr)
	if err != nil {
		return LeafItem{}, false, err
	}
	if node.Header.Level == 0 {
		idx := sort.Search(len(node.Items), func(i int) bool {
			return node.Items[i].Key.Compare(target) > 0
		}) - 1
		if idx < 0 {
			return LeafItem{}, false, nil
		}
		return node.Items[idx], true, nil
	}
	if len(node.KeyPtrs) == 0 {
		return LeafItem{}, false, nil
	}
	idx := sort.Search(len(node.KeyPtrs), func(i int) bool {
		return node.KeyPtrs[i].Key.Compare(target) > 0
	}) - 1
	if idx < 0 {
		return LeafItem{}, false, nil
	}
	for i := idx; i >= 0; i-- {
		it, ok, err := ct.searchLowerNode(node.KeyPtrs[i].BlockPtr, target)
		if err != nil {
			return LeafItem{}, false, err
		}
		if ok {
			return it, true, nil
		}
	}
	return LeafItem{}, false, nil
}

// ScanRange visits all leaf items in [minKey, maxKey] in the live (in-transaction) state.
func (ct *cowTree) ScanRange(minKey, maxKey DiskKey, fn func(LeafItem) error) error {
	err := ct.scanRangeNode(ct.root, minKey, maxKey, fn)
	if err == errStopScan {
		return nil
	}
	return err
}

func (ct *cowTree) scanRangeNode(bytenr uint64, minKey, maxKey DiskKey, fn func(LeafItem) error) error {
	node, err := ct.readNode(bytenr)
	if err != nil {
		return err
	}
	if node.Header.Level == 0 {
		start := sort.Search(len(node.Items), func(i int) bool {
			return node.Items[i].Key.Compare(minKey) >= 0
		})
		for i := start; i < len(node.Items); i++ {
			it := node.Items[i]
			if it.Key.Compare(maxKey) > 0 {
				return errStopScan
			}
			if err := fn(it); err != nil {
				return err
			}
		}
		return nil
	}
	if len(node.KeyPtrs) == 0 {
		return nil
	}
	start := sort.Search(len(node.KeyPtrs), func(i int) bool {
		return node.KeyPtrs[i].Key.Compare(minKey) > 0
	}) - 1
	if start < 0 {
		start = 0
	}
	for i := start; i < len(node.KeyPtrs); i++ {
		if node.KeyPtrs[i].Key.Compare(maxKey) > 0 {
			return errStopScan
		}
		if err := ct.scanRangeNode(node.KeyPtrs[i].BlockPtr, minKey, maxKey, fn); err != nil {
			return err
		}
	}
	return nil
}

// Put inserts or replaces key with data using COW path copying and automatic splitting.
func (ct *cowTree) Put(key DiskKey, data []byte) error {
	itemData := make([]byte, len(data))
	copy(itemData, data)
	if ItemSize+len(itemData) > ct.maxLeafPayload() {
		return fmt.Errorf("btrfs: item %s size %d exceeds max leaf payload %d", key, len(itemData), ct.maxLeafPayload())
	}

	rootNode, rightSib, err := ct.putRec(ct.root, key, itemData)
	if err != nil {
		return err
	}
	if rightSib != nil {
		// Root split: allocate new parent root at level+1.
		newRoot, err := ct.allocNewNode(rootNode.Header.Level + 1)
		if err != nil {
			return err
		}
		newRoot.KeyPtrs = []KeyPtr{
			{Key: firstKeyOf(rootNode), BlockPtr: rootNode.Header.Bytenr, Generation: rootNode.Header.Generation},
			{Key: firstKeyOf(rightSib), BlockPtr: rightSib.Header.Bytenr, Generation: rightSib.Header.Generation},
		}
		ct.tx.queueTreeAlloc(newRoot.Header.Bytenr, ct.owner, newRoot.Header.Level, firstKeyOf(newRoot))
		ct.root = newRoot.Header.Bytenr
		ct.level = newRoot.Header.Level
	} else {
		ct.root = rootNode.Header.Bytenr
		ct.level = rootNode.Header.Level
	}
	return nil
}

func (ct *cowTree) putRec(bytenr uint64, key DiskKey, data []byte) (left *TreeNode, right *TreeNode, err error) {
	node, err := ct.cowNode(bytenr)
	if err != nil {
		return nil, nil, err
	}

	if node.Header.Level == 0 {
		idx := sort.Search(len(node.Items), func(i int) bool {
			return node.Items[i].Key.Compare(key) >= 0
		})
		if idx < len(node.Items) && node.Items[idx].Key == key {
			node.Items[idx].Data = data
		} else {
			node.Items = append(node.Items, LeafItem{})
			copy(node.Items[idx+1:], node.Items[idx:])
			node.Items[idx] = LeafItem{Key: key, Data: data}
		}

		if leafBytes(node.Items) <= ct.maxLeafPayload() {
			return node, nil, nil
		}

		// Split leaf roughly by half of payload bytes (guaranteeing at least 1 item on each side).
		splitIdx := chooseLeafSplit(node.Items, ct.maxLeafPayload())
		sib, err := ct.allocNewNode(0)
		if err != nil {
			return nil, nil, err
		}
		sib.Items = append([]LeafItem(nil), node.Items[splitIdx:]...)
		node.Items = append([]LeafItem(nil), node.Items[:splitIdx]...)
		ct.tx.queueTreeAlloc(sib.Header.Bytenr, ct.owner, 0, firstKeyOf(sib))
		return node, sib, nil
	}

	// Internal node: find child to descend into (last KeyPtr with Key <= key, or 0).
	idx := sort.Search(len(node.KeyPtrs), func(i int) bool {
		return node.KeyPtrs[i].Key.Compare(key) > 0
	}) - 1
	if idx < 0 {
		idx = 0
	}

	childLeft, childRight, err := ct.putRec(node.KeyPtrs[idx].BlockPtr, key, data)
	if err != nil {
		return nil, nil, err
	}
	node.KeyPtrs[idx] = KeyPtr{
		Key:        firstKeyOf(childLeft),
		BlockPtr:   childLeft.Header.Bytenr,
		Generation: childLeft.Header.Generation,
	}

	if childRight != nil {
		kp := KeyPtr{
			Key:        firstKeyOf(childRight),
			BlockPtr:   childRight.Header.Bytenr,
			Generation: childRight.Header.Generation,
		}
		ins := idx + 1
		node.KeyPtrs = append(node.KeyPtrs, KeyPtr{})
		copy(node.KeyPtrs[ins+1:], node.KeyPtrs[ins:])
		node.KeyPtrs[ins] = kp

		if len(node.KeyPtrs) > ct.maxKeyPtrs() {
			mid := len(node.KeyPtrs) / 2
			sib, err := ct.allocNewNode(node.Header.Level)
			if err != nil {
				return nil, nil, err
			}
			sib.KeyPtrs = append([]KeyPtr(nil), node.KeyPtrs[mid:]...)
			node.KeyPtrs = append([]KeyPtr(nil), node.KeyPtrs[:mid]...)
			ct.tx.queueTreeAlloc(sib.Header.Bytenr, ct.owner, sib.Header.Level, firstKeyOf(sib))
			return node, sib, nil
		}
	}
	return node, nil, nil
}

func chooseLeafSplit(items []LeafItem, maxBytes int) int {
	total := leafBytes(items)
	target := total / 2
	leftBytes := 0
	best := 1
	bestDist := total + 1
	for i := 1; i < len(items); i++ {
		leftBytes += ItemSize + len(items[i-1].Data)
		rightBytes := total - leftBytes
		if leftBytes <= maxBytes && rightBytes <= maxBytes {
			dist := leftBytes - target
			if dist < 0 {
				dist = -dist
			}
			if dist < bestDist {
				bestDist = dist
				best = i
			}
		}
	}
	return best
}

// Delete removes key from the tree if present, returning whether it existed.
// Automatically prunes empty children, merges underfull adjacent siblings, and collapses single-child roots.
// Performs a read-only existence check first, then descends strictly top-down COW so multi-level
// shared snapshot trees always establish child backrefs before mutating/freeing descendant nodes.
func (ct *cowTree) Delete(key DiskKey) (bool, error) {
	if _, exists, err := ct.Get(key); err != nil || !exists {
		return false, err
	}

	rootNode, deleted, err := ct.deleteRec(ct.root, key)
	if err != nil {
		return false, err
	}
	if !deleted {
		return false, nil
	}

	// Collapse root if it is an internal node with a single child.
	// Always COW the promoted child so the new root has Header.Generation == ct.tx.gen and
	// Header.Owner == ct.owner with properly transferred backrefs (never publishing a stale generation).
	for rootNode.Header.Level > 0 && len(rootNode.KeyPtrs) == 1 {
		childBytenr := rootNode.KeyPtrs[0].BlockPtr
		childNode, err := ct.cowNode(childBytenr)
		if err != nil {
			return false, err
		}
		ct.freeNode(rootNode)
		rootNode = childNode
	}

	ct.root = rootNode.Header.Bytenr
	ct.level = rootNode.Header.Level
	return true, nil
}

func (ct *cowTree) deleteRec(bytenr uint64, key DiskKey) (*TreeNode, bool, error) {
	// Strictly top-down COW: establish parent's FULL_BACKREF / child edges BEFORE descending into children.
	node, err := ct.cowNode(bytenr)
	if err != nil {
		return nil, false, err
	}

	if node.Header.Level == 0 {
		idx := sort.Search(len(node.Items), func(i int) bool {
			return node.Items[i].Key.Compare(key) >= 0
		})
		if idx >= len(node.Items) || node.Items[idx].Key != key {
			return node, false, nil
		}
		node.Items = append(node.Items[:idx], node.Items[idx+1:]...)
		return node, true, nil
	}

	if len(node.KeyPtrs) == 0 {
		return node, false, nil
	}
	idx := sort.Search(len(node.KeyPtrs), func(i int) bool {
		return node.KeyPtrs[i].Key.Compare(key) > 0
	}) - 1
	if idx < 0 {
		return node, false, nil
	}

	child, deleted, err := ct.deleteRec(node.KeyPtrs[idx].BlockPtr, key)
	if err != nil || !deleted {
		return node, deleted, err
	}

	// If child became completely empty, remove its KeyPtr and free it.
	childEmpty := (child.Header.Level == 0 && len(child.Items) == 0) ||
		(child.Header.Level > 0 && len(child.KeyPtrs) == 0)
	if childEmpty {
		ct.freeNode(child)
		node.KeyPtrs = append(node.KeyPtrs[:idx], node.KeyPtrs[idx+1:]...)
		return node, true, nil
	}

	// Update KeyPtr with child's potentially changed bytenr, first key, and generation.
	node.KeyPtrs[idx] = KeyPtr{
		Key:        firstKeyOf(child),
		BlockPtr:   child.Header.Bytenr,
		Generation: child.Header.Generation,
	}

	// Try merging underfull adjacent siblings to avoid fragmented trees unless hysteresis suppressed it.
	if !ct.tx.suppressNonEmptyLeafMerge {
		if err := ct.tryMergeSiblings(node, idx); err != nil {
			return nil, false, err
		}
	}
	return node, true, nil
}

func (ct *cowTree) tryMergeSiblings(parent *TreeNode, idx int) error {
	if len(parent.KeyPtrs) < 2 {
		return nil
	}
	child, err := ct.readNode(parent.KeyPtrs[idx].BlockPtr)
	if err != nil {
		return err
	}
	// Only merge siblings that are exclusively owned in this transaction to avoid breaking snapshot sharing.
	isExclusive := func(n *TreeNode) bool {
		return n.Header.Generation == ct.tx.gen && n.Header.Owner == ct.owner
	}
	if !isExclusive(child) {
		return nil
	}

	if child.Header.Level == 0 {
		maxB := ct.maxLeafPayload()
		childB := leafBytes(child.Items)
		if childB > maxB/4 {
			return nil
		}
		// Prefer merging with left sibling if it fits comfortably (< 75% of maxLeafPayload).
		if idx > 0 {
			leftSib, err := ct.readNode(parent.KeyPtrs[idx-1].BlockPtr)
			if err != nil {
				return err
			}
			if leafBytes(leftSib.Items)+childB <= (maxB*3)/4 {
				leftW, err := ct.cowNode(leftSib.Header.Bytenr)
				if err != nil {
					return err
				}
				leftW.Items = append(leftW.Items, child.Items...)
				ct.freeNode(child)
				parent.KeyPtrs[idx-1] = KeyPtr{
					Key:        firstKeyOf(leftW),
					BlockPtr:   leftW.Header.Bytenr,
					Generation: leftW.Header.Generation,
				}
				parent.KeyPtrs = append(parent.KeyPtrs[:idx], parent.KeyPtrs[idx+1:]...)
				return nil
			}
		}
		if idx+1 < len(parent.KeyPtrs) {
			rightSib, err := ct.readNode(parent.KeyPtrs[idx+1].BlockPtr)
			if err != nil {
				return err
			}
			if isExclusive(rightSib) && childB+leafBytes(rightSib.Items) <= (maxB*3)/4 {
				childW, err := ct.cowNode(child.Header.Bytenr)
				if err != nil {
					return err
				}
				childW.Items = append(childW.Items, rightSib.Items...)
				ct.freeNode(rightSib)
				parent.KeyPtrs[idx] = KeyPtr{
					Key:        firstKeyOf(childW),
					BlockPtr:   childW.Header.Bytenr,
					Generation: childW.Header.Generation,
				}
				parent.KeyPtrs = append(parent.KeyPtrs[:idx+1], parent.KeyPtrs[idx+2:]...)
				return nil
			}
		}
		return nil
	}

	// Internal node sibling merge.
	maxP := ct.maxKeyPtrs()
	if len(child.KeyPtrs) > maxP/4 {
		return nil
	}
	if idx > 0 {
		leftSib, err := ct.readNode(parent.KeyPtrs[idx-1].BlockPtr)
		if err != nil {
			return err
		}
		if len(leftSib.KeyPtrs)+len(child.KeyPtrs) <= (maxP*3)/4 {
			leftW, err := ct.cowNode(leftSib.Header.Bytenr)
			if err != nil {
				return err
			}
			leftW.KeyPtrs = append(leftW.KeyPtrs, child.KeyPtrs...)
			ct.freeNode(child)
			parent.KeyPtrs[idx-1] = KeyPtr{
				Key:        firstKeyOf(leftW),
				BlockPtr:   leftW.Header.Bytenr,
				Generation: leftW.Header.Generation,
			}
			parent.KeyPtrs = append(parent.KeyPtrs[:idx], parent.KeyPtrs[idx+1:]...)
			return nil
		}
	}
	return nil
}
