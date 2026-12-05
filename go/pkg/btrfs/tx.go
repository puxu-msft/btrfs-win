package btrfs

import (
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"sort"
)

type delayedRefKind uint8

const (
	refTreeAlloc delayedRefKind = iota
	refTreeFree
	refDataAlloc
	refDataFree
)

type delayedRef struct {
	kind       delayedRefKind
	bytenr     uint64
	length     uint64 // nodeSize for tree, numBytes for data
	owner      uint64 // root objectid
	level      uint8  // for tree blocks
	firstKey   DiskKey
	origGen    uint64 // for tree free (to decide pinning)
	dataObjID  uint64 // inode number for data ref
	dataOffset uint64 // orig_offset (file_offset - extent.offset) for data ref
}

type csumWrite struct {
	logical uint64
	csums   []byte // concatenated sector checksums
}

// tx represents an atomic single-device Copy-on-Write transaction at generation fs.sb.Generation + 1.
type tx struct {
	fs    *FS
	gen   uint64
	alloc *spaceAllocator

	dirtyNodes map[uint64]*TreeNode // bytenr -> live writable node at tx.gen

	// Active COW tree handles opened in this transaction
	trees map[uint64]*cowTree

	// Pending extent tree updates & data csum updates
	delayedRefs     []delayedRef
	csumWrites      []csumWrite
	csumRemoves     []interval // logical [start, end) ranges whose data extents reached refcount 0
	pendingDataIO   []dataWrite
	freedTreeBlocks []uint64

	// Track chunk tree changes when a dynamic chunk is allocated
	chunkTreeDirty bool
	newChunks      []ChunkItem
}

type dataWrite struct {
	logical uint64
	data    []byte
}

func (fs *FS) beginTxLocked() (*tx, error) {
	if fs.readOnly {
		return nil, ErrReadOnlyFS
	}
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		return nil, err
	}
	return &tx{
		fs:         fs,
		gen:        fs.sb.Generation + 1,
		alloc:      alloc,
		dirtyNodes: make(map[uint64]*TreeNode),
		trees:      make(map[uint64]*cowTree),
	}, nil
}

func (t *tx) tree(owner uint64) (*cowTree, error) {
	if ct, ok := t.trees[owner]; ok {
		return ct, nil
	}
	var root uint64
	var level uint8
	var bytesUsed uint64

	switch owner {
	case RootTreeObjectID:
		root = t.fs.sb.Root
		level = t.fs.sb.RootLevel
		bytesUsed = 0 // ROOT_TREE has no ROOT_ITEM of its own
	case ChunkTreeObjectID:
		root = t.fs.sb.ChunkRoot
		level = t.fs.sb.ChunkRootLevel
		bytesUsed = 0
	case ExtentTreeObjectID:
		root = t.fs.extentRoot.Bytenr
		level = t.fs.extentRoot.Level
		bytesUsed = t.fs.extentRoot.BytesUsed
	case DevTreeObjectID:
		root = t.fs.devRoot.Bytenr
		level = t.fs.devRoot.Level
		bytesUsed = t.fs.devRoot.BytesUsed
	case CsumTreeObjectID:
		root = t.fs.csumRoot.Bytenr
		level = t.fs.csumRoot.Level
		bytesUsed = t.fs.csumRoot.BytesUsed
	case FreeSpaceTreeObjectID:
		if !t.fs.hasFreeSpace {
			return nil, fmt.Errorf("btrfs: filesystem has no FREE_SPACE_TREE")
		}
		root = t.fs.freeSpaceRoot.Bytenr
		level = t.fs.freeSpaceRoot.Level
		bytesUsed = t.fs.freeSpaceRoot.BytesUsed
	case BlockGroupTreeObjectID:
		if !t.fs.hasBlockGroup {
			return nil, fmt.Errorf("btrfs: filesystem has no BLOCK_GROUP_TREE")
		}
		root = t.fs.blockGroupRoot.Bytenr
		level = t.fs.blockGroupRoot.Level
		bytesUsed = t.fs.blockGroupRoot.BytesUsed
	default:
		ri, ok := t.fs.subvols[owner]
		if !ok {
			return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, owner)
		}
		if ri.Flags&RootSubvolReadOnly != 0 {
			return nil, fmt.Errorf("%w: subvolume %d is read-only", ErrReadOnlyFS, owner)
		}
		root = ri.Bytenr
		level = ri.Level
		bytesUsed = ri.BytesUsed
	}

	ct := &cowTree{
		tx:        t,
		owner:     owner,
		root:      root,
		level:     level,
		bytesUsed: bytesUsed,
	}
	t.trees[owner] = ct
	return ct, nil
}

func (t *tx) allocTreeBlock(owner uint64) (uint64, error) {
	nodeSize := uint64(t.fs.sb.NodeSize)
	reqType := BlockGroupMetadata
	if owner == ChunkTreeObjectID {
		reqType = BlockGroupSystem
	}
	addr, err := t.alloc.allocRange(reqType, nodeSize, nodeSize)
	if err != nil && errors.Is(err, ErrNoSpace) && reqType == BlockGroupMetadata {
		if cerr := t.allocateNewChunk(BlockGroupMetadata); cerr == nil {
			addr, err = t.alloc.allocRange(reqType, nodeSize, nodeSize)
		}
	}
	return addr, err
}

func (t *tx) allocDataExtent(data []byte, owner, ino, origOffset uint64, withCsum bool) (uint64, error) {
	sectorSize := uint64(t.fs.sb.SectorSize)
	length := alignUp(uint64(len(data)), sectorSize)
	addr, err := t.alloc.allocRange(BlockGroupData, length, sectorSize)
	if err != nil && errors.Is(err, ErrNoSpace) {
		if cerr := t.allocateNewChunk(BlockGroupData); cerr == nil {
			addr, err = t.alloc.allocRange(BlockGroupData, length, sectorSize)
		}
	}
	if err != nil {
		return 0, err
	}

	var padded []byte
	if uint64(len(data)) == length {
		padded = data
	} else {
		padded = make([]byte, length)
		copy(padded, data)
	}
	t.pendingDataIO = append(t.pendingDataIO, dataWrite{logical: addr, data: padded})
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:       refDataAlloc,
		bytenr:     addr,
		length:     length,
		owner:      owner,
		dataObjID:  ino,
		dataOffset: origOffset,
	})

	if withCsum {
		csumSz, err := CsumSize(t.fs.sb.CsumType)
		if err != nil {
			return 0, err
		}
		numSectors := int(length / sectorSize)
		csums := make([]byte, numSectors*csumSz)
		for i := 0; i < numSectors; i++ {
			sum, _, err := ComputeCsum(t.fs.sb.CsumType, padded[uint64(i)*sectorSize:uint64(i+1)*sectorSize])
			if err != nil {
				return 0, err
			}
			copy(csums[i*csumSz:(i+1)*csumSz], sum[:csumSz])
		}
		t.csumWrites = append(t.csumWrites, csumWrite{logical: addr, csums: csums})
	}
	return addr, nil
}

func (t *tx) queueDataFree(bytenr, length, owner, ino, origOffset uint64) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:       refDataFree,
		bytenr:     bytenr,
		length:     length,
		owner:      owner,
		dataObjID:  ino,
		dataOffset: origOffset,
	})
}

func (t *tx) queueDataRefAdd(bytenr, length, owner, ino, origOffset uint64) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:       refDataAlloc,
		bytenr:     bytenr,
		length:     length,
		owner:      owner,
		dataObjID:  ino,
		dataOffset: origOffset,
	})
}

func (t *tx) queueTreeAlloc(bytenr, owner uint64, level uint8, firstKey DiskKey) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:     refTreeAlloc,
		bytenr:   bytenr,
		length:   uint64(t.fs.sb.NodeSize),
		owner:    owner,
		level:    level,
		firstKey: firstKey,
	})
}

func (t *tx) queueTreeFree(bytenr, owner uint64, level uint8, origGen uint64) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:    refTreeFree,
		bytenr:  bytenr,
		length:  uint64(t.fs.sb.NodeSize),
		owner:   owner,
		level:   level,
		origGen: origGen,
	})
}

// allocateNewChunk allocates a fresh DATA (SINGLE) or METADATA (DUP or SINGLE) chunk on the single device.
func (t *tx) allocateNewChunk(kind uint64) error {
	devTree, err := t.tree(DevTreeObjectID)
	if err != nil {
		return err
	}
	chunkTree, err := t.tree(ChunkTreeObjectID)
	if err != nil {
		return err
	}

	devID := t.fs.sb.DevItem.DevID
	// Gather all existing DEV_EXTENTs on devID.
	var usedPhys []interval
	minKey := DiskKey{ObjectID: devID, Type: DevExtentKey, Offset: 0}
	maxKey := DiskKey{ObjectID: devID, Type: DevExtentKey, Offset: math.MaxUint64}
	if err := devTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
		de, err := ParseDevExtent(item.Data)
		if err != nil {
			return err
		}
		usedPhys = insertInterval(usedPhys, interval{start: item.Key.Offset, end: item.Key.Offset + de.Length})
		return nil
	}); err != nil {
		return err
	}

	// Determine stripe count & profile matching existing chunks of this kind.
	numStripes := 1
	chunkType := kind
	if kind == BlockGroupMetadata {
		for _, c := range t.fs.chunks.Chunks() {
			if c.Type&BlockGroupMetadata != 0 && c.Type&BlockGroupDUP != 0 {
				numStripes = 2
				chunkType = BlockGroupMetadata | BlockGroupDUP
				break
			}
		}
	}

	const oneMiB = 1024 * 1024
	desiredLen := uint64(32 * oneMiB)
	if kind == BlockGroupMetadata {
		desiredLen = uint64(16 * oneMiB)
	}
	minLen := uint64(4 * oneMiB)
	devTotal := t.fs.sb.DevItem.TotalBytes

	// Reserve [0, 1 MiB) on device.
	usedPhys = insertInterval(usedPhys, interval{start: 0, end: oneMiB})

	findPhysStripe := func(targetLen uint64) (uint64, uint64, bool) {
		cur := uint64(oneMiB)
		var bestOff, bestLen uint64
		for _, iv := range usedPhys {
			if iv.start > cur {
				gapStart := alignUp(cur, oneMiB)
				if iv.start > gapStart {
					gapLen := ((iv.start - gapStart) / oneMiB) * oneMiB
					if gapLen >= targetLen {
						return gapStart, targetLen, true
					}
					if gapLen > bestLen {
						bestOff, bestLen = gapStart, gapLen
					}
				}
			}
			if iv.end > cur {
				cur = iv.end
			}
		}
		gapStart := alignUp(cur, oneMiB)
		if devTotal > gapStart {
			gapLen := ((devTotal - gapStart) / oneMiB) * oneMiB
			if gapLen >= targetLen {
				return gapStart, targetLen, true
			}
			if gapLen > bestLen {
				bestOff, bestLen = gapStart, gapLen
			}
		}
		if bestLen >= minLen {
			return bestOff, bestLen, true
		}
		return 0, 0, false
	}

	var stripes []Stripe
	var chunkLen uint64
	if numStripes == 1 {
		off, l, ok := findPhysStripe(desiredLen)
		if !ok {
			return fmt.Errorf("%w: no free device space for new chunk", ErrNoSpace)
		}
		chunkLen = l
		stripes = []Stripe{{DevID: devID, Offset: off, DevUUID: t.fs.sb.DevItem.UUID}}
		usedPhys = insertInterval(usedPhys, interval{start: off, end: off + chunkLen})
	} else {
		off1, l1, ok := findPhysStripe(desiredLen)
		if !ok {
			return fmt.Errorf("%w: no free device space for DUP stripe 0", ErrNoSpace)
		}
		usedPhys = insertInterval(usedPhys, interval{start: off1, end: off1 + l1})
		off2, l2, ok := findPhysStripe(l1)
		if !ok {
			return fmt.Errorf("%w: no free device space for DUP stripe 1", ErrNoSpace)
		}
		chunkLen = min(l1, l2)
		stripes = []Stripe{
			{DevID: devID, Offset: off1, DevUUID: t.fs.sb.DevItem.UUID},
			{DevID: devID, Offset: off2, DevUUID: t.fs.sb.DevItem.UUID},
		}
	}

	// Next logical address beyond all existing chunks.
	var newLogical uint64 = oneMiB
	for _, c := range t.fs.chunks.Chunks() {
		if end := c.Logical + c.Length; end > newLogical {
			newLogical = alignUp(end, oneMiB)
		}
	}

	newChunk := ChunkItem{
		Logical:    newLogical,
		Length:     chunkLen,
		Owner:      ExtentTreeObjectID,
		StripeLen:  65536,
		Type:       chunkType,
		IOAlign:    65536,
		IOWidth:    65536,
		SectorSize: t.fs.sb.SectorSize,
		NumStripes: uint16(len(stripes)),
		SubStripes: 1,
		Stripes:    stripes,
	}

	// Update CHUNK_TREE: CHUNK_ITEM + DEV_ITEM.BytesUsed
	chunkKey := DiskKey{ObjectID: FirstChunkTreeObjectID, Type: ChunkItemKey, Offset: newLogical}
	if err := chunkTree.Put(chunkKey, MarshalChunkItem(newChunk)); err != nil {
		return err
	}
	devKey := DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: devID}
	devItem := t.fs.sb.DevItem
	devItem.BytesUsed += chunkLen * uint64(len(stripes))
	devBuf := make([]byte, DevItemSize)
	PutDevItem(devBuf, devItem)
	if err := chunkTree.Put(devKey, devBuf); err != nil {
		return err
	}
	t.fs.sb.DevItem.BytesUsed = devItem.BytesUsed

	// Update DEV_TREE: DEV_EXTENT for each stripe
	for _, s := range stripes {
		deKey := DiskKey{ObjectID: devID, Type: DevExtentKey, Offset: s.Offset}
		de := DevExtent{
			ChunkTree:     ChunkTreeObjectID,
			ChunkObjectID: FirstChunkTreeObjectID,
			ChunkOffset:   newLogical,
			Length:        chunkLen,
			ChunkTreeUUID: t.fs.chunkTreeUUID,
		}
		if err := devTree.Put(deKey, MarshalDevExtent(de)); err != nil {
			return err
		}
	}

	// Register chunk in live ChunkMap & spaceAllocator
	t.fs.chunks.Add(newChunk)
	t.newChunks = append(t.newChunks, newChunk)
	t.chunkTreeDirty = true
	t.alloc.addBG(BlockGroupItem{
		Start:         newLogical,
		Length:        chunkLen,
		Used:          0,
		ChunkObjectID: FirstChunkTreeObjectID,
		Flags:         chunkType,
	})
	return nil
}

// commit executes the complete COW commit pipeline:
//   1. Write all new data extents to disk (into newly allocated, uncommitted blocks).
//   2. Flush CSUM_TREE additions.
//   3. Run convergence loop across EXTENT_TREE -> CSUM_TREE (removals) -> BLOCK_GROUP_TREE -> FREE_SPACE_TREE -> ROOT_TREE.
//   4. Serialize & write all dirty gen==tx.gen tree blocks (to all DUP mirrors).
//   5. Sync device.
//   6. Update & write Superblock (with rotated backup roots) to all valid superblock offsets.
//   7. Sync device and update in-memory FS state.
func (t *tx) commit() error {
	// 1. Write all new file data blocks to disk (unreferenced by committed superblock -> safe COW).
	for _, dw := range t.pendingDataIO {
		if err := t.fs.chunks.WriteLogical(t.fs.dev, dw.logical, dw.data); err != nil {
			return err
		}
	}

	// 2. Apply pending CSUM_TREE additions.
	if err := t.flushCsumWrites(); err != nil {
		return err
	}

	// 3. Convergence loop: resolves delayed extent refs, data csum removals, block group items,
	// free space tree, and root tree updates until a fixed point is reached.
	const maxIters = 16
	isSkinny := (t.fs.sb.IncompatFlags & IncompatSkinnyMetadata) != 0
	hasFST := (t.fs.sb.CompatROFlags&CompatROFreeSpaceTree != 0) &&
		(t.fs.sb.CompatROFlags&CompatROFreeSpaceTreeValid != 0) && t.fs.hasFreeSpace
	hasBGT := (t.fs.sb.CompatROFlags&CompatROBlockGroupTree != 0) && t.fs.hasBlockGroup

	// Snapshot last-written root snapshots to detect convergence.
	type rootSnap struct {
		bytenr    uint64
		level     uint8
		bytesUsed uint64
	}
	writtenRoots := make(map[uint64]rootSnap)
	writtenBGUsed := make(map[uint64]uint64)
	writtenNonSkinnyFirstKey := make(map[uint64]DiskKey)
	writtenFST := make(map[uint64]string) // bg.Start -> fingerprint of free intervals

	for iter := 0; iter < maxIters; iter++ {
		changed := false

		// 3a. Drain delayedRefs into EXTENT_TREE (may generate new delayedRefs if EXTENT_TREE COWs/splits).
		if len(t.delayedRefs) > 0 {
			refs := t.delayedRefs
			t.delayedRefs = nil
			if err := t.applyDelayedRefs(refs, isSkinny, writtenNonSkinnyFirstKey); err != nil {
				return err
			}
			changed = true
		}

		// 3b. Remove CSUMs for any data extents that reached refcount 0 in step 3a.
		if len(t.csumRemoves) > 0 {
			rems := t.csumRemoves
			t.csumRemoves = nil
			if err := t.applyCsumRemoves(rems); err != nil {
				return err
			}
			changed = true
		}

		// 3c. For non-skinny metadata, ensure every dirty node's EXTENT_ITEM.FirstKey matches its live firstKeyOf(node).
		if !isSkinny {
			extTree, err := t.tree(ExtentTreeObjectID)
			if err != nil {
				return err
			}
			nodeSize := uint64(t.fs.sb.NodeSize)
			for bytenr, node := range t.dirtyNodes {
				fk := firstKeyOf(node)
				if prev, ok := writtenNonSkinnyFirstKey[bytenr]; ok && prev != fk {
					key := DiskKey{ObjectID: bytenr, Type: ExtentItemKey, Offset: nodeSize}
					if item, found, err := extTree.Get(key); err != nil {
						return err
					} else if found {
						ei, err := ParseExtentItem(key, item.Data, nodeSize)
						if err != nil {
							return err
						}
						ei.FirstKey = fk
						k2, raw := MarshalExtentItem(ei)
						if err := extTree.Put(k2, raw); err != nil {
							return err
						}
						writtenNonSkinnyFirstKey[bytenr] = fk
						changed = true
					}
				}
			}
		}

		// 3d. Update dirty BLOCK_GROUP_ITEMs in BLOCK_GROUP_TREE (or EXTENT_TREE).
		bgTreeID := ExtentTreeObjectID
		if hasBGT {
			bgTreeID = BlockGroupTreeObjectID
		}
		for _, bg := range t.alloc.groups {
			if !bg.dirty {
				continue
			}
			prevUsed, seen := writtenBGUsed[bg.item.Start]
			if seen && prevUsed == bg.item.Used {
				continue
			}
			bgTree, err := t.tree(bgTreeID)
			if err != nil {
				return err
			}
			bgKey := DiskKey{ObjectID: bg.item.Start, Type: BlockGroupItemKey, Offset: bg.item.Length}
			if err := bgTree.Put(bgKey, MarshalBlockGroupItem(bg.item)); err != nil {
				return err
			}
			writtenBGUsed[bg.item.Start] = bg.item.Used
			changed = true
		}

		// 3e. Update FREE_SPACE_TREE for every dirty block group.
		if hasFST {
			for _, bg := range t.alloc.groups {
				if !bg.dirty {
					continue
				}
				freeIvs := freeSpaceIntervals(bg)
				fp := intervalsFingerprint(freeIvs)
				if prev, ok := writtenFST[bg.item.Start]; ok && prev == fp {
					continue
				}
				if err := t.syncFreeSpaceTreeForBG(bg, freeIvs); err != nil {
					return err
				}
				writtenFST[bg.item.Start] = fp
				changed = true
			}
		}

		// 3f. Update ROOT_TREE with latest ROOT_ITEMs for every dirty non-ROOT/non-CHUNK tree.
		var dirtyOwners []uint64
		for owner, ct := range t.trees {
			if !ct.dirty || owner == RootTreeObjectID || owner == ChunkTreeObjectID {
				continue
			}
			dirtyOwners = append(dirtyOwners, owner)
		}
		sort.Slice(dirtyOwners, func(i, j int) bool { return dirtyOwners[i] < dirtyOwners[j] })

		for _, owner := range dirtyOwners {
			ct := t.trees[owner]
			snap := rootSnap{bytenr: ct.root, level: ct.level, bytesUsed: ct.bytesUsed}
			if prev, ok := writtenRoots[owner]; ok && prev == snap {
				continue
			}
			if err := t.updateRootItem(owner, ct); err != nil {
				return err
			}
			writtenRoots[owner] = snap
			changed = true
		}

		if !changed && len(t.delayedRefs) == 0 && len(t.csumRemoves) == 0 {
			break
		}
		if iter == maxIters-1 {
			return fmt.Errorf("btrfs: transaction commit failed to converge after %d iterations", maxIters)
		}
	}

	// 4. Serialize and write all dirty tree blocks (to every stripe for DUP chunks).
	nodeSize := int(t.fs.sb.NodeSize)
	csumType := t.fs.sb.CsumType
	for bytenr, node := range t.dirtyNodes {
		raw, err := MarshalTreeNode(node, nodeSize, csumType)
		if err != nil {
			return fmt.Errorf("btrfs: marshal tree block 0x%x: %w", bytenr, err)
		}
		if err := t.fs.chunks.WriteLogical(t.fs.dev, bytenr, raw); err != nil {
			return fmt.Errorf("btrfs: write tree block 0x%x: %w", bytenr, err)
		}
	}

	// 5. Barrier sync before updating superblocks (true COW crash-consistency ordering).
	if err := t.fs.dev.Sync(); err != nil {
		return fmt.Errorf("btrfs: sync data/metadata before superblock write: %w", err)
	}

	// 6. Prepare updated superblock and write all mirrors.
	newSB := *t.fs.sb
	newSB.Generation = t.gen
	newSB.BytesUsed = t.alloc.totalUsedBytes()
	if rt, ok := t.trees[RootTreeObjectID]; ok && rt.dirty {
		newSB.Root = rt.root
		newSB.RootLevel = rt.level
	}
	if ct, ok := t.trees[ChunkTreeObjectID]; ok && ct.dirty {
		newSB.ChunkRoot = ct.root
		newSB.ChunkRootLevel = ct.level
		newSB.ChunkRootGeneration = t.gen
	}
	// Invalidate v1 free space cache generation on classic layouts so Linux ignores stale v1 space cache.
	if !hasFST {
		newSB.CacheGeneration = 0
	}

	// Update super_roots backup ring buffer.
	t.updateSuperRoots(&newSB)

	for _, sbOff := range SuperblockOffsets {
		if sbOff+SuperblockSize > t.fs.dev.Size() {
			continue
		}
		rawSB, err := newSB.Marshal(uint64(sbOff))
		if err != nil {
			return fmt.Errorf("btrfs: marshal superblock at 0x%x: %w", sbOff, err)
		}
		if _, err := t.fs.dev.WriteAt(rawSB, sbOff); err != nil {
			return fmt.Errorf("btrfs: write superblock at 0x%x: %w", sbOff, err)
		}
	}

	// 7. Final barrier sync.
	if err := t.fs.dev.Sync(); err != nil {
		return fmt.Errorf("btrfs: sync superblocks: %w", err)
	}

	// 8. Commit in-memory FS state incrementally (no full ROOT_TREE rescan).
	newSB.Bytenr = SuperblockOffset0
	t.fs.sb = &newSB
	for _, oldBytenr := range t.freedTreeBlocks {
		t.fs.nodeCache.Delete(oldBytenr)
	}
	for bytenr, node := range t.dirtyNodes {
		t.fs.nodeCache.Put(bytenr, node)
	}
	for owner, ct := range t.trees {
		if !ct.dirty {
			continue
		}
		switch owner {
		case RootTreeObjectID, ChunkTreeObjectID:
			// Already updated in newSB.
		case ExtentTreeObjectID:
			t.fs.extentRoot.Bytenr = ct.root
			t.fs.extentRoot.Level = ct.level
			t.fs.extentRoot.BytesUsed = ct.bytesUsed
			t.fs.extentRoot.Generation = t.gen
		case DevTreeObjectID:
			t.fs.devRoot.Bytenr = ct.root
			t.fs.devRoot.Level = ct.level
			t.fs.devRoot.BytesUsed = ct.bytesUsed
			t.fs.devRoot.Generation = t.gen
		case CsumTreeObjectID:
			t.fs.csumRoot.Bytenr = ct.root
			t.fs.csumRoot.Level = ct.level
			t.fs.csumRoot.BytesUsed = ct.bytesUsed
			t.fs.csumRoot.Generation = t.gen
		case FreeSpaceTreeObjectID:
			t.fs.freeSpaceRoot.Bytenr = ct.root
			t.fs.freeSpaceRoot.Level = ct.level
			t.fs.freeSpaceRoot.BytesUsed = ct.bytesUsed
			t.fs.freeSpaceRoot.Generation = t.gen
		case BlockGroupTreeObjectID:
			t.fs.blockGroupRoot.Bytenr = ct.root
			t.fs.blockGroupRoot.Level = ct.level
			t.fs.blockGroupRoot.BytesUsed = ct.bytesUsed
			t.fs.blockGroupRoot.Generation = t.gen
		default:
			if ri, ok := t.fs.subvols[owner]; ok {
				ri.Bytenr = ct.root
				ri.Level = ct.level
				ri.BytesUsed = ct.bytesUsed
				ri.Generation = t.gen
				if ri.IsV2 {
					ri.GenerationV2 = t.gen
					ri.CTransID = t.gen
				}
				t.fs.subvols[owner] = ri
			}
		}
	}
	t.alloc.unpinAll()
	return nil
}

func (t *tx) updateSuperRoots(sb *Superblock) {
	// Find slot with highest TreeRootGen and write into next ring slot.
	bestSlot := 0
	for i := 1; i < 4; i++ {
		if sb.SuperRoots[i].TreeRootGen >= sb.SuperRoots[bestSlot].TreeRootGen {
			bestSlot = i
		}
	}
	nextSlot := (bestSlot + 1) % 4

	extRoot, extGen, extLvl := t.fs.extentRoot.Bytenr, t.fs.extentRoot.Generation, t.fs.extentRoot.Level
	if ct, ok := t.trees[ExtentTreeObjectID]; ok && ct.dirty {
		extRoot, extGen, extLvl = ct.root, t.gen, ct.level
	}
	fsRI := t.fs.subvols[FSTreeObjectID]
	fsRoot, fsGen, fsLvl := fsRI.Bytenr, fsRI.Generation, fsRI.Level
	if ct, ok := t.trees[FSTreeObjectID]; ok && ct.dirty {
		fsRoot, fsGen, fsLvl = ct.root, t.gen, ct.level
	}
	devRoot, devGen, devLvl := t.fs.devRoot.Bytenr, t.fs.devRoot.Generation, t.fs.devRoot.Level
	if ct, ok := t.trees[DevTreeObjectID]; ok && ct.dirty {
		devRoot, devGen, devLvl = ct.root, t.gen, ct.level
	}
	csumRoot, csumGen, csumLvl := t.fs.csumRoot.Bytenr, t.fs.csumRoot.Generation, t.fs.csumRoot.Level
	if ct, ok := t.trees[CsumTreeObjectID]; ok && ct.dirty {
		csumRoot, csumGen, csumLvl = ct.root, t.gen, ct.level
	}

	sb.SuperRoots[nextSlot] = RootBackup{
		TreeRoot:        sb.Root,
		TreeRootGen:     sb.Generation,
		ChunkRoot:       sb.ChunkRoot,
		ChunkRootGen:    sb.ChunkRootGeneration,
		ExtentRoot:      extRoot,
		ExtentRootGen:   extGen,
		FSRoot:          fsRoot,
		FSRootGen:       fsGen,
		DevRoot:         devRoot,
		DevRootGen:      devGen,
		CsumRoot:        csumRoot,
		CsumRootGen:     csumGen,
		TotalBytes:      sb.TotalBytes,
		BytesUsed:       sb.BytesUsed,
		NumDevices:      sb.NumDevices,
		TreeRootLevel:   sb.RootLevel,
		ChunkRootLevel:  sb.ChunkRootLevel,
		ExtentRootLevel: extLvl,
		FSRootLevel:     fsLvl,
		DevRootLevel:    devLvl,
		CsumRootLevel:   csumLvl,
	}
}

func (t *tx) updateRootItem(owner uint64, ct *cowTree) error {
	rootTree, err := t.tree(RootTreeObjectID)
	if err != nil {
		return err
	}
	// Find the existing ROOT_ITEM key for owner (offset is usually 0, or snapshot transid for snapshots).
	minKey := DiskKey{ObjectID: owner, Type: RootItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: owner, Type: RootItemKey, Offset: math.MaxUint64}
	var targetKey DiskKey
	var found bool
	var rawItem []byte
	if err := rootTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
		targetKey = item.Key
		rawItem = item.Data
		found = true
		return nil
	}); err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("btrfs: ROOT_ITEM for owner %d not found in ROOT_TREE", owner)
	}
	ri, err := ParseRootItem(rawItem)
	if err != nil {
		return err
	}
	ri.Generation = t.gen
	if ri.IsV2 {
		ri.GenerationV2 = t.gen
		if owner == FSTreeObjectID || owner >= FirstFreeObjectID {
			ri.CTransID = t.gen
		}
	}
	ri.Bytenr = ct.root
	ri.Level = ct.level
	ri.BytesUsed = ct.bytesUsed
	return rootTree.Put(targetKey, MarshalRootItem(ri))
}

func (t *tx) applyDelayedRefs(refs []delayedRef, isSkinny bool, writtenFirstKey map[uint64]DiskKey) error {
	extTree, err := t.tree(ExtentTreeObjectID)
	if err != nil {
		return err
	}
	nodeSize := uint64(t.fs.sb.NodeSize)

	for _, ref := range refs {
		switch ref.kind {
		case refTreeAlloc:
			fk := ref.firstKey
			if liveNode, ok := t.dirtyNodes[ref.bytenr]; ok {
				fk = firstKeyOf(liveNode)
			}
			ei := ExtentItem{
				Bytenr:           ref.bytenr,
				Length:           nodeSize,
				IsSkinny:         isSkinny,
				Refs:             1,
				Generation:       t.gen,
				Flags:            ExtentFlagTreeBlock,
				HasTreeBlockInfo: !isSkinny,
				FirstKey:         fk,
				TreeLevel:        ref.level,
				InlineRefs: []ExtentInlineRef{
					{Type: TreeBlockRefKey, Offset: ref.owner},
				},
			}
			k, b := MarshalExtentItem(ei)
			if err := extTree.Put(k, b); err != nil {
				return err
			}
			if !isSkinny {
				writtenFirstKey[ref.bytenr] = fk
			}

		case refTreeFree:
			// Locate existing METADATA_ITEM or EXTENT_ITEM for this tree block.
			ei, key, found, err := findExtentItem(extTree, ref.bytenr, nodeSize)
			if err != nil {
				return err
			}
			if !found {
				return fmt.Errorf("btrfs: tree block 0x%x not found in EXTENT_TREE during free", ref.bytenr)
			}
			// Remove matching TREE_BLOCK_REF (inline or keyed).
			removedRef := false
			for i := range ei.InlineRefs {
				if ei.InlineRefs[i].Type == TreeBlockRefKey && ei.InlineRefs[i].Offset == ref.owner {
					ei.InlineRefs = append(ei.InlineRefs[:i], ei.InlineRefs[i+1:]...)
					removedRef = true
					break
				}
			}
			if !removedRef {
				// Check standalone keyed TREE_BLOCK_REF_KEY.
				kRef := DiskKey{ObjectID: ref.bytenr, Type: TreeBlockRefKey, Offset: ref.owner}
				if ok, err := extTree.Delete(kRef); err != nil {
					return err
				} else if ok {
					removedRef = true
				}
			}
			if !removedRef {
				return fmt.Errorf("btrfs: missing TREE_BLOCK_REF owner=%d for tree block 0x%x", ref.owner, ref.bytenr)
			}
			if ei.Refs > 1 {
				ei.Refs--
				k2, b2 := MarshalExtentItem(ei)
				if err := extTree.Put(k2, b2); err != nil {
					return err
				}
			} else {
				if _, err := extTree.Delete(key); err != nil {
					return err
				}
				delete(writtenFirstKey, ref.bytenr)
				pin := ref.origGen < t.gen
				if err := t.alloc.freeRange(ref.bytenr, nodeSize, pin); err != nil {
					return err
				}
				t.freedTreeBlocks = append(t.freedTreeBlocks, ref.bytenr)
			}

		case refDataAlloc:
			key := DiskKey{ObjectID: ref.bytenr, Type: ExtentItemKey, Offset: ref.length}
			item, found, err := extTree.Get(key)
			if err != nil {
				return err
			}
			if !found {
				ei := ExtentItem{
					Bytenr:     ref.bytenr,
					Length:     ref.length,
					IsSkinny:   false,
					Refs:       1,
					Generation: t.gen,
					Flags:      ExtentFlagData,
					InlineRefs: []ExtentInlineRef{
						{
							Type:         ExtentDataRefKey,
							DataRoot:     ref.owner,
							DataObjectID: ref.dataObjID,
							DataOffset:   ref.dataOffset,
							DataCount:    1,
						},
					},
				}
				k2, b2 := MarshalExtentItem(ei)
				if err := extTree.Put(k2, b2); err != nil {
					return err
				}
			} else {
				ei, err := ParseExtentItem(key, item.Data, nodeSize)
				if err != nil {
					return err
				}
				ei.Refs++
				merged := false
				for i := range ei.InlineRefs {
					r := &ei.InlineRefs[i]
					if r.Type == ExtentDataRefKey &&
						r.DataRoot == ref.owner &&
						r.DataObjectID == ref.dataObjID &&
						r.DataOffset == ref.dataOffset {
						r.DataCount++
						merged = true
						break
					}
				}
				if !merged {
					ei.InlineRefs = append(ei.InlineRefs, ExtentInlineRef{
						Type:         ExtentDataRefKey,
						DataRoot:     ref.owner,
						DataObjectID: ref.dataObjID,
						DataOffset:   ref.dataOffset,
						DataCount:    1,
					})
				}
				k2, b2 := MarshalExtentItem(ei)
				if err := extTree.Put(k2, b2); err != nil {
					return err
				}
			}

		case refDataFree:
			key := DiskKey{ObjectID: ref.bytenr, Type: ExtentItemKey, Offset: ref.length}
			item, found, err := extTree.Get(key)
			if err != nil {
				return err
			}
			if !found {
				return fmt.Errorf("btrfs: data extent 0x%x (len %d) not found in EXTENT_TREE during free", ref.bytenr, ref.length)
			}
			ei, err := ParseExtentItem(key, item.Data, nodeSize)
			if err != nil {
				return err
			}
			removedRef := false
			for i := range ei.InlineRefs {
				r := &ei.InlineRefs[i]
				if r.Type == ExtentDataRefKey &&
					r.DataRoot == ref.owner &&
					r.DataObjectID == ref.dataObjID &&
					r.DataOffset == ref.dataOffset {
					if r.DataCount > 1 {
						r.DataCount--
					} else {
						ei.InlineRefs = append(ei.InlineRefs[:i], ei.InlineRefs[i+1:]...)
					}
					removedRef = true
					break
				}
			}
			if !removedRef {
				// Try standalone keyed EXTENT_DATA_REF_KEY.
				h := ExtentDataRefHash(ref.owner, ref.dataObjID, ref.dataOffset)
				kRef := DiskKey{ObjectID: ref.bytenr, Type: ExtentDataRefKey, Offset: h}
				if krItem, ok, err := extTree.Get(kRef); err != nil {
					return err
				} else if ok {
					kr, err := ParseKeyedExtentDataRef(krItem.Data)
					if err != nil {
						return err
					}
					if kr.DataCount > 1 {
						kr.DataCount--
						if err := extTree.Put(kRef, MarshalKeyedExtentDataRef(kr)); err != nil {
							return err
						}
					} else {
						if _, err := extTree.Delete(kRef); err != nil {
							return err
						}
					}
					removedRef = true
				}
			}
			if !removedRef {
				return fmt.Errorf("btrfs: missing EXTENT_DATA_REF (root=%d ino=%d off=%d) for extent 0x%x",
					ref.owner, ref.dataObjID, ref.dataOffset, ref.bytenr)
			}

			if ei.Refs > 1 {
				ei.Refs--
				k2, b2 := MarshalExtentItem(ei)
				if err := extTree.Put(k2, b2); err != nil {
					return err
				}
			} else {
				if _, err := extTree.Delete(key); err != nil {
					return err
				}
				pin := ei.Generation < t.gen
				if err := t.alloc.freeRange(ref.bytenr, ref.length, pin); err != nil {
					return err
				}
				if t.fs.compCache != nil {
					t.fs.compCache.EvictBytenr(ref.bytenr)
				}
				t.csumRemoves = append(t.csumRemoves, interval{start: ref.bytenr, end: ref.bytenr + ref.length})
			}
		}
	}
	return nil
}

func findExtentItem(extTree *cowTree, bytenr, nodeSize uint64) (ExtentItem, DiskKey, bool, error) {
	// Check both EXTENT_ITEM_KEY (168) and METADATA_ITEM_KEY (169) for bytenr.
	minKey := DiskKey{ObjectID: bytenr, Type: ExtentItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: bytenr, Type: MetadataItemKey, Offset: math.MaxUint64}
	var res ExtentItem
	var resKey DiskKey
	var found bool
	err := extTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type != ExtentItemKey && item.Key.Type != MetadataItemKey {
			return nil
		}
		ei, err := ParseExtentItem(item.Key, item.Data, nodeSize)
		if err != nil {
			return err
		}
		res = ei
		resKey = item.Key
		found = true
		return errStopScan
	})
	return res, resKey, found, err
}

func (t *tx) flushCsumWrites() error {
	if len(t.csumWrites) == 0 {
		return nil
	}
	csumTree, err := t.tree(CsumTreeObjectID)
	if err != nil {
		return err
	}
	sectorSize := uint64(t.fs.sb.SectorSize)
	csumSz, err := CsumSize(t.fs.sb.CsumType)
	if err != nil {
		return err
	}
	// Cap each EXTENT_CSUM item to <= 4096 bytes (multiple of csumSz) so it always fits cleanly in a leaf.
	maxSectorsPerItem := 4096 / csumSz
	if maxSectorsPerItem < 1 {
		maxSectorsPerItem = 1
	}

	for _, cw := range t.csumWrites {
		totalSectors := len(cw.csums) / csumSz
		for sec := 0; sec < totalSectors; sec += maxSectorsPerItem {
			n := min(maxSectorsPerItem, totalSectors-sec)
			addr := cw.logical + uint64(sec)*sectorSize
			slice := cw.csums[sec*csumSz : (sec+n)*csumSz]
			key := DiskKey{ObjectID: ExtentCsumObjectID, Type: ExtentCsumKey, Offset: addr}
			if err := csumTree.Put(key, slice); err != nil {
				return err
			}
		}
	}
	t.csumWrites = nil
	return nil
}

func (t *tx) applyCsumRemoves(rems []interval) error {
	csumTree, err := t.tree(CsumTreeObjectID)
	if err != nil {
		return err
	}
	sectorSize := uint64(t.fs.sb.SectorSize)
	csumSz, err := CsumSize(t.fs.sb.CsumType)
	if err != nil {
		return err
	}

	for _, rem := range rems {
		var overlapping []LeafItem
		if prev, ok, err := csumTree.SearchLower(DiskKey{
			ObjectID: ExtentCsumObjectID,
			Type:     ExtentCsumKey,
			Offset:   rem.start,
		}); err != nil {
			return err
		} else if ok && prev.Key.ObjectID == ExtentCsumObjectID && prev.Key.Type == ExtentCsumKey {
			itemEnd := prev.Key.Offset + uint64(len(prev.Data)/csumSz)*sectorSize
			if itemEnd > rem.start {
				overlapping = append(overlapping, prev)
			}
		}

		minKey := DiskKey{ObjectID: ExtentCsumObjectID, Type: ExtentCsumKey, Offset: rem.start + 1}
		if len(overlapping) == 0 {
			minKey.Offset = rem.start
		}
		if rem.end > minKey.Offset {
			maxKey := DiskKey{ObjectID: ExtentCsumObjectID, Type: ExtentCsumKey, Offset: rem.end - 1}
			if err := csumTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
				overlapping = append(overlapping, item)
				return nil
			}); err != nil {
				return err
			}
		}

		for _, it := range overlapping {
			itemStart := it.Key.Offset
			itemSectors := uint64(len(it.Data) / csumSz)
			itemEnd := itemStart + itemSectors*sectorSize
			if itemEnd <= rem.start || itemStart >= rem.end {
				continue
			}
			// Delete old item and re-insert surviving left/right sub-ranges.
			if _, err := csumTree.Delete(it.Key); err != nil {
				return err
			}
			if itemStart < rem.start {
				leftSectors := int((rem.start - itemStart) / sectorSize)
				leftData := it.Data[:leftSectors*csumSz]
				if err := csumTree.Put(DiskKey{
					ObjectID: ExtentCsumObjectID,
					Type:     ExtentCsumKey,
					Offset:   itemStart,
				}, leftData); err != nil {
					return err
				}
			}
			if itemEnd > rem.end {
				skipSectors := int((rem.end - itemStart) / sectorSize)
				rightData := it.Data[skipSectors*csumSz:]
				if err := csumTree.Put(DiskKey{
					ObjectID: ExtentCsumObjectID,
					Type:     ExtentCsumKey,
					Offset:   rem.end,
				}, rightData); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

func (t *tx) syncFreeSpaceTreeForBG(bg *bgState, freeIvs []interval) error {
	fst, err := t.tree(FreeSpaceTreeObjectID)
	if err != nil {
		return err
	}
	bgStart := bg.item.Start
	bgEnd := bg.item.Start + bg.item.Length

	// Collect all existing FST keys in [bgStart, bgEnd).
	var toDelete []DiskKey
	minKey := DiskKey{ObjectID: bgStart, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: bgEnd - 1, Type: math.MaxUint8, Offset: math.MaxUint64}
	if err := fst.ScanRange(minKey, maxKey, func(item LeafItem) error {
		switch item.Key.Type {
		case FreeSpaceInfoKey, FreeSpaceExtentKey, FreeSpaceBitmapKey:
			toDelete = append(toDelete, item.Key)
		}
		return nil
	}); err != nil {
		return err
	}
	for _, k := range toDelete {
		if _, err := fst.Delete(k); err != nil {
			return err
		}
	}

	// Write FREE_SPACE_INFO + FREE_SPACE_EXTENT items.
	infoKey := DiskKey{ObjectID: bgStart, Type: FreeSpaceInfoKey, Offset: bg.item.Length}
	info := FreeSpaceInfo{ExtentCount: uint32(len(freeIvs)), Flags: 0}
	if err := fst.Put(infoKey, MarshalFreeSpaceInfo(info)); err != nil {
		return err
	}
	for _, iv := range freeIvs {
		extKey := DiskKey{ObjectID: iv.start, Type: FreeSpaceExtentKey, Offset: iv.end - iv.start}
		if err := fst.Put(extKey, nil); err != nil {
			return err
		}
	}
	return nil
}

func intervalsFingerprint(ivs []interval) string {
	b := make([]byte, len(ivs)*16)
	for i, iv := range ivs {
		binary.LittleEndian.PutUint64(b[i*16:i*16+8], iv.start)
		binary.LittleEndian.PutUint64(b[i*16+8:i*16+16], iv.end)
	}
	return string(b)
}
