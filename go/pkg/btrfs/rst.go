package btrfs

import (
	"encoding/binary"
	"fmt"
	"math"
)

// RaidStride represents one btrfs_raid_stride (16 bytes) inside a RAID_STRIPE_KEY item.
type RaidStride struct {
	DevID    uint64
	Physical uint64
}

// RaidStripeExtent represents a parsed RAID_STRIPE_KEY (230) item in RAID_STRIPE_TREE (root 12).
type RaidStripeExtent struct {
	Logical        uint64
	Length         uint64
	Encoding       uint8
	IsLegacyHeader bool // true if decoded from pre-Linux-6.13 experimental 8-byte header format
	Strides        []RaidStride
}

// ChunkProfileToRaidEncoding maps Btrfs chunk profile flags to legacy btrfs_stripe_extent.encoding.
func ChunkProfileToRaidEncoding(chunkType uint64) uint8 {
	switch chunkType & BlockGroupProfileMask {
	case BlockGroupRAID0:
		return RaidStripeEncodingRAID0
	case BlockGroupRAID1:
		return RaidStripeEncodingRAID1
	case BlockGroupDUP:
		return RaidStripeEncodingDUP
	case BlockGroupRAID10:
		return RaidStripeEncodingRAID10
	case BlockGroupRAID5:
		return RaidStripeEncodingRAID5
	case BlockGroupRAID6:
		return RaidStripeEncodingRAID6
	case BlockGroupRAID1C3:
		return RaidStripeEncodingRAID1C3
	case BlockGroupRAID1C4:
		return RaidStripeEncodingRAID1C4
	default:
		return RaidStripeEncodingUnknown
	}
}

// ParseRaidStripeExtent parses a RAID_STRIPE_KEY (230) leaf item payload.
// Per Linux v6.18 UAPI (include/uapi/linux/btrfs_tree.h), struct btrfs_stripe_extent is a bare array
// of 16-byte struct btrfs_raid_stride entries starting at offset 0 (size = 16 * N).
// Pre-6.13 experimental items with an 8-byte encoding header (size = 8 + 16 * N) are disjoint mod 16
// and are explicitly tagged with IsLegacyHeader=true so RW mounts refuse mixing wire layouts.
func ParseRaidStripeExtent(key DiskKey, data []byte) (RaidStripeExtent, error) {
	if len(data) >= RaidStrideSize && len(data)%RaidStrideSize == 0 {
		n := len(data) / RaidStrideSize
		strides := make([]RaidStride, n)
		for i := 0; i < n; i++ {
			off := i * RaidStrideSize
			strides[i] = RaidStride{
				DevID:    binary.LittleEndian.Uint64(data[off : off+8]),
				Physical: binary.LittleEndian.Uint64(data[off+8 : off+16]),
			}
		}
		return RaidStripeExtent{
			Logical: key.ObjectID,
			Length:  key.Offset,
			Strides: strides,
		}, nil
	}
	if len(data) >= RaidStripeLegacyHeaderSize+RaidStrideSize && (len(data)-RaidStripeLegacyHeaderSize)%RaidStrideSize == 0 {
		n := (len(data) - RaidStripeLegacyHeaderSize) / RaidStrideSize
		strides := make([]RaidStride, n)
		for i := 0; i < n; i++ {
			off := RaidStripeLegacyHeaderSize + i*RaidStrideSize
			strides[i] = RaidStride{
				DevID:    binary.LittleEndian.Uint64(data[off : off+8]),
				Physical: binary.LittleEndian.Uint64(data[off+8 : off+16]),
			}
		}
		return RaidStripeExtent{
			Logical:        key.ObjectID,
			Length:         key.Offset,
			Encoding:       data[0],
			IsLegacyHeader: true,
			Strides:        strides,
		}, nil
	}
	return RaidStripeExtent{}, fmt.Errorf("btrfs: invalid RAID_STRIPE item size %d at logical 0x%x", len(data), key.ObjectID)
}

// MarshalRaidStripeExtent encodes a RaidStripeExtent into Linux 6.18 UAPI struct btrfs_stripe_extent
// wire format (bare array of 16-byte struct btrfs_raid_stride entries starting at offset 0).
func MarshalRaidStripeExtent(e RaidStripeExtent) []byte {
	buf := make([]byte, len(e.Strides)*RaidStrideSize)
	for i, s := range e.Strides {
		off := i * RaidStrideSize
		binary.LittleEndian.PutUint64(buf[off:off+8], s.DevID)
		binary.LittleEndian.PutUint64(buf[off+8:off+16], s.Physical)
	}
	return buf
}

// rstSupportedProfileMask matches Linux v6.18 BTRFS_RST_SUPP_BLOCK_GROUP_MASK.
const rstSupportedProfileMask = BlockGroupDUP | BlockGroupRAID1 | BlockGroupRAID1C3 | BlockGroupRAID1C4 | BlockGroupRAID0 | BlockGroupRAID10

// needsRaidStripe matches Linux v6.18 btrfs_need_stripe_tree_update:
// strictly pure DATA block groups (NOT mixed DATA|METADATA) with a supported RAID profile.
func (fs *FS) needsRaidStripe(chunkType uint64) bool {
	if !fs.hasRaidStripe {
		return false
	}
	if (chunkType & BlockGroupTypeMask) != BlockGroupData {
		return false
	}
	return (chunkType & rstSupportedProfileMask) != 0
}

// probeRaidStripeCompatLocked scans RAID_STRIPE_TREE on open; if any item uses the obsolete
// pre-Linux-6.13 8-byte header format or an unparseable payload, returns an error so the volume
// degrades safely to read-only instead of writing incompatible Linux 6.18 entries alongside it.
func (fs *FS) probeRaidStripeCompatLocked() error {
	if !fs.hasRaidStripe || fs.raidStripeRoot.Bytenr == 0 {
		return nil
	}
	minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
	var incompatErr error
	err := fs.ScanRange(fs.raidStripeRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type != RaidStripeKey {
			return nil
		}
		e, perr := ParseRaidStripeExtent(item.Key, item.Data)
		if perr != nil {
			incompatErr = fmt.Errorf("invalid RAID_STRIPE_TREE item at 0x%x: %w", item.Key.ObjectID, perr)
			return errStopScan
		}
		if e.IsLegacyHeader {
			incompatErr = fmt.Errorf("legacy pre-Linux-6.13 8-byte RAID_STRIPE_TREE layout detected at 0x%x; mounted read-only to prevent mixed wire formats", item.Key.ObjectID)
			return errStopScan
		}
		return nil
	})
	if err != nil {
		return fmt.Errorf("failed to inspect RAID_STRIPE_TREE: %w", err)
	}
	return incompatErr
}

func (fs *FS) liveRaidStripeRootLocked() uint64 {
	if fs.activeTx != nil {
		if ct, ok := fs.activeTx.trees[RaidStripeTreeObjectID]; ok {
			return ct.root
		}
	}
	return fs.raidStripeRoot.Bytenr
}

// lookupRaidStripeSegments maps [logical, logical+length) using RAID_STRIPE_TREE entries.
// Any uncovered sub-range falls back to ChunkMap.MapSegments.
func (fs *FS) lookupRaidStripeSegments(logical, length uint64) ([]MappedSegment, error) {
	rstRoot := fs.liveRaidStripeRootLocked()
	if rstRoot == 0 || length == 0 {
		return fs.chunks.MapSegments(logical, length)
	}
	end := logical + length
	var entries []RaidStripeExtent

	// Check predecessor item that may overlap logical.
	if prev, ok, err := fs.SearchLower(rstRoot, DiskKey{
		ObjectID: logical,
		Type:     RaidStripeKey,
		Offset:   math.MaxUint64,
	}); err != nil {
		return nil, err
	} else if ok && prev.Key.Type == RaidStripeKey && prev.Key.ObjectID+prev.Key.Offset > logical {
		e, err := ParseRaidStripeExtent(prev.Key, prev.Data)
		if err != nil {
			return nil, err
		}
		entries = append(entries, e)
	}

	// Scan remaining items strictly after prev (or from logical if no prev).
	scanStart := logical
	if len(entries) > 0 {
		scanStart = entries[0].Logical + 1
	}
	if end > scanStart {
		minKey := DiskKey{ObjectID: scanStart, Type: RaidStripeKey, Offset: 0}
		maxKey := DiskKey{ObjectID: end - 1, Type: RaidStripeKey, Offset: math.MaxUint64}
		if err := fs.ScanRange(rstRoot, minKey, maxKey, func(item LeafItem) error {
			if item.Key.Type != RaidStripeKey {
				return nil
			}
			e, err := ParseRaidStripeExtent(item.Key, item.Data)
			if err != nil {
				return err
			}
			entries = append(entries, e)
			return nil
		}); err != nil {
			return nil, err
		}
	}

	if len(entries) == 0 {
		return fs.chunks.MapSegments(logical, length)
	}

	var segs []MappedSegment
	cur := logical
	for _, e := range entries {
		eEnd := e.Logical + e.Length
		if eEnd <= cur || e.Logical >= end {
			continue
		}
		if e.Logical > cur {
			gapSegs, err := fs.chunks.MapSegments(cur, e.Logical-cur)
			if err != nil {
				return nil, err
			}
			for i := range gapSegs {
				gapSegs[i].BufOff += cur - logical
			}
			segs = append(segs, gapSegs...)
			cur = e.Logical
		}
		ovEnd := min(eEnd, end)
		delta := cur - e.Logical
		targets := make([]PhysTarget, len(e.Strides))
		for i, st := range e.Strides {
			targets[i] = PhysTarget{
				DevID:  st.DevID,
				Offset: int64(st.Physical + delta),
			}
		}
		segs = append(segs, MappedSegment{
			Logical: cur,
			BufOff:  cur - logical,
			Length:  ovEnd - cur,
			Targets: targets,
		})
		cur = ovEnd
		if cur >= end {
			break
		}
	}
	if cur < end {
		tailSegs, err := fs.chunks.MapSegments(cur, end-cur)
		if err != nil {
			return nil, err
		}
		for i := range tailSegs {
			tailSegs[i].BufOff += cur - logical
		}
		segs = append(segs, tailSegs...)
	}
	return segs, nil
}

// queueRaidStripeInsert records RAID_STRIPE_TREE entries for a newly allocated data extent.
func (t *tx) queueRaidStripeInsert(logical, length uint64) error {
	c, err := t.fs.chunks.FindChunk(logical, length)
	if err != nil {
		return err
	}
	if !t.fs.needsRaidStripe(c.Type) {
		return nil
	}
	segs, err := t.fs.chunks.MapSegments(logical, length)
	if err != nil {
		return err
	}
	enc := ChunkProfileToRaidEncoding(c.Type)
	for _, seg := range segs {
		strides := make([]RaidStride, len(seg.Targets))
		for i, tgt := range seg.Targets {
			strides[i] = RaidStride{
				DevID:    tgt.DevID,
				Physical: uint64(tgt.Offset),
			}
		}
		t.rstInserts = append(t.rstInserts, RaidStripeExtent{
			Logical:  seg.Logical,
			Length:   seg.Length,
			Encoding: enc,
			Strides:  strides,
		})
	}
	return nil
}

func (t *tx) flushRaidStripeWrites() error {
	if len(t.rstInserts) == 0 || !t.fs.hasRaidStripe {
		t.rstInserts = nil
		return nil
	}
	rstTree, err := t.tree(RaidStripeTreeObjectID)
	if err != nil {
		return err
	}
	for _, e := range t.rstInserts {
		key := DiskKey{ObjectID: e.Logical, Type: RaidStripeKey, Offset: e.Length}
		if err := rstTree.Put(key, MarshalRaidStripeExtent(e)); err != nil {
			return err
		}
	}
	t.rstInserts = nil
	return nil
}

func (t *tx) applyRaidStripeRemoves(rems []interval) error {
	if len(rems) == 0 || !t.fs.hasRaidStripe {
		return nil
	}
	rstTree, err := t.tree(RaidStripeTreeObjectID)
	if err != nil {
		return err
	}
	for _, rem := range rems {
		var overlapping []LeafItem
		if prev, ok, err := rstTree.SearchLower(DiskKey{
			ObjectID: rem.start,
			Type:     RaidStripeKey,
			Offset:   math.MaxUint64,
		}); err != nil {
			return err
		} else if ok && prev.Key.Type == RaidStripeKey && prev.Key.ObjectID+prev.Key.Offset > rem.start {
			overlapping = append(overlapping, prev)
		}
		scanStart := rem.start
		if len(overlapping) > 0 {
			scanStart = overlapping[0].Key.ObjectID + 1
		}
		if rem.end > scanStart {
			minKey := DiskKey{ObjectID: scanStart, Type: RaidStripeKey, Offset: 0}
			maxKey := DiskKey{ObjectID: rem.end - 1, Type: RaidStripeKey, Offset: math.MaxUint64}
			if err := rstTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
				if item.Key.Type == RaidStripeKey {
					overlapping = append(overlapping, item)
				}
				return nil
			}); err != nil {
				return err
			}
		}

		for _, it := range overlapping {
			e, err := ParseRaidStripeExtent(it.Key, it.Data)
			if err != nil {
				return err
			}
			eEnd := e.Logical + e.Length
			if eEnd <= rem.start || e.Logical >= rem.end {
				continue
			}
			if _, err := rstTree.Delete(it.Key); err != nil {
				return err
			}
			// Preserve any surviving left/right sub-ranges (defensive for partial frees).
			if e.Logical < rem.start {
				left := RaidStripeExtent{
					Logical:  e.Logical,
					Length:   rem.start - e.Logical,
					Encoding: e.Encoding,
					Strides:  e.Strides,
				}
				if err := rstTree.Put(DiskKey{ObjectID: left.Logical, Type: RaidStripeKey, Offset: left.Length}, MarshalRaidStripeExtent(left)); err != nil {
					return err
				}
			}
			if eEnd > rem.end {
				delta := rem.end - e.Logical
				rightStrides := make([]RaidStride, len(e.Strides))
				for i, st := range e.Strides {
					rightStrides[i] = RaidStride{DevID: st.DevID, Physical: st.Physical + delta}
				}
				right := RaidStripeExtent{
					Logical:  rem.end,
					Length:   eEnd - rem.end,
					Encoding: e.Encoding,
					Strides:  rightStrides,
				}
				if err := rstTree.Put(DiskKey{ObjectID: right.Logical, Type: RaidStripeKey, Offset: right.Length}, MarshalRaidStripeExtent(right)); err != nil {
					return err
				}
			}
		}
	}
	return nil
}
