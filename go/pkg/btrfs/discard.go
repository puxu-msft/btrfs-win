package btrfs

import (
	"math"
)

// DiscardReport summarizes the physical ranges and bytes discarded/trimmed across all devices.
type DiscardReport struct {
	DevicesProcessed int
	RangesDiscarded  int
	BytesDiscarded   uint64
}

// safeSubtractProtected removes [0, 1 MiB) and a 64 KiB guard window around every Btrfs superblock offset
// from physical candidate intervals so discard/TRIM can NEVER touch boot sectors or superblocks.
func safeSubtractProtected(ivs []interval, devSize uint64, align uint64) []interval {
	const oneMiB uint64 = 1024 * 1024
	const sbGuard uint64 = 65536

	protected := []interval{{start: 0, end: oneMiB}}
	for _, sbOff := range SuperblockOffsets {
		s := uint64(sbOff)
		if s < devSize {
			protected = insertInterval(protected, interval{start: s, end: min(devSize, s+sbGuard)})
		}
	}

	cur := ivs
	for _, p := range protected {
		cur, _ = removeInterval(cur, p)
	}

	// Clamp to devSize and align inward to align boundary (start up, end down).
	var out []interval
	for _, iv := range cur {
		s := iv.start
		e := iv.end
		if e > devSize {
			e = devSize
		}
		s = alignUp(s, align)
		e = (e / align) * align
		if e > s {
			out = append(out, interval{start: s, end: e})
		}
	}
	return out
}

// Discard issues block-level Discard/TRIM (or sparse hole-punching on image files) across:
//   1. Unallocated physical regions outside all DEV_EXTENTs on every device;
//   2. Free (unallocated & unpinned) regions inside every allocated block group.
// Protected regions [0, 1 MiB) and all superblock locations are strictly excluded.
func (fs *FS) Discard() (DiscardReport, error) {
	fs.mu.Lock()
	defer fs.mu.Unlock()

	if fs.readOnly {
		return DiscardReport{}, ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitLocked(); err != nil {
			return DiscardReport{}, err
		}
	}
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		return DiscardReport{}, err
	}

	const oneMiB uint64 = 1024 * 1024
	candidatesByDev := make(map[uint64][]interval, fs.devices.Count())

	// 1. Collect unallocated physical device space (outside all DEV_EXTENTs) for each device.
	for _, m := range fs.devices.Members() {
		devID := m.DevItem.DevID
		devTotal := m.DevItem.TotalBytes
		if sz := uint64(m.Dev.Size()); sz < devTotal {
			devTotal = sz
		}
		usedPhys := []interval{{start: 0, end: oneMiB}}
		minKey := DiskKey{ObjectID: devID, Type: DevExtentKey, Offset: 0}
		maxKey := DiskKey{ObjectID: devID, Type: DevExtentKey, Offset: math.MaxUint64}
		if err := fs.ScanRange(fs.devRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
			de, err := ParseDevExtent(item.Data)
			if err != nil {
				return err
			}
			usedPhys = insertInterval(usedPhys, interval{start: item.Key.Offset, end: item.Key.Offset + de.Length})
			return nil
		}); err != nil {
			return DiscardReport{}, err
		}

		cur := oneMiB
		for _, iv := range usedPhys {
			if iv.start > cur {
				candidatesByDev[devID] = insertInterval(candidatesByDev[devID], interval{start: cur, end: iv.start})
			}
			if iv.end > cur {
				cur = iv.end
			}
		}
		if cur < devTotal {
			candidatesByDev[devID] = insertInterval(candidatesByDev[devID], interval{start: cur, end: devTotal})
		}
	}

	// 2. Collect free space intervals inside every block group and map them to physical stripes.
	for _, bg := range alloc.groups {
		for _, freeIV := range freeSpaceIntervals(bg) {
			segs, err := fs.chunks.MapSegments(freeIV.start, freeIV.end-freeIV.start)
			if err != nil {
				continue
			}
			for _, seg := range segs {
				for _, tgt := range seg.Targets {
					if tgt.Offset < 0 {
						continue
					}
					pStart := uint64(tgt.Offset)
					candidatesByDev[tgt.DevID] = insertInterval(candidatesByDev[tgt.DevID], interval{
						start: pStart,
						end:   pStart + seg.Length,
					})
				}
			}
		}
	}

	// 3. Filter protected regions and invoke Device.Discard on every member device.
	var rep DiscardReport
	align := uint64(fs.sb.SectorSize)
	if align < 4096 {
		align = 4096
	}
	for _, m := range fs.devices.Members() {
		devID := m.DevItem.DevID
		devSize := uint64(m.Dev.Size())
		devAlign := max(align, uint64(m.Dev.SectorSize()))
		safe := safeSubtractProtected(candidatesByDev[devID], devSize, devAlign)
		rep.DevicesProcessed++
		for _, iv := range safe {
			length := iv.end - iv.start
			if err := m.Dev.Discard(int64(iv.start), int64(length)); err != nil {
				return rep, err
			}
			rep.RangesDiscarded++
			rep.BytesDiscarded += length
		}
	}
	return rep, nil
}

// discardLogicalIntervalsLocked issues online discard for specific logical data ranges
// that were just freed and committed (used when mount -discard is enabled).
func (fs *FS) discardLogicalIntervalsLocked(ivs []interval) {
	candidatesByDev := make(map[uint64][]interval, fs.devices.Count())
	for _, iv := range ivs {
		if iv.end <= iv.start {
			continue
		}
		segs, err := fs.chunks.MapSegments(iv.start, iv.end-iv.start)
		if err != nil {
			continue
		}
		for _, seg := range segs {
			for _, tgt := range seg.Targets {
				if tgt.Offset < 0 {
					continue
				}
				pStart := uint64(tgt.Offset)
				candidatesByDev[tgt.DevID] = insertInterval(candidatesByDev[tgt.DevID], interval{
					start: pStart,
					end:   pStart + seg.Length,
				})
			}
		}
	}
	align := uint64(fs.sb.SectorSize)
	if align < 4096 {
		align = 4096
	}
	for devID, cands := range candidatesByDev {
		m, ok := fs.devices.Member(devID)
		if !ok || m.Dev.ReadOnly() {
			continue
		}
		devAlign := max(align, uint64(m.Dev.SectorSize()))
		safe := safeSubtractProtected(cands, uint64(m.Dev.Size()), devAlign)
		for _, iv := range safe {
			_ = m.Dev.Discard(int64(iv.start), int64(iv.end-iv.start))
		}
	}
}
