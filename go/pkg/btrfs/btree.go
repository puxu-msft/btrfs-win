package btrfs

import (
	"fmt"
	"sort"
)

// LeafItem is a key/value entry inside a B-tree leaf node.
type LeafItem struct {
	Key  DiskKey
	Data []byte
}

// TreeNode represents a parsed B-tree block (either leaf or internal node).
type TreeNode struct {
	Header  Header
	Items   []LeafItem // populated when Header.Level == 0
	KeyPtrs []KeyPtr   // populated when Header.Level > 0
	rawBuf  []byte     // backing buffer sliced by zero-copy LeafItem.Data
}

// ParseTreeNode parses and validates a raw nodesize tree block.
// The returned TreeNode takes ownership of raw so LeafItem.Data slices it with zero extra heap allocations.
func ParseTreeNode(raw []byte, csumType uint16, expectedUUID [16]byte, expectedBytenr uint64) (*TreeNode, error) {
	if len(raw) < HeaderSize {
		return nil, fmt.Errorf("btrfs: tree block too short (%d)", len(raw))
	}
	if err := VerifyCsum(csumType, raw[0x20:], raw[0x00:0x20]); err != nil {
		return nil, fmt.Errorf("btrfs: tree block 0x%x csum: %w", expectedBytenr, err)
	}
	hdr, err := ParseHeader(raw)
	if err != nil {
		return nil, err
	}
	if expectedBytenr != 0 && hdr.Bytenr != expectedBytenr {
		return nil, fmt.Errorf("btrfs: tree block bytenr mismatch: got 0x%x want 0x%x", hdr.Bytenr, expectedBytenr)
	}
	if hdr.FSID != expectedUUID {
		return nil, fmt.Errorf("btrfs: tree block 0x%x fsid mismatch: got %s want %s",
			hdr.Bytenr, FormatUUID(hdr.FSID), FormatUUID(expectedUUID))
	}

	node := &TreeNode{Header: hdr, rawBuf: raw}
	nodeSize := len(raw)

	if hdr.Level == 0 {
		headersEnd := HeaderSize + int(hdr.NrItems)*ItemSize
		if headersEnd > nodeSize {
			return nil, fmt.Errorf("btrfs: leaf 0x%x nritems=%d overflows nodesize=%d", hdr.Bytenr, hdr.NrItems, nodeSize)
		}
		node.Items = make([]LeafItem, hdr.NrItems)
		for i := 0; i < int(hdr.NrItems); i++ {
			off := HeaderSize + i*ItemSize
			ih := ParseItemHeader(raw[off : off+ItemSize])
			dataStart := HeaderSize + int(ih.Offset)
			dataEnd := dataStart + int(ih.Size)
			if dataStart < headersEnd || dataEnd > nodeSize || dataStart > dataEnd {
				return nil, fmt.Errorf("btrfs: leaf 0x%x item %d bounds [%d,%d) invalid (headersEnd=%d nodeSize=%d)",
					hdr.Bytenr, i, dataStart, dataEnd, headersEnd, nodeSize)
			}
			// Full slice expression caps capacity so appends never alias adjacent item bytes in rawBuf.
			node.Items[i] = LeafItem{
				Key:  ih.Key,
				Data: raw[dataStart:dataEnd:dataEnd],
			}
		}
	} else {
		ptrsEnd := HeaderSize + int(hdr.NrItems)*KeyPtrSize
		if ptrsEnd > nodeSize {
			return nil, fmt.Errorf("btrfs: node 0x%x nritems=%d overflows nodesize=%d", hdr.Bytenr, hdr.NrItems, nodeSize)
		}
		node.KeyPtrs = make([]KeyPtr, hdr.NrItems)
		for i := 0; i < int(hdr.NrItems); i++ {
			off := HeaderSize + i*KeyPtrSize
			node.KeyPtrs[i] = ParseKeyPtr(raw[off : off+KeyPtrSize])
		}
	}
	return node, nil
}

// MarshalTreeNode serializes a TreeNode into a nodesize byte slice with checksum computed.
func MarshalTreeNode(node *TreeNode, nodeSize int, csumType uint16) ([]byte, error) {
	raw := make([]byte, nodeSize)
	hdr := node.Header
	if hdr.Level == 0 {
		hdr.NrItems = uint32(len(node.Items))
		headersEnd := HeaderSize + len(node.Items)*ItemSize
		dataCursor := nodeSize
		for i, item := range node.Items {
			dataCursor -= len(item.Data)
			if dataCursor < headersEnd {
				return nil, fmt.Errorf("btrfs: leaf 0x%x overflow: item %d does not fit in nodesize=%d", hdr.Bytenr, i, nodeSize)
			}
			copy(raw[dataCursor:dataCursor+len(item.Data)], item.Data)
			ih := ItemHeader{
				Key:    item.Key,
				Offset: uint32(dataCursor - HeaderSize),
				Size:   uint32(len(item.Data)),
			}
			PutItemHeader(raw[HeaderSize+i*ItemSize:HeaderSize+(i+1)*ItemSize], ih)
		}
	} else {
		hdr.NrItems = uint32(len(node.KeyPtrs))
		if HeaderSize+len(node.KeyPtrs)*KeyPtrSize > nodeSize {
			return nil, fmt.Errorf("btrfs: internal node 0x%x overflow: %d ptrs exceed nodesize=%d", hdr.Bytenr, len(node.KeyPtrs), nodeSize)
		}
		for i, kp := range node.KeyPtrs {
			PutKeyPtr(raw[HeaderSize+i*KeyPtrSize:HeaderSize+(i+1)*KeyPtrSize], kp)
		}
	}
	PutHeader(raw[:HeaderSize], hdr)
	csum, _, err := ComputeCsum(csumType, raw[0x20:])
	if err != nil {
		return nil, err
	}
	copy(raw[0x00:0x20], csum[:])
	return raw, nil
}

// readNode loads a tree node by logical address, checking active uncommitted tx nodes first,
// then the concurrent sharded LRU nodeCache. Safe under fs.mu.RLock() and fs.mu.Lock().
func (fs *FS) readNode(logical uint64) (*TreeNode, error) {
	if fs.activeTx != nil {
		if n, ok := fs.activeTx.dirtyNodes[logical]; ok {
			return n, nil
		}
	}
	if cached, ok := fs.nodeCache.Get(logical); ok {
		return cached, nil
	}
	buf := make([]byte, fs.sb.NodeSize)
	metaUUID := fs.sb.EffectiveMetadataUUID()
	var parsed *TreeNode
	heal := !fs.readOnly && !fs.suppressSelfHeal
	err := fs.chunks.ReadLogical(fs.devices, logical, buf, func(b []byte) error {
		n, err := ParseTreeNode(b, fs.sb.CsumType, metaUUID, logical)
		if err != nil {
			return err
		}
		parsed = n
		return nil
	}, heal)
	if err != nil {
		return nil, err
	}
	fs.nodeCache.Put(logical, parsed)
	return parsed, nil
}

// Search finds an exact key match in the B-tree rooted at rootBytenr.
func (fs *FS) Search(rootBytenr uint64, target DiskKey) (LeafItem, bool, error) {
	cur := rootBytenr
	for {
		node, err := fs.readNode(cur)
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
		// Find last child whose first key <= target
		idx := sort.Search(len(node.KeyPtrs), func(i int) bool {
			return node.KeyPtrs[i].Key.Compare(target) > 0
		}) - 1
		if idx < 0 {
			return LeafItem{}, false, nil
		}
		cur = node.KeyPtrs[idx].BlockPtr
	}
}

// SearchLower finds the largest item with key <= target in the B-tree rooted at rootBytenr.
func (fs *FS) SearchLower(rootBytenr uint64, target DiskKey) (LeafItem, bool, error) {
	return fs.searchLowerNode(rootBytenr, target)
}

func (fs *FS) searchLowerNode(bytenr uint64, target DiskKey) (LeafItem, bool, error) {
	node, err := fs.readNode(bytenr)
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
	// Try the matching child; if it happens to have no item <= target (rare), try predecessor.
	for i := idx; i >= 0; i-- {
		item, found, err := fs.searchLowerNode(node.KeyPtrs[i].BlockPtr, target)
		if err != nil {
			return LeafItem{}, false, err
		}
		if found {
			return item, true, nil
		}
	}
	return LeafItem{}, false, nil
}

// errStopScan is a sentinel error to stop ScanRange early without failing.
var errStopScan = fmt.Errorf("stop scan")

// ScanRange visits all leaf items with minKey <= key <= maxKey in ascending key order.
func (fs *FS) ScanRange(rootBytenr uint64, minKey, maxKey DiskKey, fn func(LeafItem) error) error {
	err := fs.scanRangeNode(rootBytenr, minKey, maxKey, fn)
	if err == errStopScan {
		return nil
	}
	return err
}

func (fs *FS) scanRangeNode(bytenr uint64, minKey, maxKey DiskKey, fn func(LeafItem) error) error {
	node, err := fs.readNode(bytenr)
	if err != nil {
		return err
	}
	if node.Header.Level == 0 {
		start := sort.Search(len(node.Items), func(i int) bool {
			return node.Items[i].Key.Compare(minKey) >= 0
		})
		for i := start; i < len(node.Items); i++ {
			item := node.Items[i]
			if item.Key.Compare(maxKey) > 0 {
				return errStopScan
			}
			if err := fn(item); err != nil {
				return err
			}
		}
		return nil
	}
	if len(node.KeyPtrs) == 0 {
		return nil
	}
	// First child that could contain keys >= minKey is the last child with key <= minKey (or 0).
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
		if err := fs.scanRangeNode(node.KeyPtrs[i].BlockPtr, minKey, maxKey, fn); err != nil {
			return err
		}
	}
	return nil
}

// walkTreeBlocks visits every tree block reachable from rootBytenr (used by Verify).
func (fs *FS) walkTreeBlocks(bytenr uint64, visited map[uint64]bool, fn func(*TreeNode) error) error {
	if visited[bytenr] {
		return nil
	}
	node, err := fs.readNode(bytenr)
	if err != nil {
		return err
	}
	visited[bytenr] = true
	if fn != nil {
		if err := fn(node); err != nil {
			return err
		}
	}
	if node.Header.Level > 0 {
		for _, kp := range node.KeyPtrs {
			if err := fs.walkTreeBlocks(kp.BlockPtr, visited, fn); err != nil {
				return err
			}
		}
	}
	return nil
}
