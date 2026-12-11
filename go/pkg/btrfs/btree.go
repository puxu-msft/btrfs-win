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

// TreeExpectation describes the expected identity of a tree block obtained from its parent KeyPtr
// or superblock/ROOT_ITEM. Used by read-time self-healing, scrub, and check to ensure a stale
// replica (valid CRC/FSID/bytenr from an older generation) is never accepted or propagated.
type TreeExpectation struct {
	ExpectedLevel    int // -1 means unspecified
	ExpectedGen      uint64
	HasExpectedGen   bool
	ExpectedFirstKey *DiskKey
}

func validateTreeNodeExpectation(n *TreeNode, exp TreeExpectation) error {
	if exp.ExpectedLevel >= 0 && int(n.Header.Level) != exp.ExpectedLevel {
		return fmt.Errorf("btrfs: tree block 0x%x level=%d want=%d", n.Header.Bytenr, n.Header.Level, exp.ExpectedLevel)
	}
	if exp.HasExpectedGen && exp.ExpectedGen != 0 && n.Header.Generation != exp.ExpectedGen {
		return fmt.Errorf("btrfs: tree block 0x%x generation=%d want=%d", n.Header.Bytenr, n.Header.Generation, exp.ExpectedGen)
	}
	if exp.ExpectedFirstKey != nil {
		fk := firstKeyOf(n)
		if fk.Compare(*exp.ExpectedFirstKey) != 0 {
			return fmt.Errorf("btrfs: tree block 0x%x first key %+v != expected %+v", n.Header.Bytenr, fk, *exp.ExpectedFirstKey)
		}
	}
	return nil
}

// readNode loads a tree node by logical address, checking active uncommitted tx nodes first,
// then the concurrent sharded LRU nodeCache. Safe under fs.mu.RLock() and fs.mu.Lock().
func (fs *FS) readNode(logical uint64) (*TreeNode, error) {
	return fs.readNodeExpected(logical, TreeExpectation{ExpectedLevel: -1})
}

func (fs *FS) readNodeExpected(logical uint64, exp TreeExpectation) (*TreeNode, error) {
	if fs.activeTx != nil {
		if n, ok := fs.activeTx.dirtyNodes[logical]; ok {
			if err := validateTreeNodeExpectation(n, exp); err != nil {
				return nil, err
			}
			return n, nil
		}
	}
	if fs.inFlightNodes != nil {
		if n, ok := fs.inFlightNodes[logical]; ok {
			if err := validateTreeNodeExpectation(n, exp); err != nil {
				return nil, err
			}
			return n, nil
		}
	}
	if cached, ok := fs.nodeCache.Get(logical); ok {
		if err := validateTreeNodeExpectation(cached, exp); err == nil {
			return cached, nil
		}
	}
	buf := make([]byte, fs.sb.NodeSize)
	metaUUID := fs.sb.EffectiveMetadataUUID()
	var parsed *TreeNode
	attempts := 0
	// Only enable automatic read-time self-healing when the replica passes both ParseTreeNode AND
	// any parent-supplied generation/level/first-key expectation (and only when an expectation
	// was supplied or on a single-copy chunk so an unverified stale replica is never propagated).
	heal := !fs.readOnly && !fs.suppressSelfHeal && (exp.HasExpectedGen || exp.ExpectedLevel >= 0)
	err := fs.chunks.ReadLogicalWithMetrics(fs.devices, logical, buf, func(b []byte) error {
		attempts++
		n, err := ParseTreeNode(b, fs.sb.CsumType, metaUUID, logical)
		if err != nil {
			return err
		}
		if err := validateTreeNodeExpectation(n, exp); err != nil {
			return err
		}
		parsed = n
		return nil
	}, heal, fs.metrics)
	if err != nil {
		return nil, err
	}
	if fs.deferStartupHeal && attempts > 1 && (exp.HasExpectedGen || exp.ExpectedLevel >= 0) {
		fs.startupHealQueue = append(fs.startupHealQueue, startupHealNode{logical: logical, exp: exp})
	}
	fs.nodeCache.Put(logical, parsed)
	return parsed, nil
}

// rootExpectationLocked derives the authoritative TreeExpectation (Level, Generation) for
// a known tree root bytenr from the superblock or cached ROOT_ITEMs so read-time self-healing
// works on root nodes while still rejecting stale-generation replicas (CHECK-STALE-REPLICA).
func (fs *FS) rootExpectationLocked(rootBytenr uint64) TreeExpectation {
	if rootBytenr == 0 || fs.sb == nil {
		return TreeExpectation{ExpectedLevel: -1}
	}
	if rootBytenr == fs.sb.Root {
		return TreeExpectation{ExpectedLevel: int(fs.sb.RootLevel), ExpectedGen: fs.sb.Generation, HasExpectedGen: fs.sb.Generation != 0}
	}
	if rootBytenr == fs.sb.ChunkRoot {
		return TreeExpectation{ExpectedLevel: int(fs.sb.ChunkRootLevel), ExpectedGen: fs.sb.ChunkRootGeneration, HasExpectedGen: fs.sb.ChunkRootGeneration != 0}
	}
	for _, ri := range []RootItem{
		fs.extentRoot, fs.devRoot, fs.csumRoot, fs.quotaRoot, fs.uuidRoot,
		fs.freeSpaceRoot, fs.blockGroupRoot, fs.raidStripeRoot,
	} {
		if ri.Bytenr == rootBytenr {
			return TreeExpectation{ExpectedLevel: int(ri.Level), ExpectedGen: ri.Generation, HasExpectedGen: ri.Generation != 0}
		}
	}
	for _, ri := range fs.subvols {
		if ri.Bytenr == rootBytenr {
			return TreeExpectation{ExpectedLevel: int(ri.Level), ExpectedGen: ri.Generation, HasExpectedGen: ri.Generation != 0}
		}
	}
	return TreeExpectation{ExpectedLevel: -1}
}

// Search finds an exact key match in the B-tree rooted at rootBytenr.
func (fs *FS) Search(rootBytenr uint64, target DiskKey) (LeafItem, bool, error) {
	cur := rootBytenr
	exp := fs.rootExpectationLocked(rootBytenr)
	for {
		node, err := fs.readNodeExpected(cur, exp)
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
		kp := node.KeyPtrs[idx]
		fk := kp.Key
		cur = kp.BlockPtr
		exp = TreeExpectation{
			ExpectedLevel:    int(node.Header.Level) - 1,
			ExpectedGen:      kp.Generation,
			HasExpectedGen:   kp.Generation != 0,
			ExpectedFirstKey: &fk,
		}
	}
}

// SearchLower finds the largest item with key <= target in the B-tree rooted at rootBytenr.
func (fs *FS) SearchLower(rootBytenr uint64, target DiskKey) (LeafItem, bool, error) {
	return fs.searchLowerNode(rootBytenr, target, fs.rootExpectationLocked(rootBytenr))
}

func (fs *FS) searchLowerNode(bytenr uint64, target DiskKey, exp TreeExpectation) (LeafItem, bool, error) {
	node, err := fs.readNodeExpected(bytenr, exp)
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
		kp := node.KeyPtrs[i]
		fk := kp.Key
		childExp := TreeExpectation{
			ExpectedLevel:    int(node.Header.Level) - 1,
			ExpectedGen:      kp.Generation,
			HasExpectedGen:   kp.Generation != 0,
			ExpectedFirstKey: &fk,
		}
		item, found, err := fs.searchLowerNode(kp.BlockPtr, target, childExp)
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
	var ignored int64
	err := fs.scanRangeNode(rootBytenr, minKey, maxKey, fs.rootExpectationLocked(rootBytenr), fn, &ignored)
	if err == errStopScan {
		return nil
	}
	return err
}

// scanRangeCounted is like ScanRange and additionally counts the number of B-tree nodes visited.
func (fs *FS) scanRangeCounted(rootBytenr uint64, minKey, maxKey DiskKey, fn func(LeafItem) error) (int64, error) {
	var visited int64
	err := fs.scanRangeNode(rootBytenr, minKey, maxKey, fs.rootExpectationLocked(rootBytenr), fn, &visited)
	if err == errStopScan {
		return visited, nil
	}
	return visited, err
}

func (fs *FS) scanRangeNode(bytenr uint64, minKey, maxKey DiskKey, exp TreeExpectation, fn func(LeafItem) error, visited *int64) error {
	node, err := fs.readNodeExpected(bytenr, exp)
	if err != nil {
		return err
	}
	*visited++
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
		kp := node.KeyPtrs[i]
		fk := kp.Key
		childExp := TreeExpectation{
			ExpectedLevel:    int(node.Header.Level) - 1,
			ExpectedGen:      kp.Generation,
			HasExpectedGen:   kp.Generation != 0,
			ExpectedFirstKey: &fk,
		}
		if err := fs.scanRangeNode(kp.BlockPtr, minKey, maxKey, childExp, fn, visited); err != nil {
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
