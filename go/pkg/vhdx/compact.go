package vhdx

import (
	"fmt"
	"sort"
)

// CompactReport summarizes the physical space reclaimed by Compact.
type CompactReport struct {
	BeforeBytes     int64 `json:"beforeBytes"`
	AfterBytes      int64 `json:"afterBytes"`
	BlocksReclaimed int   `json:"blocksReclaimed"`
	BlocksMoved     int   `json:"blocksMoved"`
}

type allocatedChunk struct {
	batIdx   uint64
	state    uint64
	physOff  int64
	lenBytes int64
}

func isAllZeroBytes(b []byte) bool {
	for _, v := range b {
		if v != 0 {
			return false
		}
	}
	return true
}

// CompactOptions configures VHDX Compact behavior.
// Zero-value CompactOptions{} enables write-log BAT protection by default for crash safety;
// set DisableWriteLog: true to explicitly disable log-journaled BAT updates during compaction.
type CompactOptions struct {
	DisableWriteLog bool
}

// Compact physically shrinks a dynamic or differencing VHDX container using default crash-safe
// write-log BAT protection. Fixed VHDX containers (LeaveBlocksAllocated=1) are left unchanged.
func Compact(path string) (CompactReport, error) {
	return CompactWithOptions(path, CompactOptions{})
}

// CompactWithOptions physically shrinks a dynamic or differencing VHDX container with explicit options.
func CompactWithOptions(path string, opts CompactOptions) (CompactReport, error) {
	return compactInternal(path, opts, nil, nil)
}

func compactInternal(
	path string,
	opts CompactOptions,
	orderHook func(step string),
	afterRelocHook func(d *Device, batIdx uint64, oldEntry uint64) error,
) (CompactReport, error) {
	d, err := OpenDeviceWithOptions(path, false, OpenOptions{EnableWriteLog: !opts.DisableWriteLog})
	if err != nil {
		return CompactReport{}, err
	}
	defer d.Close()
	d.diffOrderHook = orderHook

	st, err := d.file.Stat()
	if err != nil {
		return CompactReport{}, err
	}
	rep := CompactReport{
		BeforeBytes: st.Size(),
		AfterBytes:  st.Size(),
	}
	if d.leaveAlloc {
		return rep, nil
	}

	d.mu.Lock()
	defer d.mu.Unlock()

	if len(d.pendingBat) > 0 {
		if err := d.flushPendingBatLocked(); err != nil {
			return rep, err
		}
	}

	// Compact only rearranges physical blocks without altering any virtual disk bytes,
	// so rotate FileWriteGuid ONLY (preserving DataWriteGuid so differencing children stay valid!).
	if err := d.ensureFileWriteGUIDRotatedLocked(); err != nil {
		return rep, err
	}

	totalPayloadBlocks := (uint64(d.virtualSize) + d.blockSize - 1) / d.blockSize
	buf := make([]byte, d.blockSize)

	// 1. Reclaim any FULLY_PRESENT payload blocks whose contents are entirely zero.
	for blkIdx := uint64(0); blkIdx < totalPayloadBlocks; blkIdx++ {
		batIdx := d.payloadBATIndex(blkIdx)
		entry := d.batEntries[batIdx]
		if (entry & 0x7) != batStateFullyPresent {
			continue
		}
		physOff := int64((entry >> 20) << 20)
		if _, err := d.file.ReadAt(buf, physOff); err != nil {
			return rep, fmt.Errorf("vhdx compact: read payload block %d: %w", blkIdx, err)
		}
		if isAllZeroBytes(buf) {
			if d.diffOrderHook != nil {
				d.diffOrderHook("compact_reclaim_bat_write")
			}
			if err := d.writeBATEntryLocked(batIdx, batStateZero); err != nil {
				return rep, err
			}
			rep.BlocksReclaimed++
		}
	}
	// Crash-safety barrier: in -no-vhdx-log mode, writeBATEntryLocked updates BAT in page cache
	// without flushing. MUST Sync() reclaimed BAT entries BEFORE Phase 4 relocation overwrites
	// the freed physical slots, so a crash mid-relocation never leaves an old on-disk BAT entry
	// pointing at overwritten slot bytes!
	if rep.BlocksReclaimed > 0 && !d.enableWriteLog {
		if d.diffOrderHook != nil {
			d.diffOrderHook("compact_reclaim_bat_sync")
		}
		if err := d.file.Sync(); err != nil {
			return rep, fmt.Errorf("vhdx compact: sync reclaimed BAT entries before relocation: %w", err)
		}
	}

	// 2. Collect all remaining live allocated blocks (payload blocks + differencing sector bitmap blocks).
	var live []allocatedChunk
	isSectorBitmapBAT := func(idx uint64) bool {
		return (idx % (d.chunkRatio + 1)) == d.chunkRatio
	}
	for batIdx, entry := range d.batEntries {
		state := entry & 0x7
		physOff := int64((entry >> 20) << 20)
		if physOff == 0 {
			continue
		}
		if isSectorBitmapBAT(uint64(batIdx)) {
			if state == sbStatePresent {
				live = append(live, allocatedChunk{
					batIdx:   uint64(batIdx),
					state:    state,
					physOff:  physOff,
					lenBytes: vhdxMiB,
				})
			}
		} else {
			if state == batStateFullyPresent || state == batStatePartiallyPresent {
				live = append(live, allocatedChunk{
					batIdx:   uint64(batIdx),
					state:    state,
					physOff:  physOff,
					lenBytes: int64(d.blockSize),
				})
			}
		}
	}

	// 3. Build MiB-granularity occupancy bitmap starting at minDataOff (above Header/Log/BAT/Metadata).
	minMiB := d.minDataOff / vhdxMiB
	endMiB := d.fileEndOff / vhdxMiB
	for _, c := range live {
		if cEnd := (c.physOff + c.lenBytes) / vhdxMiB; cEnd > endMiB {
			endMiB = cEnd
		}
	}
	if endMiB < minMiB {
		endMiB = minMiB
	}
	used := make([]bool, endMiB)
	for i := int64(0); i < minMiB; i++ {
		used[i] = true
	}
	for _, c := range live {
		s := c.physOff / vhdxMiB
		n := c.lenBytes / vhdxMiB
		for k := int64(0); k < n; k++ {
			if s+k < int64(len(used)) {
				used[s+k] = true
			}
		}
	}

	findFreeRun := func(needMiB, limitStartMiB int64) int64 {
		run := int64(0)
		for i := minMiB; i < limitStartMiB; i++ {
			if !used[i] {
				run++
				if run == needMiB {
					return i - needMiB + 1
				}
			} else {
				run = 0
			}
		}
		return -1
	}

	// 4. Relocate trailing live blocks STRICTLY into non-overlapping lower free MiB runs
	// (never overwrite any bytes of the source block before BAT points to the new copy!).
	sort.Slice(live, func(i, j int) bool { return live[i].physOff > live[j].physOff })
	for i := range live {
		c := &live[i]
		srcMiB := c.physOff / vhdxMiB
		needMiB := c.lenBytes / vhdxMiB

		dstMiB := findFreeRun(needMiB, srcMiB)
		if dstMiB < 0 || dstMiB+needMiB > srcMiB {
			continue
		}

		dstOff := dstMiB * vhdxMiB
		copyBuf := buf[:c.lenBytes]
		if _, err := d.file.ReadAt(copyBuf, c.physOff); err != nil {
			return rep, fmt.Errorf("vhdx compact: read block at 0x%x: %w", c.physOff, err)
		}
		if d.diffOrderHook != nil {
			d.diffOrderHook("compact_reloc_write")
		}
		if _, err := d.file.WriteAt(copyBuf, dstOff); err != nil {
			return rep, fmt.Errorf("vhdx compact: write relocated block at 0x%x: %w", dstOff, err)
		}
		if d.diffOrderHook != nil {
			d.diffOrderHook("compact_reloc_payload_sync")
		}
		if err := d.file.Sync(); err != nil {
			return rep, fmt.Errorf("vhdx compact: sync relocated block: %w", err)
		}
		oldEntry := d.batEntries[c.batIdx]
		newEntry := (uint64(dstMiB) << 20) | c.state
		if d.diffOrderHook != nil {
			d.diffOrderHook("compact_reloc_bat_write")
		}
		if err := d.writeBATEntryLocked(c.batIdx, newEntry); err != nil {
			return rep, err
		}
		if d.diffOrderHook != nil {
			d.diffOrderHook("compact_reloc_bat_sync")
		}
		if err := d.file.Sync(); err != nil {
			return rep, fmt.Errorf("vhdx compact: sync BAT after relocation: %w", err)
		}
		if afterRelocHook != nil {
			if herr := afterRelocHook(d, c.batIdx, oldEntry); herr != nil {
				return rep, herr
			}
		}

		for k := int64(0); k < needMiB; k++ {
			used[srcMiB+k] = false
		}
		for k := int64(0); k < needMiB; k++ {
			used[dstMiB+k] = true
		}
		c.physOff = dstOff
		rep.BlocksMoved++
	}

	// 5. Truncate the physical file to the highest live block end (aligned to 1 MiB, >= minDataOff),
	// fill any tiny remaining internal gap so no sparse ranges survive, and clear FILE_ATTRIBUTE_SPARSE_FILE
	// so Windows native Mount-DiskImage / vhdmp.sys can attach the compacted VHDX.
	newEndOff := d.minDataOff
	for _, c := range live {
		if cEnd := c.physOff + c.lenBytes; cEnd > newEndOff {
			newEndOff = cEnd
		}
	}
	if rem := newEndOff % vhdxMiB; rem != 0 {
		newEndOff += vhdxMiB - rem
	}
	newEndMiB := newEndOff / vhdxMiB
	var zeroMiB []byte
	for m := minMiB; m < newEndMiB && m < int64(len(used)); m++ {
		if !used[m] {
			if zeroMiB == nil {
				zeroMiB = make([]byte, vhdxMiB)
			}
			if _, err := d.file.WriteAt(zeroMiB, m*vhdxMiB); err != nil {
				return rep, fmt.Errorf("vhdx compact: fill gap at 0x%x: %w", m*vhdxMiB, err)
			}
		}
	}
	if err := d.file.Sync(); err != nil {
		return rep, err
	}
	if newEndOff < rep.BeforeBytes {
		if err := d.file.Truncate(newEndOff); err != nil {
			return rep, fmt.Errorf("vhdx compact: truncate to %d: %w", newEndOff, err)
		}
		d.fileEndOff = newEndOff
		rep.AfterBytes = newEndOff
	} else {
		rep.AfterBytes = rep.BeforeBytes
	}
	if err := clearSparseFlag(d.file, rep.AfterBytes); err != nil {
		return rep, err
	}
	if err := d.file.Sync(); err != nil {
		return rep, err
	}

	return rep, nil
}
