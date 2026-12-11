package btrfs

import (
	"bytes"
	"fmt"
	"math"
	"sort"
)

// ScrubReport summarizes a full metadata and data scrub pass across all device replicas
// and RAID5/6 parity stripes.
type ScrubReport struct {
	TreeBlocksScanned  int
	TreeCopiesChecked  int
	TreeErrorsFound    int
	TreeErrorsRepaired int
	TreeUnrepairable   int

	DataExtentsScanned int
	DataSectorsChecked int
	DataErrorsFound    int
	DataErrorsRepaired int
	DataUnrepairable   int

	ParityErrorsFound    int
	ParityErrorsRepaired int
	ParityUnrepairable   int
}

// TotalErrors returns the total number of corrupted replicas and parity blocks detected during scrub.
func (r ScrubReport) TotalErrors() int {
	return r.TreeErrorsFound + r.DataErrorsFound + r.ParityErrorsFound
}

// TotalRepaired returns the total number of corrupted replicas and parity blocks repaired during scrub.
func (r ScrubReport) TotalRepaired() int {
	return r.TreeErrorsRepaired + r.DataErrorsRepaired + r.ParityErrorsRepaired
}

// TotalUnrepairable returns the total number of corrupted blocks/sectors/parity with no recovery path.
func (r ScrubReport) TotalUnrepairable() int {
	return r.TreeUnrepairable + r.DataUnrepairable + r.ParityUnrepairable
}

func isCancelled(ch <-chan struct{}) bool {
	if ch == nil {
		return false
	}
	select {
	case <-ch:
		return true
	default:
		return false
	}
}

// Scrub scans every reachable B-tree metadata block and every allocated data extent across ALL
// physical replicas. When repair is true (requires a writable filesystem), corrupted replicas are
// overwritten from a verified healthy replica and synced to disk.
func (fs *FS) Scrub(repair bool) (ScrubReport, error) {
	return fs.ScrubWithControl(repair, nil, nil)
}

// ScrubWithControl executes online-safe scrub with strict commitMu -> mu -> wbMu locking,
// cooperative cancellation, and live progress reporting.
func (fs *FS) ScrubWithControl(repair bool, cancel <-chan struct{}, onProgress func(ScrubProgress)) (ScrubReport, error) {
	if repair && fs.readOnly {
		return ScrubReport{}, ErrReadOnlyFS
	}
	// Hold commitMu before mu (strict commitMu -> mu -> wbMu order) and drain any pending
	// writeback + deferred post_sb_sync before inspecting or repairing physical replicas.
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	if !fs.readOnly {
		if err := fs.getStickyWriteError(); err != nil {
			return ScrubReport{}, err
		}
		if err := fs.commitStagedAndDirtyUnderCommitMu(TriggerExplicitFlush, true); err != nil {
			return ScrubReport{}, err
		}
	}

	fs.mu.Lock()
	defer fs.mu.Unlock()

	if repair && fs.readOnly {
		return ScrubReport{}, ErrReadOnlyFS
	}
	if !fs.readOnly {
		if fs.hasDirtyLocked() {
			if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
				return ScrubReport{}, err
			}
		}
		if fs.needsDiskSync.Load() {
			if err := fs.devices.SyncAll(); err != nil {
				fs.recordStickyWriteError(err)
				return ScrubReport{}, err
			}
			fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
		}
	}

	// Disable silent read-time self-healing during scrub so read-only scrub reports
	// every corrupted replica accurately without mutating devices.
	prevSuppress := fs.suppressSelfHeal
	fs.suppressSelfHeal = true
	defer func() { fs.suppressSelfHeal = prevSuppress }()

	var rep ScrubReport
	healedDevs := make(map[uint64]struct{})
	zonedMetaReloc := make(map[uint64]int) // bgStart -> bad replica count to heal via COW relocation
	zonedDataReloc := make(map[uint64]int) // bgStart -> bad sector replica count to heal via COW relocation
	visitedTrees := make(map[uint64]bool)
	raid56TreeBlocks := make(map[uint64]TreeExpectation)

	nodeSize := uint64(fs.sb.NodeSize)
	sectorSize := uint64(fs.sb.SectorSize)
	metaUUID := fs.sb.EffectiveMetadataUUID()
	csumSz, err := CsumSize(fs.sb.CsumType)
	if err != nil {
		return rep, err
	}

	totalChunks := uint64(len(fs.chunks.Chunks()))
	if totalChunks == 0 {
		totalChunks = 1
	}
	var bytesScrubbed uint64
	emitProgress := func(left uint64) {
		if onProgress != nil {
			onProgress(ScrubProgress{
				TotalChunks:   totalChunks,
				ChunksLeft:    left,
				BytesScrubbed: bytesScrubbed,
				Report:        rep,
			})
		}
	}
	syncHealed := func() error {
		if repair && len(healedDevs) > 0 {
			for devID := range healedDevs {
				if dev, derr := fs.devices.Get(devID); derr == nil {
					if serr := dev.Sync(); serr != nil {
						return fmt.Errorf("btrfs: scrub repair sync devid=%d: %w", devID, serr)
					}
				}
			}
			if fs.nodeCache != nil {
				fs.nodeCache.Clear()
			}
			if fs.compCache != nil {
				fs.compCache.Clear()
			}
		}
		return nil
	}
	emitProgress(totalChunks)

	// scrubTreeBlock inspects every replica of metadata tree block logical against its expected
	// generation/level/first-key and repairs only from a verified replica matching expectation.
	// Tree blocks inside RAID5/6 chunks are recorded for the Full-Stripe parity scrub pass while
	// still being read/reconstructed in memory so all child pointers are traversed.
	scrubTreeBlock := func(logical uint64, exp TreeExpectation) (*TreeNode, error) {
		if ch, cerr := fs.chunks.FindChunk(logical, nodeSize); cerr == nil && IsRaid56Profile(ch.Type) {
			raid56TreeBlocks[logical] = exp
			buf := make([]byte, nodeSize)
			var parsed *TreeNode
			err := ReadRaid56Block(fs.devices, ch, logical, buf, func(b []byte) error {
				n, perr := ParseTreeNode(b, fs.sb.CsumType, metaUUID, logical)
				if perr != nil {
					return perr
				}
				if verr := validateTreeNodeExpectation(n, exp); verr != nil {
					return verr
				}
				parsed = n
				return nil
			}, false, nil)
			if err != nil {
				// Record unrecoverable error during Full-Stripe pass; still return nil here.
				return nil, nil
			}
			return parsed, nil
		}

		segs, err := fs.chunks.MapSegments(logical, nodeSize)
		if err != nil {
			return nil, err
		}
		rep.TreeBlocksScanned++

		// Standard tree blocks are <= StripeLen (64 KiB) and fit in a single MappedSegment.
		if len(segs) == 1 {
			seg := segs[0]
			var goodRaw []byte
			var goodNode *TreeNode
			var badTargets []PhysTarget
			ambiguousGen := false

			for _, tgt := range seg.Targets {
				rep.TreeCopiesChecked++
				dev, err := fs.devices.Get(tgt.DevID)
				if err != nil {
					rep.TreeErrorsFound++
					badTargets = append(badTargets, tgt)
					continue
				}
				buf := make([]byte, nodeSize)
				if _, err := dev.ReadAt(buf, tgt.Offset); err != nil {
					rep.TreeErrorsFound++
					badTargets = append(badTargets, tgt)
					continue
				}
				n, err := ParseTreeNode(buf, fs.sb.CsumType, metaUUID, logical)
				if err != nil {
					rep.TreeErrorsFound++
					badTargets = append(badTargets, tgt)
					continue
				}
				if verr := validateTreeNodeExpectation(n, exp); verr != nil {
					rep.TreeErrorsFound++
					badTargets = append(badTargets, tgt)
					continue
				}
				if goodNode == nil {
					goodNode = n
					goodRaw = buf
				} else if !exp.HasExpectedGen && n.Header.Generation != goodNode.Header.Generation {
					ambiguousGen = true
				}
			}

			if ambiguousGen {
				rep.TreeErrorsFound++
				rep.TreeUnrepairable++
			} else if len(badTargets) > 0 {
				if goodNode != nil {
					if repair {
						for _, bt := range badTargets {
							if dev, err := fs.devices.Get(bt.DevID); err == nil && !dev.ReadOnly() {
								if fs.zoned && isPhysicalOffsetSequential(dev, uint64(bt.Offset)) {
									if ch, cerr := fs.chunks.FindChunk(logical, nodeSize); cerr == nil && (ch.Type&BlockGroupSystem) == 0 {
										zonedMetaReloc[ch.Logical]++
									} else {
										rep.TreeUnrepairable++
									}
									continue
								}
								if _, werr := dev.WriteAt(goodRaw, bt.Offset); werr == nil {
									rep.TreeErrorsRepaired++
									healedDevs[bt.DevID] = struct{}{}
								} else {
									rep.TreeUnrepairable++
								}
							} else {
								rep.TreeUnrepairable++
							}
						}
					}
				} else {
					rep.TreeUnrepairable += len(badTargets)
				}
			}
			return goodNode, nil
		}

		// Multi-segment fallback (defensive).
		rep.TreeCopiesChecked++
		buf := make([]byte, nodeSize)
		var parsed *TreeNode
		err = ReadSegmentsWhole(fs.devices, segs, buf, func(b []byte) error {
			n, perr := ParseTreeNode(b, fs.sb.CsumType, metaUUID, logical)
			if perr != nil {
				return perr
			}
			if verr := validateTreeNodeExpectation(n, exp); verr != nil {
				return verr
			}
			parsed = n
			return nil
		}, false)
		if err != nil {
			rep.TreeErrorsFound++
			rep.TreeUnrepairable++
			return nil, nil
		}
		return parsed, nil
	}

	// Recursively walk and scrub every reachable tree block in a tree with full parent identity checks.
	var walkAndScrubTree func(bytenr uint64, exp TreeExpectation) error
	walkAndScrubTree = func(bytenr uint64, exp TreeExpectation) error {
		if isCancelled(cancel) {
			return ErrMaintenanceCancelled
		}
		if bytenr == 0 || visitedTrees[bytenr] {
			return nil
		}
		visitedTrees[bytenr] = true
		node, err := scrubTreeBlock(bytenr, exp)
		if err != nil {
			return err
		}
		bytesScrubbed += nodeSize
		if rep.TreeBlocksScanned%16 == 0 {
			emitProgress(totalChunks)
		}
		if node == nil {
			return nil
		}
		if node.Header.Level > 0 {
			for _, kp := range node.KeyPtrs {
				fk := kp.Key
				childExp := TreeExpectation{
					ExpectedLevel:    int(node.Header.Level) - 1,
					ExpectedGen:      kp.Generation,
					HasExpectedGen:   kp.Generation != 0,
					ExpectedFirstKey: &fk,
				}
				if err := walkAndScrubTree(kp.BlockPtr, childExp); err != nil {
					return err
				}
			}
		}
		return nil
	}

	// 1. Scrub all metadata trees with their authoritative root expectations.
	type scrubRootSpec struct {
		bytenr uint64
		exp    TreeExpectation
	}
	rootSpecFromRI := func(ri RootItem) scrubRootSpec {
		return scrubRootSpec{
			bytenr: ri.Bytenr,
			exp: TreeExpectation{
				ExpectedLevel:  int(ri.Level),
				ExpectedGen:    ri.Generation,
				HasExpectedGen: ri.Generation != 0,
			},
		}
	}
	rootsToScrub := []scrubRootSpec{
		{bytenr: fs.sb.Root, exp: TreeExpectation{ExpectedLevel: int(fs.sb.RootLevel), ExpectedGen: fs.sb.Generation, HasExpectedGen: fs.sb.Generation != 0}},
		{bytenr: fs.sb.ChunkRoot, exp: TreeExpectation{ExpectedLevel: int(fs.sb.ChunkRootLevel), ExpectedGen: fs.sb.ChunkRootGeneration, HasExpectedGen: fs.sb.ChunkRootGeneration != 0}},
		rootSpecFromRI(fs.extentRoot),
		rootSpecFromRI(fs.devRoot),
		rootSpecFromRI(fs.csumRoot),
	}
	if fs.hasUUIDTree {
		rootsToScrub = append(rootsToScrub, rootSpecFromRI(fs.uuidRoot))
	}
	if fs.hasFreeSpace {
		rootsToScrub = append(rootsToScrub, rootSpecFromRI(fs.freeSpaceRoot))
	}
	if fs.hasBlockGroup {
		rootsToScrub = append(rootsToScrub, rootSpecFromRI(fs.blockGroupRoot))
	}
	if fs.hasRaidStripe {
		rootsToScrub = append(rootsToScrub, rootSpecFromRI(fs.raidStripeRoot))
	}
	for _, ri := range fs.subvols {
		rootsToScrub = append(rootsToScrub, rootSpecFromRI(ri))
	}
	// Also discover any auxiliary roots (e.g. DATA_RELOC_TREE -7, QUOTA_TREE 8) from ROOT_TREE.
	if fs.sb.Root != 0 {
		rtMin := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
		rtMax := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
		_ = fs.ScanRange(fs.sb.Root, rtMin, rtMax, func(item LeafItem) error {
			if item.Key.Type != RootItemKey {
				return nil
			}
			if ri, err := ParseRootItem(item.Data); err == nil && ri.Bytenr != 0 {
				rootsToScrub = append(rootsToScrub, rootSpecFromRI(ri))
			}
			return nil
		})
	}
	for _, r := range rootsToScrub {
		if err := walkAndScrubTree(r.bytenr, r.exp); err != nil {
			_ = syncHealed()
			return rep, err
		}
	}

	// 2. Scrub all allocated data extents in EXTENT_TREE across every physical replica.
	//    Data extents belonging to RAID5/6 chunks are handed to the Full-Stripe parity pass below.
	type dataExtentSpan struct {
		bytenr uint64
		length uint64
	}
	var dataExtents []dataExtentSpan
	var raid56DataExtents []dataExtentSpan
	minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
	if fs.extentRoot.Bytenr != 0 {
		err := fs.ScanRange(fs.extentRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
			if item.Key.Type != ExtentItemKey {
				return nil
			}
			ei, err := ParseExtentItem(item.Key, item.Data, nodeSize)
			if err != nil {
				return err
			}
			if ei.Flags&ExtentFlagData != 0 {
				sp := dataExtentSpan{bytenr: ei.Bytenr, length: ei.Length}
				if ch, cerr := fs.chunks.FindChunk(ei.Bytenr, ei.Length); cerr == nil && IsRaid56Profile(ch.Type) {
					raid56DataExtents = append(raid56DataExtents, sp)
				} else {
					dataExtents = append(dataExtents, sp)
				}
			}
			return nil
		})
		if err != nil {
			_ = syncHealed()
			return rep, err
		}
	}

	csumRoot := fs.liveCsumRootLocked()
	totalExtents := len(dataExtents)
	for extIdx, ext := range dataExtents {
		if isCancelled(cancel) {
			_ = syncHealed()
			return rep, ErrMaintenanceCancelled
		}
		rep.DataExtentsScanned++
		bytesScrubbed += ext.length
		numSectors := int((ext.length + sectorSize - 1) / sectorSize)
		if numSectors == 0 || csumRoot == 0 {
			continue
		}
		expectedCsums, hasCsum, err := fs.lookupDataCsumsPartial(csumRoot, ext.bytenr, numSectors, csumSz)
		if err != nil {
			_ = syncHealed()
			return rep, err
		}

		segs, err := fs.mapLogicalForRead(ext.bytenr, ext.length)
		if err != nil {
			_ = syncHealed()
			return rep, err
		}

		for _, seg := range segs {
			numTargets := len(seg.Targets)
			// Read every physical replica for this segment.
			copies := make([][]byte, numTargets)
			readErrs := make([]error, numTargets)
			for ti, tgt := range seg.Targets {
				dev, err := fs.devices.Get(tgt.DevID)
				if err != nil {
					readErrs[ti] = err
					continue
				}
				buf := make([]byte, seg.Length)
				if _, err := dev.ReadAt(buf, tgt.Offset); err != nil {
					readErrs[ti] = err
					continue
				}
				copies[ti] = buf
			}

			// Check every sector in this segment across all replicas.
			for off := uint64(0); off < seg.Length; off += sectorSize {
				secIdx := int((seg.BufOff + off) / sectorSize)
				if secIdx >= len(hasCsum) || !hasCsum[secIdx] {
					// NODATASUM sector; no checksum to verify.
					continue
				}
				sLen := min(sectorSize, seg.Length-off)
				exp := expectedCsums[secIdx*csumSz : (secIdx+1)*csumSz]

				var goodSector []byte
				var badTargets []PhysTarget
				for ti, tgt := range seg.Targets {
					rep.DataSectorsChecked++
					if readErrs[ti] != nil || copies[ti] == nil {
						rep.DataErrorsFound++
						badTargets = append(badTargets, PhysTarget{DevID: tgt.DevID, Offset: tgt.Offset + int64(off)})
						continue
					}
					secSlice := copies[ti][off : off+sLen]
					if err := VerifyCsum(fs.sb.CsumType, secSlice, exp); err != nil {
						rep.DataErrorsFound++
						badTargets = append(badTargets, PhysTarget{DevID: tgt.DevID, Offset: tgt.Offset + int64(off)})
						continue
					}
					if goodSector == nil {
						goodSector = secSlice
					}
				}

				if len(badTargets) > 0 {
					if goodSector != nil {
						if repair {
							for _, bt := range badTargets {
								if dev, err := fs.devices.Get(bt.DevID); err == nil && !dev.ReadOnly() {
									if fs.zoned && isPhysicalOffsetSequential(dev, uint64(bt.Offset)) {
										if ch, cerr := fs.chunks.FindChunk(ext.bytenr, ext.length); cerr == nil {
											zonedDataReloc[ch.Logical]++
										} else {
											rep.DataUnrepairable++
										}
										continue
									}
									if _, werr := dev.WriteAt(goodSector, bt.Offset); werr == nil {
										rep.DataErrorsRepaired++
										healedDevs[bt.DevID] = struct{}{}
									} else {
										rep.DataUnrepairable++
									}
								} else {
									rep.DataUnrepairable++
								}
							}
						}
					} else {
						rep.DataUnrepairable += len(badTargets)
					}
				}
			}
		}

		if totalExtents > 0 && ((extIdx+1)%8 == 0 || extIdx+1 == totalExtents) {
			rem := uint64(totalExtents - (extIdx + 1))
			left := (rem * totalChunks) / uint64(totalExtents)
			emitProgress(left)
		}
	}

	// 3. Full-Stripe RAID5/6 scrub & repair pass across all RAID5/6 chunks (SYSTEM/METADATA/DATA/MIXED).
	if len(raid56TreeBlocks) > 0 || len(raid56DataExtents) > 0 {
		r56Data := make([]raid56DataExtentSpan, len(raid56DataExtents))
		for i, sp := range raid56DataExtents {
			r56Data[i] = raid56DataExtentSpan{bytenr: sp.bytenr, length: sp.length}
		}
		if err := fs.scrubRaid56ChunksLocked(
			raid56TreeBlocks, r56Data, csumRoot, csumSz, nodeSize, sectorSize, metaUUID,
			repair, cancel, healedDevs, &rep, &bytesScrubbed, func() { emitProgress(1) },
		); err != nil {
			_ = syncHealed()
			return rep, err
		}
	}

	if repair && fs.zoned && (len(zonedMetaReloc) > 0 || len(zonedDataReloc) > 0) {
		alloc, aerr := fs.ensureAllocatorLocked()
		if aerr != nil {
			return rep, aerr
		}
		for bgStart, cnt := range zonedDataReloc {
			bg := alloc.findBG(bgStart)
			if bg == nil {
				rep.DataUnrepairable += cnt
				continue
			}
			targetProf := bg.item.Flags & BlockGroupProfileMask
			if _, _, rerr := fs.relocateDataBGLocked(bg.item, targetProf); rerr == nil {
				rep.DataErrorsRepaired += cnt
			} else {
				rep.DataUnrepairable += cnt
			}
		}
		for bgStart, cnt := range zonedMetaReloc {
			bg := alloc.findBG(bgStart)
			if bg == nil {
				rep.TreeUnrepairable += cnt
				continue
			}
			targetProf := bg.item.Flags & BlockGroupProfileMask
			if _, rerr := fs.relocateMetaBGLocked(bg.item, targetProf); rerr == nil {
				rep.TreeErrorsRepaired += cnt
			} else {
				rep.TreeUnrepairable += cnt
			}
		}
		if fs.nodeCache != nil {
			fs.nodeCache.Clear()
		}
		if fs.compCache != nil {
			fs.compCache.Clear()
		}
	}

	if fs.metrics != nil {
		if rep.ParityErrorsFound > 0 {
			fs.metrics.Raid56ScrubParityErrors.Add(int64(rep.ParityErrorsFound))
		}
		if rep.ParityErrorsRepaired > 0 {
			fs.metrics.Raid56ScrubParityRepaired.Add(int64(rep.ParityErrorsRepaired))
		}
	}

	if err := syncHealed(); err != nil {
		return rep, err
	}
	emitProgress(0)

	return rep, nil
}

type raid56DataExtentSpan struct {
	bytenr uint64
	length uint64
}

type raid56UnitKind uint8

const (
	r56UnitNone raid56UnitKind = iota
	r56UnitTree
	r56UnitDataCsum
	r56UnitDataNoCsum
)

type raid56UnitMeta struct {
	kind    raid56UnitKind
	logical uint64
	treeExp TreeExpectation
	expCsum []byte
}

// scrubRaid56ChunksLocked scans every allocated Full Stripe of every RAID5/6 chunk, verifying:
//   - every reachable B-tree node (header checksum + bytenr/FSID + generation/level/firstKey),
//   - every allocated checksummed data sector (against CSUM_TREE), and
//   - P (and Q for RAID6) parity consistency across every allocated unit.
// When repair is true, reconstructs & writes back 1-disk (RAID5/6) or 2-disk (RAID6) corrupted
// data/metadata blocks AND repairs pure P / pure Q / P+Q parity corruption in place.
func (fs *FS) scrubRaid56ChunksLocked(
	treeBlocks map[uint64]TreeExpectation,
	dataExtents []raid56DataExtentSpan,
	csumRoot uint64,
	csumSz int,
	nodeSize, sectorSize uint64,
	metaUUID [16]byte,
	repair bool,
	cancel <-chan struct{},
	healedDevs map[uint64]struct{},
	rep *ScrubReport,
	bytesScrubbed *uint64,
	onStep func(),
) error {
	for _, ch := range fs.chunks.Chunks() {
		if !IsRaid56Profile(ch.Type) {
			continue
		}
		if isCancelled(cancel) {
			return ErrMaintenanceCancelled
		}
		nrData, err := Raid56DataStripes(ch)
		if err != nil {
			return err
		}
		nrParity := Raid56ParityCount(ch.Type)
		sl := ch.StripeLen
		if sl == 0 {
			sl = defaultStripe
		}
		fullLen := uint64(nrData) * sl

		// Choose verification unit matching chunk type:
		//   - DATA / MIXED (in mixed-bg, nodeSize == sectorSize): sectorSize
		//   - Pure METADATA / SYSTEM: nodeSize
		unitSize := nodeSize
		if (ch.Type & BlockGroupData) != 0 {
			unitSize = sectorSize
		}
		if unitSize == 0 || sl%unitSize != 0 {
			unitSize = sectorSize
		}
		unitsPerStripe := int(sl / unitSize)

		// Map active stripeNr -> [nrData][unitsPerStripe]raid56UnitMeta.
		active := make(map[uint64][][]raid56UnitMeta)
		getStripeUnits := func(stripeNr uint64) [][]raid56UnitMeta {
			u, ok := active[stripeNr]
			if !ok {
				u = make([][]raid56UnitMeta, nrData)
				for j := 0; j < nrData; j++ {
					u[j] = make([]raid56UnitMeta, unitsPerStripe)
				}
				active[stripeNr] = u
			}
			return u
		}

		chEnd := ch.Logical + ch.Length
		for bytenr, exp := range treeBlocks {
			if bytenr < ch.Logical || bytenr+nodeSize > chEnd {
				continue
			}
			rel := bytenr - ch.Logical
			stripeNr := rel / fullLen
			inFull := rel % fullLen
			dataSlot := int(inFull / sl)
			unitIdx := int((inFull % sl) / unitSize)
			getStripeUnits(stripeNr)[dataSlot][unitIdx] = raid56UnitMeta{
				kind:    r56UnitTree,
				logical: bytenr,
				treeExp: exp,
			}
		}

		for _, ext := range dataExtents {
			if ext.bytenr < ch.Logical || ext.bytenr+ext.length > chEnd {
				continue
			}
			rep.DataExtentsScanned++
			numSectors := int((ext.length + sectorSize - 1) / sectorSize)
			var expCsums []byte
			var hasCsum []bool
			if numSectors > 0 && csumRoot != 0 {
				expCsums, hasCsum, err = fs.lookupDataCsumsPartial(csumRoot, ext.bytenr, numSectors, csumSz)
				if err != nil {
					return err
				}
			}
			for s := 0; s < numSectors; s++ {
				secLogical := ext.bytenr + uint64(s)*sectorSize
				rel := secLogical - ch.Logical
				stripeNr := rel / fullLen
				inFull := rel % fullLen
				dataSlot := int(inFull / sl)
				unitIdx := int((inFull % sl) / unitSize)
				um := raid56UnitMeta{kind: r56UnitDataNoCsum, logical: secLogical}
				if s < len(hasCsum) && hasCsum[s] {
					um.kind = r56UnitDataCsum
					um.expCsum = expCsums[s*csumSz : (s+1)*csumSz]
				}
				getStripeUnits(stripeNr)[dataSlot][unitIdx] = um
			}
		}

		if len(active) == 0 {
			continue
		}

		stripeNrs := make([]uint64, 0, len(active))
		for sn := range active {
			stripeNrs = append(stripeNrs, sn)
		}
		sort.Slice(stripeNrs, func(i, j int) bool { return stripeNrs[i] < stripeNrs[j] })

		totalSlots := nrData + nrParity
		slotP := nrData
		slotQ := nrData + 1
		dataBufs := make([][]byte, nrData)
		for j := 0; j < nrData; j++ {
			dataBufs[j] = make([]byte, sl)
		}
		pBuf := make([]byte, sl)
		var qBuf []byte
		if nrParity == 2 {
			qBuf = make([]byte, sl)
		}
		expP := make([]byte, unitSize)
		expQ := make([]byte, unitSize)
		recA := make([]byte, unitSize)
		recB := make([]byte, unitSize)
		uData := make([][]byte, nrData)
		merged := make([][]byte, nrData)

		for idx, stripeNr := range stripeNrs {
			if isCancelled(cancel) {
				return ErrMaintenanceCancelled
			}
			rfs, err := MapRaid56FullStripe(ch, stripeNr)
			if err != nil {
				return err
			}
			ioErr := make([]bool, totalSlots)
			devMissing := make([]bool, totalSlots)
			for j := 0; j < nrData; j++ {
				dev, derr := fs.devices.Get(rfs.Data[j].DevID)
				if derr != nil {
					ioErr[j] = true
					devMissing[j] = true
					continue
				}
				if _, rerr := dev.ReadAt(dataBufs[j], rfs.Data[j].PhysOff); rerr != nil {
					ioErr[j] = true
				}
			}
			if dev, derr := fs.devices.Get(rfs.P.DevID); derr != nil {
				ioErr[slotP] = true
				devMissing[slotP] = true
			} else if _, rerr := dev.ReadAt(pBuf, rfs.P.PhysOff); rerr != nil {
				ioErr[slotP] = true
			}
			if nrParity == 2 {
				if dev, derr := fs.devices.Get(rfs.Q.DevID); derr != nil {
					ioErr[slotQ] = true
					devMissing[slotQ] = true
				} else if _, rerr := dev.ReadAt(qBuf, rfs.Q.PhysOff); rerr != nil {
					ioErr[slotQ] = true
				}
			}
			*bytesScrubbed += uint64(totalSlots) * sl

			stripeUnits := active[stripeNr]
			for uIdx := 0; uIdx < unitsPerStripe; uIdx++ {
				hasAlloc := false
				for j := 0; j < nrData; j++ {
					if stripeUnits[j][uIdx].kind != r56UnitNone {
						hasAlloc = true
						break
					}
				}
				if !hasAlloc {
					continue
				}

				off := uint64(uIdx) * unitSize
				for j := 0; j < nrData; j++ {
					uData[j] = dataBufs[j][off : off+unitSize]
				}
				uP := pBuf[off : off+unitSize]
				var uQ []byte
				if nrParity == 2 {
					uQ = qBuf[off : off+unitSize]
				}

				verifySlot := func(j int, cand []byte) bool {
					um := stripeUnits[j][uIdx]
					switch um.kind {
					case r56UnitTree:
						n, perr := ParseTreeNode(cand, fs.sb.CsumType, metaUUID, um.logical)
						if perr != nil {
							return false
						}
						return validateTreeNodeExpectation(n, um.treeExp) == nil
					case r56UnitDataCsum:
						return VerifyCsum(fs.sb.CsumType, cand, um.expCsum) == nil
					default:
						return true
					}
				}
				recordErr := func(j int) {
					if stripeUnits[j][uIdx].kind == r56UnitTree {
						rep.TreeErrorsFound++
					} else {
						rep.DataErrorsFound++
					}
				}
				recordRepaired := func(j int) {
					if stripeUnits[j][uIdx].kind == r56UnitTree {
						rep.TreeErrorsRepaired++
					} else {
						rep.DataErrorsRepaired++
					}
				}
				recordUnrep := func(j int) {
					if stripeUnits[j][uIdx].kind == r56UnitTree {
						rep.TreeUnrepairable++
					} else {
						rep.DataUnrepairable++
					}
				}
				writeSlot := func(loc Raid56StripeLoc, data []byte) bool {
					dev, derr := fs.devices.Get(loc.DevID)
					if derr != nil || dev.ReadOnly() {
						return false
					}
					if _, werr := dev.WriteAt(data, loc.PhysOff+int64(off)); werr != nil {
						return false
					}
					healedDevs[loc.DevID] = struct{}{}
					return true
				}

				var badData []int
				for j := 0; j < nrData; j++ {
					um := stripeUnits[j][uIdx]
					if um.kind == r56UnitTree {
						rep.TreeBlocksScanned++
						rep.TreeCopiesChecked++
					} else if um.kind == r56UnitDataCsum {
						rep.DataSectorsChecked++
					}
					if ioErr[j] {
						badData = append(badData, j)
					} else if (um.kind == r56UnitTree || um.kind == r56UnitDataCsum) && !verifySlot(j, uData[j]) {
						badData = append(badData, j)
					}
				}

				switch len(badData) {
				case 0:
					// All allocated data/tree slots passed checks; verify P (and Q) parity!
					if nrParity == 1 {
						_ = GenRaid5Parity(uData, expP)
						if ioErr[slotP] || !bytes.Equal(uP, expP) {
							rep.ParityErrorsFound++
							if repair {
								if !devMissing[slotP] && writeSlot(rfs.P, expP) {
									rep.ParityErrorsRepaired++
								} else {
									rep.ParityUnrepairable++
								}
							}
						}
					} else {
						_ = GenRaid6Parity(uData, expP, expQ)
						pOK := !ioErr[slotP] && bytes.Equal(uP, expP)
						qOK := !ioErr[slotQ] && bytes.Equal(uQ, expQ)
						if pOK && qOK {
							continue
						}
						if !pOK && qOK {
							// Q agrees with all data slots -> strictly P is corrupted.
							rep.ParityErrorsFound++
							if repair {
								if !devMissing[slotP] && writeSlot(rfs.P, expP) {
									rep.ParityErrorsRepaired++
								} else {
									rep.ParityUnrepairable++
								}
							}
						} else if pOK && !qOK {
							// P agrees with all data slots -> strictly Q is corrupted.
							rep.ParityErrorsFound++
							if repair {
								if !devMissing[slotQ] && writeSlot(rfs.Q, expQ) {
									rep.ParityErrorsRepaired++
								} else {
									rep.ParityUnrepairable++
								}
							}
						} else {
							// Both P and Q disagree with data: check if a single unchecksummed data slot
							// explains both syndromes (while P & Q are healthy); otherwise both P and Q are bad.
							uniqueUnverified := -1
							var uniqueRec []byte
							if !ioErr[slotP] && !ioErr[slotQ] {
								matches := 0
								for u := 0; u < nrData; u++ {
									k := stripeUnits[u][uIdx].kind
									if k != r56UnitNone && k != r56UnitDataNoCsum {
										continue
									}
									if RecoverRaid5Single(uData, uP, u, recA) != nil {
										continue
									}
									copy(merged, uData)
									merged[u] = recA
									_ = GenRaid6Parity(merged, recB, expQ)
									if bytes.Equal(expQ, uQ) {
										matches++
										uniqueUnverified = u
										uniqueRec = append([]byte(nil), recA...)
									}
								}
								if matches != 1 {
									uniqueUnverified = -1
								}
							}
							if uniqueUnverified >= 0 {
								recordErr(uniqueUnverified)
								if repair {
									if !devMissing[uniqueUnverified] && writeSlot(rfs.Data[uniqueUnverified], uniqueRec) {
										recordRepaired(uniqueUnverified)
									} else {
										recordUnrep(uniqueUnverified)
									}
								}
							} else {
								// Recompute exact P & Q from verified data slots and repair both!
								_ = GenRaid6Parity(uData, expP, expQ)
								rep.ParityErrorsFound += 2
								if repair {
									if !devMissing[slotP] && writeSlot(rfs.P, expP) {
										rep.ParityErrorsRepaired++
									} else {
										rep.ParityUnrepairable++
									}
									if !devMissing[slotQ] && writeSlot(rfs.Q, expQ) {
										rep.ParityErrorsRepaired++
									} else {
										rep.ParityUnrepairable++
									}
								}
							}
						}
					}

				case 1:
					badA := badData[0]
					recordErr(badA)
					if nrParity == 1 {
						if ioErr[slotP] {
							rep.ParityErrorsFound++
							recordUnrep(badA)
							rep.ParityUnrepairable++
							continue
						}
						if RecoverRaid5Single(uData, uP, badA, recA) == nil && verifySlot(badA, recA) {
							if repair {
								if !devMissing[badA] && writeSlot(rfs.Data[badA], recA) {
									recordRepaired(badA)
								} else {
									recordUnrep(badA)
								}
							}
						} else {
							recordUnrep(badA)
						}
					} else {
						// RAID6 single bad data slot: try P-recovery first, then Q-only (Data+P dual), then Data+unchecksummed.
						repairedA := false
						if !ioErr[slotP] && RecoverRaid5Single(uData, uP, badA, recA) == nil && verifySlot(badA, recA) {
							repairedA = true
							if repair {
								if !devMissing[badA] && writeSlot(rfs.Data[badA], recA) {
									recordRepaired(badA)
								} else {
									recordUnrep(badA)
								}
							}
							// Check whether Q is also corrupted alongside badA!
							copy(merged, uData)
							merged[badA] = recA
							_ = GenRaid6Parity(merged, expP, expQ)
							if ioErr[slotQ] || !bytes.Equal(uQ, expQ) {
								rep.ParityErrorsFound++
								if repair {
									if !devMissing[slotQ] && writeSlot(rfs.Q, expQ) {
										rep.ParityErrorsRepaired++
									} else {
										rep.ParityUnrepairable++
									}
								}
							}
						} else if !ioErr[slotQ] && RecoverRaid6Dual(uData, uP, uQ, badA, slotP, recA, recB) == nil && verifySlot(badA, recA) {
							// Both badA and P were corrupted; Q recovered both!
							repairedA = true
							rep.ParityErrorsFound++
							if repair {
								if !devMissing[badA] && writeSlot(rfs.Data[badA], recA) {
									recordRepaired(badA)
								} else {
									recordUnrep(badA)
								}
								if !devMissing[slotP] && writeSlot(rfs.P, recB) {
									rep.ParityErrorsRepaired++
								} else {
									rep.ParityUnrepairable++
								}
							}
						} else if !ioErr[slotP] && !ioErr[slotQ] {
							// Try badA + another unchecksummed data slot.
							for u := 0; u < nrData; u++ {
								if u == badA {
									continue
								}
								k := stripeUnits[u][uIdx].kind
								if k != r56UnitNone && k != r56UnitDataNoCsum {
									continue
								}
								fa, fb := badA, u
								if fa > fb {
									fa, fb = fb, fa
								}
								if RecoverRaid6Dual(uData, uP, uQ, fa, fb, recA, recB) != nil {
									continue
								}
								candBad, candU := recA, recB
								if fb == badA {
									candBad, candU = recB, recA
								}
								if verifySlot(badA, candBad) {
									repairedA = true
									recordErr(u)
									if repair {
										if !devMissing[badA] && writeSlot(rfs.Data[badA], candBad) {
											recordRepaired(badA)
										} else {
											recordUnrep(badA)
										}
										if !devMissing[u] && writeSlot(rfs.Data[u], candU) {
											recordRepaired(u)
										} else {
											recordUnrep(u)
										}
									}
									break
								}
							}
						}
						if !repairedA {
							recordUnrep(badA)
						}
					}

				case 2:
					badA, badB := badData[0], badData[1]
					recordErr(badA)
					recordErr(badB)
					if nrParity < 2 || ioErr[slotP] || ioErr[slotQ] {
						recordUnrep(badA)
						recordUnrep(badB)
						continue
					}
					if RecoverRaid6Dual(uData, uP, uQ, badA, badB, recA, recB) == nil &&
						verifySlot(badA, recA) && verifySlot(badB, recB) {
						if repair {
							if !devMissing[badA] && writeSlot(rfs.Data[badA], recA) {
								recordRepaired(badA)
							} else {
								recordUnrep(badA)
							}
							if !devMissing[badB] && writeSlot(rfs.Data[badB], recB) {
								recordRepaired(badB)
							} else {
								recordUnrep(badB)
							}
						}
					} else {
						recordUnrep(badA)
						recordUnrep(badB)
					}

				default:
					for _, b := range badData {
						recordErr(b)
						recordUnrep(b)
					}
				}
			}

			if onStep != nil && (idx+1)%8 == 0 {
				onStep()
			}
		}
	}
	return nil
}

// lookupDataCsumsPartial looks up CSUM_TREE checksums for numSectors starting at logical,
// returning both the checksum bytes and a per-sector presence mask (false for NODATASUM sectors).
func (fs *FS) lookupDataCsumsPartial(csumRoot, logical uint64, numSectors, csumSz int) ([]byte, []bool, error) {
	sectorSize := uint64(fs.sb.SectorSize)
	out := make([]byte, numSectors*csumSz)
	filled := make([]bool, numSectors)
	endAddr := logical + uint64(numSectors)*sectorSize
	filledCount := 0

	fillFromItem := func(item LeafItem) {
		if item.Key.ObjectID != ExtentCsumObjectID || item.Key.Type != ExtentCsumKey {
			return
		}
		itemStart := item.Key.Offset
		itemSectors := uint64(len(item.Data) / csumSz)
		itemEnd := itemStart + itemSectors*sectorSize
		if itemEnd <= logical || itemStart >= endAddr {
			return
		}
		ovStart := max(itemStart, logical)
		ovEnd := min(itemEnd, endAddr)
		srcOff := int((ovStart-itemStart)/sectorSize) * csumSz
		dstOff := int((ovStart-logical)/sectorSize) * csumSz
		cnt := int((ovEnd - ovStart) / sectorSize)
		copy(out[dstOff:dstOff+cnt*csumSz], item.Data[srcOff:srcOff+cnt*csumSz])
		baseIdx := int((ovStart - logical) / sectorSize)
		for i := 0; i < cnt; i++ {
			if !filled[baseIdx+i] {
				filled[baseIdx+i] = true
				filledCount++
			}
		}
	}

	if prev, ok, err := fs.SearchLower(csumRoot, DiskKey{
		ObjectID: ExtentCsumObjectID,
		Type:     ExtentCsumKey,
		Offset:   logical,
	}); err != nil {
		return nil, nil, err
	} else if ok {
		fillFromItem(prev)
		if filledCount == numSectors {
			return out, filled, nil
		}
	}

	if endAddr > logical+1 {
		minKey := DiskKey{ObjectID: ExtentCsumObjectID, Type: ExtentCsumKey, Offset: logical + 1}
		maxKey := DiskKey{ObjectID: ExtentCsumObjectID, Type: ExtentCsumKey, Offset: endAddr - 1}
		if err := fs.ScanRange(csumRoot, minKey, maxKey, func(item LeafItem) error {
			fillFromItem(item)
			if filledCount == numSectors {
				return errStopScan
			}
			return nil
		}); err != nil {
			return nil, nil, err
		}
	}
	return out, filled, nil
}
