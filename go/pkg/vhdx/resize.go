package vhdx

import (
	"encoding/binary"
	"fmt"
	"hash/crc32"
)

// ResizeOptions configures [MS-VHDX] virtual disk resizing.
type ResizeOptions struct {
	EnableWriteLog bool
}

// ResizeReport summarizes a completed VHDX resize operation.
type ResizeReport struct {
	OldVirtualSize int64
	NewVirtualSize int64
	BatRelocated   bool
}

// Resize grows (or safely shrinks when no allocated blocks lie in the truncated tail)
// a standalone [MS-VHDX] 1.0 container to newSize bytes.
//   - Dynamic VHDX growth updates Metadata VirtualDiskSize and expands (or relocates when
//     crossing existing BAT region capacity) the BAT table per [MS-VHDX] 1.0, rotating
//     FileWriteGuid & DataWriteGuid and optionally journaling metadata sectors via the VHDX log.
//   - Shrinking fails closed if any allocated payload block overlaps [newSize, oldSize).
//   - Differencing VHDX (.avhdx) and fixed VHDX shrink/incompatible layouts fail closed.
func Resize(path string, newSize uint64, opts ResizeOptions) (ResizeReport, error) {
	const minVhdxSize uint64 = 4 * vhdxMiB
	const maxVhdxSize uint64 = 64 << 40 // 64 TiB per [MS-VHDX]

	d, err := OpenDeviceWithOptions(path, false, OpenOptions{EnableWriteLog: opts.EnableWriteLog})
	if err != nil {
		return ResizeReport{}, err
	}
	defer d.Close()

	d.mu.Lock()
	defer d.mu.Unlock()

	if d.hasParent {
		return ResizeReport{}, fmt.Errorf("vhdx resize: cannot resize differencing VHDX %q", path)
	}
	if d.leaveAlloc {
		return ResizeReport{}, fmt.Errorf("vhdx resize: fixed-size VHDX %q resize is not supported (only dynamic VHDX containers are supported)", path)
	}
	if d.vdsItemOff == 0 || d.metaFileOff < vhdxMiB {
		return ResizeReport{}, fmt.Errorf("vhdx resize: missing VirtualDiskSize metadata entry in %q", path)
	}
	if newSize < minVhdxSize || newSize > maxVhdxSize {
		return ResizeReport{}, fmt.Errorf("vhdx resize: target size %d out of range [%d, %d]", newSize, minVhdxSize, maxVhdxSize)
	}
	secSz := uint64(d.sectorSize)
	if newSize%secSz != 0 {
		return ResizeReport{}, fmt.Errorf("vhdx resize: target size %d must be a multiple of LogicalSectorSize (%d)", newSize, secSz)
	}

	oldSize := uint64(d.virtualSize)
	rep := ResizeReport{
		OldVirtualSize: int64(oldSize),
		NewVirtualSize: int64(newSize),
	}
	if newSize == oldSize {
		return rep, nil
	}

	if len(d.pendingBat) > 0 {
		if err := d.flushPendingBatLocked(); err != nil {
			return ResizeReport{}, err
		}
	}

	oldPayloadBlocks := (oldSize + d.blockSize - 1) / d.blockSize
	newPayloadBlocks := (newSize + d.blockSize - 1) / d.blockSize

	oldBATEntries := oldPayloadBlocks
	if oldPayloadBlocks > 0 {
		oldBATEntries = oldPayloadBlocks + (oldPayloadBlocks-1)/d.chunkRatio
	}
	newBATEntries := newPayloadBlocks
	if newPayloadBlocks > 0 {
		newBATEntries = newPayloadBlocks + (newPayloadBlocks-1)/d.chunkRatio
	}

	// Shrink safety verification: refuse if any allocated block lies at or past newSize
	// (or if a partial trailing allocated block has non-zero data beyond newSize).
	if newSize < oldSize {
		for blkIdx := newPayloadBlocks; blkIdx < oldPayloadBlocks; blkIdx++ {
			batIdx := d.payloadBATIndex(blkIdx)
			if batIdx >= uint64(len(d.batEntries)) {
				continue
			}
			state := d.batEntries[batIdx] & 0x7
			if state == batStateFullyPresent || state == batStatePartiallyPresent {
				return ResizeReport{}, fmt.Errorf("vhdx resize: refusing to shrink %q to %d: payload block %d (offset 0x%x) is allocated; shrink filesystem and run 'vhdx compact' first",
					path, newSize, blkIdx, blkIdx*d.blockSize)
			}
		}
		if rem := newSize % d.blockSize; rem != 0 && newPayloadBlocks > 0 {
			lastBlk := newPayloadBlocks - 1
			batIdx := d.payloadBATIndex(lastBlk)
			if batIdx < uint64(len(d.batEntries)) {
				entry := d.batEntries[batIdx]
				if state := entry & 0x7; state == batStateFullyPresent || state == batStatePartiallyPresent {
					physOff := int64((entry >> 20) << 20)
					tailLen := d.blockSize - rem
					tailBuf := make([]byte, tailLen)
					if _, err := d.file.ReadAt(tailBuf, physOff+int64(rem)); err != nil {
						return ResizeReport{}, fmt.Errorf("vhdx resize: read trailing block %d: %w", lastBlk, err)
					}
					if !isAllZeroSlice(tailBuf) {
						return ResizeReport{}, fmt.Errorf("vhdx resize: refusing to shrink %q to %d: trailing block %d contains non-zero data beyond target size",
							path, newSize, lastBlk)
					}
				}
			}
		}
	}

	// Rotate FileWriteGuid + DataWriteGuid before mutating container metadata.
	if err := d.ensureDataWriteGUIDRotatedLocked(); err != nil {
		return ResizeReport{}, err
	}

	// Build updated 4 KiB metadata sector containing VirtualDiskSize.
	vdsFileOff := d.metaFileOff + int64(d.vdsItemOff)
	vdsSecOff := vdsFileOff &^ int64(vhdxLogSectorSize-1)
	var vdsSec [vhdxLogSectorSize]byte
	if _, err := d.file.ReadAt(vdsSec[:], vdsSecOff); err != nil {
		return ResizeReport{}, fmt.Errorf("vhdx resize: read VirtualDiskSize metadata sector: %w", err)
	}
	inVdsSec := vdsFileOff - vdsSecOff
	if inVdsSec+8 > vhdxLogSectorSize {
		return ResizeReport{}, fmt.Errorf("vhdx resize: VirtualDiskSize crosses 4 KiB sector boundary")
	}
	binary.LittleEndian.PutUint64(vdsSec[inVdsSec:inVdsSec+8], newSize)

	neededBATBytes := newBATEntries * 8

	if neededBATBytes <= uint64(d.batLen) {
		// Case 1: Existing BAT region holds all new BAT entries.
		// Collect zeroed BAT sectors for any newly exposed (grow) or trimmed (shrink) BAT entries.
		var updates []logDataUpdate
		var startEntry, endEntry uint64
		if newBATEntries > oldBATEntries {
			startEntry, endEntry = oldBATEntries, newBATEntries
		} else if newBATEntries < oldBATEntries {
			startEntry, endEntry = newBATEntries, oldBATEntries
		}

		if endEntry > startEntry {
			secMap := make(map[int64]*logDataUpdate)
			var secOrder []int64
			for idx := startEntry; idx < endEntry; idx++ {
				eOff := d.batFileOff + int64(idx)*8
				sOff := eOff &^ int64(vhdxLogSectorSize-1)
				u, ok := secMap[sOff]
				if !ok {
					var sec [vhdxLogSectorSize]byte
					if _, err := d.file.ReadAt(sec[:], sOff); err != nil {
						return ResizeReport{}, fmt.Errorf("vhdx resize: read BAT sector 0x%x: %w", sOff, err)
					}
					u = &logDataUpdate{fileOffset: sOff, sectorData: sec}
					secMap[sOff] = u
					secOrder = append(secOrder, sOff)
				}
				inS := eOff - sOff
				binary.LittleEndian.PutUint64(u.sectorData[inS:inS+8], 0)
			}
			for _, sOff := range secOrder {
				updates = append(updates, *secMap[sOff])
			}
		}

		updates = append(updates, logDataUpdate{fileOffset: vdsSecOff, sectorData: vdsSec})

		if d.enableWriteLog {
			if err := d.writeJournaledSectorsLocked(updates); err != nil {
				return ResizeReport{}, err
			}
		} else {
			// Write BAT zeroing first + Sync, then VirtualDiskSize + Sync.
			if len(updates) > 1 {
				for _, u := range updates[:len(updates)-1] {
					if _, err := d.file.WriteAt(u.sectorData[:], u.fileOffset); err != nil {
						return ResizeReport{}, fmt.Errorf("vhdx resize: write BAT sector 0x%x: %w", u.fileOffset, err)
					}
				}
				if err := d.file.Sync(); err != nil {
					return ResizeReport{}, fmt.Errorf("vhdx resize: sync BAT: %w", err)
				}
			}
			vdsUpd := updates[len(updates)-1]
			if _, err := d.file.WriteAt(vdsUpd.sectorData[:], vdsUpd.fileOffset); err != nil {
				return ResizeReport{}, fmt.Errorf("vhdx resize: write VirtualDiskSize metadata: %w", err)
			}
			if err := d.file.Sync(); err != nil {
				return ResizeReport{}, fmt.Errorf("vhdx resize: sync metadata: %w", err)
			}
		}
	} else {
		// Case 2: New BAT exceeds current BAT region length — relocate BAT to a new 1 MiB-aligned
		// region at fileEndOff, copy existing entries, sync, then update both Region Tables (0x30000 & 0x40000)
		// and Metadata VirtualDiskSize.
		newBatLen64 := ((neededBATBytes + vhdxMiB - 1) / vhdxMiB) * vhdxMiB
		if newBatLen64 > 0xFFFFFFFF {
			return ResizeReport{}, fmt.Errorf("vhdx resize: required BAT region length %d overflows uint32", newBatLen64)
		}
		newBatLen := uint32(newBatLen64)
		newBatOff := d.fileEndOff
		if rem := newBatOff % vhdxMiB; rem != 0 {
			newBatOff += vhdxMiB - rem
		}
		newFileEnd := newBatOff + int64(newBatLen)

		if err := d.file.Truncate(newFileEnd); err != nil {
			return ResizeReport{}, fmt.Errorf("vhdx resize: extend file for relocated BAT: %w", err)
		}
		// Copy old BAT bytes into the start of the new BAT region (remainder is already zeroed by Truncate,
		// and explicitly zeroing ensures clean non-sparse contents).
		oldBatRaw := make([]byte, oldBATEntries*8)
		if len(oldBatRaw) > 0 {
			if _, err := d.file.ReadAt(oldBatRaw, d.batFileOff); err != nil {
				return ResizeReport{}, fmt.Errorf("vhdx resize: read existing BAT: %w", err)
			}
			if _, err := d.file.WriteAt(oldBatRaw, newBatOff); err != nil {
				return ResizeReport{}, fmt.Errorf("vhdx resize: write relocated BAT: %w", err)
			}
		}
		zeroChunk := make([]byte, 128*1024)
		for pos := int64(len(oldBatRaw)); pos < int64(newBatLen); {
			n := int64(len(zeroChunk))
			if int64(newBatLen)-pos < n {
				n = int64(newBatLen) - pos
			}
			if _, err := d.file.WriteAt(zeroChunk[:n], newBatOff+pos); err != nil {
				return ResizeReport{}, fmt.Errorf("vhdx resize: zero relocated BAT tail: %w", err)
			}
			pos += n
		}
		if err := d.file.Sync(); err != nil {
			return ResizeReport{}, fmt.Errorf("vhdx resize: sync relocated BAT: %w", err)
		}
		d.fileEndOff = newFileEnd

		// Rebuild Region Table (64 KiB) with updated BAT region offset/length and recomputed CRC32C.
		newReg := d.regTableBuf
		entryCount := binary.LittleEndian.Uint32(newReg[8:12])
		updatedRegEntry := false
		for i := uint32(0); i < entryCount && int(16+(i+1)*32) <= len(newReg); i++ {
			base := 16 + i*32
			var g [16]byte
			copy(g[:], newReg[base:base+16])
			if g == guidRegionBAT {
				binary.LittleEndian.PutUint64(newReg[base+16:base+24], uint64(newBatOff))
				binary.LittleEndian.PutUint32(newReg[base+24:base+28], newBatLen)
				updatedRegEntry = true
				break
			}
		}
		if !updatedRegEntry {
			return ResizeReport{}, fmt.Errorf("vhdx resize: BAT entry not found in region table")
		}
		binary.LittleEndian.PutUint32(newReg[4:8], 0)
		regCRC := crc32.Checksum(newReg[:], vhdxCRC32CTable)
		binary.LittleEndian.PutUint32(newReg[4:8], regCRC)

		var updates []logDataUpdate
		for _, regOff := range []int64{0x30000, 0x40000} {
			for s := int64(0); s < int64(len(newReg)); s += vhdxLogSectorSize {
				var sec [vhdxLogSectorSize]byte
				copy(sec[:], newReg[s:s+vhdxLogSectorSize])
				updates = append(updates, logDataUpdate{fileOffset: regOff + s, sectorData: sec})
			}
		}
		updates = append(updates, logDataUpdate{fileOffset: vdsSecOff, sectorData: vdsSec})

		if d.enableWriteLog {
			if err := d.writeJournaledSectorsLocked(updates); err != nil {
				return ResizeReport{}, err
			}
		} else {
			// Strict 3-barrier non-journaled ordering:
			// Region Table 1 (0x30000) + Sync -> Region Table 2 (0x40000) + Sync -> VirtualDiskSize + Sync.
			for _, regOff := range []int64{0x30000, 0x40000} {
				if _, err := d.file.WriteAt(newReg[:], regOff); err != nil {
					return ResizeReport{}, fmt.Errorf("vhdx resize: write region table at 0x%x: %w", regOff, err)
				}
				if err := d.file.Sync(); err != nil {
					return ResizeReport{}, fmt.Errorf("vhdx resize: sync region table at 0x%x: %w", regOff, err)
				}
			}
			if _, err := d.file.WriteAt(vdsSec[:], vdsSecOff); err != nil {
				return ResizeReport{}, fmt.Errorf("vhdx resize: write VirtualDiskSize metadata: %w", err)
			}
			if err := d.file.Sync(); err != nil {
				return ResizeReport{}, fmt.Errorf("vhdx resize: sync VirtualDiskSize metadata: %w", err)
			}
		}

		d.batFileOff = newBatOff
		d.batLen = newBatLen
		d.regTableBuf = newReg
		if newBatOff+int64(newBatLen) > d.minDataOff {
			d.minDataOff = newBatOff + int64(newBatLen)
		}
		rep.BatRelocated = true
	}

	// Update in-memory state cleanly.
	newBat := make([]uint64, newBATEntries)
	copyLen := min(len(d.batEntries), len(newBat))
	copy(newBat[:copyLen], d.batEntries[:copyLen])
	d.batEntries = newBat
	d.virtualSize = int64(newSize)
	return rep, nil
}
