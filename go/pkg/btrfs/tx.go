package btrfs

import (
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

type delayedRefKind uint8

const (
	refTreeAlloc delayedRefKind = iota
	refTreeFree
	refTreeRefAdd
	refTreeSetFullBackref
	refDataAlloc
	refDataFree
)

type delayedRef struct {
	kind                  delayedRefKind
	bytenr                uint64
	length                uint64 // nodeSize for tree, diskNumBytes for data
	owner                 uint64 // root objectid (for direct refs)
	level                 uint8  // for tree blocks
	firstKey              DiskKey
	origGen               uint64 // for tree free (to decide pinning)
	dataObjID             uint64 // inode number for direct data ref
	dataOffset            uint64 // orig_offset (file_offset - extent.offset) for direct data ref
	quotaOwner            uint64 // explicit squota owner root override (0 => use owner)
	isShared              bool   // true => SHARED_BLOCK_REF / SHARED_DATA_REF using parent
	parent                uint64 // parent tree block logical bytenr when isShared == true
	releaseChildrenOnZero bool   // for refTreeFree: recursively drop children refs if block reaches 0 refs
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
	delayedRefs      []delayedRef
	csumWrites       []csumWrite
	csumRemoves      []interval // logical [start, end) ranges whose data extents reached refcount 0
	rstInserts       []RaidStripeExtent
	rstRemoves       []interval // logical [start, end) ranges whose data extents reached refcount 0
	freedDataExtents []interval // for post-commit online discard (mount -discard)
	pendingDataIO    []dataWrite
	pooledCompBufs   []*[]byte // compressBufPool buffers referenced by pendingDataIO; returned only after flushPendingDataIO clears pendingDataIO
	freedTreeBlocks  []uint64

	// Track chunk tree changes when a dynamic chunk is allocated or removed
	chunkTreeDirty bool
	forceCommit    bool
	sysChunkDirty  bool
	newChunks      []ChunkItem

	// Optional profile override used during balance (-dconvert / -mconvert) and lifecycle ops
	hasOverrideDataProfile bool
	overrideDataProfile    uint64
	hasOverrideMetaProfile bool
	overrideMetaProfile    uint64
	hasOverrideSysProfile  bool
	overrideSysProfile     uint64

	// Optional metadata/system block group range to evacuate during balance/lifecycle commit convergence
	evacuateMetaRange *interval
	evacuateSysRange  *interval

	// Optional device allocation constraints for offline resize shrink & device remove
	excludedDevIDs       map[uint64]bool
	devMaxTotalBytes     map[uint64]uint64
	overrideNumDevices   *uint64
	overrideTotalBytes   *uint64
	priorityFirstSbDevID uint64 // when non-zero (e.g. device add), write & sync this member's superblocks FIRST

	// Feature flag / metadata updates accumulated in this tx
	usedCompressMask  uint8 // bitmask of (1 << CompressAlgo)
	usedExtRef        bool
	usedRAID1C34      bool
	usedRAID56        bool
	usedVerity        bool
	usedSimpleQuota   bool
	clearLogRoot      bool
	uuidTreeDirty     bool
	quotaDeltas       map[uint64]int64
	quotaStatusSynced bool

	// Set true once the first superblock mirror write begins; if commit fails afterwards,
	// on-disk generation is ambiguous and further writes must be permanently halted.
	sbPublishAmbiguous bool

	// Set during later Commit() convergence iterations (iter >= 4) to suppress opportunistic
	// non-empty leaf merges and prevent merge<->split 2-cycle oscillations across EXTENT_TREE & FST.
	suppressNonEmptyLeafMerge bool

	lastCommitIters int
	lastCommitStats commitTimingStats

	// Active operation-level savepoint for atomic per-op rollback without disturbing prior dirty work.
	opUndo *txOpUndo
}

type commitTimingStats struct {
	iterations   int
	dirtyNodes   int
	delayedRefs  int64
	totalNs      int64
	convergeNs   int64
	treeWriteNs  int64
	preSbSyncNs  int64
	sbWriteNs    int64
	postSbSyncNs int64
}

type treeSnap struct {
	root      uint64
	level     uint8
	bytesUsed uint64
	dirty     bool
}

type txOpUndo struct {
	trees             map[uint64]treeSnap
	savedNodes        map[uint64]*TreeNode
	newAllocBlocks    []uint64
	delayedRefsLen    int
	csumWritesLen     int
	csumRemovesLen    int
	rstInsertsLen     int
	rstRemovesLen     int
	freedDataLen      int
	pendingDataIOLen  int
	freedTreeLen      int
	newChunksLen      int
	chunkTreeDirty    bool
	sysChunkDirty     bool
	usedCompressMask  uint8
	usedExtRef        bool
	usedRAID1C34      bool
	usedRAID56        bool
	usedVerity        bool
	usedSimpleQuota   bool
	uuidTreeDirty     bool
	quotaDeltas       map[uint64]int64
	devBytesUsed      map[uint64]uint64
	bgAllocOffsets    map[uint64]uint64
	addedBGs          []uint64
	droppedDirtyFiles map[inodeKey]*dirtyFile
	prevTotalDirty    uint64
	prevDirtyMetaOps  int
}

func (t *tx) beginOp() {
	u := &txOpUndo{
		trees:             make(map[uint64]treeSnap, len(t.trees)),
		savedNodes:        make(map[uint64]*TreeNode),
		delayedRefsLen:    len(t.delayedRefs),
		csumWritesLen:     len(t.csumWrites),
		csumRemovesLen:    len(t.csumRemoves),
		rstInsertsLen:     len(t.rstInserts),
		rstRemovesLen:     len(t.rstRemoves),
		freedDataLen:      len(t.freedDataExtents),
		pendingDataIOLen:  len(t.pendingDataIO),
		freedTreeLen:      len(t.freedTreeBlocks),
		newChunksLen:      len(t.newChunks),
		chunkTreeDirty:    t.chunkTreeDirty,
		sysChunkDirty:     t.sysChunkDirty,
		usedCompressMask:  t.usedCompressMask,
		usedExtRef:        t.usedExtRef,
		usedRAID1C34:      t.usedRAID1C34,
		usedRAID56:        t.usedRAID56,
		usedVerity:        t.usedVerity,
		usedSimpleQuota:   t.usedSimpleQuota,
		uuidTreeDirty:     t.uuidTreeDirty,
		prevDirtyMetaOps:  t.fs.dirtyMetaOps,
		devBytesUsed:      make(map[uint64]uint64),
		droppedDirtyFiles: make(map[inodeKey]*dirtyFile),
	}
	for owner, ct := range t.trees {
		u.trees[owner] = treeSnap{root: ct.root, level: ct.level, bytesUsed: ct.bytesUsed, dirty: ct.dirty}
	}
	if len(t.quotaDeltas) > 0 {
		u.quotaDeltas = make(map[uint64]int64, len(t.quotaDeltas))
		for k, v := range t.quotaDeltas {
			u.quotaDeltas[k] = v
		}
	}
	for _, m := range t.fs.devices.Members() {
		u.devBytesUsed[m.DevItem.DevID] = m.DevItem.BytesUsed
	}
	if t.fs.zoned && t.alloc != nil {
		u.bgAllocOffsets = make(map[uint64]uint64, len(t.alloc.groups))
		for _, bg := range t.alloc.groups {
			u.bgAllocOffsets[bg.item.Start] = bg.allocOffset
		}
	}
	t.fs.wbMu.Lock()
	u.prevTotalDirty = t.fs.totalDirtyBytes
	t.fs.wbMu.Unlock()
	t.opUndo = u
}

func (t *tx) commitOp() {
	if u := t.opUndo; u != nil && len(u.droppedDirtyFiles) > 0 {
		// Dropped dirtyFiles are no longer rollback-reachable and already detached from dirtyFiles.
		for _, df := range u.droppedDirtyFiles {
			df.release()
		}
	}
	t.opUndo = nil
}

func (t *tx) saveNodeBeforeMutate(bytenr uint64) {
	u := t.opUndo
	if u == nil {
		return
	}
	if _, already := u.savedNodes[bytenr]; already {
		return
	}
	if n, ok := t.dirtyNodes[bytenr]; ok {
		u.savedNodes[bytenr] = cloneTreeNode(n)
	}
}

func (t *tx) recordOpAllocBlock(bytenr uint64) {
	if t.opUndo != nil {
		t.opUndo.newAllocBlocks = append(t.opUndo.newAllocBlocks, bytenr)
	}
}

func (t *tx) rollbackOp() {
	u := t.opUndo
	if u == nil {
		return
	}
	t.opUndo = nil

	// Remove newly allocated tree blocks and return them to the allocator immediately.
	nodeSize := uint64(t.fs.sb.NodeSize)
	for _, b := range u.newAllocBlocks {
		delete(t.dirtyNodes, b)
		if t.alloc != nil {
			_ = t.alloc.freeRange(b, nodeSize, false)
		}
	}
	if t.fs.zoned && t.alloc != nil && len(u.bgAllocOffsets) > 0 {
		for _, bg := range t.alloc.groups {
			if prevOff, ok := u.bgAllocOffsets[bg.item.Start]; ok {
				bg.allocOffset = prevOff
				bg.hintCursor = bg.item.Start + prevOff
			}
		}
	}
	// Restore before-images of any existing dirtyNodes modified in place during this op.
	for bytenr, snap := range u.savedNodes {
		t.dirtyNodes[bytenr] = snap
	}
	// Restore cowTree headers and delete any trees newly opened only by this failed op.
	for owner := range t.trees {
		if snap, existed := u.trees[owner]; existed {
			ct := t.trees[owner]
			ct.root = snap.root
			ct.level = snap.level
			ct.bytesUsed = snap.bytesUsed
			ct.dirty = snap.dirty
		} else {
			delete(t.trees, owner)
		}
	}
	t.delayedRefs = t.delayedRefs[:u.delayedRefsLen]
	t.csumWrites = t.csumWrites[:u.csumWritesLen]
	t.csumRemoves = t.csumRemoves[:u.csumRemovesLen]
	t.rstInserts = t.rstInserts[:u.rstInsertsLen]
	t.rstRemoves = t.rstRemoves[:u.rstRemovesLen]
	t.freedDataExtents = t.freedDataExtents[:u.freedDataLen]
	t.pendingDataIO = t.pendingDataIO[:u.pendingDataIOLen]
	t.freedTreeBlocks = t.freedTreeBlocks[:u.freedTreeLen]
	if len(t.newChunks) > u.newChunksLen {
		for _, c := range t.newChunks[u.newChunksLen:] {
			t.fs.chunks.Remove(c.Logical)
			if t.alloc != nil {
				t.alloc.removeBG(c.Logical)
			}
		}
		t.newChunks = t.newChunks[:u.newChunksLen]
		for devID, used := range u.devBytesUsed {
			if m, ok := t.fs.devices.Member(devID); ok {
				m.DevItem.BytesUsed = used
			}
		}
	}
	t.chunkTreeDirty = u.chunkTreeDirty
	t.sysChunkDirty = u.sysChunkDirty
	t.usedCompressMask = u.usedCompressMask
	t.usedExtRef = u.usedExtRef
	t.usedRAID1C34 = u.usedRAID1C34
	t.usedRAID56 = u.usedRAID56
	t.usedVerity = u.usedVerity
	t.usedSimpleQuota = u.usedSimpleQuota
	t.uuidTreeDirty = u.uuidTreeDirty
	t.quotaDeltas = u.quotaDeltas
	t.fs.wbMu.Lock()
	if t.fs.dirtyFiles != nil {
		for k, df := range u.droppedDirtyFiles {
			t.fs.dirtyFiles[k] = df
		}
	}
	t.fs.totalDirtyBytes = u.prevTotalDirty
	t.fs.dirtyAtomic.Store(int64(u.prevTotalDirty))
	t.fs.hasDirtyAtomic.Store(len(t.fs.dirtyFiles) > 0 || len(t.fs.flushingFiles) > 0)
	t.fs.wbMu.Unlock()
	t.fs.dirtyMetaOps = u.prevDirtyMetaOps
	t.fs.dirLowerClear()
	t.fs.xattrCacheClear()
	// If no dirty work remains in activeTx after rolling back this op, release activeTx so
	// bgFlusher does not commit an empty transaction.
	anyDirty := len(t.delayedRefs) > 0 || len(t.pendingDataIO) > 0 || len(t.csumWrites) > 0 ||
		len(t.csumRemoves) > 0 || len(t.rstInserts) > 0 || len(t.rstRemoves) > 0 || t.chunkTreeDirty
	if !anyDirty {
		for _, ct := range t.trees {
			if ct.dirty {
				anyDirty = true
				break
			}
		}
	}
	if !anyDirty && t.fs.activeTx == t {
		t.fs.activeTx = nil
	}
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
	return t.openTree(owner, false)
}

func (t *tx) treeForReloc(owner uint64) (*cowTree, error) {
	return t.openTree(owner, true)
}

func (t *tx) openTree(owner uint64, allowROSubvol bool) (*cowTree, error) {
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
	case QuotaTreeObjectID:
		if !t.fs.hasQuotaTree {
			return nil, fmt.Errorf("btrfs: filesystem has no QUOTA_TREE")
		}
		root = t.fs.quotaRoot.Bytenr
		level = t.fs.quotaRoot.Level
		bytesUsed = t.fs.quotaRoot.BytesUsed
	case UUIDTreeObjectID:
		if !t.fs.hasUUIDTree {
			return nil, fmt.Errorf("btrfs: filesystem has no UUID_TREE")
		}
		root = t.fs.uuidRoot.Bytenr
		level = t.fs.uuidRoot.Level
		bytesUsed = t.fs.uuidRoot.BytesUsed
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
	case RaidStripeTreeObjectID:
		if !t.fs.hasRaidStripe {
			return nil, fmt.Errorf("btrfs: filesystem has no RAID_STRIPE_TREE")
		}
		root = t.fs.raidStripeRoot.Bytenr
		level = t.fs.raidStripeRoot.Level
		bytesUsed = t.fs.raidStripeRoot.BytesUsed
	default:
		if ri, ok := t.fs.subvols[owner]; ok {
			if !allowROSubvol && ri.Flags&RootSubvolReadOnly != 0 {
				return nil, fmt.Errorf("%w: subvolume %d is read-only", ErrReadOnlyFS, owner)
			}
			root = ri.Bytenr
			level = ri.Level
			bytesUsed = ri.BytesUsed
		} else if allowROSubvol {
			// Discover auxiliary roots stored in ROOT_TREE (e.g. DATA_RELOC_TREE -7, QUOTA_TREE 8).
			minK := DiskKey{ObjectID: owner, Type: RootItemKey, Offset: 0}
			maxK := DiskKey{ObjectID: owner, Type: RootItemKey, Offset: math.MaxUint64}
			var found bool
			var ri RootItem
			if err := t.fs.ScanRange(t.fs.sb.Root, minK, maxK, func(item LeafItem) error {
				if item.Key.Type != RootItemKey {
					return nil
				}
				parsed, perr := ParseRootItem(item.Data)
				if perr != nil {
					return perr
				}
				ri = parsed
				found = true
				return nil
			}); err != nil {
				return nil, err
			}
			if !found {
				return nil, fmt.Errorf("%w: root %d", ErrNotFound, owner)
			}
			root = ri.Bytenr
			level = ri.Level
			bytesUsed = ri.BytesUsed
		} else {
			return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, owner)
		}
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

func (t *tx) reclaimPinnedAwaitingOnNoSpaceLocked() bool {
	if t.alloc == nil || !t.alloc.hasPinnedAwaitingSync() {
		return false
	}
	targetGen := t.fs.lastWrittenSbGen
	if targetGen == 0 {
		return false
	}
	postT0 := time.Now()
	if err := t.fs.devices.SyncAll(); err != nil {
		return false
	}
	if t.fs.metrics != nil {
		t.fs.metrics.PostSbSyncNs.Add(time.Since(postT0).Nanoseconds())
	}
	t.fs.onSuperblocksSyncedUpToLocked(targetGen)
	return true
}

func (t *tx) allocTreeBlock(owner uint64) (uint64, error) {
	nodeSize := uint64(t.fs.sb.NodeSize)
	reqType := BlockGroupMetadata
	if owner == ChunkTreeObjectID {
		reqType = BlockGroupSystem
	}
	filterProfile := false
	var targetProfile uint64
	if reqType == BlockGroupMetadata && t.hasOverrideMetaProfile {
		filterProfile = true
		targetProfile = t.overrideMetaProfile
	} else if reqType == BlockGroupSystem && t.hasOverrideSysProfile {
		filterProfile = true
		targetProfile = t.overrideSysProfile
	}
	addr, err := t.alloc.allocRangeWithProfile(reqType, filterProfile, targetProfile, nodeSize, nodeSize)
	if err != nil && errors.Is(err, ErrNoSpace) {
		if reqType == BlockGroupMetadata {
			var cerr error
			if filterProfile {
				_, cerr = t.allocateNewChunkWithProfile(BlockGroupMetadata, targetProfile)
			} else {
				cerr = t.allocateNewChunk(BlockGroupMetadata)
			}
			if cerr == nil {
				addr, err = t.alloc.allocRangeWithProfile(reqType, filterProfile, targetProfile, nodeSize, nodeSize)
			} else if !errors.Is(cerr, ErrNoSpace) {
				return 0, cerr
			}
			if err != nil && errors.Is(err, ErrNoSpace) && t.reclaimPinnedAwaitingOnNoSpaceLocked() {
				addr, err = t.alloc.allocRangeWithProfile(reqType, filterProfile, targetProfile, nodeSize, nodeSize)
			}
		} else if reqType == BlockGroupSystem {
			var cerr error
			if filterProfile {
				_, cerr = t.allocateNewChunkWithProfile(BlockGroupSystem, targetProfile)
			} else {
				cerr = t.allocateNewChunk(BlockGroupSystem)
			}
			if cerr == nil {
				addr, err = t.alloc.allocRangeWithProfile(reqType, filterProfile, targetProfile, nodeSize, nodeSize)
			} else if !errors.Is(cerr, ErrNoSpace) {
				return 0, cerr
			}
			if err != nil && errors.Is(err, ErrNoSpace) && t.reclaimPinnedAwaitingOnNoSpaceLocked() {
				addr, err = t.alloc.allocRangeWithProfile(reqType, filterProfile, targetProfile, nodeSize, nodeSize)
			}
		}
	}
	return addr, err
}

func (t *tx) allocDataExtent(data []byte, owner, ino, origOffset uint64, withCsum bool) (uint64, error) {
	return t.allocDataExtentPrecomputed(data, nil, owner, ino, origOffset, withCsum)
}

func (t *tx) allocDataExtentPrecomputed(data []byte, precomputedCsums []byte, owner, ino, origOffset uint64, withCsum bool) (uint64, error) {
	if t.fs.simpleQuotaEnabled {
		sectorSize := uint64(t.fs.sb.SectorSize)
		if err := t.fs.checkQuotaLimitLocked(owner, alignUp(uint64(len(data)), sectorSize)); err != nil {
			return 0, err
		}
	}
	addr, length, err := t.allocRawDataExtentPrecomputed(data, precomputedCsums, withCsum)
	if err != nil {
		return 0, err
	}
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:       refDataAlloc,
		bytenr:     addr,
		length:     length,
		owner:      owner,
		dataObjID:  ino,
		dataOffset: origOffset,
	})
	return addr, nil
}

// allocRawDataExtent allocates space, queues disk write, CSUMs (parallel on multi-core),
// and RAID_STRIPE_TREE entries without adding an EXTENT_TREE backref.
func (t *tx) allocRawDataExtent(data []byte, withCsum bool) (uint64, uint64, error) {
	return t.allocRawDataExtentPrecomputed(data, nil, withCsum)
}

func (t *tx) allocRawDataExtentPrecomputed(data []byte, precomputedCsums []byte, withCsum bool) (uint64, uint64, error) {
	sectorSize := uint64(t.fs.sb.SectorSize)
	length := alignUp(uint64(len(data)), sectorSize)
	addr, err := t.allocDataRange(length)
	if err != nil {
		return 0, 0, err
	}

	var padded []byte
	if uint64(len(data)) == length {
		padded = data
	} else {
		padded = make([]byte, length)
		copy(padded, data)
	}
	t.pendingDataIO = append(t.pendingDataIO, dataWrite{logical: addr, data: padded})
	if t.fs.hasRaidStripe {
		if err := t.queueRaidStripeInsert(addr, length); err != nil {
			return 0, 0, err
		}
	}

	if withCsum {
		if len(precomputedCsums) > 0 && uint64(len(data)) == length {
			t.csumWrites = append(t.csumWrites, csumWrite{logical: addr, csums: precomputedCsums})
		} else {
			csT0 := time.Now()
			csums, err := ComputeSectorCsumsParallel(t.fs.sb.CsumType, padded, sectorSize)
			if err != nil {
				return 0, 0, err
			}
			if t.fs.metrics != nil {
				t.fs.metrics.CsumNs.Add(time.Since(csT0).Nanoseconds())
				t.fs.metrics.CsumBytes.Add(int64(len(padded)))
			}
			t.csumWrites = append(t.csumWrites, csumWrite{logical: addr, csums: csums})
		}
	}
	return addr, length, nil
}

func (t *tx) allocDataRange(length uint64) (uint64, error) {
	sectorSize := uint64(t.fs.sb.SectorSize)
	addr, err := t.alloc.allocRangeWithProfile(BlockGroupData, t.hasOverrideDataProfile, t.overrideDataProfile, length, sectorSize)
	if err != nil && errors.Is(err, ErrNoSpace) {
		var cerr error
		if t.hasOverrideDataProfile {
			_, cerr = t.allocateNewChunkWithProfile(BlockGroupData, t.overrideDataProfile)
		} else {
			cerr = t.allocateNewChunk(BlockGroupData)
		}
		if cerr == nil {
			addr, err = t.alloc.allocRangeWithProfile(BlockGroupData, t.hasOverrideDataProfile, t.overrideDataProfile, length, sectorSize)
		} else if !errors.Is(cerr, ErrNoSpace) {
			return 0, cerr
		}
		// Reclaim deferred post_sb_sync pins if either chunk allocation hit ENOSPC OR the newly
		// allocated chunk was smaller than the requested contiguous extent length.
		if err != nil && errors.Is(err, ErrNoSpace) && t.reclaimPinnedAwaitingOnNoSpaceLocked() {
			addr, err = t.alloc.allocRangeWithProfile(BlockGroupData, t.hasOverrideDataProfile, t.overrideDataProfile, length, sectorSize)
		}
	}
	return addr, err
}

// registerPreparedDataExtent registers an already-padded (and optionally compressed) data buffer
// with precomputed sector checksums so parallel compression/csum workers can run lock-free.
func (t *tx) registerPreparedDataExtent(
	diskData []byte,
	algo uint8,
	precomputedCsums []byte,
	owner, ino, origOffset uint64,
) (uint64, error) {
	diskLen := uint64(len(diskData))
	if t.fs.simpleQuotaEnabled {
		if err := t.fs.checkQuotaLimitLocked(owner, diskLen); err != nil {
			return 0, err
		}
	}
	addr, err := t.allocDataRange(diskLen)
	if err != nil {
		return 0, err
	}
	t.pendingDataIO = append(t.pendingDataIO, dataWrite{logical: addr, data: diskData})
	if len(precomputedCsums) > 0 {
		t.csumWrites = append(t.csumWrites, csumWrite{logical: addr, csums: precomputedCsums})
	}
	if t.fs.hasRaidStripe {
		if err := t.queueRaidStripeInsert(addr, diskLen); err != nil {
			return 0, err
		}
	}
	if algo != CompressNone {
		t.usedCompressMask |= 1 << algo
	}
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:       refDataAlloc,
		bytenr:     addr,
		length:     diskLen,
		owner:      owner,
		dataObjID:  ino,
		dataOffset: origOffset,
	})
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

func (t *tx) queueSharedDataFree(bytenr, length, parent uint64) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:     refDataFree,
		bytenr:   bytenr,
		length:   length,
		isShared: true,
		parent:   parent,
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

func (t *tx) queueSharedDataRefAdd(bytenr, length, parent uint64) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:     refDataAlloc,
		bytenr:   bytenr,
		length:   length,
		isShared: true,
		parent:   parent,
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

func (t *tx) queueTreeRefAdd(bytenr, owner uint64, isShared bool, parent uint64) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:     refTreeRefAdd,
		bytenr:   bytenr,
		length:   uint64(t.fs.sb.NodeSize),
		owner:    owner,
		isShared: isShared,
		parent:   parent,
	})
}

func (t *tx) queueTreeSetFullBackref(bytenr uint64) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:   refTreeSetFullBackref,
		bytenr: bytenr,
		length: uint64(t.fs.sb.NodeSize),
	})
}

func (t *tx) queueTreeFree(bytenr, owner uint64, level uint8, origGen uint64, releaseChildren bool) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:                  refTreeFree,
		bytenr:                bytenr,
		length:                uint64(t.fs.sb.NodeSize),
		owner:                 owner,
		level:                 level,
		origGen:               origGen,
		releaseChildrenOnZero: releaseChildren,
	})
}

func (t *tx) queueSharedTreeFree(bytenr uint64, level uint8, origGen, parent uint64, releaseChildren bool) {
	t.delayedRefs = append(t.delayedRefs, delayedRef{
		kind:                  refTreeFree,
		bytenr:                bytenr,
		length:                uint64(t.fs.sb.NodeSize),
		level:                 level,
		origGen:               origGen,
		isShared:              true,
		parent:                parent,
		releaseChildrenOnZero: releaseChildren,
	})
}

// addNodeChildrenRefs increments backrefs on every direct child (tree block or data extent) of node.
// When isShared is true, adds SHARED_BLOCK_REF/SHARED_DATA_REF(parent); otherwise adds direct refs for owner.
func (t *tx) addNodeChildrenRefs(node *TreeNode, owner uint64, isShared bool, parent uint64) error {
	if node.Header.Level > 0 {
		for _, kp := range node.KeyPtrs {
			t.queueTreeRefAdd(kp.BlockPtr, owner, isShared, parent)
		}
		return nil
	}
	for _, item := range node.Items {
		if item.Key.Type != ExtentDataKey {
			continue
		}
		fe, err := ParseFileExtent(item.Key.Offset, item.Data)
		if err != nil {
			return err
		}
		if (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0 {
			if isShared {
				t.queueSharedDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, parent)
			} else {
				t.queueDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, owner, item.Key.ObjectID, fe.FileOffset-fe.Offset)
			}
		}
	}
	return nil
}

// inspectTreeBlockExtent returns the current ExtentItem for bytenr after draining any pending delayedRefs.
func (t *tx) inspectTreeBlockExtent(bytenr uint64) (ExtentItem, bool, error) {
	if len(t.delayedRefs) > 0 {
		isSkinny := (t.fs.sb.IncompatFlags & IncompatSkinnyMetadata) != 0
		refs := t.delayedRefs
		t.delayedRefs = nil
		if err := t.applyDelayedRefs(refs, isSkinny, nil); err != nil {
			return ExtentItem{}, false, err
		}
	}
	extTree, err := t.tree(ExtentTreeObjectID)
	if err != nil {
		return ExtentItem{}, false, err
	}
	ei, _, found, err := findExtentItem(extTree, bytenr, uint64(t.fs.sb.NodeSize))
	return ei, found, err
}

// inspectDataExtentRefs returns the current total refcount of data extent [bytenr, bytenr+length).
func (t *tx) inspectDataExtentRefs(bytenr, length uint64) (uint64, error) {
	if len(t.delayedRefs) > 0 {
		isSkinny := (t.fs.sb.IncompatFlags & IncompatSkinnyMetadata) != 0
		refs := t.delayedRefs
		t.delayedRefs = nil
		if err := t.applyDelayedRefs(refs, isSkinny, nil); err != nil {
			return 0, err
		}
	}
	extTree, err := t.tree(ExtentTreeObjectID)
	if err != nil {
		return 0, err
	}
	key := DiskKey{ObjectID: bytenr, Type: ExtentItemKey, Offset: length}
	item, found, err := extTree.Get(key)
	if err != nil {
		return 0, err
	}
	if !found {
		return 0, nil
	}
	ei, err := ParseExtentItem(key, item.Data, uint64(t.fs.sb.NodeSize))
	if err != nil {
		return 0, err
	}
	return ei.Refs, nil
}

// allocateNewChunk allocates a fresh chunk matching the latest existing profile for kind.
func (t *tx) allocateNewChunk(kind uint64) error {
	profile := uint64(0)
	var latestLogical uint64
	found := false
	for _, c := range t.fs.chunks.Chunks() {
		if c.Type&kind != 0 {
			if !found || c.Logical >= latestLogical {
				profile = c.Type & BlockGroupProfileMask
				latestLogical = c.Logical
				found = true
			}
		}
	}
	_, err := t.allocateNewChunkWithProfile(kind, profile)
	return err
}

// allocateNewChunkWithProfile allocates a new chunk of type (kind|profile) across the multi-device pool,
// choosing devices with the largest available unallocated space and updating CHUNK_TREE, DEV_TREE, and DeviceSet.
func (t *tx) allocateNewChunkWithProfile(kind, profile uint64) (ChunkItem, error) {
	if t.fs.zoned {
		return t.zonedAllocateNewChunkWithProfile(kind, profile)
	}
	devTree, err := t.tree(DevTreeObjectID)
	if err != nil {
		return ChunkItem{}, err
	}
	chunkTree, err := t.tree(ChunkTreeObjectID)
	if err != nil {
		return ChunkItem{}, err
	}

	const oneMiB uint64 = 1024 * 1024
	const stripeAlign uint64 = 65536

	type devGap struct {
		member    *DeviceMember
		usedPhys  []interval
		bestStart uint64
		bestLen   uint64
		totalFree uint64
	}

	findBestGap := func(used []interval, totalBytes uint64, align uint64) (uint64, uint64) {
		cur := oneMiB
		var bestOff, bestLen uint64
		for _, iv := range used {
			if iv.start > cur {
				gs := alignUp(cur, align)
				if iv.start > gs {
					gl := ((iv.start - gs) / align) * align
					if gl > bestLen {
						bestOff, bestLen = gs, gl
					}
				}
			}
			if iv.end > cur {
				cur = iv.end
			}
		}
		gs := alignUp(cur, align)
		if totalBytes > gs {
			gl := ((totalBytes - gs) / align) * align
			if gl > bestLen {
				bestOff, bestLen = gs, gl
			}
		}
		return bestOff, bestLen
	}

	members := t.fs.devices.Members()
	candidates := make([]*devGap, 0, len(members))
	for _, m := range members {
		devID := m.DevItem.DevID
		if t.excludedDevIDs != nil && t.excludedDevIDs[devID] {
			continue
		}
		usedPhys := []interval{{start: 0, end: oneMiB}} // always protect [0, 1 MiB)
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
			return ChunkItem{}, err
		}
		devTotal := m.DevItem.TotalBytes
		if sz := uint64(m.Dev.Size()); sz < devTotal {
			devTotal = sz
		}
		if t.devMaxTotalBytes != nil {
			if lim, ok := t.devMaxTotalBytes[devID]; ok && lim < devTotal {
				devTotal = lim
			}
		}
		bs, bl := findBestGap(usedPhys, devTotal, oneMiB)
		if bl < oneMiB {
			// Fall back to 64 KiB alignment on very tight disks.
			bs, bl = findBestGap(usedPhys, devTotal, stripeAlign)
		}
		var totalFree uint64
		if devTotal > m.DevItem.BytesUsed {
			totalFree = devTotal - m.DevItem.BytesUsed
		}
		candidates = append(candidates, &devGap{
			member:    m,
			usedPhys:  usedPhys,
			bestStart: bs,
			bestLen:   bl,
			totalFree: totalFree,
		})
	}

	// Sort candidates by largest contiguous gap descending, then totalFree descending, then DevID ascending.
	sort.Slice(candidates, func(i, j int) bool {
		if candidates[i].bestLen != candidates[j].bestLen {
			return candidates[i].bestLen > candidates[j].bestLen
		}
		if candidates[i].totalFree != candidates[j].totalFree {
			return candidates[i].totalFree > candidates[j].totalFree
		}
		return candidates[i].member.DevItem.DevID < candidates[j].member.DevItem.DevID
	})

	var maxDevTotal uint64
	for _, c := range candidates {
		if c.member.DevItem.TotalBytes > maxDevTotal {
			maxDevTotal = c.member.DevItem.TotalBytes
		}
	}
	var desiredStripe uint64
	minStripe := uint64(1 * oneMiB)
	switch {
	case kind == BlockGroupSystem:
		desiredStripe = 8 * oneMiB
	case (kind&BlockGroupMetadata) != 0 && (kind&BlockGroupData) == 0:
		scaled := ((maxDevTotal / 128) / oneMiB) * oneMiB
		if scaled < 16*oneMiB {
			scaled = 16 * oneMiB
		} else if scaled > 64*oneMiB {
			scaled = 64 * oneMiB
		}
		desiredStripe = scaled
	default:
		scaled := ((maxDevTotal / 32) / oneMiB) * oneMiB
		if scaled < 16*oneMiB {
			scaled = 16 * oneMiB
		} else if scaled > 256*oneMiB {
			scaled = 256 * oneMiB
		}
		desiredStripe = scaled
	}
	// Cap desiredStripe proportionally on smaller devices (< 512 MiB) so balance/tests keep headroom.
	if maxDevTotal > 0 && maxDevTotal < 512*oneMiB {
		capLen := alignUp(maxDevTotal/8, oneMiB)
		if capLen < 4*oneMiB {
			capLen = 4 * oneMiB
		}
		if desiredStripe > capLen {
			desiredStripe = capLen
		}
	}

	var stripes []Stripe
	var stripeSize uint64
	var logicalLen uint64
	var subStripes uint16 = 1

	switch profile {
	case 0: // SINGLE
		if len(candidates) < 1 || candidates[0].bestLen < minStripe {
			return ChunkItem{}, fmt.Errorf("%w: no free device space for SINGLE chunk", ErrNoSpace)
		}
		c := candidates[0]
		stripeSize = min(desiredStripe, c.bestLen)
		logicalLen = stripeSize
		stripes = []Stripe{{DevID: c.member.DevItem.DevID, Offset: c.bestStart, DevUUID: c.member.DevItem.UUID}}

	case BlockGroupDUP:
		// Needs 2 non-overlapping physical stripes on one device.
		var chosen *devGap
		var off1, off2, sLen uint64
		for _, c := range candidates {
			if c.bestLen < minStripe {
				continue
			}
			// Try allocating stripe 0 of up to desiredStripe (or half of bestLen if only 1 gap exists).
			tryLen := min(desiredStripe, c.bestLen)
			devTotal := c.member.DevItem.TotalBytes
			if sz := uint64(c.member.Dev.Size()); sz < devTotal {
				devTotal = sz
			}
			if t.devMaxTotalBytes != nil {
				if lim, ok := t.devMaxTotalBytes[c.member.DevItem.DevID]; ok && lim < devTotal {
					devTotal = lim
				}
			}
			used2 := insertInterval(c.usedPhys, interval{start: c.bestStart, end: c.bestStart + tryLen})
			o2, l2 := findBestGap(used2, devTotal, oneMiB)
			if l2 < minStripe {
				// Split best gap in half!
				half := ((c.bestLen / 2) / oneMiB) * oneMiB
				if half < minStripe {
					half = ((c.bestLen / 2) / stripeAlign) * stripeAlign
				}
				if half >= minStripe {
					tryLen = min(desiredStripe, half)
					used2 = insertInterval(c.usedPhys, interval{start: c.bestStart, end: c.bestStart + tryLen})
					o2, l2 = findBestGap(used2, devTotal, oneMiB)
					if l2 < tryLen {
						o2, l2 = findBestGap(used2, devTotal, stripeAlign)
					}
				}
			}
			if l2 >= minStripe {
				chosen = c
				sLen = min(tryLen, l2)
				off1 = c.bestStart
				off2 = o2
				break
			}
		}
		if chosen == nil {
			return ChunkItem{}, fmt.Errorf("%w: no free device space for DUP chunk", ErrNoSpace)
		}
		stripeSize = sLen
		logicalLen = stripeSize
		stripes = []Stripe{
			{DevID: chosen.member.DevItem.DevID, Offset: off1, DevUUID: chosen.member.DevItem.UUID},
			{DevID: chosen.member.DevItem.DevID, Offset: off2, DevUUID: chosen.member.DevItem.UUID},
		}

	case BlockGroupRAID0:
		var usable []*devGap
		for _, c := range candidates {
			if c.bestLen >= minStripe {
				usable = append(usable, c)
			}
		}
		if len(usable) < 2 {
			return ChunkItem{}, fmt.Errorf("%w: RAID0 requires at least 2 devices with free space (have %d)", ErrNoSpace, len(usable))
		}
		stripeSize = desiredStripe
		for _, c := range usable {
			if c.bestLen < stripeSize {
				stripeSize = c.bestLen
			}
		}
		stripeSize = (stripeSize / stripeAlign) * stripeAlign
		logicalLen = stripeSize * uint64(len(usable))
		for _, c := range usable {
			stripes = append(stripes, Stripe{DevID: c.member.DevItem.DevID, Offset: c.bestStart, DevUUID: c.member.DevItem.UUID})
		}

	case BlockGroupRAID1, BlockGroupRAID1C3, BlockGroupRAID1C4:
		need := 2
		if profile == BlockGroupRAID1C3 {
			need = 3
		} else if profile == BlockGroupRAID1C4 {
			need = 4
		}
		if len(candidates) < need {
			return ChunkItem{}, fmt.Errorf("%w: %s requires %d devices (have %d)", ErrNoSpace, BlockGroupFlagsString(profile), need, len(candidates))
		}
		chosen := candidates[:need]
		stripeSize = desiredStripe
		for _, c := range chosen {
			if c.bestLen < minStripe {
				return ChunkItem{}, fmt.Errorf("%w: insufficient free space on devid=%d for %s", ErrNoSpace, c.member.DevItem.DevID, BlockGroupFlagsString(profile))
			}
			if c.bestLen < stripeSize {
				stripeSize = c.bestLen
			}
		}
		stripeSize = (stripeSize / stripeAlign) * stripeAlign
		logicalLen = stripeSize
		for _, c := range chosen {
			stripes = append(stripes, Stripe{DevID: c.member.DevItem.DevID, Offset: c.bestStart, DevUUID: c.member.DevItem.UUID})
		}
		if profile == BlockGroupRAID1C3 || profile == BlockGroupRAID1C4 {
			t.usedRAID1C34 = true
		}

	case BlockGroupRAID10:
		var usable []*devGap
		for _, c := range candidates {
			if c.bestLen >= minStripe {
				usable = append(usable, c)
			}
		}
		if len(usable) < 4 {
			return ChunkItem{}, fmt.Errorf("%w: RAID10 requires at least 4 devices with free space (have %d)", ErrNoSpace, len(usable))
		}
		// RAID10 uses an even number of stripes >= 4 with sub_stripes = 2.
		if len(usable)%2 != 0 {
			usable = usable[:len(usable)-1]
		}
		stripeSize = desiredStripe
		for _, c := range usable {
			if c.bestLen < stripeSize {
				stripeSize = c.bestLen
			}
		}
		stripeSize = (stripeSize / stripeAlign) * stripeAlign
		subStripes = 2
		logicalLen = stripeSize * uint64(len(usable)/2)
		for _, c := range usable {
			stripes = append(stripes, Stripe{DevID: c.member.DevItem.DevID, Offset: c.bestStart, DevUUID: c.member.DevItem.UUID})
		}

	case BlockGroupRAID5, BlockGroupRAID6:
		if t.fs.hasRaidStripe || (t.fs.sb.IncompatFlags&IncompatRAIDStripeTree) != 0 {
			return ChunkItem{}, fmt.Errorf("%w: RAID5/6 cannot be combined with RAID_STRIPE_TREE", ErrUnsupported)
		}
		nrParity := Raid56ParityCount(profile)
		minDevs := nrParity + 1
		var usable []*devGap
		for _, c := range candidates {
			if c.bestLen >= minStripe {
				usable = append(usable, c)
			}
		}
		if len(usable) < minDevs {
			return ChunkItem{}, fmt.Errorf("%w: %s requires at least %d devices with free space (have %d)",
				ErrNoSpace, BlockGroupFlagsString(profile), minDevs, len(usable))
		}
		if nrParity == 2 && len(usable)-nrParity > raid6MaxData {
			usable = usable[:raid6MaxData+nrParity]
		}
		stripeSize = desiredStripe
		for _, c := range usable {
			if c.bestLen < stripeSize {
				stripeSize = c.bestLen
			}
		}
		stripeSize = (stripeSize / stripeAlign) * stripeAlign
		if stripeSize < stripeAlign {
			return ChunkItem{}, fmt.Errorf("%w: insufficient aligned space for %s", ErrNoSpace, BlockGroupFlagsString(profile))
		}
		subStripes = 1
		logicalLen = stripeSize * uint64(len(usable)-nrParity)
		for _, c := range usable {
			stripes = append(stripes, Stripe{DevID: c.member.DevItem.DevID, Offset: c.bestStart, DevUUID: c.member.DevItem.UUID})
		}
		t.usedRAID56 = true

	default:
		return ChunkItem{}, fmt.Errorf("%w: cannot allocate chunk with profile %s", ErrUnsupportedProfile, BlockGroupFlagsString(profile))
	}

	// Next logical address beyond all existing chunks (aligned to 1 MiB).
	var newLogical uint64 = oneMiB
	for _, c := range t.fs.chunks.Chunks() {
		if end := c.Logical + c.Length; end > newLogical {
			newLogical = alignUp(end, oneMiB)
		}
	}

	// Mixed block group filesystems store DATA and METADATA in combined DATA|METADATA chunks.
	if t.fs.sb.IncompatFlags&IncompatMixedGroups != 0 && (kind == BlockGroupData || kind == BlockGroupMetadata) {
		kind = BlockGroupData | BlockGroupMetadata
	}
	chunkType := kind | profile
	newChunk := ChunkItem{
		Logical:    newLogical,
		Length:     logicalLen,
		Owner:      ExtentTreeObjectID,
		StripeLen:  65536,
		Type:       chunkType,
		IOAlign:    65536,
		IOWidth:    65536,
		SectorSize: t.fs.sb.SectorSize,
		NumStripes: uint16(len(stripes)),
		SubStripes: subStripes,
		Stripes:    stripes,
	}

	// Register new chunk in live ChunkMap & spaceAllocator BEFORE updating CHUNK_TREE/DEV_TREE
	// so COWing DEV_TREE (which lives in METADATA) can allocate immediately from the new chunk.
	t.fs.chunks.Add(newChunk)
	t.newChunks = append(t.newChunks, newChunk)
	t.chunkTreeDirty = true
	if kind == BlockGroupSystem {
		t.sysChunkDirty = true
	}
	t.alloc.addBG(BlockGroupItem{
		Start:         newLogical,
		Length:        logicalLen,
		Used:          0,
		ChunkObjectID: FirstChunkTreeObjectID,
		Flags:         chunkType,
	})

	// Update CHUNK_TREE: CHUNK_ITEM + DEV_ITEM.BytesUsed for every touched device.
	chunkKey := DiskKey{ObjectID: FirstChunkTreeObjectID, Type: ChunkItemKey, Offset: newLogical}
	if err := chunkTree.Put(chunkKey, MarshalChunkItem(newChunk)); err != nil {
		return ChunkItem{}, err
	}
	touchedDevs := make(map[uint64]uint64, len(stripes))
	for _, s := range stripes {
		touchedDevs[s.DevID] += stripeSize
	}
	for devID, added := range touchedDevs {
		m, ok := t.fs.devices.Member(devID)
		if !ok {
			return ChunkItem{}, fmt.Errorf("btrfs: missing member devid=%d", devID)
		}
		m.DevItem.BytesUsed += added
		if t.fs.allDevItems != nil {
			t.fs.allDevItems[devID] = m.DevItem
		}
		devKey := DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: devID}
		devBuf := make([]byte, DevItemSize)
		PutDevItem(devBuf, m.DevItem)
		if err := chunkTree.Put(devKey, devBuf); err != nil {
			return ChunkItem{}, err
		}
		if devID == t.fs.sb.DevItem.DevID {
			t.fs.sb.DevItem.BytesUsed = m.DevItem.BytesUsed
		}
	}

	// Update DEV_TREE: DEV_EXTENT for each stripe (Length = stripeSize!).
	for _, s := range stripes {
		deKey := DiskKey{ObjectID: s.DevID, Type: DevExtentKey, Offset: s.Offset}
		de := DevExtent{
			ChunkTree:     ChunkTreeObjectID,
			ChunkObjectID: FirstChunkTreeObjectID,
			ChunkOffset:   newLogical,
			Length:        stripeSize,
			ChunkTreeUUID: t.fs.chunkTreeUUID,
		}
		if err := devTree.Put(deKey, MarshalDevExtent(de)); err != nil {
			return ChunkItem{}, err
		}
	}

	return newChunk, nil
}

// zonedAllocateNewChunkWithProfile allocates a 1:1 zone-aligned chunk on Zoned Btrfs devices.
// Every stripe occupies one exact Empty (or Conventional) non-reserved zone of length zoneSize;
// DUP allocates two distinct physical zones on the same device.
func (t *tx) zonedAllocateNewChunkWithProfile(kind, profile uint64) (ChunkItem, error) {
	// Prevent CowNode re-entrancy on DEV_TREE/CHUNK_TREE when METADATA/SYSTEM is near full.
	headroom := 8 * uint64(t.fs.sb.NodeSize)
	if (kind&BlockGroupMetadata) == 0 && !t.alloc.hasZonedHeadroom(BlockGroupMetadata, headroom) {
		if err := t.allocateNewChunk(BlockGroupMetadata); err != nil {
			return ChunkItem{}, err
		}
	}
	if kind != BlockGroupSystem && !t.alloc.hasZonedHeadroom(BlockGroupSystem, headroom) {
		if err := t.allocateNewChunk(BlockGroupSystem); err != nil {
			return ChunkItem{}, err
		}
	}

	chunkType := kind | profile
	if !ZonedProfileSupported(chunkType, t.fs.hasRaidStripe) {
		return ChunkItem{}, fmt.Errorf("%w: zoned mode does not support chunk profile %s (data non-SINGLE requires RAID_STRIPE_TREE)",
			ErrUnsupported, BlockGroupFlagsString(chunkType))
	}
	devTree, err := t.tree(DevTreeObjectID)
	if err != nil {
		return ChunkItem{}, err
	}
	chunkTree, err := t.tree(ChunkTreeObjectID)
	if err != nil {
		return ChunkItem{}, err
	}

	zoneSize := t.fs.zoneSize
	type zonedDevCand struct {
		member    *DeviceMember
		freeZones []blockdev.ZoneInfo
	}

	members := t.fs.devices.Members()
	candidates := make([]*zonedDevCand, 0, len(members))
	for _, m := range members {
		zd, ok := blockdev.AsZoned(m.Dev)
		if !ok {
			return ChunkItem{}, fmt.Errorf("btrfs zoned: member devid=%d is not a ZonedDevice", m.DevItem.DevID)
		}
		usedStarts := make(map[uint64]bool)
		minKey := DiskKey{ObjectID: m.DevItem.DevID, Type: DevExtentKey, Offset: 0}
		maxKey := DiskKey{ObjectID: m.DevItem.DevID, Type: DevExtentKey, Offset: math.MaxUint64}
		if err := devTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
			de, err := ParseDevExtent(item.Data)
			if err != nil {
				return err
			}
			for off := item.Key.Offset; off < item.Key.Offset+de.Length; off += zoneSize {
				usedStarts[(off/zoneSize)*zoneSize] = true
			}
			return nil
		}); err != nil {
			return ChunkItem{}, err
		}

		zinfo := zd.ZonedInfo()
		allZones, err := zd.ReportZones(0, zinfo.NumZones)
		if err != nil {
			return ChunkItem{}, fmt.Errorf("btrfs zoned: report zones on devid=%d: %w", m.DevItem.DevID, err)
		}
		var free []blockdev.ZoneInfo
		for _, z := range allZones {
			if z.Length != zoneSize || z.Start%zoneSize != 0 {
				continue
			}
			if IsReservedZonedZone(z.Start, zoneSize) || usedStarts[z.Start] {
				continue
			}
			if z.Condition == blockdev.ZoneCondReadOnly || z.Condition == blockdev.ZoneCondOffline {
				continue
			}
			if z.Type.IsSequential() {
				if z.Condition != blockdev.ZoneCondEmpty || z.WritePointer != z.Start {
					continue
				}
			}
			free = append(free, z)
		}
		candidates = append(candidates, &zonedDevCand{member: m, freeZones: free})
	}

	sort.Slice(candidates, func(i, j int) bool {
		if len(candidates[i].freeZones) != len(candidates[j].freeZones) {
			return len(candidates[i].freeZones) > len(candidates[j].freeZones)
		}
		return candidates[i].member.DevItem.DevID < candidates[j].member.DevItem.DevID
	})

	var stripes []Stripe
	stripeSize := zoneSize
	var logicalLen uint64
	var subStripes uint16 = 1

	switch profile {
	case 0: // SINGLE
		if len(candidates) < 1 || len(candidates[0].freeZones) < 1 {
			return ChunkItem{}, fmt.Errorf("%w: no empty zone available for zoned SINGLE chunk", ErrNoSpace)
		}
		c := candidates[0]
		logicalLen = zoneSize
		stripes = []Stripe{{
			DevID:   c.member.DevItem.DevID,
			Offset:  c.freeZones[0].Start,
			DevUUID: c.member.DevItem.UUID,
		}}

	case BlockGroupDUP:
		var chosen *zonedDevCand
		for _, c := range candidates {
			if len(c.freeZones) >= 2 {
				chosen = c
				break
			}
		}
		if chosen == nil {
			return ChunkItem{}, fmt.Errorf("%w: need 2 empty zones on one device for zoned DUP chunk", ErrNoSpace)
		}
		logicalLen = zoneSize
		stripes = []Stripe{
			{DevID: chosen.member.DevItem.DevID, Offset: chosen.freeZones[0].Start, DevUUID: chosen.member.DevItem.UUID},
			{DevID: chosen.member.DevItem.DevID, Offset: chosen.freeZones[1].Start, DevUUID: chosen.member.DevItem.UUID},
		}

	case BlockGroupRAID0:
		var usable []*zonedDevCand
		for _, c := range candidates {
			if len(c.freeZones) >= 1 {
				usable = append(usable, c)
			}
		}
		if len(usable) < 2 {
			return ChunkItem{}, fmt.Errorf("%w: zoned RAID0 requires at least 2 devices with empty zones", ErrNoSpace)
		}
		logicalLen = zoneSize * uint64(len(usable))
		for _, c := range usable {
			stripes = append(stripes, Stripe{DevID: c.member.DevItem.DevID, Offset: c.freeZones[0].Start, DevUUID: c.member.DevItem.UUID})
		}

	case BlockGroupRAID1, BlockGroupRAID1C3, BlockGroupRAID1C4:
		need := 2
		if profile == BlockGroupRAID1C3 {
			need = 3
		} else if profile == BlockGroupRAID1C4 {
			need = 4
		}
		var usable []*zonedDevCand
		for _, c := range candidates {
			if len(c.freeZones) >= 1 {
				usable = append(usable, c)
			}
		}
		if len(usable) < need {
			return ChunkItem{}, fmt.Errorf("%w: zoned %s requires %d devices with empty zones (have %d)",
				ErrNoSpace, BlockGroupFlagsString(profile), need, len(usable))
		}
		logicalLen = zoneSize
		for _, c := range usable[:need] {
			stripes = append(stripes, Stripe{DevID: c.member.DevItem.DevID, Offset: c.freeZones[0].Start, DevUUID: c.member.DevItem.UUID})
		}
		if profile == BlockGroupRAID1C3 || profile == BlockGroupRAID1C4 {
			t.usedRAID1C34 = true
		}

	case BlockGroupRAID10:
		var usable []*zonedDevCand
		for _, c := range candidates {
			if len(c.freeZones) >= 1 {
				usable = append(usable, c)
			}
		}
		if len(usable) < 4 {
			return ChunkItem{}, fmt.Errorf("%w: zoned RAID10 requires at least 4 devices with empty zones", ErrNoSpace)
		}
		if len(usable)%2 != 0 {
			usable = usable[:len(usable)-1]
		}
		subStripes = 2
		logicalLen = zoneSize * uint64(len(usable)/2)
		for _, c := range usable {
			stripes = append(stripes, Stripe{DevID: c.member.DevItem.DevID, Offset: c.freeZones[0].Start, DevUUID: c.member.DevItem.UUID})
		}

	default:
		return ChunkItem{}, fmt.Errorf("%w: unsupported zoned profile %s", ErrUnsupportedProfile, BlockGroupFlagsString(profile))
	}

	// Next logical address strictly aligned to zoneSize (never below 2*zoneSize or prior high-water mark).
	newLogical := max(2*zoneSize, t.fs.highWaterLogical)
	for _, c := range t.fs.chunks.Chunks() {
		if end := c.Logical + c.Length; end > newLogical {
			newLogical = alignUp(end, zoneSize)
		}
	}
	newLogical = alignUp(newLogical, zoneSize)
	t.fs.highWaterLogical = newLogical + logicalLen

	newChunk := ChunkItem{
		Logical:    newLogical,
		Length:     logicalLen,
		Owner:      ExtentTreeObjectID,
		StripeLen:  65536,
		Type:       chunkType,
		IOAlign:    65536,
		IOWidth:    65536,
		SectorSize: t.fs.sb.SectorSize,
		NumStripes: uint16(len(stripes)),
		SubStripes: subStripes,
		Stripes:    stripes,
	}

	t.fs.chunks.Add(newChunk)
	t.newChunks = append(t.newChunks, newChunk)
	t.chunkTreeDirty = true
	if kind == BlockGroupSystem {
		t.sysChunkDirty = true
	}
	t.alloc.addBG(BlockGroupItem{
		Start:         newLogical,
		Length:        logicalLen,
		Used:          0,
		ChunkObjectID: FirstChunkTreeObjectID,
		Flags:         chunkType,
	})

	chunkKey := DiskKey{ObjectID: FirstChunkTreeObjectID, Type: ChunkItemKey, Offset: newLogical}
	if err := chunkTree.Put(chunkKey, MarshalChunkItem(newChunk)); err != nil {
		return ChunkItem{}, err
	}
	touchedDevs := make(map[uint64]uint64, len(stripes))
	for _, s := range stripes {
		touchedDevs[s.DevID] += stripeSize
	}
	for devID, added := range touchedDevs {
		m, ok := t.fs.devices.Member(devID)
		if !ok {
			return ChunkItem{}, fmt.Errorf("btrfs zoned: missing member devid=%d", devID)
		}
		m.DevItem.BytesUsed += added
		devBuf := make([]byte, DevItemSize)
		PutDevItem(devBuf, m.DevItem)
		if err := chunkTree.Put(DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: devID}, devBuf); err != nil {
			return ChunkItem{}, err
		}
		if devID == t.fs.sb.DevItem.DevID {
			t.fs.sb.DevItem.BytesUsed = m.DevItem.BytesUsed
		}
	}
	for _, s := range stripes {
		de := DevExtent{
			ChunkTree:     ChunkTreeObjectID,
			ChunkObjectID: FirstChunkTreeObjectID,
			ChunkOffset:   newLogical,
			Length:        stripeSize,
			ChunkTreeUUID: t.fs.chunkTreeUUID,
		}
		if err := devTree.Put(DiskKey{ObjectID: s.DevID, Type: DevExtentKey, Offset: s.Offset}, MarshalDevExtent(de)); err != nil {
			return ChunkItem{}, err
		}
	}
	return newChunk, nil
}

var coalesce1MPool = sync.Pool{
	New: func() any {
		b := make([]byte, 1024*1024)
		return &b
	},
}

var coalesce8MPool = sync.Pool{
	New: func() any {
		b := make([]byte, 8*1024*1024)
		return &b
	},
}

func (t *tx) writeDataLogicalWithMetrics(logical uint64, data []byte) error {
	t0 := time.Now()
	err := t.fs.writeLogicalZonedAware(logical, data)
	if t.fs.metrics != nil {
		t.fs.metrics.DataWriteNs.Add(time.Since(t0).Nanoseconds())
		t.fs.metrics.DataWriteCalls.Add(1)
		t.fs.metrics.DataWriteBytes.Add(int64(len(data)))
	}
	return err
}

func (t *tx) flushPendingDataIO() error {
	if len(t.pendingDataIO) == 0 {
		return nil
	}
	if len(t.pendingDataIO) > 1 {
		sort.SliceStable(t.pendingDataIO, func(i, j int) bool {
			return t.pendingDataIO[i].logical < t.pendingDataIO[j].logical
		})
	}
	const maxCoalescedData = 8 * 1024 * 1024
	var raid56Items []Raid56WriteItem
	var raid56Bytes int64
	i := 0
	for i < len(t.pendingDataIO) {
		runStart := t.pendingDataIO[i].logical
		runLen := uint64(len(t.pendingDataIO[i].data))
		runChunk, err := t.fs.chunks.FindChunk(runStart, runLen)
		if err != nil {
			return err
		}
		if IsRaid56Profile(runChunk.Type) {
			raid56Items = append(raid56Items, Raid56WriteItem{Logical: runStart, Data: t.pendingDataIO[i].data})
			raid56Bytes += int64(runLen)
			i++
			continue
		}
		runChunkEnd := runChunk.Logical + runChunk.Length
		j := i + 1
		for j < len(t.pendingDataIO) {
			next := t.pendingDataIO[j]
			nextLen := uint64(len(next.data))
			if next.logical != runStart+runLen || runStart+runLen+nextLen > runChunkEnd || runLen+nextLen > maxCoalescedData {
				break
			}
			runLen += nextLen
			j++
		}
		if j-i == 1 {
			if err := t.writeDataLogicalWithMetrics(runStart, t.pendingDataIO[i].data); err != nil {
				return err
			}
		} else {
			bufPtr := coalesce8MPool.Get().(*[]byte)
			buf := (*bufPtr)[:runLen]
			dst := 0
			for k := i; k < j; k++ {
				dst += copy(buf[dst:], t.pendingDataIO[k].data)
			}
			err := t.writeDataLogicalWithMetrics(runStart, buf)
			coalesce8MPool.Put(bufPtr)
			if err != nil {
				return err
			}
		}
		i = j
	}
	if len(raid56Items) > 0 {
		t0 := time.Now()
		err := WriteRaid56Batch(t.fs.devices, t.fs.chunks, raid56Items, Raid56WriteOpts{Metrics: t.fs.metrics})
		if t.fs.metrics != nil {
			t.fs.metrics.DataWriteNs.Add(time.Since(t0).Nanoseconds())
			t.fs.metrics.DataWriteCalls.Add(int64(len(raid56Items)))
			t.fs.metrics.DataWriteBytes.Add(raid56Bytes)
		}
		if err != nil {
			return err
		}
	}
	t.pendingDataIO = nil
	t.releasePooledCompBufs()
	return nil
}

func (t *tx) releasePooledCompBufs() {
	if len(t.pooledCompBufs) == 0 {
		return
	}
	for i, p := range t.pooledCompBufs {
		putCompressBuf(p)
		t.pooledCompBufs[i] = nil
	}
	t.pooledCompBufs = nil
}

func (t *tx) buildConvergenceFailureMessage(maxIters int, iterTrace []string) string {
	start := len(iterTrace) - 12
	if start < 0 {
		start = 0
	}
	tail := strings.Join(iterTrace[start:], " | ")
	dirtyBGs := 0
	for _, bg := range t.alloc.groups {
		if bg.dirty {
			dirtyBGs++
		}
	}
	return fmt.Sprintf("btrfs: transaction commit failed to converge after %d iterations (gen=%d, pendingRefs=%d, csumRem=%d, rstRem=%d, dirtyBgs=%d/%d, dirtyNodes=%d; lastIters: %s)",
		maxIters, t.gen, len(t.delayedRefs), len(t.csumRemoves), len(t.rstRemoves), dirtyBGs, len(t.alloc.groups), len(t.dirtyNodes), tail)
}

type dirtyNodePair struct {
	bytenr uint64
	node   *TreeNode
}

type memberDevSnapshot struct {
	member  *DeviceMember
	devItem DevItem
}

type preCommitFSState struct {
	sb             *Superblock
	extentRoot     RootItem
	devRoot        RootItem
	csumRoot       RootItem
	quotaRoot      RootItem
	uuidRoot       RootItem
	freeSpaceRoot  RootItem
	blockGroupRoot RootItem
	raidStripeRoot RootItem
	subvols        map[uint64]RootItem
	quotaStatus    QgroupStatus
	qgroupInfos    map[uint64]QgroupInfo
	qgroupLimits   map[uint64]QgroupLimit
}

type preparedCommitPlan struct {
	commitT0         time.Time
	convergeNs       int64
	totalDelayedRefs int64
	sortedNodes      []dirtyNodePair
	rawNodes         [][]byte
	newSB            Superblock
	memberSnaps      []memberDevSnapshot
	treeWriteNs      int64
	preSbSyncNs      int64
	sbWriteNs        int64
	postSbSyncNs     int64
	preSbSynced      bool // true once mandatory pre_sb_sync completed (guarantees all superblocks < gen are durable)
	postSbSynced     bool // true once post_sb_sync completed (guarantees superblocks <= gen are durable)
}

func (fs *FS) capturePreCommitStateLocked() *preCommitFSState {
	sbCopy := *fs.sb
	svCopy := make(map[uint64]RootItem, len(fs.subvols))
	for k, v := range fs.subvols {
		svCopy[k] = v
	}
	qiCopy := make(map[uint64]QgroupInfo, len(fs.qgroupInfos))
	for k, v := range fs.qgroupInfos {
		qiCopy[k] = v
	}
	qlCopy := make(map[uint64]QgroupLimit, len(fs.qgroupLimits))
	for k, v := range fs.qgroupLimits {
		qlCopy[k] = v
	}
	return &preCommitFSState{
		sb:             &sbCopy,
		extentRoot:     fs.extentRoot,
		devRoot:        fs.devRoot,
		csumRoot:       fs.csumRoot,
		quotaRoot:      fs.quotaRoot,
		uuidRoot:       fs.uuidRoot,
		freeSpaceRoot:  fs.freeSpaceRoot,
		blockGroupRoot: fs.blockGroupRoot,
		raidStripeRoot: fs.raidStripeRoot,
		subvols:        svCopy,
		quotaStatus:    fs.quotaStatus,
		qgroupInfos:    qiCopy,
		qgroupLimits:   qlCopy,
	}
}

func (fs *FS) restorePreCommitStateLocked(st *preCommitFSState) {
	if st == nil {
		return
	}
	fs.sb = st.sb
	fs.extentRoot = st.extentRoot
	fs.devRoot = st.devRoot
	fs.csumRoot = st.csumRoot
	fs.quotaRoot = st.quotaRoot
	fs.uuidRoot = st.uuidRoot
	fs.freeSpaceRoot = st.freeSpaceRoot
	fs.blockGroupRoot = st.blockGroupRoot
	fs.raidStripeRoot = st.raidStripeRoot
	fs.subvols = st.subvols
	fs.quotaStatus = st.quotaStatus
	fs.qgroupInfos = st.qgroupInfos
	fs.qgroupLimits = st.qgroupLimits
}

// commit executes the complete COW commit pipeline synchronously while caller holds fs.mu.Lock()
// with post-superblock sync enabled.
func (t *tx) commit() error {
	return t.commitWithSync(true)
}

func (t *tx) commitWithSync(syncToDisk bool) error {
	plan, err := t.commitPhase1PrepareInMemory()
	if err != nil || plan == nil {
		return err
	}
	if err := t.commitPhase2PersistToDisk(plan, syncToDisk); err != nil {
		return err
	}
	t.publishProvisionalStateLocked(plan)
	t.commitPhase3FinalizeInMemory(plan, true, syncToDisk)
	return nil
}

// commitPhase1PrepareInMemory runs pure in-memory B-tree convergence, root verification,
// parallel tree node marshaling, and superblock/member snapshotting under fs.mu.Lock()
// with ZERO disk I/O so fs.mu can be released before data/tree writes and disk barriers.
func (t *tx) commitPhase1PrepareInMemory() (*preparedCommitPlan, error) {
	// Skip no-op transactions so an empty activeTx never bumps sb.Generation without COWing ROOT_TREE.
	anyDirtyTree := false
	for _, ct := range t.trees {
		if ct.dirty {
			anyDirtyTree = true
			break
		}
	}
	if !anyDirtyTree && len(t.pendingDataIO) == 0 && len(t.delayedRefs) == 0 && len(t.csumWrites) == 0 &&
		len(t.csumRemoves) == 0 && len(t.rstInserts) == 0 && len(t.rstRemoves) == 0 &&
		!t.clearLogRoot && !t.forceCommit && !t.usedVerity && !t.usedSimpleQuota && !t.chunkTreeDirty {
		return nil, nil
	}

	commitT0 := time.Now()

	// 1. Apply pending CSUM_TREE & RAID_STRIPE_TREE additions (in-memory B-tree updates).
	if err := t.flushCsumWrites(); err != nil {
		return nil, err
	}
	if err := t.flushRaidStripeWrites(); err != nil {
		return nil, err
	}

	// Ensure ROOT_TREE root block is COWed whenever we commit a new superblock generation
	// (e.g. log_root-only or check-repair metadata cleanup where no other tree became dirty),
	// keeping sb.Root's header.generation strictly equal to sb.Generation.
	if t.clearLogRoot || t.forceCommit {
		rt, err := t.tree(RootTreeObjectID)
		if err != nil {
			return nil, err
		}
		rn, err := rt.cowNode(rt.root)
		if err != nil {
			return nil, err
		}
		rt.root = rn.Header.Bytenr
	}

	// 3. Phased convergence loop:
	//    Phase A: EXTENT_TREE (delayedRefs) + CSUM/RST removals + non-skinny first-key fixes + Quota
	//    Phase B: BLOCK_GROUP_TREE / EXTENT_TREE BG items + incremental-diff FREE_SPACE_TREE sync
	//    Phase C: ROOT_TREE updates (only once Phase A & B are quiesced)
	//    Hysteresis: after iter >= 4, suppress opportunistic non-empty leaf merges (tryMergeSiblings).
	convergeT0 := time.Now()
	const maxIters = 64
	isSkinny := (t.fs.sb.IncompatFlags & IncompatSkinnyMetadata) != 0
	hasFST := (t.fs.sb.CompatROFlags&CompatROFreeSpaceTree != 0) &&
		(t.fs.sb.CompatROFlags&CompatROFreeSpaceTreeValid != 0) && t.fs.hasFreeSpace
	hasBGT := (t.fs.sb.CompatROFlags&CompatROBlockGroupTree != 0) && t.fs.hasBlockGroup

	type rootSnap struct {
		bytenr    uint64
		level     uint8
		bytesUsed uint64
	}
	writtenRoots := make(map[uint64]rootSnap)
	writtenBGUsed := make(map[uint64]uint64)
	writtenNonSkinnyFirstKey := make(map[uint64]DiskKey)
	writtenFST := make(map[uint64]string)
	appliedQuotaDeltas := make(map[uint64]int64)
	iterTrace := make([]string, 0, 16)
	var totalDelayedRefs int64

	prevSuppress := t.suppressNonEmptyLeafMerge
	defer func() { t.suppressNonEmptyLeafMerge = prevSuppress }()

	for iter := 0; iter < maxIters; iter++ {
		if iter >= 4 {
			t.suppressNonEmptyLeafMerge = true
		}

		changed := false
		iterRefs := 0
		iterCsumRems := 0
		iterRstRems := 0
		iterQuota := 0
		iterBgtUpd := 0
		iterFstUpd := 0
		iterFstPuts := 0
		iterFstDels := 0
		iterRootUpd := 0

		// Phase A: drain delayedRefs, csumRemoves, rstRemoves, non-skinny first keys, and Quota first
		// so BG Used and free intervals settle before touching BGT/FST/ROOT_TREE.
		if len(t.delayedRefs) > 0 {
			refs := t.delayedRefs
			t.delayedRefs = nil
			iterRefs = len(refs)
			totalDelayedRefs += int64(len(refs))
			if err := t.applyDelayedRefs(refs, isSkinny, writtenNonSkinnyFirstKey); err != nil {
				return nil, err
			}
			changed = true
		}

		if len(t.csumRemoves) > 0 {
			rems := t.csumRemoves
			t.csumRemoves = nil
			iterCsumRems = len(rems)
			if err := t.applyCsumRemoves(rems); err != nil {
				return nil, err
			}
			changed = true
		}
		if len(t.rstRemoves) > 0 {
			rems := t.rstRemoves
			t.rstRemoves = nil
			iterRstRems = len(rems)
			if err := t.applyRaidStripeRemoves(rems); err != nil {
				return nil, err
			}
			changed = true
		}

		if !isSkinny {
			extTree, err := t.tree(ExtentTreeObjectID)
			if err != nil {
				return nil, err
			}
			nodeSize := uint64(t.fs.sb.NodeSize)
			dirtyKeys := make([]uint64, 0, len(t.dirtyNodes))
			for bytenr := range t.dirtyNodes {
				dirtyKeys = append(dirtyKeys, bytenr)
			}
			for _, bytenr := range dirtyKeys {
				node, ok := t.dirtyNodes[bytenr]
				if !ok {
					continue
				}
				fk := firstKeyOf(node)
				if prev, ok := writtenNonSkinnyFirstKey[bytenr]; ok && prev != fk {
					key := DiskKey{ObjectID: bytenr, Type: ExtentItemKey, Offset: nodeSize}
					if item, found, err := extTree.Get(key); err != nil {
						return nil, err
					} else if found {
						ei, err := ParseExtentItem(key, item.Data, nodeSize)
						if err != nil {
							return nil, err
						}
						ei.FirstKey = fk
						k2, raw := MarshalExtentItem(ei)
						if err := extTree.Put(k2, raw); err != nil {
							return nil, err
						}
						writtenNonSkinnyFirstKey[bytenr] = fk
						changed = true
					}
				}
			}
		}

		if t.fs.simpleQuotaEnabled && t.fs.hasQuotaTree {
			qChanged, err := t.syncQuotaTreeTx(appliedQuotaDeltas)
			if err != nil {
				return nil, err
			}
			if qChanged {
				iterQuota++
				changed = true
			}
		}

		// If Phase A generated new delayed refs/removals, drain them BEFORE mutating BGT/FST/ROOT_TREE.
		if len(t.delayedRefs) > 0 || len(t.csumRemoves) > 0 || len(t.rstRemoves) > 0 {
			iterTrace = append(iterTrace, fmt.Sprintf("i%d[A]:refs=%d->+%d,csumR=%d,rstR=%d,q=%d,dirty=%d,bgs=%d",
				iter, iterRefs, len(t.delayedRefs), iterCsumRems, iterRstRems, iterQuota, len(t.dirtyNodes), len(t.alloc.groups)))
			if iter == maxIters-1 {
				return nil, errors.New(t.buildConvergenceFailureMessage(maxIters, iterTrace))
			}
			continue
		}

		// Phase B: sync BLOCK_GROUP_ITEMs and incremental-diff FREE_SPACE_TREE once extent refs are settled.
		bgTreeID := ExtentTreeObjectID
		if hasBGT {
			bgTreeID = BlockGroupTreeObjectID
		}
		groupsSnap := append([]*bgState(nil), t.alloc.groups...)
		for _, bg := range groupsSnap {
			if !bg.dirty {
				continue
			}
			prevUsed, seen := writtenBGUsed[bg.item.Start]
			if seen && prevUsed == bg.item.Used {
				continue
			}
			bgTree, err := t.tree(bgTreeID)
			if err != nil {
				return nil, err
			}
			bgKey := DiskKey{ObjectID: bg.item.Start, Type: BlockGroupItemKey, Offset: bg.item.Length}
			if err := bgTree.Put(bgKey, MarshalBlockGroupItem(bg.item)); err != nil {
				return nil, err
			}
			writtenBGUsed[bg.item.Start] = bg.item.Used
			iterBgtUpd++
			changed = true
		}

		if hasFST {
			groupsSnap = append([]*bgState(nil), t.alloc.groups...)
			for _, bg := range groupsSnap {
				if !bg.dirty {
					continue
				}
				freeIvs := freeSpaceIntervals(bg)
				fp := intervalsFingerprint(freeIvs)
				if prev, ok := writtenFST[bg.item.Start]; ok && prev == fp {
					continue
				}
				puts, dels, err := t.syncFreeSpaceTreeForBG(bg, freeIvs)
				if err != nil {
					return nil, err
				}
				writtenFST[bg.item.Start] = fp
				iterFstUpd++
				iterFstPuts += puts
				iterFstDels += dels
				changed = true
			}
		}

		// If Phase B generated new delayed refs (e.g., BGT/FST COW or split), drain them before updating ROOT_TREE.
		if len(t.delayedRefs) > 0 || len(t.csumRemoves) > 0 || len(t.rstRemoves) > 0 {
			iterTrace = append(iterTrace, fmt.Sprintf("i%d[B]:refs=%d,bgt=%d,fst=%d(+%d/-%d)->+%d,dirty=%d,bgs=%d",
				iter, iterRefs, iterBgtUpd, iterFstUpd, iterFstPuts, iterFstDels, len(t.delayedRefs), len(t.dirtyNodes), len(t.alloc.groups)))
			if iter == maxIters-1 {
				return nil, errors.New(t.buildConvergenceFailureMessage(maxIters, iterTrace))
			}
			continue
		}

		// Phase C: update ROOT_TREE items once all child trees and space trees are quiescent.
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
				return nil, err
			}
			writtenRoots[owner] = snap
			iterRootUpd++
			changed = true
		}

		// When evacuating a metadata block group during balance, ensure all system trees have zero remaining nodes in that range.
		if t.evacuateMetaRange != nil && !changed && len(t.delayedRefs) == 0 && len(t.csumRemoves) == 0 && len(t.rstRemoves) == 0 {
			sysTrees := []uint64{ExtentTreeObjectID}
			if hasBGT {
				sysTrees = append(sysTrees, BlockGroupTreeObjectID)
			}
			if hasFST {
				sysTrees = append(sysTrees, FreeSpaceTreeObjectID)
			}
			sysTrees = append(sysTrees, RootTreeObjectID)
			for _, owner := range sysTrees {
				ct, err := t.tree(owner)
				if err != nil {
					return nil, err
				}
				moved, err := ct.relocateNodesInRange(t.evacuateMetaRange.start, t.evacuateMetaRange.end)
				if err != nil {
					return nil, err
				}
				if moved {
					changed = true
				}
			}
		}

		// When evacuating a SYSTEM block group, ensure CHUNK_TREE has zero remaining nodes in that range.
		if t.evacuateSysRange != nil && !changed && len(t.delayedRefs) == 0 && len(t.csumRemoves) == 0 && len(t.rstRemoves) == 0 {
			ct, err := t.tree(ChunkTreeObjectID)
			if err != nil {
				return nil, err
			}
			moved, err := ct.relocateNodesInRange(t.evacuateSysRange.start, t.evacuateSysRange.end)
			if err != nil {
				return nil, err
			}
			if moved {
				changed = true
			}
		}

		iterTrace = append(iterTrace, fmt.Sprintf("i%d[C]:refs=%d,bgt=%d,fst=%d(+%d/-%d),roots=%d->+%d,dirty=%d,bgs=%d",
			iter, iterRefs, iterBgtUpd, iterFstUpd, iterFstPuts, iterFstDels, iterRootUpd, len(t.delayedRefs), len(t.dirtyNodes), len(t.alloc.groups)))

		if !changed && len(t.delayedRefs) == 0 && len(t.csumRemoves) == 0 && len(t.rstRemoves) == 0 {
			t.lastCommitIters = iter + 1
			break
		}
		if iter == maxIters-1 {
			return nil, errors.New(t.buildConvergenceFailureMessage(maxIters, iterTrace))
		}
	}

	convergeNs := time.Since(convergeT0).Nanoseconds()
	if t.fs.metrics != nil {
		t.fs.metrics.BtreeConvergeNs.Add(convergeNs)
		t.fs.metrics.BtreeDelayedRefsTotal.Add(totalDelayedRefs)
		t.fs.metrics.BtreeDirtyNodesTotal.Add(int64(len(t.dirtyNodes)))
	}
	if t.fs.opts.EventLog != nil {
		t.fs.opts.EventLog.LogConvergenceHighItersIfExceeded(
			t.lastCommitIters,
			len(t.dirtyNodes),
			totalDelayedRefs,
			len(t.alloc.groups),
			iterTrace,
		)
	}

	// 3h. Hard pre-commit squota enforcement across every subvolume with net positive allocation
	// (covering both data and metadata allocations before any blocks or superblocks hit disk).
	if t.fs.simpleQuotaEnabled && len(t.quotaDeltas) > 0 {
		for svID, delta := range t.quotaDeltas {
			if delta <= 0 {
				continue
			}
			lim, ok := t.fs.qgroupLimits[svID]
			if !ok || (lim.Flags&(QgroupLimitMaxRfer|QgroupLimitMaxExcl)) == 0 {
				continue
			}
			info := t.fs.qgroupInfos[svID]
			newRfer := applySignedDelta(info.Referenced, delta)
			newExcl := applySignedDelta(info.Exclusive, delta)
			if lim.Flags&QgroupLimitMaxRfer != 0 && newRfer > lim.MaxReferenced {
				return nil, fmt.Errorf("%w: pre-commit qgroup 0/%d max_referenced limit exceeded (%d > %d)",
					ErrNoSpace, svID, newRfer, lim.MaxReferenced)
			}
			if lim.Flags&QgroupLimitMaxExcl != 0 && newExcl > lim.MaxExclusive {
				return nil, fmt.Errorf("%w: pre-commit qgroup 0/%d max_exclusive limit exceeded (%d > %d)",
					ErrNoSpace, svID, newExcl, lim.MaxExclusive)
			}
		}
	}

	// 3i. Verify every dirty tree's actual root node header matches published generation & level.
	for owner, ct := range t.trees {
		if !ct.dirty {
			continue
		}
		rn, rerr := t.readNodeAny(ct.root)
		if rerr != nil {
			return nil, fmt.Errorf("btrfs: verify dirty root for owner %d at 0x%x: %w", owner, ct.root, rerr)
		}
		if rn.Header.Generation != t.gen || rn.Header.Level != ct.level {
			return nil, fmt.Errorf("btrfs: root generation/level mismatch for owner %d: block has gen=%d level=%d, expected gen=%d level=%d",
				owner, rn.Header.Generation, rn.Header.Level, t.gen, ct.level)
		}
	}

	// 4a. Sort and parallel-marshal all dirty tree blocks in memory (zero disk I/O).
	var sortedNodes []dirtyNodePair
	var rawNodes [][]byte
	nodeSize := int(t.fs.sb.NodeSize)
	csumType := t.fs.sb.CsumType
	if len(t.dirtyNodes) > 0 {
		sortedNodes = make([]dirtyNodePair, 0, len(t.dirtyNodes))
		for bytenr, node := range t.dirtyNodes {
			sortedNodes = append(sortedNodes, dirtyNodePair{bytenr: bytenr, node: node})
		}
		if len(sortedNodes) > 1 {
			sort.Slice(sortedNodes, func(i, j int) bool { return sortedNodes[i].bytenr < sortedNodes[j].bytenr })
		}

		rawNodes = make([][]byte, len(sortedNodes))
		workers := runtime.GOMAXPROCS(0)
		if workers > 8 {
			workers = 8
		}
		if len(sortedNodes) >= 8 && workers > 1 {
			var wg sync.WaitGroup
			var cursor atomic.Int64
			var firstErr error
			var errOnce sync.Once
			if workers > len(sortedNodes) {
				workers = len(sortedNodes)
			}
			wg.Add(workers)
			for w := 0; w < workers; w++ {
				go func() {
					defer wg.Done()
					for {
						idx := int(cursor.Add(1) - 1)
						if idx >= len(sortedNodes) {
							return
						}
						raw, err := MarshalTreeNode(sortedNodes[idx].node, nodeSize, csumType)
						if err != nil {
							errOnce.Do(func() {
								firstErr = fmt.Errorf("btrfs: marshal tree block 0x%x: %w", sortedNodes[idx].bytenr, err)
							})
							return
						}
						rawNodes[idx] = raw
					}
				}()
			}
			wg.Wait()
			if firstErr != nil {
				return nil, firstErr
			}
		} else {
			for i, p := range sortedNodes {
				raw, err := MarshalTreeNode(p.node, nodeSize, csumType)
				if err != nil {
					return nil, fmt.Errorf("btrfs: marshal tree block 0x%x: %w", p.bytenr, err)
				}
				rawNodes[i] = raw
			}
		}
	}

	// 4b. Prepare immutable superblock & per-member DevItem snapshot for lock-free Phase 3 disk persistence.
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
	if t.sysChunkDirty {
		arr, sz, err := RebuildSysChunkArray(t.fs.chunks.Chunks())
		if err != nil {
			return nil, err
		}
		newSB.SysChunkArray = arr
		newSB.SysChunkArraySize = sz
	}
	if t.usedCompressMask&(1<<CompressZstd) != 0 {
		newSB.IncompatFlags |= IncompatCompressZstd
	}
	if t.usedCompressMask&(1<<CompressLZO) != 0 {
		newSB.IncompatFlags |= IncompatCompressLZO
	}
	if t.usedExtRef {
		newSB.IncompatFlags |= IncompatExtendedIref
	}
	if t.usedRAID1C34 {
		newSB.IncompatFlags |= IncompatRAID1C34
	}
	if t.usedRAID56 {
		newSB.IncompatFlags |= IncompatRAID56
	}
	if t.usedSimpleQuota {
		newSB.IncompatFlags |= IncompatSimpleQuota
	}
	if t.usedVerity {
		newSB.CompatROFlags |= CompatROVerity
	}
	if t.uuidTreeDirty {
		newSB.UUIDTreeGeneration = t.gen
	}
	if t.clearLogRoot {
		newSB.LogRoot = 0
		newSB.LogRootTransID = 0
		newSB.LogRootLevel = 0
	}
	if t.overrideNumDevices != nil {
		newSB.NumDevices = *t.overrideNumDevices
	}
	if t.overrideTotalBytes != nil {
		newSB.TotalBytes = *t.overrideTotalBytes
	}
	if !hasFST {
		newSB.CacheGeneration = 0
	}
	t.updateSuperRoots(&newSB)

	members := t.fs.devices.Members()
	memberSnaps := make([]memberDevSnapshot, len(members))
	matchedSBDev := false
	for i, m := range members {
		memberSnaps[i] = memberDevSnapshot{member: m, devItem: m.DevItem}
		if m.DevItem.DevID == newSB.DevItem.DevID {
			newSB.DevItem = m.DevItem
			matchedSBDev = true
		}
	}
	if !matchedSBDev && len(memberSnaps) > 0 {
		newSB.DevItem = memberSnaps[0].devItem
	}
	newSB.Bytenr = SuperblockOffset0

	return &preparedCommitPlan{
		commitT0:         commitT0,
		convergeNs:       convergeNs,
		totalDelayedRefs: totalDelayedRefs,
		sortedNodes:      sortedNodes,
		rawNodes:         rawNodes,
		newSB:            newSB,
		memberSnaps:      memberSnaps,
	}, nil
}

// publishProvisionalStateLocked publishes the prepared generation's roots, superblock, and quota updates
// to in-memory FS state under fs.mu.Lock() so concurrent metadata operations can proceed at gen+1
// while Phase 3 persists data/tree blocks and barriers to disk outside fs.mu.
func (t *tx) publishProvisionalStateLocked(plan *preparedCommitPlan) {
	sbCopy := plan.newSB
	t.fs.sb = &sbCopy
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
		case QuotaTreeObjectID:
			t.fs.quotaRoot.Bytenr = ct.root
			t.fs.quotaRoot.Level = ct.level
			t.fs.quotaRoot.BytesUsed = ct.bytesUsed
			t.fs.quotaRoot.Generation = t.gen
		case UUIDTreeObjectID:
			t.fs.uuidRoot.Bytenr = ct.root
			t.fs.uuidRoot.Level = ct.level
			t.fs.uuidRoot.BytesUsed = ct.bytesUsed
			t.fs.uuidRoot.Generation = t.gen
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
		case RaidStripeTreeObjectID:
			t.fs.raidStripeRoot.Bytenr = ct.root
			t.fs.raidStripeRoot.Level = ct.level
			t.fs.raidStripeRoot.BytesUsed = ct.bytesUsed
			t.fs.raidStripeRoot.Generation = t.gen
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
	if t.fs.simpleQuotaEnabled && t.fs.hasQuotaTree {
		t.fs.quotaStatus.Generation = t.gen
		for id, delta := range t.quotaDeltas {
			info := t.fs.qgroupInfos[id]
			info.Generation = t.gen
			info.Referenced = applySignedDelta(info.Referenced, delta)
			info.Exclusive = applySignedDelta(info.Exclusive, delta)
			t.fs.qgroupInfos[id] = info
			if _, hasLim := t.fs.qgroupLimits[id]; !hasLim {
				t.fs.qgroupLimits[id] = QgroupLimit{}
			}
		}
	}
}

// commitPhase2PersistToDisk executes ALL disk I/O and barriers (data writes, coalesced tree writes,
// mandatory pre-SB SyncAll, superblock mirror writes, and optional post-SB SyncAll when syncToDisk is true)
// completely OUTSIDE fs.mu.
func (t *tx) commitPhase2PersistToDisk(plan *preparedCommitPlan, syncToDisk bool) error {
	// 1. Write all new file data blocks to disk (coalesced up to 8 MiB per run).
	if err := t.flushPendingDataIO(); err != nil {
		return err
	}

	// 2. Write all dirty tree blocks in sorted coalesced runs (up to 1 MiB);
	//    RAID5/6 tree blocks are grouped per Full Stripe via WriteRaid56Batch so multiple
	//    16 KiB nodes in the same 64 KiB stripe coalesce into a single parity update.
	treeWriteT0 := time.Now()
	nodeSize := int(plan.newSB.NodeSize)
	if len(plan.sortedNodes) > 0 {
		maxNodesPerRun := (1024 * 1024) / nodeSize
		if maxNodesPerRun < 1 {
			maxNodesPerRun = 1
		}
		var raid56TreeItems []Raid56WriteItem
		iNode := 0
		for iNode < len(plan.sortedNodes) {
			runStart := plan.sortedNodes[iNode].bytenr
			runChunk, err := t.fs.chunks.FindChunk(runStart, uint64(nodeSize))
			if err != nil {
				return fmt.Errorf("btrfs: find chunk for tree block 0x%x: %w", runStart, err)
			}
			if IsRaid56Profile(runChunk.Type) {
				raid56TreeItems = append(raid56TreeItems, Raid56WriteItem{Logical: runStart, Data: plan.rawNodes[iNode]})
				iNode++
				continue
			}
			runChunkEnd := runChunk.Logical + runChunk.Length
			runCount := 1
			for iNode+runCount < len(plan.sortedNodes) &&
				runCount < maxNodesPerRun &&
				plan.sortedNodes[iNode+runCount].bytenr == runStart+uint64(runCount)*uint64(nodeSize) &&
				runStart+uint64(runCount+1)*uint64(nodeSize) <= runChunkEnd {
				runCount++
			}
			if runCount == 1 {
				if err := t.fs.writeLogicalZonedAware(runStart, plan.rawNodes[iNode]); err != nil {
					return fmt.Errorf("btrfs: write tree block 0x%x: %w", runStart, err)
				}
			} else {
				runBytes := runCount * nodeSize
				bufPtr := coalesce1MPool.Get().(*[]byte)
				buf := (*bufPtr)[:runBytes]
				for k := 0; k < runCount; k++ {
					copy(buf[k*nodeSize:(k+1)*nodeSize], plan.rawNodes[iNode+k])
				}
				err := t.fs.writeLogicalZonedAware(runStart, buf)
				coalesce1MPool.Put(bufPtr)
				if err != nil {
					return fmt.Errorf("btrfs: write coalesced tree blocks 0x%x (%d blocks): %w", runStart, runCount, err)
				}
			}
			iNode += runCount
		}
		if len(raid56TreeItems) > 0 {
			if err := WriteRaid56Batch(t.fs.devices, t.fs.chunks, raid56TreeItems, Raid56WriteOpts{Metrics: t.fs.metrics}); err != nil {
				return fmt.Errorf("btrfs: write RAID56 tree blocks (%d blocks): %w", len(raid56TreeItems), err)
			}
		}
	}
	plan.treeWriteNs = time.Since(treeWriteT0).Nanoseconds()
	if t.fs.metrics != nil {
		t.fs.metrics.TreeWriteNs.Add(plan.treeWriteNs)
	}

	// 3. Mandatory COW barrier sync across all member devices BEFORE writing superblocks.
	// Also guarantees any previously written unsynced superblocks (< t.gen) are now durable on disk.
	preSbT0 := time.Now()
	if err := t.fs.devices.SyncAll(); err != nil {
		return fmt.Errorf("btrfs: sync data/metadata before superblock write: %w", err)
	}
	plan.preSbSynced = true
	plan.preSbSyncNs = time.Since(preSbT0).Nanoseconds()
	if t.fs.metrics != nil {
		t.fs.metrics.PreSbSyncNs.Add(plan.preSbSyncNs)
		t.fs.metrics.PreSbSyncLatency.RecordNs(plan.preSbSyncNs)
	}

	// 4. Write superblock mirrors on EVERY member device using the immutable DevItem snapshots.
	// When priorityFirstSbDevID != 0 (e.g. device add), persist and sync the new device's superblocks
	// FIRST before updating existing members so a torn crash never leaves existing members declaring
	// NumDevices=N+1 while the new device still lacks a valid superblock.
	sbWriteT0 := time.Now()
	t.sbPublishAmbiguous = true
	writeMemberSuperblocks := func(ms memberDevSnapshot) error {
		devSB := plan.newSB
		devSB.DevItem = ms.devItem
		if t.fs.zoned {
			zd, ok := blockdev.AsZoned(ms.member.Dev)
			if !ok {
				return fmt.Errorf("btrfs zoned: member devid=%d is not a ZonedDevice", ms.devItem.DevID)
			}
			if err := writeZonedSuperblock(ms.member.Dev, zd, devSB, t.fs.metrics, t.fs.opts.EventLog); err != nil {
				return fmt.Errorf("btrfs zoned: write superblock devid=%d: %w", ms.devItem.DevID, err)
			}
			return nil
		}
		devLimit := ms.member.Dev.Size()
		if ms.devItem.TotalBytes > 0 && int64(ms.devItem.TotalBytes) < devLimit {
			devLimit = int64(ms.devItem.TotalBytes)
		}
		for _, sbOff := range SuperblockOffsets {
			if sbOff+SuperblockSize > devLimit {
				continue
			}
			rawSB, err := devSB.Marshal(uint64(sbOff))
			if err != nil {
				return fmt.Errorf("btrfs: marshal superblock devid=%d at 0x%x: %w", ms.devItem.DevID, sbOff, err)
			}
			if _, err := ms.member.Dev.WriteAt(rawSB, sbOff); err != nil {
				return fmt.Errorf("btrfs: write superblock devid=%d at 0x%x: %w", ms.devItem.DevID, sbOff, err)
			}
		}
		return nil
	}
	if t.priorityFirstSbDevID != 0 {
		for _, ms := range plan.memberSnaps {
			if ms.devItem.DevID != t.priorityFirstSbDevID {
				continue
			}
			if err := writeMemberSuperblocks(ms); err != nil {
				return err
			}
			if err := ms.member.Dev.Sync(); err != nil {
				return fmt.Errorf("btrfs: sync priority superblock devid=%d: %w", ms.devItem.DevID, err)
			}
		}
	}
	for _, ms := range plan.memberSnaps {
		if t.priorityFirstSbDevID != 0 && ms.devItem.DevID == t.priorityFirstSbDevID {
			continue
		}
		if err := writeMemberSuperblocks(ms); err != nil {
			return err
		}
	}
	plan.sbWriteNs = time.Since(sbWriteT0).Nanoseconds()
	if t.fs.metrics != nil {
		t.fs.metrics.SbWriteNs.Add(plan.sbWriteNs)
	}
	if t.fs.zoned {
		t.fs.refreshZonedActiveCount()
	}

	// 5. Optional post-superblock barrier sync (always executed on Flush/Unmount/Handoff/SyncMode/post-sb-sync=always;
	// skipped on intermediate commits in on-flush mode while freed blocks stay pinned in pinnedAwaitingSync).
	if syncToDisk {
		postSbT0 := time.Now()
		if err := t.fs.devices.SyncAll(); err != nil {
			return fmt.Errorf("btrfs: sync superblocks: %w", err)
		}
		plan.postSbSynced = true
		plan.postSbSyncNs = time.Since(postSbT0).Nanoseconds()
		if t.fs.metrics != nil {
			t.fs.metrics.PostSbSyncNs.Add(plan.postSbSyncNs)
		}
	}
	t.sbPublishAmbiguous = false
	return nil
}

// commitPhase3FinalizeInMemory completes cache warming, manages crash-safe pinned space & deferred
// discards based on whether post_sb_sync ran, updates per-member superblocks, and records latency.
func (t *tx) commitPhase3FinalizeInMemory(plan *preparedCommitPlan, fullUnpin bool, syncToDisk bool) {
	for _, ms := range plan.memberSnaps {
		cp := plan.newSB
		cp.DevItem = ms.devItem
		cp.Bytenr = SuperblockOffset0
		ms.member.Superblock = &cp
	}
	for _, oldBytenr := range t.freedTreeBlocks {
		t.fs.nodeCache.Delete(oldBytenr)
	}
	for bytenr, node := range t.dirtyNodes {
		t.fs.nodeCache.Put(bytenr, node)
	}
	if t.gen > t.fs.lastWrittenSbGen {
		t.fs.lastWrittenSbGen = t.gen
	}

	if syncToDisk && plan.postSbSynced {
		// Superblock for t.gen (and all earlier gens) is durably synced on disk.
		if t.gen > t.fs.lastSyncedSbGen {
			t.fs.lastSyncedSbGen = t.gen
		}
		if fullUnpin {
			t.alloc.unpinSyncedUpTo(t.gen)
		} else {
			t.alloc.releaseSyncedPinsUpTo(t.gen)
		}
		if t.fs.lastUnsyncedGen <= t.gen {
			t.fs.needsDiskSync.Store(false)
		}
		// Issue any previously deferred discards <= t.gen plus current tx's freed extents.
		t.fs.flushDeferredDiscardsUpToLocked(t.gen)
		if t.fs.discardOnCommit && len(t.freedDataExtents) > 0 {
			t.fs.discardLogicalIntervalsLocked(t.freedDataExtents)
		}
	} else {
		// pre_sb_sync ran (so superblocks < t.gen are durable), while t.gen's superblock is not yet post-synced!
		// Keep t.gen's freed blocks in pinnedAwaitingSync and defer t.gen's discards until a later SyncAll().
		if t.fs.metrics != nil {
			t.fs.metrics.PostSbSyncSkipped.Add(1)
		}
		if fullUnpin {
			t.alloc.promotePinnedToInFlight(t.gen)
		}
		t.alloc.deferInFlightPinnedToAwaitingSync(t.gen)
		if t.gen > 0 {
			if t.gen-1 > t.fs.lastSyncedSbGen {
				t.fs.lastSyncedSbGen = t.gen - 1
			}
			// Earlier gens < t.gen were made durable by t.gen's pre_sb_sync; flush their deferred discards & saved pins.
			t.fs.flushDeferredDiscardsUpToLocked(t.gen - 1)
			if len(t.fs.savedPinnedAwaiting) > 0 {
				kept := t.fs.savedPinnedAwaiting[:0]
				for _, e := range t.fs.savedPinnedAwaiting {
					if e.freeGen >= t.gen {
						kept = append(kept, e)
					}
				}
				if len(kept) == 0 {
					t.fs.savedPinnedAwaiting = nil
				} else {
					t.fs.savedPinnedAwaiting = kept
				}
			}
		}
		if t.fs.discardOnCommit && len(t.freedDataExtents) > 0 {
			copied := append([]interval(nil), t.freedDataExtents...)
			t.fs.deferredDiscards = append(t.fs.deferredDiscards, deferredDiscardBatch{
				freeGen:   t.gen,
				intervals: copied,
			})
		}
		t.fs.lastUnsyncedGen = t.gen
		t.fs.needsDiskSync.Store(true)
	}

	totalCommitNs := time.Since(plan.commitT0).Nanoseconds()
	if t.fs.metrics != nil {
		t.fs.metrics.CommitTotalLatency.RecordNs(totalCommitNs)
	}
	t.lastCommitStats = commitTimingStats{
		iterations:   t.lastCommitIters,
		dirtyNodes:   len(t.dirtyNodes),
		delayedRefs:  plan.totalDelayedRefs,
		totalNs:      totalCommitNs,
		convergeNs:   plan.convergeNs,
		treeWriteNs:  plan.treeWriteNs,
		preSbSyncNs:  plan.preSbSyncNs,
		sbWriteNs:    plan.sbWriteNs,
		postSbSyncNs: plan.postSbSyncNs,
	}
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
	rootNode, err := t.readNodeAny(ct.root)
	if err != nil {
		return err
	}
	pubGen := rootNode.Header.Generation
	ri.Generation = pubGen
	if ri.IsV2 {
		ri.GenerationV2 = pubGen
		if owner == FSTreeObjectID || owner >= FirstFreeObjectID {
			ri.CTransID = pubGen
		}
	}
	ri.Bytenr = ct.root
	ri.Level = rootNode.Header.Level
	ri.BytesUsed = ct.bytesUsed
	return rootTree.Put(targetKey, MarshalRootItem(ri))
}

func (t *tx) readNodeAny(bytenr uint64) (*TreeNode, error) {
	if n, ok := t.dirtyNodes[bytenr]; ok {
		return n, nil
	}
	return t.fs.readNode(bytenr)
}

func (t *tx) applyDelayedRefs(refs []delayedRef, isSkinny bool, writtenFirstKey map[uint64]DiskKey) error {
	extTree, err := t.tree(ExtentTreeObjectID)
	if err != nil {
		return err
	}
	nodeSize := uint64(t.fs.sb.NodeSize)

	// Use an internal FIFO queue so recursive releaseChildrenOnZero cascades complete cleanly.
	queue := make([]delayedRef, len(refs))
	copy(queue, refs)

	for qi := 0; qi < len(queue); qi++ {
		ref := queue[qi]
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
			if !isSkinny && writtenFirstKey != nil {
				writtenFirstKey[ref.bytenr] = fk
			}
			if t.fs.simpleQuotaEnabled && isSubvolOwner(ref.owner) {
				t.addQuotaDelta(ref.owner, int64(nodeSize))
			}

		case refTreeSetFullBackref:
			ei, _, found, err := findExtentItem(extTree, ref.bytenr, nodeSize)
			if err != nil {
				return err
			}
			if !found {
				return fmt.Errorf("btrfs: tree block 0x%x not found during SetFullBackref", ref.bytenr)
			}
			ei.Flags |= BlockFlagFullBackref
			k2, b2 := MarshalExtentItem(ei)
			if err := extTree.Put(k2, b2); err != nil {
				return err
			}

		case refTreeRefAdd:
			ei, _, found, err := findExtentItem(extTree, ref.bytenr, nodeSize)
			if err != nil {
				return err
			}
			if !found {
				return fmt.Errorf("btrfs: tree block 0x%x not found during TreeRefAdd", ref.bytenr)
			}
			refType := TreeBlockRefKey
			refOff := ref.owner
			if ref.isShared {
				refType = SharedBlockRefKey
				refOff = ref.parent
			}
			// Guard against accidental duplicate tree backref.
			exists := false
			for _, r := range ei.InlineRefs {
				if r.Type == refType && r.Offset == refOff {
					exists = true
					break
				}
			}
			if !exists {
				ei.Refs++
				ei.InlineRefs = append(ei.InlineRefs, ExtentInlineRef{Type: refType, Offset: refOff})
				k2, b2 := MarshalExtentItem(ei)
				if err := extTree.Put(k2, b2); err != nil {
					return err
				}
			}

		case refTreeFree:
			ei, key, found, err := findExtentItem(extTree, ref.bytenr, nodeSize)
			if err != nil {
				return err
			}
			if !found {
				return fmt.Errorf("btrfs: tree block 0x%x not found in EXTENT_TREE during free", ref.bytenr)
			}
			refType := TreeBlockRefKey
			refOff := ref.owner
			if ref.isShared {
				refType = SharedBlockRefKey
				refOff = ref.parent
			}
			removedRef := false
			for i := range ei.InlineRefs {
				if ei.InlineRefs[i].Type == refType && ei.InlineRefs[i].Offset == refOff {
					ei.InlineRefs = append(ei.InlineRefs[:i], ei.InlineRefs[i+1:]...)
					removedRef = true
					break
				}
			}
			if !removedRef {
				kRef := DiskKey{ObjectID: ref.bytenr, Type: refType, Offset: refOff}
				if ok, err := extTree.Delete(kRef); err != nil {
					return err
				} else if ok {
					removedRef = true
				}
			}
			if !removedRef {
				return fmt.Errorf("btrfs: missing tree backref (type=%d off=0x%x) for tree block 0x%x", refType, refOff, ref.bytenr)
			}
			if ei.Refs > 1 {
				// If the original owner is dropping its reference to a non-FULL_BACKREF block
				// while other snapshots still reference it (e.g. SubvolDelete of the original subvol),
				// upgrade the surviving block to FULL_BACKREF and migrate its children's backrefs
				// from direct(node.Header.Owner) to shared(parent=ref.bytenr).
				wasFull := (ei.Flags & BlockFlagFullBackref) != 0
				if !wasFull && !ref.isShared && ref.releaseChildrenOnZero {
					node, nerr := t.readNodeAny(ref.bytenr)
					if nerr != nil {
						return fmt.Errorf("btrfs: read surviving shared tree block 0x%x: %w", ref.bytenr, nerr)
					}
					if node.Header.Owner == ref.owner {
						ei.Flags |= BlockFlagFullBackref
						if node.Header.Level > 0 {
							for _, kp := range node.KeyPtrs {
								queue = append(queue, delayedRef{
									kind:     refTreeRefAdd,
									bytenr:   kp.BlockPtr,
									length:   nodeSize,
									isShared: true,
									parent:   ref.bytenr,
								})
								queue = append(queue, delayedRef{
									kind:                  refTreeFree,
									bytenr:                kp.BlockPtr,
									length:                nodeSize,
									owner:                 node.Header.Owner,
									level:                 node.Header.Level - 1,
									origGen:               kp.Generation,
									releaseChildrenOnZero: true,
								})
							}
						} else {
							for _, item := range node.Items {
								if item.Key.Type != ExtentDataKey {
									continue
								}
								fe, ferr := ParseFileExtent(item.Key.Offset, item.Data)
								if ferr != nil {
									return ferr
								}
								if (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0 {
									queue = append(queue, delayedRef{
										kind:     refDataAlloc,
										bytenr:   fe.DiskBytenr,
										length:   fe.DiskNumBytes,
										isShared: true,
										parent:   ref.bytenr,
									})
									queue = append(queue, delayedRef{
										kind:       refDataFree,
										bytenr:     fe.DiskBytenr,
										length:     fe.DiskNumBytes,
										owner:      node.Header.Owner,
										dataObjID:  item.Key.ObjectID,
										dataOffset: fe.FileOffset - fe.Offset,
									})
								}
							}
						}
					}
				}
				ei.Refs--
				k2, b2 := MarshalExtentItem(ei)
				if err := extTree.Put(k2, b2); err != nil {
					return err
				}
			} else {
				wasFull := (ei.Flags & BlockFlagFullBackref) != 0
				if _, err := extTree.Delete(key); err != nil {
					return err
				}
				if writtenFirstKey != nil {
					delete(writtenFirstKey, ref.bytenr)
				}
				if t.fs.simpleQuotaEnabled && ei.Generation >= t.fs.quotaStatus.EnableGen {
					var origOwner uint64
					if node, nerr := t.readNodeAny(ref.bytenr); nerr == nil {
						origOwner = node.Header.Owner
					} else if !ref.isShared {
						origOwner = ref.owner
					}
					if isSubvolOwner(origOwner) {
						t.addQuotaDelta(origOwner, -int64(nodeSize))
					}
				}
				if ref.releaseChildrenOnZero {
					node, nerr := t.readNodeAny(ref.bytenr)
					if nerr != nil {
						return fmt.Errorf("btrfs: read freed tree block 0x%x to drop children: %w", ref.bytenr, nerr)
					}
					if node.Header.Level > 0 {
						for _, kp := range node.KeyPtrs {
							if wasFull {
								queue = append(queue, delayedRef{
									kind:                  refTreeFree,
									bytenr:                kp.BlockPtr,
									length:                nodeSize,
									level:                 node.Header.Level - 1,
									origGen:               kp.Generation,
									isShared:              true,
									parent:                ref.bytenr,
									releaseChildrenOnZero: true,
								})
							} else {
								queue = append(queue, delayedRef{
									kind:                  refTreeFree,
									bytenr:                kp.BlockPtr,
									length:                nodeSize,
									owner:                 node.Header.Owner,
									level:                 node.Header.Level - 1,
									origGen:               kp.Generation,
									releaseChildrenOnZero: true,
								})
							}
						}
					} else {
						for _, item := range node.Items {
							if item.Key.Type != ExtentDataKey {
								continue
							}
							fe, ferr := ParseFileExtent(item.Key.Offset, item.Data)
							if ferr != nil {
								return ferr
							}
							if (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0 {
								if wasFull {
									queue = append(queue, delayedRef{
										kind:     refDataFree,
										bytenr:   fe.DiskBytenr,
										length:   fe.DiskNumBytes,
										isShared: true,
										parent:   ref.bytenr,
									})
								} else {
									queue = append(queue, delayedRef{
										kind:       refDataFree,
										bytenr:     fe.DiskBytenr,
										length:     fe.DiskNumBytes,
										owner:      node.Header.Owner,
										dataObjID:  item.Key.ObjectID,
										dataOffset: fe.FileOffset - fe.Offset,
									})
								}
							}
						}
					}
				}
				delete(t.dirtyNodes, ref.bytenr)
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
				var newRef ExtentInlineRef
				if ref.isShared {
					newRef = ExtentInlineRef{Type: SharedDataRefKey, Offset: ref.parent, SharedCount: 1}
				} else {
					newRef = ExtentInlineRef{
						Type:         ExtentDataRefKey,
						DataRoot:     ref.owner,
						DataObjectID: ref.dataObjID,
						DataOffset:   ref.dataOffset,
						DataCount:    1,
					}
				}
				inlineRefs := []ExtentInlineRef{newRef}
				if t.fs.simpleQuotaEnabled {
					qOwner := ref.quotaOwner
					if qOwner == 0 {
						qOwner = ref.owner
					}
					if isSubvolOwner(qOwner) {
						inlineRefs = append(inlineRefs, ExtentInlineRef{
							Type:   ExtentOwnerRefKey,
							Offset: qOwner,
						})
						t.addQuotaDelta(qOwner, int64(ref.length))
					}
				}
				ei := ExtentItem{
					Bytenr:     ref.bytenr,
					Length:     ref.length,
					IsSkinny:   false,
					Refs:       1,
					Generation: t.gen,
					Flags:      ExtentFlagData,
					InlineRefs: inlineRefs,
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
				if ref.isShared {
					for i := range ei.InlineRefs {
						r := &ei.InlineRefs[i]
						if r.Type == SharedDataRefKey && r.Offset == ref.parent {
							r.SharedCount++
							merged = true
							break
						}
					}
					if !merged {
						ei.InlineRefs = append(ei.InlineRefs, ExtentInlineRef{
							Type:        SharedDataRefKey,
							Offset:      ref.parent,
							SharedCount: 1,
						})
					}
				} else {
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
			if ref.isShared {
				for i := range ei.InlineRefs {
					r := &ei.InlineRefs[i]
					if r.Type == SharedDataRefKey && r.Offset == ref.parent {
						if r.SharedCount > 1 {
							r.SharedCount--
						} else {
							ei.InlineRefs = append(ei.InlineRefs[:i], ei.InlineRefs[i+1:]...)
						}
						removedRef = true
						break
					}
				}
				if !removedRef {
					kRef := DiskKey{ObjectID: ref.bytenr, Type: SharedDataRefKey, Offset: ref.parent}
					if krItem, ok, err := extTree.Get(kRef); err != nil {
						return err
					} else if ok {
						cnt, err := ParseKeyedSharedDataRef(krItem.Data)
						if err != nil {
							return err
						}
						if cnt > 1 {
							if err := extTree.Put(kRef, MarshalKeyedSharedDataRef(cnt-1)); err != nil {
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
			} else {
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
			}
			if !removedRef {
				return fmt.Errorf("btrfs: missing data backref (shared=%v parent=0x%x root=%d ino=%d off=%d) for extent 0x%x",
					ref.isShared, ref.parent, ref.owner, ref.dataObjID, ref.dataOffset, ref.bytenr)
			}

			if ei.Refs > 1 {
				ei.Refs--
				k2, b2 := MarshalExtentItem(ei)
				if err := extTree.Put(k2, b2); err != nil {
					return err
				}
			} else {
				if t.fs.simpleQuotaEnabled && ei.Generation >= t.fs.quotaStatus.EnableGen {
					for _, r := range ei.InlineRefs {
						if r.Type == ExtentOwnerRefKey && isSubvolOwner(r.Offset) {
							t.addQuotaDelta(r.Offset, -int64(ei.Length))
							break
						}
					}
				}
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
				iv := interval{start: ref.bytenr, end: ref.bytenr + ref.length}
				t.csumRemoves = append(t.csumRemoves, iv)
				if t.fs.hasRaidStripe {
					t.rstRemoves = append(t.rstRemoves, iv)
				}
				if t.fs.discardOnCommit {
					t.freedDataExtents = append(t.freedDataExtents, iv)
				}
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
	// Cap each EXTENT_CSUM item to fit comfortably inside a leaf (even on 4 KiB mixed-bg nodes!).
	maxItemBytes := min(4096, int(t.fs.sb.NodeSize)-HeaderSize-ItemSize-256)
	if maxItemBytes < csumSz {
		maxItemBytes = csumSz
	}
	maxSectorsPerItem := maxItemBytes / csumSz
	if maxSectorsPerItem < 1 {
		maxSectorsPerItem = 1
	}
	maxChunkBytes := maxSectorsPerItem * csumSz

	if len(t.csumWrites) > 1 {
		sort.Slice(t.csumWrites, func(i, j int) bool {
			return t.csumWrites[i].logical < t.csumWrites[j].logical
		})
	}

	var itemsWritten int64
	idx := 0
	for idx < len(t.csumWrites) {
		runStart := t.csumWrites[idx].logical
		runEnd := runStart + uint64(len(t.csumWrites[idx].csums)/csumSz)*sectorSize
		runCount := 1
		runBytes := len(t.csumWrites[idx].csums)

		for idx+runCount < len(t.csumWrites) {
			next := t.csumWrites[idx+runCount]
			if next.logical != runEnd {
				break
			}
			runEnd += uint64(len(next.csums)/csumSz) * sectorSize
			runBytes += len(next.csums)
			runCount++
		}

		if runCount == 1 && runBytes <= maxChunkBytes {
			key := DiskKey{ObjectID: ExtentCsumObjectID, Type: ExtentCsumKey, Offset: runStart}
			if err := csumTree.Put(key, t.csumWrites[idx].csums); err != nil {
				return err
			}
			itemsWritten++
			idx++
			continue
		}

		// Stream the coalesced logical run into exact <= maxChunkBytes per-item slices.
		srcItem := idx
		srcByteOff := 0
		remaining := runBytes
		curAddr := runStart
		for remaining > 0 {
			take := min(maxChunkBytes, remaining)
			chunk := make([]byte, take)
			dstOff := 0
			for dstOff < take {
				srcArr := t.csumWrites[srcItem].csums
				avail := len(srcArr) - srcByteOff
				cp := min(take-dstOff, avail)
				copy(chunk[dstOff:dstOff+cp], srcArr[srcByteOff:srcByteOff+cp])
				dstOff += cp
				srcByteOff += cp
				if srcByteOff == len(srcArr) {
					srcItem++
					srcByteOff = 0
				}
			}
			key := DiskKey{ObjectID: ExtentCsumObjectID, Type: ExtentCsumKey, Offset: curAddr}
			if err := csumTree.Put(key, chunk); err != nil {
				return err
			}
			itemsWritten++
			curAddr += uint64(take/csumSz) * sectorSize
			remaining -= take
		}
		idx += runCount
	}
	if t.fs.metrics != nil {
		t.fs.metrics.BtreeCsumItemsTotal.Add(itemsWritten)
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

// syncFreeSpaceTreeForBG incrementally synchronizes FREE_SPACE_TREE items for bg:
// computes exact diff against existing FREE_SPACE_INFO / FREE_SPACE_EXTENT / FREE_SPACE_BITMAP items,
// inserts/updates new entries BEFORE deleting obsolete ones to avoid whole-BG delete-then-reinsert churn.
func (t *tx) syncFreeSpaceTreeForBG(bg *bgState, freeIvs []interval) (int, int, error) {
	fst, err := t.tree(FreeSpaceTreeObjectID)
	if err != nil {
		return 0, 0, err
	}
	bgStart := bg.item.Start
	bgEnd := bg.item.Start + bg.item.Length

	existingExtents := make(map[DiskKey]struct{})
	var staleNonExtents []DiskKey
	hasMatchingInfo := false
	infoKey := DiskKey{ObjectID: bgStart, Type: FreeSpaceInfoKey, Offset: bg.item.Length}

	minKey := DiskKey{ObjectID: bgStart, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: bgEnd - 1, Type: math.MaxUint8, Offset: math.MaxUint64}
	if err := fst.ScanRange(minKey, maxKey, func(item LeafItem) error {
		switch item.Key.Type {
		case FreeSpaceExtentKey:
			existingExtents[item.Key] = struct{}{}
		case FreeSpaceInfoKey:
			if item.Key == infoKey && len(item.Data) >= 8 {
				cnt := binary.LittleEndian.Uint32(item.Data[0:4])
				flags := binary.LittleEndian.Uint32(item.Data[4:8])
				if cnt == uint32(len(freeIvs)) && flags == 0 {
					hasMatchingInfo = true
				}
			} else {
				staleNonExtents = append(staleNonExtents, item.Key)
			}
		case FreeSpaceBitmapKey:
			staleNonExtents = append(staleNonExtents, item.Key)
		}
		return nil
	}); err != nil {
		return 0, 0, err
	}

	puts := 0
	deletes := 0

	// 1. Update FREE_SPACE_INFO only if missing, stale, or count/flags changed.
	if !hasMatchingInfo {
		info := FreeSpaceInfo{ExtentCount: uint32(len(freeIvs)), Flags: 0}
		if err := fst.Put(infoKey, MarshalFreeSpaceInfo(info)); err != nil {
			return puts, deletes, err
		}
		puts++
	}

	// 2. Insert ONLY newly appearing FREE_SPACE_EXTENT keys BEFORE deleting removed ones.
	desiredExtents := make(map[DiskKey]struct{}, len(freeIvs))
	for _, iv := range freeIvs {
		extKey := DiskKey{ObjectID: iv.start, Type: FreeSpaceExtentKey, Offset: iv.end - iv.start}
		desiredExtents[extKey] = struct{}{}
		if _, exists := existingExtents[extKey]; !exists {
			if err := fst.Put(extKey, nil); err != nil {
				return puts, deletes, err
			}
			puts++
		}
	}

	// 3. Delete ONLY obsolete FREE_SPACE_EXTENT / FREE_SPACE_BITMAP / stale INFO keys.
	for k := range existingExtents {
		if _, want := desiredExtents[k]; !want {
			if _, err := fst.Delete(k); err != nil {
				return puts, deletes, err
			}
			deletes++
		}
	}
	for _, k := range staleNonExtents {
		if _, err := fst.Delete(k); err != nil {
			return puts, deletes, err
		}
		deletes++
	}
	return puts, deletes, nil
}

func intervalsFingerprint(ivs []interval) string {
	b := make([]byte, len(ivs)*16)
	for i, iv := range ivs {
		binary.LittleEndian.PutUint64(b[i*16:i*16+8], iv.start)
		binary.LittleEndian.PutUint64(b[i*16+8:i*16+16], iv.end)
	}
	return string(b)
}
