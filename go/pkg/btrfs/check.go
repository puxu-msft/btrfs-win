package btrfs

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"math"
	"runtime"
	"sort"
	"sync"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

// CheckOptions configures an offline deep filesystem check and optional safe in-place repair.
type CheckOptions struct {
	Repair    bool // Safely repair deterministically recomputable metadata and redundant replicas
	CheckData bool // Verify all file data sectors against CSUM_TREE across all replicas
}

// CheckIssue describes a single detected inconsistency or corruption.
type CheckIssue struct {
	Category string // superblock | chunk | tree | extent | fst | csum | fs
	Message  string
	Repaired bool
}

// CheckReport summarizes all 7 consistency dimensions checked by FS.Check.
type CheckReport struct {
	SuperblocksChecked int
	ChunksChecked      int
	TreeBlocksChecked  int
	TreeCopiesChecked  int
	ExtentsChecked     int
	BlockGroupsChecked int
	FSTGroupsChecked   int
	CsumExtentsChecked int
	DataSectorsChecked int
	SubvolsChecked     int
	InodesChecked      int

	Errors    int
	Repaired  int
	Remaining int
	Issues    []CheckIssue
}

func (r *CheckReport) addIssue(category, msg string, repaired bool) {
	r.Errors++
	if repaired {
		r.Repaired++
	} else {
		r.Remaining++
	}
	r.Issues = append(r.Issues, CheckIssue{
		Category: category,
		Message:  msg,
		Repaired: repaired,
	})
}

type inodeRepairSpec struct {
	subvolID  uint64
	ino       uint64
	fixNLink  bool
	wantNLink uint32
	fixNBytes bool
	wantNByte uint64
	fixSize   bool
	wantSize  uint64
}

// Check performs a pure-Go 7-dimension offline Btrfs integrity check (and optional safe in-place repair)
// without requiring Linux btrfs-progs:
//  1. Superblock mirrors (all valid offsets across all member devices)
//  2. Chunk / Dev reconciliation (sys_chunk_array, CHUNK_ITEM stripes, DEV_EXTENTs, DEV_ITEM.bytes_used)
//  3. Full B-tree structural validation across all trees and all physical replicas
//  4. Extent Tree & Block Group reconciliation (refcounts, bounds, overlaps, BG.used, SB.bytes_used)
//  5. Free Space Tree reconciliation (extents and bitmaps vs EXTENT_TREE complement)
//  6. CSUM_TREE coverage and optional (-data) per-sector data replica verification
//  7. FS trees (all subvolumes/snapshots) metadata reconciliation (nlink, DIR_ITEM<->DIR_INDEX, dir size, nbytes, extent overlaps, ROOT_REF<->ROOT_BACKREF)
func (fs *FS) Check(opts CheckOptions) (CheckReport, error) {
	if opts.Repair && fs.readOnly {
		return CheckReport{}, ErrReadOnlyFS
	}
	if opts.Repair && fs.degraded {
		return CheckReport{}, fmt.Errorf("btrfs: check -repair is not allowed on a degraded volume; run 'device remove missing' first")
	}
	if !fs.readOnly {
		// Hold commitMu across Check/repair (strict commitMu -> fs.mu order) so no background
		// decoupled commit can publish provisional roots between the initial flush and fs.mu.Lock().
		fs.commitMu.Lock()
		defer fs.commitMu.Unlock()
		if err := fs.getStickyWriteError(); err != nil {
			return CheckReport{}, err
		}
		if err := fs.commitStagedAndDirtyUnderCommitMu(TriggerExplicitFlush, true); err != nil {
			return CheckReport{}, err
		}
	}

	fs.mu.Lock()
	defer fs.mu.Unlock()
	if !fs.readOnly && fs.needsDiskSync.Load() {
		if err := fs.devices.SyncAll(); err != nil {
			fs.recordStickyWriteError(err)
			return CheckReport{}, err
		}
		fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
	}

	prevSuppress := fs.suppressSelfHeal
	fs.suppressSelfHeal = true
	defer func() { fs.suppressSelfHeal = prevSuppress }()

	var rep CheckReport
	healedDevs := make(map[uint64]struct{})
	nodeSize := uint64(fs.sb.NodeSize)
	sectorSize := uint64(fs.sb.SectorSize)
	metaUUID := fs.sb.EffectiveMetadataUUID()
	csumSz, err := CsumSize(fs.sb.CsumType)
	if err != nil {
		return rep, err
	}

	// Repair intents collected across dimensions and applied atomically in a single COW transaction.
	devBytesUsedFix := make(map[uint64]uint64)
	dirtyBGs := make(map[uint64]bool)
	needSBBytesUsedFix := false
	var inodeFixes []inodeRepairSpec

	// =========================================================================
	// Dimension 1: Superblock mirrors across all devices & valid offsets
	// =========================================================================
	authSB := *fs.sb
	for _, m := range fs.devices.Members() {
		if fs.zoned {
			zd, ok := blockdev.AsZoned(m.Dev)
			if !ok {
				rep.addIssue("superblock", fmt.Sprintf("devid=%d is not a ZonedDevice on zoned filesystem", m.DevItem.DevID), false)
				continue
			}
			for mirror := 0; mirror < len(SuperblockOffsets); mirror++ {
				parsed, exists, rerr := readZonedSuperblockMirror(m.Dev, zd, mirror)
				if !exists {
					continue
				}
				rep.SuperblocksChecked++
				var mirrorErr string
				if rerr != nil {
					mirrorErr = fmt.Sprintf("devid=%d zoned superblock mirror %d invalid: %v", m.DevItem.DevID, mirror, rerr)
				} else {
					var diffs []string
					if parsed.FSID != authSB.FSID {
						diffs = append(diffs, fmt.Sprintf("fsid mismatch (%s != %s)", FormatUUID(parsed.FSID), FormatUUID(authSB.FSID)))
					}
					if parsed.Generation != authSB.Generation {
						diffs = append(diffs, fmt.Sprintf("generation %d != %d", parsed.Generation, authSB.Generation))
					}
					if parsed.Root != authSB.Root {
						diffs = append(diffs, fmt.Sprintf("root 0x%x != 0x%x", parsed.Root, authSB.Root))
					}
					if parsed.ChunkRoot != authSB.ChunkRoot {
						diffs = append(diffs, fmt.Sprintf("chunk_root 0x%x != 0x%x", parsed.ChunkRoot, authSB.ChunkRoot))
					}
					if parsed.TotalBytes != authSB.TotalBytes {
						diffs = append(diffs, fmt.Sprintf("total_bytes %d != %d", parsed.TotalBytes, authSB.TotalBytes))
					}
					if parsed.BytesUsed != authSB.BytesUsed {
						diffs = append(diffs, fmt.Sprintf("bytes_used %d != %d", parsed.BytesUsed, authSB.BytesUsed))
					}
					if parsed.DevItem.DevID != m.DevItem.DevID {
						diffs = append(diffs, fmt.Sprintf("devid %d != %d", parsed.DevItem.DevID, m.DevItem.DevID))
					}
					if len(diffs) > 0 {
						mirrorErr = fmt.Sprintf("devid=%d zoned superblock mirror %d out of sync: %v", m.DevItem.DevID, mirror, diffs)
					}
				}
				if mirrorErr != "" {
					rep.addIssue("superblock", mirrorErr, false)
				}
			}
			continue
		}
		devSize := m.Dev.Size()
		if m.DevItem.TotalBytes > 0 && int64(m.DevItem.TotalBytes) < devSize {
			devSize = int64(m.DevItem.TotalBytes)
		}
		for _, sbOff := range SuperblockOffsets {
			if sbOff+SuperblockSize > devSize {
				continue
			}
			rep.SuperblocksChecked++
			raw := make([]byte, SuperblockSize)
			var mirrorErr string
			if _, rerr := m.Dev.ReadAt(raw, sbOff); rerr != nil {
				mirrorErr = fmt.Sprintf("devid=%d superblock at 0x%x read failed: %v", m.DevItem.DevID, sbOff, rerr)
			} else if parsed, perr := ParseSuperblock(raw, uint64(sbOff)); perr != nil {
				mirrorErr = fmt.Sprintf("devid=%d superblock at 0x%x corrupt: %v", m.DevItem.DevID, sbOff, perr)
			} else {
				var diffs []string
				if parsed.FSID != authSB.FSID {
					diffs = append(diffs, fmt.Sprintf("fsid mismatch (%s != %s)", FormatUUID(parsed.FSID), FormatUUID(authSB.FSID)))
				}
				if parsed.Generation != authSB.Generation {
					diffs = append(diffs, fmt.Sprintf("generation %d != %d", parsed.Generation, authSB.Generation))
				}
				if parsed.Root != authSB.Root {
					diffs = append(diffs, fmt.Sprintf("root 0x%x != 0x%x", parsed.Root, authSB.Root))
				}
				if parsed.ChunkRoot != authSB.ChunkRoot {
					diffs = append(diffs, fmt.Sprintf("chunk_root 0x%x != 0x%x", parsed.ChunkRoot, authSB.ChunkRoot))
				}
				if parsed.TotalBytes != authSB.TotalBytes {
					diffs = append(diffs, fmt.Sprintf("total_bytes %d != %d", parsed.TotalBytes, authSB.TotalBytes))
				}
				if parsed.BytesUsed != authSB.BytesUsed {
					diffs = append(diffs, fmt.Sprintf("bytes_used %d != %d", parsed.BytesUsed, authSB.BytesUsed))
				}
				if parsed.DevItem.DevID != m.DevItem.DevID {
					diffs = append(diffs, fmt.Sprintf("devid %d != %d", parsed.DevItem.DevID, m.DevItem.DevID))
				}
				if len(diffs) > 0 {
					mirrorErr = fmt.Sprintf("devid=%d superblock at 0x%x out of sync: %v", m.DevItem.DevID, sbOff, diffs)
				}
			}

			if mirrorErr != "" {
				repaired := false
				if opts.Repair && !m.Dev.ReadOnly() {
					fixSB := authSB
					fixSB.DevItem = m.DevItem
					if marshaled, merr := fixSB.Marshal(uint64(sbOff)); merr == nil {
						if _, werr := m.Dev.WriteAt(marshaled, sbOff); werr == nil {
							repaired = true
							healedDevs[m.DevItem.DevID] = struct{}{}
						}
					}
				}
				rep.addIssue("superblock", mirrorErr, repaired)
			}
		}
	}

	// =========================================================================
	// Dimension 3 (run early so corrupted tree replicas are healed before scans):
	// Full B-tree structural validation across ALL trees & ALL physical replicas
	// =========================================================================
	visitedTrees := make(map[uint64]*TreeNode)
	reachableTreeBlocks := make(map[uint64]uint8) // bytenr -> level

	checkTreeBlock := func(logical uint64, expectedLevel int, expectedGen uint64, hasExpectedGen bool, expectedFirstKey *DiskKey) (*TreeNode, error) {
		ch, chErr := fs.chunks.FindChunk(logical, nodeSize)
		if chErr != nil {
			rep.addIssue("tree", fmt.Sprintf("tree block 0x%x chunk map failed: %v", logical, chErr), false)
			return nil, chErr
		}
		rep.TreeBlocksChecked++

		exp := TreeExpectation{
			ExpectedLevel:    expectedLevel,
			ExpectedGen:      expectedGen,
			HasExpectedGen:   hasExpectedGen,
			ExpectedFirstKey: expectedFirstKey,
		}

		var goodNode *TreeNode
		var goodRaw []byte
		var badTargets []PhysTarget
		var staleTargets []struct {
			tgt PhysTarget
			msg string
		}
		var firstUnverifiedNode *TreeNode
		var ambiguousReplicaGen bool

		if IsRaid56Profile(ch.Type) {
			slices, serr := SplitRaid56Slices(ch, logical, nodeSize)
			if serr != nil || len(slices) != 1 {
				rep.addIssue("tree", fmt.Sprintf("RAID56 tree block 0x%x slice map failed: %v", logical, serr), false)
				return nil, fmt.Errorf("RAID56 tree block 0x%x map failed: %w", logical, serr)
			}
			sl := slices[0]
			directOK := false
			directMissing := false
			if dev, derr := fs.devices.Get(sl.Target.DevID); derr != nil {
				directMissing = true
			} else {
				rep.TreeCopiesChecked++
				buf := make([]byte, nodeSize)
				if _, rerr := dev.ReadAt(buf, sl.Target.Offset); rerr == nil {
					if n, perr := ParseTreeNode(buf, fs.sb.CsumType, metaUUID, logical); perr == nil {
						if verr := validateTreeNodeExpectation(n, exp); verr == nil {
							goodNode = n
							goodRaw = buf
							directOK = true
						}
					}
				}
			}
			if !directOK {
				buf := make([]byte, nodeSize)
				var recNode *TreeNode
				recErr := ReadRaid56Block(fs.devices, ch, logical, buf, func(b []byte) error {
					n, perr := ParseTreeNode(b, fs.sb.CsumType, metaUUID, logical)
					if perr != nil {
						return perr
					}
					if verr := validateTreeNodeExpectation(n, exp); verr != nil {
						return verr
					}
					recNode = n
					return nil
				}, false, nil)
				if recErr == nil && recNode != nil {
					goodNode = recNode
					goodRaw = buf
					if !(directMissing && fs.degraded) {
						repaired := false
						if opts.Repair && !directMissing {
							if dev, derr := fs.devices.Get(sl.Target.DevID); derr == nil && !dev.ReadOnly() {
								if _, werr := dev.WriteAt(goodRaw, sl.Target.Offset); werr == nil {
									repaired = true
									healedDevs[sl.Target.DevID] = struct{}{}
								}
							}
						}
						rep.addIssue("tree", fmt.Sprintf("corrupt RAID56 tree block logical=0x%x devid=%d phys=0x%x", logical, sl.Target.DevID, sl.Target.Offset), repaired)
					}
				} else {
					rep.addIssue("tree", fmt.Sprintf("unrecoverable RAID56 tree block logical=0x%x: %v", logical, recErr), false)
					return nil, recErr
				}
			}
		} else {
			segs, err := fs.chunks.MapSegments(logical, nodeSize)
			if err != nil {
				rep.addIssue("tree", fmt.Sprintf("tree block 0x%x chunk map failed: %v", logical, err), false)
				return nil, err
			}

			if len(segs) == 1 {
				seg := segs[0]
				for _, tgt := range seg.Targets {
					dev, derr := fs.devices.Get(tgt.DevID)
					if derr != nil {
						if fs.degraded {
							continue
						}
						rep.TreeCopiesChecked++
						badTargets = append(badTargets, tgt)
						continue
					}
					rep.TreeCopiesChecked++
					buf := make([]byte, nodeSize)
					if _, rerr := dev.ReadAt(buf, tgt.Offset); rerr != nil {
						badTargets = append(badTargets, tgt)
						continue
					}
					n, perr := ParseTreeNode(buf, fs.sb.CsumType, metaUUID, logical)
					if perr != nil {
						badTargets = append(badTargets, tgt)
						continue
					}
					if verr := validateTreeNodeExpectation(n, exp); verr != nil {
						staleTargets = append(staleTargets, struct {
							tgt PhysTarget
							msg string
						}{tgt: tgt, msg: verr.Error()})
						if firstUnverifiedNode == nil {
							firstUnverifiedNode = n
						}
						continue
					}
					if goodNode == nil {
						goodNode = n
						goodRaw = buf
					} else if !hasExpectedGen && n.Header.Generation != goodNode.Header.Generation {
						// Without an authoritative expected generation, diverging replicas cannot be safely repaired!
						ambiguousReplicaGen = true
					}
				}

				if ambiguousReplicaGen {
					rep.addIssue("tree", fmt.Sprintf("tree block 0x%x replicas have conflicting generations without authoritative expected generation; refusing blind repair", logical), false)
				}

				canRepairReplica := goodNode != nil && opts.Repair && !ambiguousReplicaGen && (hasExpectedGen || expectedLevel >= 0 || len(staleTargets) == 0)
				for _, bt := range badTargets {
					msg := fmt.Sprintf("corrupt tree block replica logical=0x%x devid=%d phys=0x%x", logical, bt.DevID, bt.Offset)
					repaired := false
					if canRepairReplica {
						if dev, derr := fs.devices.Get(bt.DevID); derr == nil && !dev.ReadOnly() {
							if _, werr := dev.WriteAt(goodRaw, bt.Offset); werr == nil {
								repaired = true
								healedDevs[bt.DevID] = struct{}{}
							}
						}
					}
					rep.addIssue("tree", msg, repaired)
				}
				for _, st := range staleTargets {
					msg := fmt.Sprintf("stale/mismatched tree block replica logical=0x%x devid=%d phys=0x%x (%s)", logical, st.tgt.DevID, st.tgt.Offset, st.msg)
					repaired := false
					if goodNode != nil && opts.Repair && !ambiguousReplicaGen {
						if dev, derr := fs.devices.Get(st.tgt.DevID); derr == nil && !dev.ReadOnly() {
							if _, werr := dev.WriteAt(goodRaw, st.tgt.Offset); werr == nil {
								repaired = true
								healedDevs[st.tgt.DevID] = struct{}{}
							}
						}
					}
					rep.addIssue("tree", msg, repaired)
				}
			} else {
				rep.TreeCopiesChecked++
				buf := make([]byte, nodeSize)
				var parsed *TreeNode
				rerr := ReadSegmentsWhole(fs.devices, segs, buf, func(b []byte) error {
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
				if rerr != nil {
					rep.addIssue("tree", fmt.Sprintf("corrupt multi-segment tree block 0x%x: %v", logical, rerr), false)
					return nil, rerr
				}
				goodNode = parsed
			}
		}

		if goodNode == nil {
			if firstUnverifiedNode != nil {
				return nil, fmt.Errorf("no replica matching expected generation/level/key for tree block 0x%x", logical)
			}
			return nil, fmt.Errorf("no healthy replica for tree block 0x%x", logical)
		}

		// Validate strictly ascending unique keys and leaf item offset/size bounds.
		if goodNode.Header.Level == 0 {
			for i := 1; i < len(goodNode.Items); i++ {
				if goodNode.Items[i-1].Key.Compare(goodNode.Items[i].Key) >= 0 {
					rep.addIssue("tree", fmt.Sprintf("leaf 0x%x keys out of order or duplicated at slot %d", logical, i), false)
					break
				}
			}
			if goodRaw != nil {
				dataArea := uint32(nodeSize - HeaderSize)
				nr := int(goodNode.Header.NrItems)
				type span struct{ lo, hi uint32 }
				spans := make([]span, 0, nr)
				metaEnd := uint32(nr * ItemSize)
				for i := 0; i < nr; i++ {
					ih := ParseItemHeader(goodRaw[HeaderSize+i*ItemSize : HeaderSize+(i+1)*ItemSize])
					if ih.Size == 0 {
						continue
					}
					if uint64(ih.Offset)+uint64(ih.Size) > uint64(dataArea) || ih.Offset < metaEnd {
						rep.addIssue("tree", fmt.Sprintf("leaf 0x%x item[%d] offset=%d size=%d out of bounds (metaEnd=%d dataArea=%d)", logical, i, ih.Offset, ih.Size, metaEnd, dataArea), false)
						break
					}
					spans = append(spans, span{lo: ih.Offset, hi: ih.Offset + ih.Size})
				}
				sort.Slice(spans, func(i, j int) bool { return spans[i].lo < spans[j].lo })
				for i := 1; i < len(spans); i++ {
					if spans[i-1].hi > spans[i].lo {
						rep.addIssue("tree", fmt.Sprintf("leaf 0x%x overlapping item payloads [%d,%d) and [%d,%d)", logical, spans[i-1].lo, spans[i-1].hi, spans[i].lo, spans[i].hi), false)
						break
					}
				}
			}
		} else {
			for i := 1; i < len(goodNode.KeyPtrs); i++ {
				if goodNode.KeyPtrs[i-1].Key.Compare(goodNode.KeyPtrs[i].Key) >= 0 {
					rep.addIssue("tree", fmt.Sprintf("node 0x%x keyptrs out of order or duplicated at slot %d", logical, i), false)
					break
				}
			}
		}

		return goodNode, nil
	}

	var walkCheckTree func(bytenr uint64, expectedLevel int, expectedGen uint64, hasExpectedGen bool, expectedFirstKey *DiskKey)
	walkCheckTree = func(bytenr uint64, expectedLevel int, expectedGen uint64, hasExpectedGen bool, expectedFirstKey *DiskKey) {
		if bytenr == 0 {
			return
		}
		if prev, seen := visitedTrees[bytenr]; seen {
			if expectedLevel >= 0 && int(prev.Header.Level) != expectedLevel {
				rep.addIssue("tree", fmt.Sprintf("shared tree block 0x%x level=%d want=%d", bytenr, prev.Header.Level, expectedLevel), false)
			}
			if hasExpectedGen && expectedGen != 0 && prev.Header.Generation != expectedGen {
				rep.addIssue("tree", fmt.Sprintf("shared tree block 0x%x generation=%d want=%d", bytenr, prev.Header.Generation, expectedGen), false)
			}
			if expectedFirstKey != nil {
				fk := firstKeyOf(prev)
				if fk.Compare(*expectedFirstKey) != 0 {
					rep.addIssue("tree", fmt.Sprintf("shared tree block 0x%x first key mismatch", bytenr), false)
				}
			}
			return
		}
		node, nerr := checkTreeBlock(bytenr, expectedLevel, expectedGen, hasExpectedGen, expectedFirstKey)
		if nerr != nil || node == nil {
			return
		}
		visitedTrees[bytenr] = node
		reachableTreeBlocks[bytenr] = node.Header.Level
		if node.Header.Level > 0 {
			for i := range node.KeyPtrs {
				kp := node.KeyPtrs[i]
				fk := kp.Key
				walkCheckTree(kp.BlockPtr, int(node.Header.Level)-1, kp.Generation, true, &fk)
			}
		}
	}

	// Walk CHUNK_TREE and ROOT_TREE first, then all trees registered in ROOT_TREE.
	walkCheckTree(fs.sb.ChunkRoot, int(fs.sb.ChunkRootLevel), fs.sb.ChunkRootGeneration, fs.sb.ChunkRootGeneration != 0, nil)
	walkCheckTree(fs.sb.Root, int(fs.sb.RootLevel), fs.sb.Generation, fs.sb.Generation != 0, nil)

	type rootEntry struct {
		objID uint64
		ri    RootItem
	}
	var allRoots []rootEntry
	type rootRefKey struct {
		parent uint64
		child  uint64
	}
	rootRefs := make(map[rootRefKey]RootRef)
	rootBackrefs := make(map[rootRefKey]RootRef)

	minAll := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxAll := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
	_ = fs.ScanRange(fs.sb.Root, minAll, maxAll, func(item LeafItem) error {
		switch item.Key.Type {
		case RootItemKey:
			ri, perr := ParseRootItem(item.Data)
			if perr != nil {
				rep.addIssue("fs", fmt.Sprintf("corrupt ROOT_ITEM %d: %v", item.Key.ObjectID, perr), false)
				return nil
			}
			allRoots = append(allRoots, rootEntry{objID: item.Key.ObjectID, ri: ri})
		case RootRefKey:
			rr, perr := ParseRootRef(item.Data)
			if perr != nil {
				rep.addIssue("fs", fmt.Sprintf("corrupt ROOT_REF (%d->%d): %v", item.Key.ObjectID, item.Key.Offset, perr), false)
				return nil
			}
			rootRefs[rootRefKey{parent: item.Key.ObjectID, child: item.Key.Offset}] = rr
		case RootBackrefKey:
			rb, perr := ParseRootRef(item.Data)
			if perr != nil {
				rep.addIssue("fs", fmt.Sprintf("corrupt ROOT_BACKREF (%d->%d): %v", item.Key.ObjectID, item.Key.Offset, perr), false)
				return nil
			}
			rootBackrefs[rootRefKey{parent: item.Key.Offset, child: item.Key.ObjectID}] = rb
		}
		return nil
	})
	for _, re := range allRoots {
		if re.ri.Bytenr != 0 {
			walkCheckTree(re.ri.Bytenr, int(re.ri.Level), re.ri.Generation, re.ri.Generation != 0, nil)
		}
	}

	// Clear node cache if any replica was repaired on disk so subsequent reads see clean data.
	if len(healedDevs) > 0 {
		fs.nodeCache.Clear()
	}

	// =========================================================================
	// Dimension 2: Chunk / Dev reconciliation
	// =========================================================================
	sysCM := NewChunkMap(0)
	if serr := sysCM.LoadSysChunkArray(fs.sb.SysChunkArray[:fs.sb.SysChunkArraySize]); serr != nil {
		rep.addIssue("chunk", fmt.Sprintf("invalid sys_chunk_array: %v", serr), false)
	}
	sysChunksByLogical := make(map[uint64]ChunkItem)
	for _, c := range sysCM.Chunks() {
		sysChunksByLogical[c.Logical] = c
	}

	devItems := make(map[uint64]DevItem)
	chunkItems := make(map[uint64]ChunkItem)
	_ = fs.ScanRange(fs.sb.ChunkRoot, minAll, maxAll, func(item LeafItem) error {
		switch item.Key.Type {
		case DevItemKey:
			di, perr := ParseDevItem(item.Data)
			if perr != nil {
				rep.addIssue("chunk", fmt.Sprintf("corrupt DEV_ITEM devid=%d: %v", item.Key.Offset, perr), false)
				return nil
			}
			devItems[di.DevID] = di
		case ChunkItemKey:
			ci, _, perr := ParseChunkItem(item.Key.Offset, item.Data)
			if perr != nil {
				rep.addIssue("chunk", fmt.Sprintf("corrupt CHUNK_ITEM at 0x%x: %v", item.Key.Offset, perr), false)
				return nil
			}
			chunkItems[ci.Logical] = ci
			rep.ChunksChecked++
		}
		return nil
	})

	// Check sys_chunk_array <-> CHUNK_TREE SYSTEM chunks bijection.
	for logical, ci := range chunkItems {
		if ci.Type&BlockGroupSystem != 0 {
			sc, ok := sysChunksByLogical[logical]
			if !ok {
				rep.addIssue("chunk", fmt.Sprintf("SYSTEM chunk 0x%x missing from superblock sys_chunk_array", logical), false)
			} else if sc.Length != ci.Length || sc.Type != ci.Type || len(sc.Stripes) != len(ci.Stripes) {
				rep.addIssue("chunk", fmt.Sprintf("SYSTEM chunk 0x%x differs between sys_chunk_array and CHUNK_TREE", logical), false)
			}
		}
	}
	for logical := range sysChunksByLogical {
		ci, ok := chunkItems[logical]
		if !ok || ci.Type&BlockGroupSystem == 0 {
			rep.addIssue("chunk", fmt.Sprintf("sys_chunk_array entry 0x%x missing from CHUNK_TREE", logical), false)
		}
	}

	// Scan DEV_TREE DEV_EXTENTs and check overlaps, bounds, chunk stripe matching, and DEV_ITEM.BytesUsed.
	type devExtKey struct {
		devID  uint64
		offset uint64
	}
	devExtents := make(map[devExtKey]DevExtent)
	devExtByDev := make(map[uint64][]interval)
	devExtSum := make(map[uint64]uint64)

	_ = fs.ScanRange(fs.devRoot.Bytenr, minAll, maxAll, func(item LeafItem) error {
		if item.Key.Type != DevExtentKey {
			return nil
		}
		de, perr := ParseDevExtent(item.Data)
		if perr != nil {
			rep.addIssue("chunk", fmt.Sprintf("corrupt DEV_EXTENT dev=%d off=0x%x: %v", item.Key.ObjectID, item.Key.Offset, perr), false)
			return nil
		}
		k := devExtKey{devID: item.Key.ObjectID, offset: item.Key.Offset}
		devExtents[k] = de
		devExtByDev[k.devID] = append(devExtByDev[k.devID], interval{start: k.offset, end: k.offset + de.Length})
		devExtSum[k.devID] += de.Length

		di, hasDev := devItems[k.devID]
		if !hasDev {
			rep.addIssue("chunk", fmt.Sprintf("DEV_EXTENT dev=%d off=0x%x references unknown device", k.devID, k.offset), false)
		} else if k.offset+de.Length > di.TotalBytes {
			rep.addIssue("chunk", fmt.Sprintf("DEV_EXTENT dev=%d [0x%x, 0x%x) exceeds device total_bytes 0x%x", k.devID, k.offset, k.offset+de.Length, di.TotalBytes), false)
		}
		if _, hasChunk := chunkItems[de.ChunkOffset]; !hasChunk {
			rep.addIssue("chunk", fmt.Sprintf("DEV_EXTENT dev=%d off=0x%x references missing chunk 0x%x", k.devID, k.offset, de.ChunkOffset), false)
		}
		return nil
	})

	// Check DEV_EXTENT non-overlap per device.
	for devID, ivs := range devExtByDev {
		sort.Slice(ivs, func(i, j int) bool { return ivs[i].start < ivs[j].start })
		for i := 1; i < len(ivs); i++ {
			if ivs[i-1].end > ivs[i].start {
				rep.addIssue("chunk", fmt.Sprintf("overlapping DEV_EXTENTs on dev=%d: [0x%x,0x%x) and [0x%x,0x%x)", devID, ivs[i-1].start, ivs[i-1].end, ivs[i].start, ivs[i].end), false)
			}
		}
	}

	// Verify every CHUNK_ITEM stripe has a matching DEV_EXTENT with exact physical stripe length.
	for logical, ci := range chunkItems {
		wantStripeLen := ChunkStripeSize(ci)
		for si, st := range ci.Stripes {
			de, ok := devExtents[devExtKey{devID: st.DevID, offset: st.Offset}]
			if !ok {
				rep.addIssue("chunk", fmt.Sprintf("chunk 0x%x stripe[%d] (dev=%d off=0x%x) missing matching DEV_EXTENT", logical, si, st.DevID, st.Offset), false)
			} else if de.ChunkOffset != logical {
				rep.addIssue("chunk", fmt.Sprintf("chunk 0x%x stripe[%d] DEV_EXTENT points to wrong chunk 0x%x", logical, si, de.ChunkOffset), false)
			} else if de.Length != wantStripeLen {
				rep.addIssue("chunk", fmt.Sprintf("chunk 0x%x stripe[%d] DEV_EXTENT length=%d != expected stripeSize=%d", logical, si, de.Length, wantStripeLen), false)
			}
		}
	}

	// Verify DEV_ITEM.BytesUsed == sum(DEV_EXTENT.Length).
	for devID, di := range devItems {
		want := devExtSum[devID]
		if di.BytesUsed != want {
			repaired := false
			if opts.Repair {
				devBytesUsedFix[devID] = want
				repaired = true
			}
			rep.addIssue("chunk", fmt.Sprintf("DEV_ITEM dev=%d bytes_used=%d != actual DEV_EXTENT sum=%d", devID, di.BytesUsed, want), repaired)
		}
	}

	// =========================================================================
	// Dimension 4: Extent Tree & Block Group Reconciliation
	// =========================================================================
	bgs, err := fs.loadBlockGroupsLocked()
	if err != nil {
		rep.addIssue("extent", fmt.Sprintf("failed to load block groups: %v", err), false)
	}
	sort.Slice(bgs, func(i, j int) bool { return bgs[i].Start < bgs[j].Start })
	rep.BlockGroupsChecked = len(bgs)

	bgByStart := make(map[uint64]BlockGroupItem, len(bgs))
	bgAllocated := make(map[uint64][]interval, len(bgs))
	bgActualUsed := make(map[uint64]uint64, len(bgs))

	for _, bg := range bgs {
		bgByStart[bg.Start] = bg
		ci, ok := chunkItems[bg.Start]
		if !ok {
			rep.addIssue("extent", fmt.Sprintf("BLOCK_GROUP 0x%x (len %d) has no matching CHUNK_ITEM", bg.Start, bg.Length), false)
		} else if ci.Length != bg.Length || ci.Type != bg.Flags {
			rep.addIssue("extent", fmt.Sprintf("BLOCK_GROUP 0x%x mismatch vs CHUNK_ITEM (len %d/%d flags 0x%x/0x%x)", bg.Start, bg.Length, ci.Length, bg.Flags, ci.Type), false)
		}
	}
	for logical := range chunkItems {
		if _, ok := bgByStart[logical]; !ok {
			rep.addIssue("extent", fmt.Sprintf("CHUNK_ITEM 0x%x has no matching BLOCK_GROUP_ITEM", logical), false)
		}
	}

	findBGFor := func(addr uint64) (BlockGroupItem, bool) {
		idx := sort.Search(len(bgs), func(i int) bool { return bgs[i].Start > addr }) - 1
		if idx < 0 {
			return BlockGroupItem{}, false
		}
		bg := bgs[idx]
		if addr >= bg.Start && addr < bg.Start+bg.Length {
			return bg, true
		}
		return BlockGroupItem{}, false
	}

	extentTreeEntries := make(map[uint64]ExtentItem)
	_ = fs.ScanRange(fs.extentRoot.Bytenr, minAll, maxAll, func(item LeafItem) error {
		if item.Key.Type != ExtentItemKey && item.Key.Type != MetadataItemKey {
			return nil
		}
		ei, perr := ParseExtentItem(item.Key, item.Data, nodeSize)
		if perr != nil {
			rep.addIssue("extent", fmt.Sprintf("corrupt extent item at 0x%x: %v", item.Key.ObjectID, perr), false)
			return nil
		}
		rep.ExtentsChecked++
		extentTreeEntries[ei.Bytenr] = ei

		bg, ok := findBGFor(ei.Bytenr)
		if !ok || ei.Bytenr+ei.Length > bg.Start+bg.Length {
			rep.addIssue("extent", fmt.Sprintf("extent [0x%x, 0x%x) falls outside any block group", ei.Bytenr, ei.Bytenr+ei.Length), false)
			return nil
		}
		if ei.Flags&ExtentFlagTreeBlock != 0 {
			if bg.Flags&(BlockGroupMetadata|BlockGroupSystem) == 0 {
				rep.addIssue("extent", fmt.Sprintf("tree block extent 0x%x placed in non-metadata BG 0x%x (flags=0x%x)", ei.Bytenr, bg.Start, bg.Flags), false)
			}
		} else if ei.Flags&ExtentFlagData != 0 {
			if bg.Flags&BlockGroupData == 0 {
				rep.addIssue("extent", fmt.Sprintf("data extent 0x%x placed in non-data BG 0x%x (flags=0x%x)", ei.Bytenr, bg.Start, bg.Flags), false)
			}
		}
		if ei.Refs == 0 {
			rep.addIssue("extent", fmt.Sprintf("extent 0x%x has zero refcount in EXTENT_TREE", ei.Bytenr), false)
		}
		bgAllocated[bg.Start] = append(bgAllocated[bg.Start], interval{start: ei.Bytenr, end: ei.Bytenr + ei.Length})
		bgActualUsed[bg.Start] += ei.Length
		return nil
	})

	// Verify all reachable tree blocks exist in EXTENT_TREE as tree blocks.
	for tb := range reachableTreeBlocks {
		ei, ok := extentTreeEntries[tb]
		if !ok {
			rep.addIssue("extent", fmt.Sprintf("reachable tree block 0x%x missing from EXTENT_TREE", tb), false)
		} else if ei.Flags&ExtentFlagTreeBlock == 0 {
			rep.addIssue("extent", fmt.Sprintf("reachable tree block 0x%x does not have ExtentFlagTreeBlock", tb), false)
		}
	}

	// Verify non-overlapping extents per BG, BG.Used, and total SB.BytesUsed.
	var totalActualUsed uint64
	for _, bg := range bgs {
		ivs := bgAllocated[bg.Start]
		sort.Slice(ivs, func(i, j int) bool { return ivs[i].start < ivs[j].start })
		for i := 1; i < len(ivs); i++ {
			if ivs[i-1].end > ivs[i].start {
				rep.addIssue("extent", fmt.Sprintf("overlapping extents in BG 0x%x: [0x%x,0x%x) and [0x%x,0x%x)", bg.Start, ivs[i-1].start, ivs[i-1].end, ivs[i].start, ivs[i].end), false)
			}
		}
		wantUsed := bgActualUsed[bg.Start]
		totalActualUsed += wantUsed
		if bg.Used != wantUsed {
			repaired := false
			if opts.Repair {
				dirtyBGs[bg.Start] = true
				repaired = true
			}
			rep.addIssue("extent", fmt.Sprintf("BLOCK_GROUP 0x%x used=%d != actual extent sum=%d", bg.Start, bg.Used, wantUsed), repaired)
		}
		// Zoned invariant check: every SWR block group's highest allocated offset must not exceed physical write pointer.
		if fs.zoned {
			if ci, ok := chunkItems[bg.Start]; ok {
				if ci.Length%fs.zoneSize != 0 {
					rep.addIssue("chunk", fmt.Sprintf("zoned chunk 0x%x length 0x%x not aligned to zone_size 0x%x", ci.Logical, ci.Length, fs.zoneSize), false)
				}
				if !ZonedProfileSupported(ci.Type, fs.hasRaidStripe) {
					rep.addIssue("chunk", fmt.Sprintf("zoned chunk 0x%x uses unsupported profile %s", ci.Logical, BlockGroupFlagsString(ci.Type)), false)
				}
				if ci.Type&BlockGroupDUP != 0 && len(ci.Stripes) >= 2 && ci.Stripes[0].DevID == ci.Stripes[1].DevID && ci.Stripes[0].Offset == ci.Stripes[1].Offset {
					rep.addIssue("chunk", fmt.Sprintf("zoned DUP chunk 0x%x shares same physical zone 0x%x", ci.Logical, ci.Stripes[0].Offset), false)
				}
				var maxAllocRel uint64
				if len(ivs) > 0 {
					maxAllocRel = ivs[len(ivs)-1].end - bg.Start
				}
				for si, st := range ci.Stripes {
					if st.Offset%fs.zoneSize != 0 {
						rep.addIssue("chunk", fmt.Sprintf("zoned chunk 0x%x stripe[%d] offset 0x%x not aligned to zone_size 0x%x", ci.Logical, si, st.Offset, fs.zoneSize), false)
						continue
					}
					dev, derr := fs.devices.Get(st.DevID)
					if derr != nil {
						continue
					}
					zd, zok := blockdev.AsZoned(dev)
					if !zok {
						rep.addIssue("chunk", fmt.Sprintf("zoned chunk 0x%x stripe[%d] devid=%d is not a ZonedDevice", ci.Logical, si, st.DevID), false)
						continue
					}
					zones, zerr := zd.ReportZones(st.Offset, 1)
					if zerr != nil || len(zones) == 0 {
						rep.addIssue("chunk", fmt.Sprintf("zoned chunk 0x%x stripe[%d] failed to report zone 0x%x: %v", ci.Logical, si, st.Offset, zerr), false)
						continue
					}
					z := zones[0]
					if z.Condition == blockdev.ZoneCondOffline || z.Condition == blockdev.ZoneCondReadOnly {
						rep.addIssue("extent", fmt.Sprintf("zoned BG 0x%x stripe[%d] zone 0x%x condition is %s", bg.Start, si, st.Offset, z.Condition), false)
					}
					if z.Type.IsSequential() && (ci.Type&(BlockGroupRAID0|BlockGroupRAID10)) == 0 {
						var wpRel uint64
						if z.Condition == blockdev.ZoneCondFull {
							wpRel = z.Capacity
						} else if z.WritePointer > z.Start {
							wpRel = z.WritePointer - z.Start
						}
						if maxAllocRel > wpRel {
							rep.addIssue("extent", fmt.Sprintf("zoned BG 0x%x stripe[%d] highest allocated offset 0x%x exceeds physical wp 0x%x", bg.Start, si, maxAllocRel, wpRel), false)
						}
						if maxAllocRel > z.Capacity {
							rep.addIssue("extent", fmt.Sprintf("zoned BG 0x%x stripe[%d] highest allocated offset 0x%x exceeds zone capacity 0x%x", bg.Start, si, maxAllocRel, z.Capacity), false)
						}
					}
				}
			}
		}
	}
	if fs.sb.BytesUsed != totalActualUsed {
		repaired := false
		if opts.Repair {
			needSBBytesUsedFix = true
			repaired = true
		}
		rep.addIssue("extent", fmt.Sprintf("superblock bytes_used=%d != total BG used sum=%d", fs.sb.BytesUsed, totalActualUsed), repaired)
	}

	// =========================================================================
	// Dimension 5: Free Space Tree Reconciliation
	// =========================================================================
	hasFST := (fs.sb.CompatROFlags&CompatROFreeSpaceTree != 0) &&
		(fs.sb.CompatROFlags&CompatROFreeSpaceTreeValid != 0) && fs.hasFreeSpace
	if hasFST {
		for _, bg := range bgs {
			rep.FSTGroupsChecked++
			wantFree := freeSpaceIntervals(&bgState{
				item:      bg,
				allocated: bgAllocated[bg.Start],
			})
			fstFree, hasInfo, infoCount, ferr := fs.readFSTForBGLocked(bg, sectorSize)
			mismatchMsg := ""
			if ferr != nil {
				mismatchMsg = fmt.Sprintf("FST read error for BG 0x%x: %v", bg.Start, ferr)
			} else if !hasInfo {
				mismatchMsg = fmt.Sprintf("FST missing FREE_SPACE_INFO for BG 0x%x", bg.Start)
			} else if int(infoCount) != len(fstFree) {
				mismatchMsg = fmt.Sprintf("FST BG 0x%x extent_count=%d != decoded=%d", bg.Start, infoCount, len(fstFree))
			} else if !intervalsEqual(fstFree, wantFree) {
				mismatchMsg = fmt.Sprintf("FST BG 0x%x free space intervals mismatch EXTENT_TREE (fst=%d want=%d extents)", bg.Start, len(fstFree), len(wantFree))
			}
			if mismatchMsg != "" {
				repaired := false
				if opts.Repair {
					dirtyBGs[bg.Start] = true
					repaired = true
				}
				rep.addIssue("fst", mismatchMsg, repaired)
			}
		}
	}

	// =========================================================================
	// Dimension 7 (collected before Dimension 6 so we know every referenced data extent & NODATASUM flag):
	// FS Trees (all subvolumes/snapshots) Metadata Reconciliation & ROOT_REF/ROOT_BACKREF pairing
	// =========================================================================
	for k, rr := range rootRefs {
		rb, ok := rootBackrefs[k]
		if !ok {
			rep.addIssue("fs", fmt.Sprintf("ROOT_REF (parent=%d child=%d name=%q) missing matching ROOT_BACKREF", k.parent, k.child, rr.Name), false)
		} else if rb.DirID != rr.DirID || rb.Sequence != rr.Sequence || rb.Name != rr.Name {
			rep.addIssue("fs", fmt.Sprintf("ROOT_REF/ROOT_BACKREF mismatch for parent=%d child=%d", k.parent, k.child), false)
		}
	}
	for k, rb := range rootBackrefs {
		if _, ok := rootRefs[k]; !ok {
			rep.addIssue("fs", fmt.Sprintf("ROOT_BACKREF (child=%d parent=%d name=%q) missing matching ROOT_REF", k.child, k.parent, rb.Name), false)
		}
	}

	type dataExtCheck struct {
		diskBytenr uint64
		diskLen    uint64
		noDataSum  bool
	}
	dataExtentsToCheck := make(map[uint64]dataExtCheck)
	dataExtentRefSeen := make(map[uint64]uint64) // diskBytenr -> count of file extent references

	// Collect all subvolume IDs (FS_TREE + user subvols >= 256) sorted ascending.
	var svIDs []uint64
	for svID := range fs.subvols {
		svIDs = append(svIDs, svID)
	}
	sort.Slice(svIDs, func(i, j int) bool { return svIDs[i] < svIDs[j] })

	for _, svID := range svIDs {
		ri := fs.subvols[svID]
		if ri.Bytenr == 0 {
			continue
		}
		rep.SubvolsChecked++

		inodes := make(map[uint64]InodeItem)
		refCounts := make(map[uint64]uint32)
		dirItems := make(map[uint64]map[string]DirItem)
		dirIndexes := make(map[uint64]map[string]DirItem)
		fileExtents := make(map[uint64][]FileExtent)

		_ = fs.ScanRange(ri.Bytenr, minAll, maxAll, func(item LeafItem) error {
			switch item.Key.Type {
			case InodeItemKey:
				in, perr := ParseInodeItem(item.Data)
				if perr != nil {
					rep.addIssue("fs", fmt.Sprintf("subvol %d corrupt INODE_ITEM %d: %v", svID, item.Key.ObjectID, perr), false)
					return nil
				}
				inodes[item.Key.ObjectID] = in
				rep.InodesChecked++

			case InodeRefKey:
				refs, perr := ParseInodeRefs(item.Data)
				if perr != nil {
					rep.addIssue("fs", fmt.Sprintf("subvol %d corrupt INODE_REF %d: %v", svID, item.Key.ObjectID, perr), false)
					return nil
				}
				refCounts[item.Key.ObjectID] += uint32(len(refs))

			case InodeExtRefKey:
				refs, perr := ParseInodeExtRefs(item.Data)
				if perr != nil {
					rep.addIssue("fs", fmt.Sprintf("subvol %d corrupt INODE_EXTREF %d: %v", svID, item.Key.ObjectID, perr), false)
					return nil
				}
				refCounts[item.Key.ObjectID] += uint32(len(refs))

			case DirItemKey:
				dis, perr := ParseDirItems(item.Data)
				if perr != nil {
					rep.addIssue("fs", fmt.Sprintf("subvol %d corrupt DIR_ITEM dir=%d: %v", svID, item.Key.ObjectID, perr), false)
					return nil
				}
				m := dirItems[item.Key.ObjectID]
				if m == nil {
					m = make(map[string]DirItem)
					dirItems[item.Key.ObjectID] = m
				}
				for _, di := range dis {
					m[di.Name] = di
				}

			case DirIndexKey:
				dis, perr := ParseDirItems(item.Data)
				if perr != nil {
					rep.addIssue("fs", fmt.Sprintf("subvol %d corrupt DIR_INDEX dir=%d: %v", svID, item.Key.ObjectID, perr), false)
					return nil
				}
				m := dirIndexes[item.Key.ObjectID]
				if m == nil {
					m = make(map[string]DirItem)
					dirIndexes[item.Key.ObjectID] = m
				}
				for _, di := range dis {
					m[di.Name] = di
				}

			case ExtentDataKey:
				fe, perr := ParseFileExtent(item.Key.Offset, item.Data)
				if perr != nil {
					rep.addIssue("fs", fmt.Sprintf("subvol %d corrupt EXTENT_DATA ino=%d off=%d: %v", svID, item.Key.ObjectID, item.Key.Offset, perr), false)
					return nil
				}
				fileExtents[item.Key.ObjectID] = append(fileExtents[item.Key.ObjectID], fe)
			}
			return nil
		})

		// Reconcile every inode in this subvolume.
		var inoIDs []uint64
		for ino := range inodes {
			inoIDs = append(inoIDs, ino)
		}
		sort.Slice(inoIDs, func(i, j int) bool { return inoIDs[i] < inoIDs[j] })

		for _, ino := range inoIDs {
			in := inodes[ino]
			var fix inodeRepairSpec
			fix.subvolID = svID
			fix.ino = ino
			needsFix := false

			// 7a. inode.NLink == count of INODE_REF + INODE_EXTREF
			wantNLink := refCounts[ino]
			if in.NLink != wantNLink {
				repaired := false
				if opts.Repair {
					fix.fixNLink = true
					fix.wantNLink = wantNLink
					needsFix = true
					repaired = true
				}
				rep.addIssue("fs", fmt.Sprintf("subvol %d ino=%d nlink=%d != ref count=%d", svID, ino, in.NLink, wantNLink), repaired)
			}

			// 7b. Directory DIR_ITEM <-> DIR_INDEX consistency + dir inode.Size == sum(2 * len(name))
			if in.IsDir() {
				dm := dirItems[ino]
				im := dirIndexes[ino]
				var wantDirSize uint64
				for name, di := range dm {
					wantDirSize += uint64(2 * len(name))
					idxDI, ok := im[name]
					if !ok {
						rep.addIssue("fs", fmt.Sprintf("subvol %d dir=%d entry %q in DIR_ITEM missing from DIR_INDEX", svID, ino, name), false)
					} else if idxDI.Location != di.Location || idxDI.Type != di.Type {
						rep.addIssue("fs", fmt.Sprintf("subvol %d dir=%d entry %q DIR_ITEM/DIR_INDEX mismatch", svID, ino, name), false)
					}
					if di.Location.Type == InodeItemKey && di.Location.ObjectID != emptySubvolDirObjectID {
						if _, ok := inodes[di.Location.ObjectID]; !ok {
							rep.addIssue("fs", fmt.Sprintf("subvol %d dir=%d entry %q references missing inode %d", svID, ino, name, di.Location.ObjectID), false)
						}
					}
				}
				for name := range im {
					if _, ok := dm[name]; !ok {
						rep.addIssue("fs", fmt.Sprintf("subvol %d dir=%d entry %q in DIR_INDEX missing from DIR_ITEM", svID, ino, name), false)
					}
				}
				if in.Size != wantDirSize {
					repaired := false
					if opts.Repair {
						fix.fixSize = true
						fix.wantSize = wantDirSize
						needsFix = true
						repaired = true
					}
					rep.addIssue("fs", fmt.Sprintf("subvol %d dir=%d size=%d != sum(2*len(name))=%d", svID, ino, in.Size, wantDirSize), repaired)
				}
			}

			// 7c. Regular file extent overlap + inode.NBytes + collect data extents for CSUM check
			if in.IsRegular() {
				exts := fileExtents[ino]
				sort.Slice(exts, func(i, j int) bool { return exts[i].FileOffset < exts[j].FileOffset })
				var actualNBytes uint64
				var prevEnd uint64
				noSum := (in.Flags & InodeNoDataSum) != 0

				for i, fe := range exts {
					var extLen uint64
					switch fe.Type {
					case FileExtentInline:
						extLen = fe.RamBytes
						actualNBytes += fe.RamBytes
						if fe.FileOffset != 0 {
							rep.addIssue("fs", fmt.Sprintf("subvol %d ino=%d inline extent at non-zero offset %d", svID, ino, fe.FileOffset), false)
						}
						if fe.RamBytes == 0 {
							rep.addIssue("fs", fmt.Sprintf("subvol %d ino=%d inline extent has zero ram_bytes", svID, ino), false)
						} else if fe.RamBytes > sectorSize {
							rep.addIssue("fs", fmt.Sprintf("subvol %d ino=%d inline extent ram_bytes=%d exceeds sectorsize=%d", svID, ino, fe.RamBytes, sectorSize), false)
						}
						if fe.Compression == CompressNone {
							if uint64(len(fe.InlineData)) != fe.RamBytes {
								rep.addIssue("fs", fmt.Sprintf("subvol %d ino=%d uncompressed inline extent len=%d != ram_bytes=%d", svID, ino, len(fe.InlineData), fe.RamBytes), false)
							}
						} else {
							if fe.Compression == CompressZstd && (fs.sb.IncompatFlags&IncompatCompressZstd) == 0 {
								rep.addIssue("fs", fmt.Sprintf("subvol %d ino=%d zstd inline extent missing INCOMPAT_COMPRESS_ZSTD flag", svID, ino), false)
							}
							if fe.Compression == CompressLZO && (fs.sb.IncompatFlags&IncompatCompressLZO) == 0 {
								rep.addIssue("fs", fmt.Sprintf("subvol %d ino=%d lzo inline extent missing INCOMPAT_COMPRESS_LZO flag", svID, ino), false)
							}
							if opts.CheckData && fe.RamBytes > 0 && fe.RamBytes <= sectorSize {
								plain, derr := DecompressExtent(fe.Compression, fe.InlineData, int(fe.RamBytes), int(sectorSize))
								if derr != nil || uint64(len(plain)) != fe.RamBytes {
									rep.addIssue("csum", fmt.Sprintf("subvol %d ino=%d corrupt compressed inline extent (algo=%s, ram=%d, err=%v)", svID, ino, CompressionName(fe.Compression), fe.RamBytes, derr), false)
								}
							}
						}
					case FileExtentReg:
						extLen = fe.NumBytes
						if fe.DiskBytenr != 0 {
							actualNBytes += fe.NumBytes
							dataExtentRefSeen[fe.DiskBytenr]++
							// Per btrfs-progs v6.17: uncompressed REG extents only have CSUMs for the
							// initialized sub-range [DiskBytenr+Offset, +NumBytes) (so partial writes
							// into a preallocated extent do not expect CSUMs on unwritten prealloc tail);
							// compressed extents have CSUMs across the full encoded [DiskBytenr, +DiskNumBytes).
							csumAddr := fe.DiskBytenr
							csumLen := fe.DiskNumBytes
							if fe.Compression == CompressNone {
								csumAddr = fe.DiskBytenr + fe.Offset
								csumLen = fe.NumBytes
							}
							if csumLen > 0 {
								if prev, exists := dataExtentsToCheck[csumAddr]; !exists || csumLen > prev.diskLen {
									noSumMerged := noSum
									if exists && (!prev.noDataSum || !noSum) {
										noSumMerged = false
									}
									dataExtentsToCheck[csumAddr] = dataExtCheck{
										diskBytenr: csumAddr,
										diskLen:    csumLen,
										noDataSum:  noSumMerged,
									}
								} else if !noSum && prev.noDataSum {
									prev.noDataSum = false
									dataExtentsToCheck[csumAddr] = prev
								}
							}
							if _, ok := extentTreeEntries[fe.DiskBytenr]; !ok {
								rep.addIssue("extent", fmt.Sprintf("subvol %d ino=%d data extent 0x%x (len %d) missing from EXTENT_TREE", svID, ino, fe.DiskBytenr, fe.DiskNumBytes), false)
							}
						}
					case FileExtentPrealloc:
						extLen = fe.NumBytes
						if fe.DiskBytenr != 0 {
							// Per Linux / btrfs-progs v6.17: preallocated extents with non-zero
							// disk_bytenr contribute NumBytes to inode.nbytes, and carry no data CSUMs.
							actualNBytes += fe.NumBytes
							dataExtentRefSeen[fe.DiskBytenr]++
							if _, ok := extentTreeEntries[fe.DiskBytenr]; !ok {
								rep.addIssue("extent", fmt.Sprintf("subvol %d ino=%d prealloc extent 0x%x missing from EXTENT_TREE", svID, ino, fe.DiskBytenr), false)
							}
						}
					}
					if i > 0 && prevEnd > fe.FileOffset {
						rep.addIssue("fs", fmt.Sprintf("subvol %d ino=%d overlapping file extents at offset %d (prevEnd=%d)", svID, ino, fe.FileOffset, prevEnd), false)
					}
					if fe.FileOffset+extLen > prevEnd {
						prevEnd = fe.FileOffset + extLen
					}
				}
				if in.NBytes != actualNBytes {
					repaired := false
					if opts.Repair {
						fix.fixNBytes = true
						fix.wantNByte = actualNBytes
						needsFix = true
						repaired = true
					}
					rep.addIssue("fs", fmt.Sprintf("subvol %d ino=%d nbytes=%d != actual extent bytes=%d", svID, ino, in.NBytes, actualNBytes), repaired)
				}
			}

			if needsFix {
				inodeFixes = append(inodeFixes, fix)
			}
		}
	}

	// Cross-check data extent refcounts: every data extent in EXTENT_TREE should have >= 1 ref if live.
	for bytenr, ei := range extentTreeEntries {
		if ei.Flags&ExtentFlagData != 0 {
			if seen := dataExtentRefSeen[bytenr]; seen == 0 {
				rep.addIssue("extent", fmt.Sprintf("orphaned data extent 0x%x (len %d, refs=%d) not referenced by any FS tree", bytenr, ei.Length, ei.Refs), false)
			}
		}
	}

	// =========================================================================
	// Dimension 6: CSUM_TREE coverage & optional (-data) per-sector replica verification
	// =========================================================================
	var sortedDataExts []dataExtCheck
	for _, de := range dataExtentsToCheck {
		if !de.noDataSum && de.diskLen > 0 {
			sortedDataExts = append(sortedDataExts, de)
		}
	}
	sort.Slice(sortedDataExts, func(i, j int) bool { return sortedDataExts[i].diskBytenr < sortedDataExts[j].diskBytenr })

	csumRoot := fs.liveCsumRootLocked()
	// Reusable chunk buffer for batched sequential reads (up to 4 MiB) to avoid per-sector ReadAt syscalls & heap allocs.
	const maxCheckChunkBytes uint64 = 4 * 1024 * 1024
	var checkReadBuf []byte
	checkWorkers := runtime.GOMAXPROCS(0)
	if checkWorkers > 8 {
		checkWorkers = 8
	}

	for _, de := range sortedDataExts {
		rep.CsumExtentsChecked++
		numSectors := int((de.diskLen + sectorSize - 1) / sectorSize)
		expectedCsums, presentMask, cerr := fs.lookupDataCsumsPartial(csumRoot, de.diskBytenr, numSectors, csumSz)
		if cerr != nil {
			rep.addIssue("csum", fmt.Sprintf("CSUM_TREE lookup failed for data extent 0x%x: %v", de.diskBytenr, cerr), false)
			continue
		}
		missingSectors := 0
		for i := 0; i < numSectors; i++ {
			if !presentMask[i] {
				missingSectors++
			}
		}
		if missingSectors > 0 {
			rep.addIssue("csum", fmt.Sprintf("data extent 0x%x (len %d) missing %d/%d sector checksums in CSUM_TREE", de.diskBytenr, de.diskLen, missingSectors, numSectors), false)
			continue
		}

		if !opts.CheckData {
			continue
		}

		// RAID5/6 data extent verification: handles degraded parity reconstruction and reports any
		// sector corruption on non-degraded volumes (with optional parity repair).
		if r56Chunk, cerr := fs.chunks.FindChunk(de.diskBytenr, de.diskLen); cerr == nil && IsRaid56Profile(r56Chunk.Type) {
			slices, serr := SplitRaid56Slices(r56Chunk, de.diskBytenr, de.diskLen)
			if serr != nil {
				rep.addIssue("csum", fmt.Sprintf("RAID56 data extent 0x%x slice map failed: %v", de.diskBytenr, serr), false)
				continue
			}
			for _, sl := range slices {
				slSectors := int((sl.Length + sectorSize - 1) / sectorSize)
				baseSecIdx := int(sl.BufOff / sectorSize)
				rep.DataSectorsChecked += slSectors
				dev, derr := fs.devices.Get(sl.Target.DevID)
				if derr != nil {
					if fs.degraded {
						recBuf := make([]byte, sl.Length)
						slCsums := expectedCsums[baseSecIdx*csumSz : (baseSecIdx+slSectors)*csumSz]
						if rerr := ReadRaid56DataVerified(fs.devices, r56Chunk, sl.Logical, recBuf, fs.sb.CsumType, slCsums, csumSz, sectorSize, false, nil, nil); rerr != nil {
							rep.addIssue("csum", fmt.Sprintf("degraded RAID56 data slice logical=0x%x recovery failed: %v", sl.Logical, rerr), false)
						}
						continue
					}
					for s := 0; s < slSectors; s++ {
						off := uint64(s) * sectorSize
						rep.addIssue("csum", fmt.Sprintf("corrupt RAID56 data sector logical=0x%x devid=%d phys=0x%x", sl.Logical+off, sl.Target.DevID, sl.Target.Offset+int64(off)), false)
					}
					continue
				}
				if uint64(len(checkReadBuf)) < sl.Length {
					checkReadBuf = make([]byte, sl.Length)
				}
				buf := checkReadBuf[:sl.Length]
				_, rerr := dev.ReadAt(buf, sl.Target.Offset)
				for s := 0; s < slSectors; s++ {
					off := uint64(s) * sectorSize
					sLen := min(sectorSize, sl.Length-off)
					wantSum := expectedCsums[(baseSecIdx+s)*csumSz : (baseSecIdx+s+1)*csumSz]
					ok := false
					if rerr == nil {
						gotSum, gotLen, herr := ComputeCsum(fs.sb.CsumType, buf[off:off+sLen])
						ok = herr == nil && bytes.Equal(gotSum[:gotLen], wantSum)
					}
					if ok {
						continue
					}
					repaired := false
					if opts.Repair {
						recSec := make([]byte, sLen)
						if recErr := ReadRaid56DataVerified(fs.devices, r56Chunk, sl.Logical+off, recSec, fs.sb.CsumType, wantSum, csumSz, sectorSize, true, nil, nil); recErr == nil {
							repaired = true
							healedDevs[sl.Target.DevID] = struct{}{}
						}
					}
					rep.addIssue("csum", fmt.Sprintf("corrupt RAID56 data sector logical=0x%x devid=%d phys=0x%x", sl.Logical+off, sl.Target.DevID, sl.Target.Offset+int64(off)), repaired)
				}
			}
			continue
		}

		segs, merr := fs.mapLogicalForRead(de.diskBytenr, de.diskLen)
		if merr != nil {
			rep.addIssue("csum", fmt.Sprintf("data extent 0x%x map failed: %v", de.diskBytenr, merr), false)
			continue
		}

		for _, seg := range segs {
			chunkMax := (maxCheckChunkBytes / sectorSize) * sectorSize
			if chunkMax < sectorSize {
				chunkMax = sectorSize
			}
			for chunkOff := uint64(0); chunkOff < seg.Length; chunkOff += chunkMax {
				chunkLen := min(chunkMax, seg.Length-chunkOff)
				chunkSectors := int((chunkLen + sectorSize - 1) / sectorSize)
				baseSecIdx := int((seg.BufOff + chunkOff) / sectorSize)

				// Fast single-replica path (99% of SINGLE data chunks): one contiguous ReadAt + parallel sector verify.
				if len(seg.Targets) == 1 {
					tgt := seg.Targets[0]
					rep.DataSectorsChecked += chunkSectors
					dev, derr := fs.devices.Get(tgt.DevID)
					if derr != nil {
						for s := 0; s < chunkSectors; s++ {
							off := chunkOff + uint64(s)*sectorSize
							rep.addIssue("csum", fmt.Sprintf("corrupt data sector logical=0x%x devid=%d phys=0x%x", de.diskBytenr+seg.BufOff+off, tgt.DevID, tgt.Offset+int64(off)), false)
						}
						continue
					}
					if uint64(len(checkReadBuf)) < chunkLen {
						checkReadBuf = make([]byte, chunkLen)
					}
					buf := checkReadBuf[:chunkLen]
					if _, rerr := dev.ReadAt(buf, tgt.Offset+int64(chunkOff)); rerr != nil {
						// Fall back to per-sector reads so a single bad sector doesn't taint healthy neighbors.
						for s := 0; s < chunkSectors; s++ {
							off := chunkOff + uint64(s)*sectorSize
							sLen := min(sectorSize, seg.Length-off)
							sBuf := buf[uint64(s)*sectorSize : uint64(s)*sectorSize+sLen]
							wantSum := expectedCsums[(baseSecIdx+s)*csumSz : (baseSecIdx+s+1)*csumSz]
							if _, srerr := dev.ReadAt(sBuf, tgt.Offset+int64(off)); srerr != nil {
								rep.addIssue("csum", fmt.Sprintf("corrupt data sector logical=0x%x devid=%d phys=0x%x", de.diskBytenr+seg.BufOff+off, tgt.DevID, tgt.Offset+int64(off)), false)
								continue
							}
							gotSum, gotLen, herr := ComputeCsum(fs.sb.CsumType, sBuf)
							if herr != nil || !bytes.Equal(gotSum[:gotLen], wantSum) {
								rep.addIssue("csum", fmt.Sprintf("corrupt data sector logical=0x%x devid=%d phys=0x%x", de.diskBytenr+seg.BufOff+off, tgt.DevID, tgt.Offset+int64(off)), false)
							}
						}
						continue
					}

					badMask := make([]bool, chunkSectors)
					if chunkSectors >= 64 && checkWorkers > 1 {
						wCount := checkWorkers
						if chunkSectors/32 < wCount {
							wCount = max(1, chunkSectors/32)
						}
						perW := (chunkSectors + wCount - 1) / wCount
						var wg sync.WaitGroup
						for w := 0; w < wCount; w++ {
							sStart := w * perW
							if sStart >= chunkSectors {
								break
							}
							sEnd := min(chunkSectors, sStart+perW)
							wg.Add(1)
							go func(start, end int) {
								defer wg.Done()
								for s := start; s < end; s++ {
									relOff := uint64(s) * sectorSize
									sLen := min(sectorSize, chunkLen-relOff)
									wantSum := expectedCsums[(baseSecIdx+s)*csumSz : (baseSecIdx+s+1)*csumSz]
									gotSum, gotLen, herr := ComputeCsum(fs.sb.CsumType, buf[relOff:relOff+sLen])
									if herr != nil || !bytes.Equal(gotSum[:gotLen], wantSum) {
										badMask[s] = true
									}
								}
							}(sStart, sEnd)
						}
						wg.Wait()
					} else {
						for s := 0; s < chunkSectors; s++ {
							relOff := uint64(s) * sectorSize
							sLen := min(sectorSize, chunkLen-relOff)
							wantSum := expectedCsums[(baseSecIdx+s)*csumSz : (baseSecIdx+s+1)*csumSz]
							gotSum, gotLen, herr := ComputeCsum(fs.sb.CsumType, buf[relOff:relOff+sLen])
							if herr != nil || !bytes.Equal(gotSum[:gotLen], wantSum) {
								badMask[s] = true
							}
						}
					}
					for s := 0; s < chunkSectors; s++ {
						if badMask[s] {
							off := chunkOff + uint64(s)*sectorSize
							rep.addIssue("csum", fmt.Sprintf("corrupt data sector logical=0x%x devid=%d phys=0x%x", de.diskBytenr+seg.BufOff+off, tgt.DevID, tgt.Offset+int64(off)), false)
						}
					}
					continue
				}

				// Multi-replica path (DUP / RAID1 / RAID1C3 / RAID1C4 / RAID10): batch read each replica and heal any bad sector.
				replicaBufs := make([][]byte, len(seg.Targets))
				replicaOK := make([][]bool, len(seg.Targets))
				replicaMissing := make([]bool, len(seg.Targets))
				for ti, tgt := range seg.Targets {
					replicaOK[ti] = make([]bool, chunkSectors)
					dev, derr := fs.devices.Get(tgt.DevID)
					if derr != nil {
						if fs.degraded {
							replicaMissing[ti] = true
							continue
						}
						rep.DataSectorsChecked += chunkSectors
						continue
					}
					rep.DataSectorsChecked += chunkSectors
					rbuf := make([]byte, chunkLen)
					if _, rerr := dev.ReadAt(rbuf, tgt.Offset+int64(chunkOff)); rerr != nil {
						for s := 0; s < chunkSectors; s++ {
							off := chunkOff + uint64(s)*sectorSize
							sLen := min(sectorSize, seg.Length-off)
							sBuf := rbuf[uint64(s)*sectorSize : uint64(s)*sectorSize+sLen]
							if _, srerr := dev.ReadAt(sBuf, tgt.Offset+int64(off)); srerr != nil {
								continue
							}
							wantSum := expectedCsums[(baseSecIdx+s)*csumSz : (baseSecIdx+s+1)*csumSz]
							gotSum, gotLen, herr := ComputeCsum(fs.sb.CsumType, sBuf)
							if herr == nil && bytes.Equal(gotSum[:gotLen], wantSum) {
								replicaOK[ti][s] = true
							}
						}
						replicaBufs[ti] = rbuf
						continue
					}
					replicaBufs[ti] = rbuf
					for s := 0; s < chunkSectors; s++ {
						relOff := uint64(s) * sectorSize
						sLen := min(sectorSize, chunkLen-relOff)
						wantSum := expectedCsums[(baseSecIdx+s)*csumSz : (baseSecIdx+s+1)*csumSz]
						gotSum, gotLen, herr := ComputeCsum(fs.sb.CsumType, rbuf[relOff:relOff+sLen])
						if herr == nil && bytes.Equal(gotSum[:gotLen], wantSum) {
							replicaOK[ti][s] = true
						}
					}
				}

				for s := 0; s < chunkSectors; s++ {
					off := chunkOff + uint64(s)*sectorSize
					relOff := uint64(s) * sectorSize
					sLen := min(sectorSize, chunkLen-relOff)
					var goodData []byte
					for ti := range seg.Targets {
						if replicaOK[ti][s] {
							goodData = replicaBufs[ti][relOff : relOff+sLen]
							break
						}
					}
					for ti, tgt := range seg.Targets {
						if replicaOK[ti][s] || (replicaMissing[ti] && goodData != nil) {
							continue
						}
						msg := fmt.Sprintf("corrupt data sector logical=0x%x devid=%d phys=0x%x", de.diskBytenr+seg.BufOff+off, tgt.DevID, tgt.Offset+int64(off))
						repaired := false
						if goodData != nil && opts.Repair {
							if dev, derr := fs.devices.Get(tgt.DevID); derr == nil && !dev.ReadOnly() {
								if _, werr := dev.WriteAt(goodData, tgt.Offset+int64(off)); werr == nil {
									repaired = true
									healedDevs[tgt.DevID] = struct{}{}
								}
							}
						}
						rep.addIssue("csum", msg, repaired)
					}
				}
			}
		}
	}

	// Dimension 6b: RAID5/6 P & Q parity consistency verification across all allocated Full Stripes.
	if opts.CheckData && !fs.degraded {
		for _, ch := range fs.chunks.Chunks() {
			if !IsRaid56Profile(ch.Type) {
				continue
			}
			nrData, err := Raid56DataStripes(ch)
			if err != nil {
				rep.addIssue("csum", fmt.Sprintf("invalid RAID56 chunk 0x%x: %v", ch.Logical, err), false)
				continue
			}
			nrParity := Raid56ParityCount(ch.Type)
			sl := ch.StripeLen
			if sl == 0 {
				sl = defaultStripe
			}
			fullLen := uint64(nrData) * sl
			unitSize := nodeSize
			if (ch.Type & BlockGroupData) != 0 {
				unitSize = sectorSize
			}
			if unitSize == 0 || sl%unitSize != 0 {
				unitSize = sectorSize
			}
			unitsPerStripe := int(sl / unitSize)

			// Collect active (stripeNr, unitIdx) from allocated extents in this BG.
			activeUnits := make(map[uint64][]bool)
			for _, iv := range bgAllocated[ch.Logical] {
				start := max(iv.start, ch.Logical)
				end := min(iv.end, ch.Logical+ch.Length)
				for addr := start; addr < end; addr += unitSize {
					rel := addr - ch.Logical
					sn := rel / fullLen
					uIdx := int(((rel % fullLen) % sl) / unitSize)
					mask := activeUnits[sn]
					if mask == nil {
						mask = make([]bool, unitsPerStripe)
						activeUnits[sn] = mask
					}
					mask[uIdx] = true
				}
			}
			if len(activeUnits) == 0 {
				continue
			}
			stripeNrs := make([]uint64, 0, len(activeUnits))
			for sn := range activeUnits {
				stripeNrs = append(stripeNrs, sn)
			}
			sort.Slice(stripeNrs, func(i, j int) bool { return stripeNrs[i] < stripeNrs[j] })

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
			uData := make([][]byte, nrData)

			for _, sn := range stripeNrs {
				rfs, err := MapRaid56FullStripe(ch, sn)
				if err != nil {
					continue
				}
				allDataRead := true
				for j := 0; j < nrData; j++ {
					dev, derr := fs.devices.Get(rfs.Data[j].DevID)
					if derr != nil {
						allDataRead = false
						break
					}
					if _, rerr := dev.ReadAt(dataBufs[j], rfs.Data[j].PhysOff); rerr != nil {
						allDataRead = false
						break
					}
				}
				if !allDataRead {
					continue
				}
				pReadOK := false
				if dev, derr := fs.devices.Get(rfs.P.DevID); derr == nil {
					if _, rerr := dev.ReadAt(pBuf, rfs.P.PhysOff); rerr == nil {
						pReadOK = true
					}
				}
				qReadOK := nrParity < 2
				if nrParity == 2 {
					if dev, derr := fs.devices.Get(rfs.Q.DevID); derr == nil {
						if _, rerr := dev.ReadAt(qBuf, rfs.Q.PhysOff); rerr == nil {
							qReadOK = true
						}
					}
				}
				mask := activeUnits[sn]
				for uIdx := 0; uIdx < unitsPerStripe; uIdx++ {
					if !mask[uIdx] {
						continue
					}
					off := uint64(uIdx) * unitSize
					for j := 0; j < nrData; j++ {
						uData[j] = dataBufs[j][off : off+unitSize]
					}
					if nrParity == 1 {
						_ = GenRaid5Parity(uData, expP)
					} else {
						_ = GenRaid6Parity(uData, expP, expQ)
					}
					if !pReadOK || !bytes.Equal(pBuf[off:off+unitSize], expP) {
						repaired := false
						if opts.Repair && rep.Remaining == 0 {
							if dev, derr := fs.devices.Get(rfs.P.DevID); derr == nil && !dev.ReadOnly() {
								if _, werr := dev.WriteAt(expP, rfs.P.PhysOff+int64(off)); werr == nil {
									repaired = true
									healedDevs[rfs.P.DevID] = struct{}{}
								}
							}
						}
						rep.addIssue("csum", fmt.Sprintf("RAID56 parity P mismatch chunk=0x%x stripe=%d off=0x%x devid=%d", ch.Logical, sn, off, rfs.P.DevID), repaired)
					}
					if nrParity == 2 && (!qReadOK || !bytes.Equal(qBuf[off:off+unitSize], expQ)) {
						repaired := false
						if opts.Repair && rep.Remaining == 0 {
							if dev, derr := fs.devices.Get(rfs.Q.DevID); derr == nil && !dev.ReadOnly() {
								if _, werr := dev.WriteAt(expQ, rfs.Q.PhysOff+int64(off)); werr == nil {
									repaired = true
									healedDevs[rfs.Q.DevID] = struct{}{}
								}
							}
						}
						rep.addIssue("csum", fmt.Sprintf("RAID56 parity Q mismatch chunk=0x%x stripe=%d off=0x%x devid=%d", ch.Logical, sn, off, rfs.Q.DevID), repaired)
					}
				}
			}
		}
	}

	// =========================================================================
	// Apply collected safe metadata repairs in a single atomic COW transaction
	// =========================================================================
	if opts.Repair && (len(devBytesUsedFix) > 0 || len(dirtyBGs) > 0 || needSBBytesUsedFix || len(inodeFixes) > 0) {
		// Reload allocator fresh from healed disk state while preserving any unsynced pin protection.
		fs.invalidateAllocatorPreservingPinsLocked()
		t, terr := fs.ensureActiveTxLocked()
		if terr != nil {
			return rep, fmt.Errorf("btrfs check -repair: begin tx: %w", terr)
		}
		t.forceCommit = true

		// 1. Apply DEV_ITEM.BytesUsed fixes in CHUNK_TREE.
		if len(devBytesUsedFix) > 0 {
			chunkTree, cerr := t.tree(ChunkTreeObjectID)
			if cerr != nil {
				fs.rollbackFailedCommitLocked()
				return rep, cerr
			}
			for devID, wantUsed := range devBytesUsedFix {
				m, ok := fs.devices.Member(devID)
				if !ok {
					continue
				}
				m.DevItem.BytesUsed = wantUsed
				devBuf := make([]byte, DevItemSize)
				PutDevItem(devBuf, m.DevItem)
				if err := chunkTree.Put(DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: devID}, devBuf); err != nil {
					fs.rollbackFailedCommitLocked()
					return rep, err
				}
				if devID == fs.sb.DevItem.DevID {
					fs.sb.DevItem.BytesUsed = wantUsed
				}
			}
			t.chunkTreeDirty = true
		}

		// 2. Mark mismatched Block Groups dirty so commit rewrites BLOCK_GROUP_ITEM.Used & rebuilds FST.
		for bgStart := range dirtyBGs {
			if bg := t.alloc.findBG(bgStart); bg != nil {
				bg.dirty = true
			}
		}

		// 3. Apply INODE_ITEM fixes (nlink, nbytes, dir size) across subvolumes/snapshots.
		for _, fx := range inodeFixes {
			svTree, serr := t.openTree(fx.subvolID, true)
			if serr != nil {
				fs.rollbackFailedCommitLocked()
				return rep, serr
			}
			in, gerr := t.getInodeTx(svTree, fx.ino)
			if gerr != nil {
				fs.rollbackFailedCommitLocked()
				return rep, gerr
			}
			if fx.fixNLink {
				in.NLink = fx.wantNLink
			}
			if fx.fixNBytes {
				in.NBytes = fx.wantNByte
			}
			if fx.fixSize {
				in.Size = fx.wantSize
			}
			in.TransID = t.gen
			in.Sequence++
			if err := svTree.Put(DiskKey{ObjectID: fx.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
				fs.rollbackFailedCommitLocked()
				return rep, err
			}
		}

		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return rep, fmt.Errorf("btrfs check -repair: commit metadata fixes: %w", err)
		}
		fs.dirLowerClear()
	} else if len(healedDevs) > 0 {
		for devID := range healedDevs {
			if dev, derr := fs.devices.Get(devID); derr == nil {
				if serr := dev.Sync(); serr != nil {
					return rep, serr
				}
			}
		}
		fs.nodeCache.Clear()
		fs.compCache.Clear()
	}

	return rep, nil
}

// readFSTForBGLocked decodes FREE_SPACE_INFO + FREE_SPACE_EXTENT / FREE_SPACE_BITMAP items for bg.
func (fs *FS) readFSTForBGLocked(bg BlockGroupItem, sectorSize uint64) (freeIvs []interval, hasInfo bool, infoCount uint32, err error) {
	bgStart := bg.Start
	bgEnd := bg.Start + bg.Length
	minKey := DiskKey{ObjectID: bgStart, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: bgEnd - 1, Type: math.MaxUint8, Offset: math.MaxUint64}

	var ivs []interval
	err = fs.ScanRange(fs.freeSpaceRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
		switch item.Key.Type {
		case FreeSpaceInfoKey:
			if item.Key.ObjectID == bgStart && item.Key.Offset == bg.Length && len(item.Data) >= FreeSpaceInfoSize {
				hasInfo = true
				infoCount = binary.LittleEndian.Uint32(item.Data[0:4])
			}
		case FreeSpaceExtentKey:
			s := item.Key.ObjectID
			e := s + item.Key.Offset
			if item.Key.Offset > 0 {
				ivs = append(ivs, interval{start: s, end: e})
			}
		case FreeSpaceBitmapKey:
			bmStart := item.Key.ObjectID
			bmLen := item.Key.Offset
			numBits := bmLen / sectorSize
			var runStart uint64
			inRun := false
			for bit := uint64(0); bit < numBits; bit++ {
				byteIdx := bit >> 3
				if byteIdx >= uint64(len(item.Data)) {
					break
				}
				isFree := (item.Data[byteIdx] & (1 << (bit & 7))) != 0
				if isFree && !inRun {
					runStart = bmStart + bit*sectorSize
					inRun = true
				} else if !isFree && inRun {
					ivs = append(ivs, interval{start: runStart, end: bmStart + bit*sectorSize})
					inRun = false
				}
			}
			if inRun {
				ivs = append(ivs, interval{start: runStart, end: bmStart + numBits*sectorSize})
			}
		}
		return nil
	})
	if err != nil {
		return nil, false, 0, err
	}
	// Sort and merge adjacent intervals (a free span may cross a bitmap item boundary).
	sort.Slice(ivs, func(i, j int) bool { return ivs[i].start < ivs[j].start })
	merged := ivs[:0]
	for _, iv := range ivs {
		if len(merged) > 0 && merged[len(merged)-1].end == iv.start {
			merged[len(merged)-1].end = iv.end
		} else {
			merged = append(merged, iv)
		}
	}
	return merged, hasInfo, infoCount, nil
}

func intervalsEqual(a, b []interval) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
