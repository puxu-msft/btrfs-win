package btrfs

import (
	"fmt"
	"math"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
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
	return fs.DiscardWithControl(nil, nil)
}

// DiscardWithControl executes online-safe block discard under strict commitMu -> mu locking,
// supporting cooperative cancellation between physical ranges and live progress reporting.
func (fs *FS) DiscardWithControl(cancel <-chan struct{}, onProgress func(DiscardProgress)) (DiscardReport, error) {
	if fs.readOnly {
		return DiscardReport{}, ErrReadOnlyFS
	}
	// Hold commitMu across Discard (strict commitMu -> fs.mu order) so no background
	// writeback batch can interleave or overtake between flush and free-space trimming.
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	if err := fs.getStickyWriteError(); err != nil {
		return DiscardReport{}, err
	}
	if err := fs.commitStagedAndDirtyUnderCommitMu(TriggerExplicitFlush, true); err != nil {
		return DiscardReport{}, err
	}

	fs.mu.Lock()
	defer fs.mu.Unlock()

	if fs.readOnly {
		return DiscardReport{}, ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return DiscardReport{}, err
		}
	}
	if fs.needsDiskSync.Load() {
		if err := fs.devices.SyncAll(); err != nil {
			fs.recordStickyWriteError(err)
			return DiscardReport{}, err
		}
		fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
	}
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		return DiscardReport{}, err
	}

	if fs.zoned {
		// 1. Reclaim any empty unpinned SWR block groups (deletes chunk + calls ResetZone).
		reclaimed, rerr := fs.reclaimEmptyZonedBGsLocked()
		if rerr != nil {
			return DiscardReport{}, rerr
		}
		var rep DiscardReport
		rep.RangesDiscarded += reclaimed
		rep.BytesDiscarded += uint64(reclaimed) * fs.zoneSize

		// 2. Reset any unmapped non-empty SWR zones outside reserved SB zones, and discard Conventional unmapped zones.
		for _, m := range fs.devices.Members() {
			rep.DevicesProcessed++
			zd, ok := blockdev.AsZoned(m.Dev)
			if !ok {
				continue
			}
			usedStarts := make(map[uint64]bool)
			minKey := DiskKey{ObjectID: m.DevItem.DevID, Type: DevExtentKey, Offset: 0}
			maxKey := DiskKey{ObjectID: m.DevItem.DevID, Type: DevExtentKey, Offset: math.MaxUint64}
			if err := fs.ScanRange(fs.devRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
				de, err := ParseDevExtent(item.Data)
				if err != nil {
					return err
				}
				for off := item.Key.Offset; off < item.Key.Offset+de.Length; off += fs.zoneSize {
					usedStarts[(off/fs.zoneSize)*fs.zoneSize] = true
				}
				return nil
			}); err != nil {
				return rep, err
			}
			allZ, err := zd.ReportZones(0, zd.ZonedInfo().NumZones)
			if err != nil {
				return rep, err
			}
			for _, z := range allZ {
				if IsReservedZonedZone(z.Start, fs.zoneSize) || usedStarts[z.Start] {
					continue
				}
				if z.Type.IsSequential() {
					if z.Condition != blockdev.ZoneCondEmpty && z.Condition != blockdev.ZoneCondReadOnly && z.Condition != blockdev.ZoneCondOffline {
						if err := zd.ResetZone(z.Start); err != nil {
							return rep, fmt.Errorf("btrfs zoned discard: reset unmapped zone 0x%x on devid=%d: %w", z.Start, m.DevItem.DevID, err)
						}
						rep.RangesDiscarded++
						rep.BytesDiscarded += z.Length
						if fs.metrics != nil {
							fs.metrics.ZonedResets.Add(1)
						}
						if fs.opts.EventLog != nil {
							fs.opts.EventLog.LogZonedZoneReset(m.DevItem.DevID, z.Start, z.Start/fs.zoneSize, "discard")
						}
					}
				} else if z.Type == blockdev.ZoneTypeConventional {
					if err := m.Dev.Discard(int64(z.Start), int64(z.Length)); err == nil {
						rep.RangesDiscarded++
						rep.BytesDiscarded += z.Length
					}
				}
			}
		}
		fs.refreshZonedActiveCount()
		return rep, nil
	}

	const oneMiB uint64 = 1024 * 1024
	candidatesByDev := make(map[uint64][]interval, fs.devices.Count())

	// 1. Collect unallocated physical device space (outside all DEV_EXTENTs) for each device.
	for _, m := range fs.devices.Members() {
		if isCancelled(cancel) {
			return DiscardReport{}, ErrMaintenanceCancelled
		}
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
	//    For RAID5/6 block groups, ONLY completely-free Full Stripes may be discarded (all data + P/Q
	//    stripes together); discarding a partial Full Stripe would corrupt P/Q parity for live neighbors.
	for _, bg := range alloc.groups {
		if isCancelled(cancel) {
			return DiscardReport{}, ErrMaintenanceCancelled
		}
		if IsRaid56Profile(bg.item.Flags) {
			ch, err := fs.chunks.FindChunk(bg.item.Start, bg.item.Length)
			if err != nil {
				continue
			}
			collectRaid56SafeDiscardRanges(ch, freeSpaceIntervals(bg), candidatesByDev)
			continue
		}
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
	members := fs.devices.Members()
	safeByDev := make([][]interval, len(members))
	var totalRanges uint64
	for i, m := range members {
		devID := m.DevItem.DevID
		devSize := uint64(m.Dev.Size())
		devAlign := max(align, uint64(m.Dev.SectorSize()))
		safeByDev[i] = safeSubtractProtected(candidatesByDev[devID], devSize, devAlign)
		totalRanges += uint64(len(safeByDev[i]))
	}
	rangesLeft := totalRanges
	emitProgress := func() {
		if onProgress != nil {
			onProgress(DiscardProgress{
				TotalRanges: totalRanges,
				RangesLeft:  rangesLeft,
				Report:      rep,
			})
		}
	}
	emitProgress()

	for i, m := range members {
		rep.DevicesProcessed++
		for _, iv := range safeByDev[i] {
			if isCancelled(cancel) {
				return rep, ErrMaintenanceCancelled
			}
			length := iv.end - iv.start
			if err := m.Dev.Discard(int64(iv.start), int64(length)); err != nil {
				return rep, err
			}
			rep.RangesDiscarded++
			rep.BytesDiscarded += length
			if rangesLeft > 0 {
				rangesLeft--
			}
			emitProgress()
		}
	}
	return rep, nil
}

// subtractIntervals removes all intervals in sub (sorted, non-overlapping) from ivs.
func subtractIntervals(ivs []interval, sub []interval) []interval {
	if len(ivs) == 0 || len(sub) == 0 {
		return ivs
	}
	cur := ivs
	for _, s := range sub {
		if len(cur) == 0 {
			break
		}
		// Quick reject when s is strictly outside [cur[0].start, cur[last].end).
		if s.end <= cur[0].start || s.start >= cur[len(cur)-1].end {
			continue
		}
		cur, _ = removeInterval(cur, s)
	}
	return cur
}

// discardLogicalIntervalsLocked issues online discard for specific logical data ranges
// that were just freed and committed (used when mount -discard is enabled).
// Every candidate interval is intersected against live allocator state so ranges that
// were reallocated (e.g. same-tx or cross-tx reuse) or remain pinned are NEVER discarded.
func (fs *FS) discardLogicalIntervalsLocked(ivs []interval) {
	if fs.alloc == nil || len(ivs) == 0 {
		return
	}
	candidatesByDev := make(map[uint64][]interval, fs.devices.Count())
	for _, iv := range ivs {
		if iv.end <= iv.start {
			continue
		}
		bg := fs.alloc.findBG(iv.start)
		if bg == nil {
			continue
		}
		bgEnd := bg.item.Start + bg.item.Length
		clamped := interval{start: max(iv.start, bg.item.Start), end: min(iv.end, bgEnd)}
		if clamped.end <= clamped.start {
			continue
		}
		freeSub := []interval{clamped}
		freeSub = subtractIntervals(freeSub, bg.allocated)
		freeSub = subtractIntervals(freeSub, bg.pinned)
		freeSub = subtractIntervals(freeSub, bg.pinnedInFlight)
		freeSub = subtractIntervals(freeSub, bg.pinnedAwaitingFlat)
		if IsRaid56Profile(bg.item.Flags) {
			// Online discard on RAID5/6: only discard Full Stripes that are 100% free across all slots.
			ch, err := fs.chunks.FindChunk(bg.item.Start, bg.item.Length)
			if err == nil {
				collectRaid56SafeDiscardRanges(ch, freeSpaceIntervals(bg), candidatesByDev)
			}
			continue
		}
		for _, fiv := range freeSub {
			segs, err := fs.chunks.MapSegments(fiv.start, fiv.end-fiv.start)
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

// collectRaid56SafeDiscardRanges maps only 100%-free Full Stripes inside RAID5/6 chunk ch
// into physical discard ranges across all nrData + nrParity stripes (preserving P/Q=0 parity).
func collectRaid56SafeDiscardRanges(ch ChunkItem, freeIvs []interval, candidatesByDev map[uint64][]interval) {
	nrData, err := Raid56DataStripes(ch)
	if err != nil || nrData <= 0 {
		return
	}
	sl := ch.StripeLen
	if sl == 0 {
		sl = defaultStripe
	}
	fullLen := uint64(nrData) * sl
	for _, iv := range freeIvs {
		if iv.end <= ch.Logical || iv.start >= ch.Logical+ch.Length {
			continue
		}
		relStart := max(iv.start, ch.Logical) - ch.Logical
		relEnd := min(iv.end, ch.Logical+ch.Length) - ch.Logical
		firstFull := alignUp(relStart, fullLen)
		lastFull := (relEnd / fullLen) * fullLen
		if lastFull <= firstFull {
			continue
		}
		startNr := firstFull / fullLen
		endNr := lastFull / fullLen
		for fsNr := startNr; fsNr < endNr; fsNr++ {
			fs, err := MapRaid56FullStripe(ch, fsNr)
			if err != nil {
				break
			}
			for _, loc := range fs.AllSlots() {
				if loc.PhysOff < 0 {
					continue
				}
				pStart := uint64(loc.PhysOff)
				candidatesByDev[loc.DevID] = insertInterval(candidatesByDev[loc.DevID], interval{
					start: pStart,
					end:   pStart + sl,
				})
			}
		}
	}
}
