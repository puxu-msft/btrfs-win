package btrfs

import (
	"fmt"
	"math"
	"sort"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

// BalanceOptions controls which block groups are relocated and their target RAID profiles.
type BalanceOptions struct {
	HasDataConvert  bool
	DataProfile     uint64 // BlockGroupProfileMask bits (0 = single)
	HasMetaConvert  bool
	MetaProfile     uint64 // BlockGroupProfileMask bits (0 = single)
	HasDataUsage    bool
	DataUsageMax    int // 0..100 (only relocate DATA BGs with usage <= DataUsageMax%)
	HasExplicitData bool
	BalanceData     bool
	HasExplicitMeta bool
	BalanceMeta     bool
}

// BalanceReport summarizes the completed balance operation.
type BalanceReport struct {
	DataChunksRelocated int
	MetaChunksRelocated int
	ExtentsMoved        int
	ChunksRemoved       int
}

// Balance performs full COW online block-group relocation and/or RAID profile conversion.
// Every relocated chunk is evacuated atomically in one COW transaction (updating all FS trees,
// snapshots, reflinks, compressed extents, EXTENT_TREE, CSUM_TREE, FREE_SPACE_TREE, BLOCK_GROUP_TREE,
// and RAID_STRIPE_TREE) and its empty chunk/DEV_EXTENTs are then removed in a follow-up commit.
func (fs *FS) Balance(opts BalanceOptions) (BalanceReport, error) {
	return fs.BalanceWithControl(opts, nil, nil)
}

// BalanceWithControl executes online-safe COW balance one block group per commitMu -> mu -> wbMu
// critical section, allowing concurrent live-volume I/O, per-chunk progress reporting, and clean
// cooperative cancellation between chunks.
func (fs *FS) BalanceWithControl(opts BalanceOptions, cancel <-chan struct{}, onProgress func(BalanceProgress)) (BalanceReport, error) {
	if fs.readOnly {
		return BalanceReport{}, ErrReadOnlyFS
	}
	usageMax := 100
	if opts.HasDataUsage {
		if opts.DataUsageMax < 0 || opts.DataUsageMax > 100 {
			return BalanceReport{}, fmt.Errorf("btrfs: invalid -dusage %d (must be 0..100)", opts.DataUsageMax)
		}
		usageMax = opts.DataUsageMax
	}

	doData := opts.HasDataConvert || opts.HasDataUsage || (!opts.HasDataConvert && !opts.HasMetaConvert)
	if opts.HasExplicitData {
		doData = opts.BalanceData
	}
	doMeta := opts.HasMetaConvert
	if opts.HasExplicitMeta {
		doMeta = opts.BalanceMeta
	}

	if fs.zoned {
		if opts.HasDataConvert && !ZonedProfileSupported(BlockGroupData|opts.DataProfile, fs.hasRaidStripe) {
			return BalanceReport{}, fmt.Errorf("%w: zoned balance does not support data profile %s (non-SINGLE requires RAID_STRIPE_TREE)",
				ErrUnsupported, BlockGroupFlagsString(opts.DataProfile))
		}
		if opts.HasMetaConvert && !ZonedProfileSupported(BlockGroupMetadata|opts.MetaProfile, fs.hasRaidStripe) {
			return BalanceReport{}, fmt.Errorf("%w: zoned balance does not support metadata profile %s",
				ErrUnsupported, BlockGroupFlagsString(opts.MetaProfile))
		}
	}

	// Step 0: Drain writeback and snapshot pre-existing target block groups under commitMu -> mu.
	var dataTargets []BlockGroupItem
	var metaTargets []BlockGroupItem
	var mixedTargets []BlockGroupItem
	var sysTargets []BlockGroupItem
	sysTargetProf := opts.MetaProfile
	if err := func() error {
		fs.commitMu.Lock()
		defer fs.commitMu.Unlock()
		if err := fs.getStickyWriteError(); err != nil {
			return err
		}
		if err := fs.commitStagedAndDirtyUnderCommitMu(TriggerExplicitFlush, true); err != nil {
			return err
		}
		fs.mu.Lock()
		defer fs.mu.Unlock()
		if fs.readOnly {
			return ErrReadOnlyFS
		}
		if (fs.hasRaidStripe || (fs.sb.IncompatFlags&IncompatRAIDStripeTree) != 0) &&
			((opts.HasDataConvert && IsRaid56Profile(opts.DataProfile)) || (opts.HasMetaConvert && IsRaid56Profile(opts.MetaProfile))) {
			return fmt.Errorf("%w: RAID5/6 cannot be combined with RAID_STRIPE_TREE", ErrUnsupported)
		}
		if opts.HasMetaConvert {
			if sysTargetProf == BlockGroupRAID0 || sysTargetProf == BlockGroupRAID10 {
				if fs.devices.Count() >= 2 {
					sysTargetProf = BlockGroupRAID1
				} else {
					sysTargetProf = 0
				}
			}
		}
		if fs.hasDirtyLocked() {
			if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
				return err
			}
		}
		if fs.needsDiskSync.Load() {
			if err := fs.devices.SyncAll(); err != nil {
				fs.recordStickyWriteError(err)
				return err
			}
			fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
		}
		alloc, err := fs.ensureAllocatorLocked()
		if err != nil {
			return err
		}
		for _, bg := range alloc.groups {
			item := bg.item
			isMixed := (item.Flags&BlockGroupData != 0) && (item.Flags&BlockGroupMetadata != 0)
			if isMixed {
				if doData || doMeta {
					if opts.HasDataConvert && opts.HasMetaConvert && opts.DataProfile != opts.MetaProfile {
						return fmt.Errorf("%w: conflicting -dconvert (%s) and -mconvert (%s) on mixed DATA|METADATA block group",
							ErrUnsupported, BlockGroupFlagsString(opts.DataProfile), BlockGroupFlagsString(opts.MetaProfile))
					}
					pct := 0
					if item.Length > 0 {
						pct = int((item.Used * 100) / item.Length)
					}
					if doData && !doMeta && pct > usageMax {
						continue
					}
					targetProf := item.Flags & BlockGroupProfileMask
					if opts.HasDataConvert {
						targetProf = opts.DataProfile
					} else if opts.HasMetaConvert {
						targetProf = opts.MetaProfile
					}
					if (opts.HasDataConvert || opts.HasMetaConvert) && !opts.HasDataUsage && (item.Flags&BlockGroupProfileMask) == targetProf {
						continue
					}
					mixedTargets = append(mixedTargets, item)
				}
				continue
			}
			if item.Flags&BlockGroupData != 0 && doData {
				pct := 0
				if item.Length > 0 {
					pct = int((item.Used * 100) / item.Length)
				}
				if pct > usageMax {
					continue
				}
				if opts.HasDataConvert && !opts.HasDataUsage && (item.Flags&BlockGroupProfileMask) == opts.DataProfile {
					continue
				}
				dataTargets = append(dataTargets, item)
			} else if item.Flags&BlockGroupMetadata != 0 && doMeta {
				if opts.HasMetaConvert && (item.Flags&BlockGroupProfileMask) == opts.MetaProfile {
					continue
				}
				metaTargets = append(metaTargets, item)
			} else if item.Flags&BlockGroupSystem != 0 && opts.HasMetaConvert {
				if (item.Flags & BlockGroupProfileMask) == sysTargetProf {
					continue
				}
				sysTargets = append(sysTargets, item)
			}
		}
		return nil
	}(); err != nil {
		return BalanceReport{}, err
	}

	var rep BalanceReport
	totalChunks := uint64(len(mixedTargets) + len(dataTargets) + len(metaTargets) + len(sysTargets))
	chunksLeft := totalChunks
	emitProgress := func() {
		if onProgress != nil {
			onProgress(BalanceProgress{
				TotalChunks: totalChunks,
				ChunksLeft:  chunksLeft,
				Report:      rep,
			})
		}
	}
	emitProgress()

	runChunkStep := func(fn func() error) error {
		if isCancelled(cancel) {
			return ErrMaintenanceCancelled
		}
		fs.commitMu.Lock()
		defer fs.commitMu.Unlock()
		if err := fs.getStickyWriteError(); err != nil {
			return err
		}
		if err := fs.commitStagedAndDirtyUnderCommitMu(TriggerExplicitFlush, true); err != nil {
			return err
		}
		fs.mu.Lock()
		defer fs.mu.Unlock()
		if fs.readOnly {
			return ErrReadOnlyFS
		}
		if fs.hasDirtyLocked() {
			if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
				return err
			}
		}
		if fs.needsDiskSync.Load() {
			if err := fs.devices.SyncAll(); err != nil {
				fs.recordStickyWriteError(err)
				return err
			}
			fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
		}
		if err := fn(); err != nil {
			return err
		}
		if fs.compCache != nil {
			fs.compCache.Clear()
		}
		return nil
	}

	// 0. Relocate MIXED (DATA|METADATA) block groups one by one.
	for _, bg := range mixedTargets {
		targetProfile := bg.Flags & BlockGroupProfileMask
		if opts.HasDataConvert {
			targetProfile = opts.DataProfile
		} else if opts.HasMetaConvert {
			targetProfile = opts.MetaProfile
		}
		if err := runChunkStep(func() error {
			moved, removed, err := fs.relocateMixedBGLocked(bg, targetProfile)
			if err != nil {
				return err
			}
			rep.DataChunksRelocated++
			rep.MetaChunksRelocated++
			rep.ExtentsMoved += moved
			if removed {
				rep.ChunksRemoved++
			}
			return nil
		}); err != nil {
			return rep, err
		}
		if chunksLeft > 0 {
			chunksLeft--
		}
		emitProgress()
	}

	// 1. Relocate DATA block groups one by one (frees old device space between chunks!).
	for _, bg := range dataTargets {
		targetProfile := bg.Flags & BlockGroupProfileMask
		if opts.HasDataConvert {
			targetProfile = opts.DataProfile
		}
		if err := runChunkStep(func() error {
			moved, removed, err := fs.relocateDataBGLocked(bg, targetProfile)
			if err != nil {
				return err
			}
			rep.DataChunksRelocated++
			rep.ExtentsMoved += moved
			if removed {
				rep.ChunksRemoved++
			}
			return nil
		}); err != nil {
			return rep, err
		}
		if chunksLeft > 0 {
			chunksLeft--
		}
		emitProgress()
	}

	// 2. Relocate METADATA block groups one by one.
	for _, bg := range metaTargets {
		targetProfile := bg.Flags & BlockGroupProfileMask
		if opts.HasMetaConvert {
			targetProfile = opts.MetaProfile
		}
		if err := runChunkStep(func() error {
			removed, err := fs.relocateMetaBGLocked(bg, targetProfile)
			if err != nil {
				return err
			}
			rep.MetaChunksRelocated++
			if removed {
				rep.ChunksRemoved++
			}
			return nil
		}); err != nil {
			return rep, err
		}
		if chunksLeft > 0 {
			chunksLeft--
		}
		emitProgress()
	}

	// 3. Relocate SYSTEM block groups when -mconvert changes the metadata profile
	//    (keeps SYSTEM profile aligned, e.g. converting raid6 -> raid1 before device remove).
	for _, bg := range sysTargets {
		if err := runChunkStep(func() error {
			removed, err := fs.relocateSystemBGWithConstraintsLocked(bg, sysTargetProf, nil)
			if err != nil {
				return err
			}
			rep.MetaChunksRelocated++
			if removed {
				rep.ChunksRemoved++
			}
			return nil
		}); err != nil {
			return rep, err
		}
		if chunksLeft > 0 {
			chunksLeft--
		}
		emitProgress()
	}

	return rep, nil
}

// relocConstraints restricts where relocated extents and newly allocated chunks may be placed
// during offline resize shrink or device remove.
type relocConstraints struct {
	excludedBGs  map[uint64]bool
	excludedDevs map[uint64]bool
	devMaxBytes  map[uint64]uint64
}

func (rc *relocConstraints) isExcludedBG(start uint64) bool {
	return rc != nil && rc.excludedBGs != nil && rc.excludedBGs[start]
}

func (rc *relocConstraints) applyToTx(t *tx) {
	if rc == nil {
		return
	}
	if len(rc.excludedDevs) > 0 {
		t.excludedDevIDs = rc.excludedDevs
	}
	if len(rc.devMaxBytes) > 0 {
		t.devMaxTotalBytes = rc.devMaxBytes
	}
}

func (fs *FS) applyNoAllocLocked(alloc *spaceAllocator, extraBG uint64, rc *relocConstraints) func() {
	prev := make(map[uint64]bool)
	setOne := func(start uint64) {
		if g := alloc.findBG(start); g != nil {
			if _, seen := prev[start]; !seen {
				prev[start] = g.noAlloc
			}
			g.noAlloc = true
		}
	}
	if extraBG != 0 {
		setOne(extraBG)
	}
	if rc != nil {
		for bgStart := range rc.excludedBGs {
			setOne(bgStart)
		}
	}
	return func() {
		if fs.alloc == nil {
			return
		}
		for start, old := range prev {
			if g := fs.alloc.findBG(start); g != nil {
				g.noAlloc = old
			}
		}
	}
}

func (fs *FS) relocateDataBGLocked(oldBG BlockGroupItem, targetProfile uint64) (int, bool, error) {
	return fs.relocateDataBGWithConstraintsLocked(oldBG, targetProfile, nil)
}

func (fs *FS) relocateDataBGWithConstraintsLocked(oldBG BlockGroupItem, targetProfile uint64, rc *relocConstraints) (int, bool, error) {
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		return 0, false, err
	}
	bgState := alloc.findBG(oldBG.Start)
	if bgState == nil {
		return 0, false, nil
	}

	bgStart := oldBG.Start
	bgEnd := oldBG.Start + oldBG.Length
	nodeSize := uint64(fs.sb.NodeSize)
	sectorSize := uint64(fs.sb.SectorSize)
	csumSz, err := CsumSize(fs.sb.CsumType)
	if err != nil {
		return 0, false, err
	}

	// Collect all live data extents inside [bgStart, bgEnd).
	type relocExtent struct {
		oldBytenr uint64
		length    uint64
		newBytenr uint64
		rawBytes  []byte
		hasCsum   bool
	}
	relocMap := make(map[uint64]*relocExtent)
	var ordered []*relocExtent

	minKey := DiskKey{ObjectID: bgStart, Type: ExtentItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: bgEnd - 1, Type: ExtentItemKey, Offset: math.MaxUint64}
	if err := fs.ScanRange(fs.extentRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type != ExtentItemKey {
			return nil
		}
		ei, err := ParseExtentItem(item.Key, item.Data, nodeSize)
		if err != nil {
			return err
		}
		if ei.Flags&ExtentFlagData == 0 {
			return nil
		}
		re := &relocExtent{oldBytenr: ei.Bytenr, length: ei.Length}
		relocMap[ei.Bytenr] = re
		ordered = append(ordered, re)
		return nil
	}); err != nil {
		return 0, false, err
	}

	// Ensure at least one writable DATA chunk of targetProfile exists outside excluded BGs.
	hasOtherTarget := false
	for _, g := range alloc.groups {
		if g.item.Start != oldBG.Start && !g.noAlloc && !rc.isExcludedBG(g.item.Start) &&
			(g.item.Flags&BlockGroupData != 0) && (g.item.Flags&BlockGroupProfileMask) == targetProfile {
			hasOtherTarget = true
			break
		}
	}

	// Step A: Evacuation transaction (move all live extents out of oldBG and commit).
	if len(ordered) > 0 || !hasOtherTarget {
		// Read and verify raw on-disk bytes for each extent BEFORE modifying any trees.
		csumRoot := fs.liveCsumRootLocked()
		for _, re := range ordered {
			numSectors := int((re.length + sectorSize - 1) / sectorSize)
			var anyCsum bool
			if csumRoot != 0 && numSectors > 0 {
				_, mask, err := fs.lookupDataCsumsPartial(csumRoot, re.oldBytenr, numSectors, csumSz)
				if err != nil {
					return 0, false, err
				}
				for _, ok := range mask {
					if ok {
						anyCsum = true
						break
					}
				}
			}
			re.hasCsum = anyCsum
			buf := make([]byte, re.length)
			if err := fs.readExtentVerified(re.oldBytenr, buf, anyCsum); err != nil {
				return 0, false, fmt.Errorf("btrfs: balance read extent 0x%x (len %d): %w", re.oldBytenr, re.length, err)
			}
			re.rawBytes = buf
		}

		restoreNoAlloc := fs.applyNoAllocLocked(alloc, oldBG.Start, rc)
		defer restoreNoAlloc()

		t, err := fs.beginTxLocked()
		if err != nil {
			return 0, false, err
		}
		rc.applyToTx(t)
		t.hasOverrideDataProfile = true
		t.overrideDataProfile = targetProfile
		fs.activeTx = t

		if !hasOtherTarget {
			if _, err := t.allocateNewChunkWithProfile(BlockGroupData, targetProfile); err != nil {
				fs.rollbackFailedCommitLocked()
				return 0, false, err
			}
		}

		// Allocate new physical extents in target-profile DATA chunk(s).
		for _, re := range ordered {
			newAddr, _, err := t.allocRawDataExtent(re.rawBytes, re.hasCsum)
			if err != nil {
				fs.rollbackFailedCommitLocked()
				return 0, false, err
			}
			re.newBytenr = newAddr
		}

		// Rewrite EVERY referencing EXTENT_DATA item across ALL subvolumes (including RO snapshots).
		subvolIDs := make([]uint64, 0, len(fs.subvols))
		for id := range fs.subvols {
			subvolIDs = append(subvolIDs, id)
		}
		sort.Slice(subvolIDs, func(i, j int) bool { return subvolIDs[i] < subvolIDs[j] })

		for _, svID := range subvolIDs {
			rootBytenr, ok := fs.liveSubvolRootLocked(svID)
			if !ok {
				continue
			}
			type pendingFix struct {
				key DiskKey
				fe  FileExtent
			}
			var fixes []pendingFix
			svMin := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
			svMax := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
			if err := fs.ScanRange(rootBytenr, svMin, svMax, func(item LeafItem) error {
				if item.Key.Type != ExtentDataKey {
					return nil
				}
				fe, err := ParseFileExtent(item.Key.Offset, item.Data)
				if err != nil {
					return err
				}
				if (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0 {
					if _, match := relocMap[fe.DiskBytenr]; match {
						fixes = append(fixes, pendingFix{key: item.Key, fe: fe})
					}
				}
				return nil
			}); err != nil {
				fs.rollbackFailedCommitLocked()
				return 0, false, err
			}

			if len(fixes) == 0 {
				continue
			}
			fsTree, err := t.treeForReloc(svID)
			if err != nil {
				fs.rollbackFailedCommitLocked()
				return 0, false, err
			}
			for _, fx := range fixes {
				re := relocMap[fx.fe.DiskBytenr]
				origOffset := fx.fe.FileOffset - fx.fe.Offset
				oldAddr := fx.fe.DiskBytenr
				newFE := fx.fe
				newFE.DiskBytenr = re.newBytenr
				newFE.Generation = t.gen
				if err := fsTree.Put(fx.key, MarshalFileExtent(newFE)); err != nil {
					fs.rollbackFailedCommitLocked()
					return 0, false, err
				}
				t.queueDataRefAdd(re.newBytenr, re.length, svID, fx.key.ObjectID, origOffset)
				t.queueDataFree(oldAddr, re.length, svID, fx.key.ObjectID, origOffset)
			}
		}

		if err := t.commit(); err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
		fs.activeTx = nil
	}

	// Step B: Verify oldBG is now completely empty and delete it in a clean follow-up commit.
	curBG := fs.alloc.findBG(oldBG.Start)
	if curBG == nil || curBG.item.Used != 0 {
		return len(ordered), false, fmt.Errorf("btrfs: balance DATA BG 0x%x still has %d bytes used after evacuation", oldBG.Start, curBG.item.Used)
	}
	if err := fs.removeEmptyBlockGroupWithConstraintsLocked(oldBG.Start, rc); err != nil {
		return len(ordered), false, err
	}
	return len(ordered), true, nil
}

func (fs *FS) relocateMetaBGLocked(oldBG BlockGroupItem, targetProfile uint64) (bool, error) {
	return fs.relocateMetaBGWithConstraintsLocked(oldBG, targetProfile, nil)
}

func (fs *FS) relocateMetaBGWithConstraintsLocked(oldBG BlockGroupItem, targetProfile uint64, rc *relocConstraints) (bool, error) {
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		return false, err
	}
	bgState := alloc.findBG(oldBG.Start)
	if bgState == nil {
		return false, nil
	}

	bgStart := oldBG.Start
	bgEnd := oldBG.Start + oldBG.Length

	restoreNoAlloc := fs.applyNoAllocLocked(alloc, oldBG.Start, rc)
	defer restoreNoAlloc()

	t, err := fs.beginTxLocked()
	if err != nil {
		return false, err
	}
	rc.applyToTx(t)
	t.hasOverrideMetaProfile = true
	t.overrideMetaProfile = targetProfile
	t.evacuateMetaRange = &interval{start: bgStart, end: bgEnd}
	fs.activeTx = t

	// Ensure a target-profile METADATA chunk exists outside excluded BGs.
	hasOtherTarget := false
	for _, g := range alloc.groups {
		if g.item.Start != oldBG.Start && !g.noAlloc && !rc.isExcludedBG(g.item.Start) &&
			(g.item.Flags&BlockGroupMetadata != 0) && (g.item.Flags&BlockGroupProfileMask) == targetProfile {
			hasOtherTarget = true
			break
		}
	}
	if !hasOtherTarget {
		if _, err := t.allocateNewChunkWithProfile(BlockGroupMetadata, targetProfile); err != nil {
			fs.rollbackFailedCommitLocked()
			return false, err
		}
	}

	// Evacuate all subvolume trees first (including RO snapshots).
	subvolIDs := make([]uint64, 0, len(fs.subvols))
	for id := range fs.subvols {
		subvolIDs = append(subvolIDs, id)
	}
	sort.Slice(subvolIDs, func(i, j int) bool { return subvolIDs[i] < subvolIDs[j] })
	for _, svID := range subvolIDs {
		ct, err := t.treeForReloc(svID)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return false, err
		}
		if _, err := ct.relocateNodesInRange(bgStart, bgEnd); err != nil {
			fs.rollbackFailedCommitLocked()
			return false, err
		}
	}

	// Evacuate ALL trees referenced in ROOT_TREE (including auxiliary roots such as DATA_RELOC_TREE = -7),
	// ordering subvolumes & auxiliary trees before EXTENT/BGT/FST/ROOT so delayed refs converge cleanly.
	seenOwners := make(map[uint64]bool)
	var auxOwners []uint64
	rtMin := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	rtMax := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
	if err := fs.ScanRange(fs.sb.Root, rtMin, rtMax, func(item LeafItem) error {
		if item.Key.Type != RootItemKey {
			return nil
		}
		oid := item.Key.ObjectID
		if seenOwners[oid] {
			return nil
		}
		seenOwners[oid] = true
		switch oid {
		case ExtentTreeObjectID, DevTreeObjectID, CsumTreeObjectID,
			UUIDTreeObjectID, FreeSpaceTreeObjectID, BlockGroupTreeObjectID, RaidStripeTreeObjectID, QuotaTreeObjectID:
			return nil
		default:
			if _, isSV := fs.subvols[oid]; !isSV {
				auxOwners = append(auxOwners, oid)
			}
		}
		return nil
	}); err != nil {
		fs.rollbackFailedCommitLocked()
		return false, err
	}
	for _, oid := range auxOwners {
		ct, err := t.treeForReloc(oid)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return false, err
		}
		if _, err := ct.relocateNodesInRange(bgStart, bgEnd); err != nil {
			fs.rollbackFailedCommitLocked()
			return false, err
		}
	}

	// Evacuate non-subvolume metadata trees (step 3g in commit also sweeps EXTENT/BGT/FST/ROOT).
	otherTrees := []uint64{DevTreeObjectID, CsumTreeObjectID}
	if fs.hasUUIDTree {
		otherTrees = append(otherTrees, UUIDTreeObjectID)
	}
	if fs.hasRaidStripe {
		otherTrees = append(otherTrees, RaidStripeTreeObjectID)
	}
	if fs.hasQuotaTree {
		otherTrees = append(otherTrees, QuotaTreeObjectID)
	}
	if fs.hasBlockGroup {
		otherTrees = append(otherTrees, BlockGroupTreeObjectID)
	}
	if fs.hasFreeSpace {
		otherTrees = append(otherTrees, FreeSpaceTreeObjectID)
	}
	otherTrees = append(otherTrees, ExtentTreeObjectID, RootTreeObjectID)

	for _, owner := range otherTrees {
		ct, err := t.tree(owner)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return false, err
		}
		if _, err := ct.relocateNodesInRange(bgStart, bgEnd); err != nil {
			fs.rollbackFailedCommitLocked()
			return false, err
		}
	}

	if err := t.commit(); err != nil {
		fs.rollbackFailedCommitLocked()
		return false, err
	}
	fs.activeTx = nil

	curBG := fs.alloc.findBG(oldBG.Start)
	if curBG == nil || curBG.item.Used != 0 {
		return false, fmt.Errorf("btrfs: balance METADATA BG 0x%x still has %d bytes used after evacuation", oldBG.Start, curBG.item.Used)
	}
	if err := fs.removeEmptyBlockGroupWithConstraintsLocked(oldBG.Start, rc); err != nil {
		return false, err
	}
	return true, nil
}

// relocateSystemBGWithConstraintsLocked evacuates CHUNK_TREE out of a SYSTEM block group
// (pre-allocating a safe target SYSTEM chunk first to avoid recursive CHUNK_TREE allocation)
// and deletes the emptied SYSTEM chunk + rebuilds sys_chunk_array.
func (fs *FS) relocateSystemBGWithConstraintsLocked(oldBG BlockGroupItem, targetProfile uint64, rc *relocConstraints) (bool, error) {
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		return false, err
	}
	if alloc.findBG(oldBG.Start) == nil {
		return false, nil
	}

	bgStart := oldBG.Start
	bgEnd := oldBG.Start + oldBG.Length

	// Step 0: Pre-allocate a target SYSTEM chunk BEFORE setting noAlloc on oldBG
	// so CHUNK_TREE updates during chunk allocation never recurse.
	hasOtherTarget := false
	for _, g := range alloc.groups {
		if g.item.Start != oldBG.Start && !g.noAlloc && !rc.isExcludedBG(g.item.Start) &&
			(g.item.Flags&BlockGroupSystem != 0) && (g.item.Flags&BlockGroupProfileMask) == targetProfile {
			hasOtherTarget = true
			break
		}
	}
	if !hasOtherTarget {
		t0, err := fs.beginTxLocked()
		if err != nil {
			return false, err
		}
		rc.applyToTx(t0)
		fs.activeTx = t0
		if _, err := t0.allocateNewChunkWithProfile(BlockGroupSystem, targetProfile); err != nil {
			fs.rollbackFailedCommitLocked()
			return false, err
		}
		if err := t0.commit(); err != nil {
			fs.rollbackFailedCommitLocked()
			return false, err
		}
		fs.activeTx = nil
	}

	// Step 1: Evacuate all CHUNK_TREE nodes out of [bgStart, bgEnd) into the safe SYSTEM chunk.
	alloc, err = fs.ensureAllocatorLocked()
	if err != nil {
		return false, err
	}
	restoreNoAlloc := fs.applyNoAllocLocked(alloc, oldBG.Start, rc)
	defer restoreNoAlloc()

	t1, err := fs.beginTxLocked()
	if err != nil {
		return false, err
	}
	rc.applyToTx(t1)
	t1.hasOverrideSysProfile = true
	t1.overrideSysProfile = targetProfile
	t1.evacuateSysRange = &interval{start: bgStart, end: bgEnd}
	fs.activeTx = t1

	ct, err := t1.tree(ChunkTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return false, err
	}
	if _, err := ct.relocateNodesInRange(bgStart, bgEnd); err != nil {
		fs.rollbackFailedCommitLocked()
		return false, err
	}
	t1.chunkTreeDirty = true
	t1.forceCommit = true
	if err := t1.commit(); err != nil {
		fs.rollbackFailedCommitLocked()
		return false, err
	}
	fs.activeTx = nil

	// Step 2: Verify oldBG is now empty and remove it (automatically updates sys_chunk_array).
	curBG := fs.alloc.findBG(oldBG.Start)
	if curBG == nil || curBG.item.Used != 0 {
		return false, fmt.Errorf("btrfs: SYSTEM BG 0x%x still has %d bytes used after evacuation", oldBG.Start, curBG.item.Used)
	}
	if err := fs.removeEmptyBlockGroupWithConstraintsLocked(oldBG.Start, rc); err != nil {
		return false, err
	}
	return true, nil
}

// relocateMixedBGLocked evacuates BOTH data extents and metadata tree blocks from a mixed DATA|METADATA BG.
func (fs *FS) relocateMixedBGLocked(oldBG BlockGroupItem, targetProfile uint64) (int, bool, error) {
	return fs.relocateMixedBGWithConstraintsLocked(oldBG, targetProfile, nil)
}

func (fs *FS) relocateMixedBGWithConstraintsLocked(oldBG BlockGroupItem, targetProfile uint64, rc *relocConstraints) (int, bool, error) {
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		return 0, false, err
	}
	bgState := alloc.findBG(oldBG.Start)
	if bgState == nil {
		return 0, false, nil
	}

	bgStart := oldBG.Start
	bgEnd := oldBG.Start + oldBG.Length
	nodeSize := uint64(fs.sb.NodeSize)
	sectorSize := uint64(fs.sb.SectorSize)
	csumSz, err := CsumSize(fs.sb.CsumType)
	if err != nil {
		return 0, false, err
	}

	type relocExtent struct {
		oldBytenr uint64
		length    uint64
		newBytenr uint64
		rawBytes  []byte
		hasCsum   bool
	}
	relocMap := make(map[uint64]*relocExtent)
	var ordered []*relocExtent

	minKey := DiskKey{ObjectID: bgStart, Type: ExtentItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: bgEnd - 1, Type: ExtentItemKey, Offset: math.MaxUint64}
	if err := fs.ScanRange(fs.extentRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type != ExtentItemKey {
			return nil
		}
		ei, err := ParseExtentItem(item.Key, item.Data, nodeSize)
		if err != nil {
			return err
		}
		if ei.Flags&ExtentFlagData == 0 {
			return nil
		}
		re := &relocExtent{oldBytenr: ei.Bytenr, length: ei.Length}
		relocMap[ei.Bytenr] = re
		ordered = append(ordered, re)
		return nil
	}); err != nil {
		return 0, false, err
	}

	csumRoot := fs.liveCsumRootLocked()
	for _, re := range ordered {
		numSectors := int((re.length + sectorSize - 1) / sectorSize)
		var anyCsum bool
		if csumRoot != 0 && numSectors > 0 {
			_, mask, err := fs.lookupDataCsumsPartial(csumRoot, re.oldBytenr, numSectors, csumSz)
			if err != nil {
				return 0, false, err
			}
			for _, ok := range mask {
				if ok {
					anyCsum = true
					break
				}
			}
		}
		re.hasCsum = anyCsum
		buf := make([]byte, re.length)
		if err := fs.readExtentVerified(re.oldBytenr, buf, anyCsum); err != nil {
			return 0, false, err
		}
		re.rawBytes = buf
	}

	restoreNoAlloc := fs.applyNoAllocLocked(alloc, oldBG.Start, rc)
	defer restoreNoAlloc()

	t, err := fs.beginTxLocked()
	if err != nil {
		return 0, false, err
	}
	rc.applyToTx(t)
	t.hasOverrideDataProfile = true
	t.overrideDataProfile = targetProfile
	t.hasOverrideMetaProfile = true
	t.overrideMetaProfile = targetProfile
	t.evacuateMetaRange = &interval{start: bgStart, end: bgEnd}
	fs.activeTx = t

	hasOtherTarget := false
	for _, g := range alloc.groups {
		if g.item.Start != oldBG.Start && !g.noAlloc && !rc.isExcludedBG(g.item.Start) &&
			(g.item.Flags&(BlockGroupData|BlockGroupMetadata) == (BlockGroupData | BlockGroupMetadata)) &&
			(g.item.Flags&BlockGroupProfileMask) == targetProfile {
			hasOtherTarget = true
			break
		}
	}
	if !hasOtherTarget {
		if _, err := t.allocateNewChunkWithProfile(BlockGroupData|BlockGroupMetadata, targetProfile); err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
	}

	for _, re := range ordered {
		newAddr, _, err := t.allocRawDataExtent(re.rawBytes, re.hasCsum)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
		re.newBytenr = newAddr
	}

	subvolIDs := make([]uint64, 0, len(fs.subvols))
	for id := range fs.subvols {
		subvolIDs = append(subvolIDs, id)
	}
	sort.Slice(subvolIDs, func(i, j int) bool { return subvolIDs[i] < subvolIDs[j] })

	for _, svID := range subvolIDs {
		rootBytenr, ok := fs.liveSubvolRootLocked(svID)
		if !ok {
			continue
		}
		type pendingFix struct {
			key DiskKey
			fe  FileExtent
		}
		var fixes []pendingFix
		svMin := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
		svMax := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
		if err := fs.ScanRange(rootBytenr, svMin, svMax, func(item LeafItem) error {
			if item.Key.Type != ExtentDataKey {
				return nil
			}
			fe, err := ParseFileExtent(item.Key.Offset, item.Data)
			if err != nil {
				return err
			}
			if (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0 {
				if _, match := relocMap[fe.DiskBytenr]; match {
					fixes = append(fixes, pendingFix{key: item.Key, fe: fe})
				}
			}
			return nil
		}); err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
		ct, err := t.treeForReloc(svID)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
		for _, fx := range fixes {
			re := relocMap[fx.fe.DiskBytenr]
			origOffset := fx.fe.FileOffset - fx.fe.Offset
			oldAddr := fx.fe.DiskBytenr
			newFE := fx.fe
			newFE.DiskBytenr = re.newBytenr
			newFE.Generation = t.gen
			if err := ct.Put(fx.key, MarshalFileExtent(newFE)); err != nil {
				fs.rollbackFailedCommitLocked()
				return 0, false, err
			}
			t.queueDataRefAdd(re.newBytenr, re.length, svID, fx.key.ObjectID, origOffset)
			t.queueDataFree(oldAddr, re.length, svID, fx.key.ObjectID, origOffset)
		}
		if _, err := ct.relocateNodesInRange(bgStart, bgEnd); err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
	}

	seenOwners := make(map[uint64]bool)
	var auxOwners []uint64
	rtMin := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	rtMax := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
	if err := fs.ScanRange(fs.sb.Root, rtMin, rtMax, func(item LeafItem) error {
		if item.Key.Type != RootItemKey {
			return nil
		}
		oid := item.Key.ObjectID
		if seenOwners[oid] {
			return nil
		}
		seenOwners[oid] = true
		switch oid {
		case ExtentTreeObjectID, DevTreeObjectID, CsumTreeObjectID,
			UUIDTreeObjectID, FreeSpaceTreeObjectID, BlockGroupTreeObjectID, RaidStripeTreeObjectID, QuotaTreeObjectID:
			return nil
		default:
			if _, isSV := fs.subvols[oid]; !isSV {
				auxOwners = append(auxOwners, oid)
			}
		}
		return nil
	}); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, false, err
	}
	for _, oid := range auxOwners {
		ct, err := t.treeForReloc(oid)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
		if _, err := ct.relocateNodesInRange(bgStart, bgEnd); err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
	}

	otherTrees := []uint64{DevTreeObjectID, CsumTreeObjectID}
	if fs.hasUUIDTree {
		otherTrees = append(otherTrees, UUIDTreeObjectID)
	}
	if fs.hasRaidStripe {
		otherTrees = append(otherTrees, RaidStripeTreeObjectID)
	}
	if fs.hasQuotaTree {
		otherTrees = append(otherTrees, QuotaTreeObjectID)
	}
	if fs.hasBlockGroup {
		otherTrees = append(otherTrees, BlockGroupTreeObjectID)
	}
	if fs.hasFreeSpace {
		otherTrees = append(otherTrees, FreeSpaceTreeObjectID)
	}
	otherTrees = append(otherTrees, ExtentTreeObjectID, RootTreeObjectID)
	for _, owner := range otherTrees {
		ct, err := t.tree(owner)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
		if _, err := ct.relocateNodesInRange(bgStart, bgEnd); err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, false, err
		}
	}

	if err := t.commit(); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, false, err
	}
	fs.activeTx = nil

	curBG := fs.alloc.findBG(oldBG.Start)
	if curBG == nil || curBG.item.Used != 0 {
		return len(ordered), false, fmt.Errorf("btrfs: balance MIXED BG 0x%x still has %d bytes used after evacuation", oldBG.Start, curBG.item.Used)
	}
	if err := fs.removeEmptyBlockGroupWithConstraintsLocked(oldBG.Start, rc); err != nil {
		return len(ordered), false, err
	}
	return len(ordered), true, nil
}

// removeEmptyBlockGroupLocked deletes an empty, unpinned block group and its backing chunk,
// DEV_EXTENTs, FREE_SPACE_TREE entries, BLOCK_GROUP_ITEM, and DEV_ITEM.BytesUsed in one commit.
func (fs *FS) removeEmptyBlockGroupLocked(bgStart uint64) error {
	return fs.removeEmptyBlockGroupWithConstraintsLocked(bgStart, nil)
}

func (fs *FS) removeEmptyBlockGroupWithConstraintsLocked(bgStart uint64, rc *relocConstraints) error {
	if fs.needsDiskSync.Load() {
		if err := fs.devices.SyncAll(); err != nil {
			fs.recordStickyWriteError(err)
			return err
		}
		fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
	}
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		return err
	}
	bg := alloc.findBG(bgStart)
	if bg == nil {
		return nil
	}
	if bg.item.Used != 0 || len(bg.allocated) != 0 || len(bg.pinned) != 0 || len(bg.pinnedInFlight) != 0 || len(bg.pinnedAwaiting) != 0 {
		return fmt.Errorf("btrfs: cannot remove non-empty or pinned block group 0x%x (used=%d)", bgStart, bg.item.Used)
	}
	chunk, err := fs.chunks.FindChunk(bgStart, bg.item.Length)
	if err != nil {
		return err
	}
	bgItem := bg.item

	restoreNoAlloc := fs.applyNoAllocLocked(alloc, 0, rc)
	defer restoreNoAlloc()

	// Exclude from allocation during removal tx, and drop from alloc.groups before commit
	// so commit step 3d/3e does not re-create its BLOCK_GROUP_ITEM or FREE_SPACE_TREE entries.
	t, err := fs.beginTxLocked()
	if err != nil {
		return err
	}
	rc.applyToTx(t)
	fs.activeTx = t
	alloc.removeBG(bgStart)

	hasFST := (fs.sb.CompatROFlags&CompatROFreeSpaceTree != 0) &&
		(fs.sb.CompatROFlags&CompatROFreeSpaceTreeValid != 0) && fs.hasFreeSpace
	hasBGT := (fs.sb.CompatROFlags&CompatROBlockGroupTree != 0) && fs.hasBlockGroup

	// 1. Delete BLOCK_GROUP_ITEM from BLOCK_GROUP_TREE or EXTENT_TREE.
	bgTreeID := ExtentTreeObjectID
	if hasBGT {
		bgTreeID = BlockGroupTreeObjectID
	}
	bgTree, err := t.tree(bgTreeID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if _, err := bgTree.Delete(DiskKey{ObjectID: bgItem.Start, Type: BlockGroupItemKey, Offset: bgItem.Length}); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}

	// 2. Delete FREE_SPACE_INFO / FREE_SPACE_EXTENT / FREE_SPACE_BITMAP for this BG.
	if hasFST {
		fst, err := t.tree(FreeSpaceTreeObjectID)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		var toDel []DiskKey
		minKey := DiskKey{ObjectID: bgItem.Start, Type: 0, Offset: 0}
		maxKey := DiskKey{ObjectID: bgItem.Start + bgItem.Length - 1, Type: math.MaxUint8, Offset: math.MaxUint64}
		if err := fst.ScanRange(minKey, maxKey, func(item LeafItem) error {
			switch item.Key.Type {
			case FreeSpaceInfoKey, FreeSpaceExtentKey, FreeSpaceBitmapKey:
				toDel = append(toDel, item.Key)
			}
			return nil
		}); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		for _, k := range toDel {
			if _, err := fst.Delete(k); err != nil {
				fs.rollbackFailedCommitLocked()
				return err
			}
		}
	}

	// 3. Delete CHUNK_ITEM and decrement DEV_ITEM.BytesUsed in CHUNK_TREE.
	chunkTree, err := t.tree(ChunkTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if _, err := chunkTree.Delete(DiskKey{ObjectID: FirstChunkTreeObjectID, Type: ChunkItemKey, Offset: chunk.Logical}); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	stripeSize := ChunkStripeSize(chunk)
	freedByDev := make(map[uint64]uint64, len(chunk.Stripes))
	for _, s := range chunk.Stripes {
		freedByDev[s.DevID] += stripeSize
	}
	for devID, sub := range freedByDev {
		var di DevItem
		if m, ok := fs.devices.Member(devID); ok {
			if m.DevItem.BytesUsed >= sub {
				m.DevItem.BytesUsed -= sub
			} else {
				m.DevItem.BytesUsed = 0
			}
			di = m.DevItem
			if fs.allDevItems != nil {
				fs.allDevItems[devID] = di
			}
		} else if existing, ok := fs.allDevItems[devID]; ok {
			// Missing device during degraded `device remove missing` chunk evacuation.
			if existing.BytesUsed >= sub {
				existing.BytesUsed -= sub
			} else {
				existing.BytesUsed = 0
			}
			di = existing
			fs.allDevItems[devID] = di
		} else {
			fs.rollbackFailedCommitLocked()
			return fmt.Errorf("btrfs: missing devid=%d during chunk removal", devID)
		}
		devBuf := make([]byte, DevItemSize)
		PutDevItem(devBuf, di)
		if err := chunkTree.Put(DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: devID}, devBuf); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		if devID == fs.sb.DevItem.DevID {
			fs.sb.DevItem.BytesUsed = di.BytesUsed
		}
	}

	// 4. Delete DEV_EXTENTs from DEV_TREE.
	devTree, err := t.tree(DevTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	for _, s := range chunk.Stripes {
		if _, err := devTree.Delete(DiskKey{ObjectID: s.DevID, Type: DevExtentKey, Offset: s.Offset}); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
	}

	// 5. Remove from live ChunkMap and commit durably BEFORE resetting any freed physical SWR zones.
	fs.chunks.Remove(chunk.Logical)
	t.chunkTreeDirty = true
	if chunk.Type&BlockGroupSystem != 0 {
		t.sysChunkDirty = true
	}
	if err := t.commit(); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	fs.activeTx = nil

	// 6. On Zoned Btrfs, evict stale caches for the deleted logical span and reset write pointers on every
	// freed physical SWR zone AFTER the superblock removing this chunk is durably committed (100% crash-safe!).
	if fs.zoned {
		if fs.nodeCache != nil {
			fs.nodeCache.Clear()
		}
		if fs.compCache != nil {
			fs.compCache.Clear()
		}
		if end := chunk.Logical + chunk.Length; end > fs.highWaterLogical {
			fs.highWaterLogical = end
		}
		for _, s := range chunk.Stripes {
			dev, derr := fs.devices.Get(s.DevID)
			if derr != nil || dev.ReadOnly() {
				continue
			}
			zd, ok := blockdev.AsZoned(dev)
			if !ok {
				continue
			}
			zones, rerr := zd.ReportZones(s.Offset, 1)
			if rerr != nil || len(zones) == 0 || !zones[0].Type.IsSequential() {
				continue
			}
			if zones[0].Condition == blockdev.ZoneCondEmpty && zones[0].WritePointer == zones[0].Start {
				continue
			}
			if zerr := zd.ResetZone(s.Offset); zerr != nil {
				return fmt.Errorf("btrfs zoned: reset freed zone 0x%x on devid=%d: %w", s.Offset, s.DevID, zerr)
			}
			if fs.metrics != nil {
				fs.metrics.ZonedResets.Add(1)
			}
			if fs.opts.EventLog != nil {
				fs.opts.EventLog.LogZonedZoneReset(s.DevID, s.Offset, s.Offset/fs.zoneSize, "bg_reclaim")
			}
		}
		fs.refreshZonedActiveCount()
	}
	return nil
}

// relocateNodesInRange performs top-down COW relocation of every tree block in ct residing within [bgStart, bgEnd).
func (ct *cowTree) relocateNodesInRange(bgStart, bgEnd uint64) (bool, error) {
	if ct.root == 0 {
		return false, nil
	}
	hasRange := make(map[uint64]bool)
	var mark func(bytenr uint64) (bool, error)
	mark = func(bytenr uint64) (bool, error) {
		if v, ok := hasRange[bytenr]; ok {
			return v, nil
		}
		hit := bytenr >= bgStart && bytenr < bgEnd
		node, err := ct.readNode(bytenr)
		if err != nil {
			return false, err
		}
		if node.Header.Level > 0 {
			for _, kp := range node.KeyPtrs {
				childHit, err := mark(kp.BlockPtr)
				if err != nil {
					return false, err
				}
				if childHit {
					hit = true
				}
			}
		}
		hasRange[bytenr] = hit
		return hit, nil
	}

	rootHit, err := mark(ct.root)
	if err != nil || !rootHit {
		return false, err
	}

	var reloc func(bytenr uint64) (uint64, error)
	reloc = func(bytenr uint64) (uint64, error) {
		node, err := ct.cowNode(bytenr)
		if err != nil {
			return 0, err
		}
		if node.Header.Level > 0 {
			for i := range node.KeyPtrs {
				childPtr := node.KeyPtrs[i].BlockPtr
				if !hasRange[childPtr] {
					continue
				}
				newChild, err := reloc(childPtr)
				if err != nil {
					return 0, err
				}
				node.KeyPtrs[i].BlockPtr = newChild
				node.KeyPtrs[i].Generation = ct.tx.gen
			}
		}
		return node.Header.Bytenr, nil
	}

	newRoot, err := reloc(ct.root)
	if err != nil {
		return false, err
	}
	ct.root = newRoot
	return true, nil
}
