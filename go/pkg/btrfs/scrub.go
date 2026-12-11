package btrfs

import (
	"fmt"
	"math"
)

// ScrubReport summarizes a full metadata and data scrub pass across all device replicas.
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
}

// TotalErrors returns the total number of corrupted replicas detected during scrub.
func (r ScrubReport) TotalErrors() int {
	return r.TreeErrorsFound + r.DataErrorsFound
}

// TotalRepaired returns the total number of corrupted replicas repaired during scrub.
func (r ScrubReport) TotalRepaired() int {
	return r.TreeErrorsRepaired + r.DataErrorsRepaired
}

// TotalUnrepairable returns the total number of corrupted blocks/sectors with no healthy replica.
func (r ScrubReport) TotalUnrepairable() int {
	return r.TreeUnrepairable + r.DataUnrepairable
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
	visitedTrees := make(map[uint64]bool)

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
	scrubTreeBlock := func(logical uint64, exp TreeExpectation) (*TreeNode, error) {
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
	type dataExtentSpan struct {
		bytenr uint64
		length uint64
	}
	var dataExtents []dataExtentSpan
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
				dataExtents = append(dataExtents, dataExtentSpan{bytenr: ei.Bytenr, length: ei.Length})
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

	if err := syncHealed(); err != nil {
		return rep, err
	}
	emitProgress(0)

	return rep, nil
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
