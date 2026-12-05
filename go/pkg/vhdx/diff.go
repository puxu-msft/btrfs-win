package vhdx

import (
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf16"
)

// guidParentLocatorVHDX = {B04AEFB7-D19E-4A81-B789-25B8E9445913} per [MS-VHDX] §2.6.2.6.3.
var guidParentLocatorVHDX = [16]byte{
	0xb7, 0xef, 0x4a, 0xb0, 0x9e, 0xd1, 0x81, 0x4a,
	0xb7, 0x89, 0x25, 0xb8, 0xe9, 0x44, 0x59, 0x13,
}

type parentLocator struct {
	locatorType     [16]byte
	parentLinkage   string
	parentLinkage2  string
	relativePath    string
	volumePath      string
	absoluteWin32   string
	extraKeyValues  map[string]string
}

func decodeUTF16LE(b []byte) string {
	n := len(b) / 2
	u := make([]uint16, n)
	for i := 0; i < n; i++ {
		u[i] = binary.LittleEndian.Uint16(b[i*2 : i*2+2])
	}
	return strings.TrimRight(string(utf16.Decode(u)), "\x00")
}

// formatWindowsGUID formats a 16-byte Microsoft mixed-endian GUID as "{xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx}".
func formatWindowsGUID(g [16]byte) string {
	d1 := binary.LittleEndian.Uint32(g[0:4])
	d2 := binary.LittleEndian.Uint16(g[4:6])
	d3 := binary.LittleEndian.Uint16(g[6:8])
	return fmt.Sprintf("{%08x-%04x-%04x-%02x%02x-%02x%02x%02x%02x%02x%02x}",
		d1, d2, d3, g[8], g[9], g[10], g[11], g[12], g[13], g[14], g[15])
}

func parseParentLocator(data []byte) (*parentLocator, error) {
	if len(data) < 20 {
		return nil, fmt.Errorf("vhdx: parent locator metadata truncated (%d bytes)", len(data))
	}
	pl := &parentLocator{
		extraKeyValues: make(map[string]string),
	}
	copy(pl.locatorType[:], data[0:16])
	if pl.locatorType != guidParentLocatorVHDX {
		return nil, fmt.Errorf("vhdx: unsupported parent locator type %s", formatWindowsGUID(pl.locatorType))
	}
	kvCount := binary.LittleEndian.Uint16(data[18:20])
	if int(20+int(kvCount)*12) > len(data) {
		return nil, fmt.Errorf("vhdx: parent locator entry table exceeds item length")
	}

	for i := uint16(0); i < kvCount; i++ {
		base := 20 + int(i)*12
		kOff := binary.LittleEndian.Uint32(data[base : base+4])
		vOff := binary.LittleEndian.Uint32(data[base+4 : base+8])
		kLen := binary.LittleEndian.Uint16(data[base+8 : base+10])
		vLen := binary.LittleEndian.Uint16(data[base+10 : base+12])
		if uint64(kOff)+uint64(kLen) > uint64(len(data)) || uint64(vOff)+uint64(vLen) > uint64(len(data)) {
			return nil, fmt.Errorf("vhdx: parent locator key/value[%d] out of bounds", i)
		}
		key := strings.ToLower(decodeUTF16LE(data[kOff : kOff+uint32(kLen)]))
		val := decodeUTF16LE(data[vOff : vOff+uint32(vLen)])
		switch key {
		case "parent_linkage":
			pl.parentLinkage = strings.ToLower(strings.TrimSpace(val))
		case "parent_linkage2":
			pl.parentLinkage2 = strings.ToLower(strings.TrimSpace(val))
		case "relative_path":
			pl.relativePath = val
		case "volume_path":
			pl.volumePath = val
		case "absolute_win32_path":
			pl.absoluteWin32 = val
		default:
			pl.extraKeyValues[key] = val
		}
	}
	if pl.parentLinkage == "" {
		return nil, fmt.Errorf("vhdx: parent locator missing required parent_linkage")
	}
	return pl, nil
}

func resolveParentCandidates(childPath string, pl *parentLocator) []string {
	childDir := filepath.Dir(childPath)
	seen := make(map[string]bool)
	var out []string
	add := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		if strings.HasPrefix(p, `\\?\`) {
			p = p[4:]
		}
		if !seen[strings.ToLower(p)] {
			seen[strings.ToLower(p)] = true
			out = append(out, p)
		}
	}
	if pl.relativePath != "" {
		rel := strings.ReplaceAll(pl.relativePath, `\`, string(filepath.Separator))
		add(filepath.Clean(filepath.Join(childDir, rel)))
	}
	if pl.absoluteWin32 != "" {
		add(pl.absoluteWin32)
	}
	if pl.volumePath != "" {
		add(pl.volumePath)
	}
	return out
}

func openParentVHDX(childPath string, pl *parentLocator, depth int) (*Device, error) {
	if depth > 64 {
		return nil, fmt.Errorf("vhdx: parent chain depth exceeds 64 (possible cycle)")
	}
	candidates := resolveParentCandidates(childPath, pl)
	if len(candidates) == 0 {
		return nil, fmt.Errorf("vhdx: parent locator contains no usable path entries")
	}

	var tried []string
	for _, cand := range candidates {
		if _, err := os.Stat(cand); err != nil {
			tried = append(tried, fmt.Sprintf("%s (%v)", cand, err))
			continue
		}
		parent, err := openDeviceInternal(cand, true, OpenOptions{}, depth+1)
		if err != nil {
			return nil, fmt.Errorf("vhdx: open parent %q: %w", cand, err)
		}
		parentGUID := formatWindowsGUID(parent.dataWriteGUID)
		if !strings.EqualFold(parentGUID, pl.parentLinkage) &&
			(pl.parentLinkage2 == "" || !strings.EqualFold(parentGUID, pl.parentLinkage2)) {
			_ = parent.Close()
			return nil, fmt.Errorf("vhdx: parent linkage mismatch for %q: parent DataWriteGuid=%s, child expects %s",
				cand, parentGUID, pl.parentLinkage)
		}
		return parent, nil
	}
	return nil, fmt.Errorf("vhdx: unable to locate parent disk for %q (tried: %s)", childPath, strings.Join(tried, "; "))
}

func (d *Device) sectorBitmapBATIndex(chunkIdx uint64) uint64 {
	return chunkIdx*(d.chunkRatio+1) + d.chunkRatio
}

// loadSectorBitmapLocked returns the cached 1 MiB sector bitmap block for chunkIdx.
// If allocate is true and the sector bitmap block is not present, allocates a zeroed 1 MiB block.
func (d *Device) loadSectorBitmapLocked(chunkIdx uint64, allocate bool) ([]byte, int64, error) {
	sbBATIdx := d.sectorBitmapBATIndex(chunkIdx)
	if sbBATIdx >= uint64(len(d.batEntries)) {
		return nil, 0, fmt.Errorf("vhdx: sector bitmap BAT index %d out of range (%d)", sbBATIdx, len(d.batEntries))
	}
	entry := d.batEntries[sbBATIdx]
	state := entry & 0x7

	if state == sbStatePresent {
		sbOff := int64((entry >> 20) << 20)
		d.sbMu.RLock()
		bm, ok := d.sbCache[chunkIdx]
		d.sbMu.RUnlock()
		if ok {
			return bm, sbOff, nil
		}
		bm = make([]byte, vhdxMiB)
		if _, err := d.readRawAtLocked(bm, sbOff); err != nil {
			return nil, 0, fmt.Errorf("vhdx: read sector bitmap chunk %d at 0x%x: %w", chunkIdx, sbOff, err)
		}
		d.sbMu.Lock()
		if existing, exists := d.sbCache[chunkIdx]; exists {
			d.sbMu.Unlock()
			return existing, sbOff, nil
		}
		d.sbCache[chunkIdx] = bm
		d.sbMu.Unlock()
		return bm, sbOff, nil
	}

	if !allocate {
		return nil, 0, fmt.Errorf("vhdx: missing sector bitmap block for chunk %d (state=%d)", chunkIdx, state)
	}

	sbOff := d.fileEndOff
	newEnd := sbOff + vhdxMiB
	if err := d.file.Truncate(newEnd); err != nil {
		return nil, 0, fmt.Errorf("vhdx: grow file for sector bitmap chunk %d: %w", chunkIdx, err)
	}
	d.fileEndOff = newEnd
	bm := make([]byte, vhdxMiB)
	newEntry := (uint64(sbOff/vhdxMiB) << 20) | sbStatePresent
	if err := d.writeBATEntryLocked(sbBATIdx, newEntry); err != nil {
		return nil, 0, err
	}
	d.sbMu.Lock()
	d.sbCache[chunkIdx] = bm
	d.sbMu.Unlock()
	return bm, sbOff, nil
}

// readPartiallyPresentLocked reads [curOff, curOff+n) within a single BAT_STATE_PARTIALLY_PRESENT block
// by consulting the chunk's 1 MiB sector bitmap (LSB-first: bit 1 -> child, bit 0 -> parent).
func (d *Device) readPartiallyPresentLocked(dst []byte, curOff uint64, physBlkOff int64) error {
	secSize := uint64(d.sectorSize)
	done := uint64(0)
	total := uint64(len(dst))

	for done < total {
		pos := curOff + done
		secIdx := pos / secSize
		inSec := pos % secSize
		chunkIdx := secIdx >> 23
		bitIdx := secIdx & ((1 << 23) - 1)

		bm, _, err := d.loadSectorBitmapLocked(chunkIdx, false)
		if err != nil {
			return err
		}
		isLocal := (bm[bitIdx>>3] & (1 << (bitIdx & 7))) != 0

		// Coalesce consecutive sectors in the same block & chunk that share the same source (child vs parent).
		runBytes := min(total-done, secSize-inSec)
		for done+runBytes < total {
			nextPos := curOff + done + runBytes
			nextSec := nextPos / secSize
			if (nextSec >> 23) != chunkIdx {
				break
			}
			nextBit := nextSec & ((1 << 23) - 1)
			nextLocal := (bm[nextBit>>3] & (1 << (nextBit & 7))) != 0
			if nextLocal != isLocal {
				break
			}
			runBytes = min(total-done, runBytes+secSize)
		}

		if isLocal {
			inBlk := pos % d.blockSize
			if _, err := d.readRawAtLocked(dst[done:done+runBytes], physBlkOff+int64(inBlk)); err != nil {
				return err
			}
		} else {
			if _, err := d.parent.ReadAt(dst[done:done+runBytes], int64(pos)); err != nil {
				return err
			}
		}
		done += runBytes
	}
	return nil
}

// writeDiffBlockLocked handles writes to a single payload block on a differencing VHDX (d.hasParent == true).
func (d *Device) writeDiffBlockLocked(slice []byte, curOff, blkIdx, inBlk uint64) error {
	batIdx := d.payloadBATIndex(blkIdx)
	entry := d.batEntries[batIdx]
	state := entry & 0x7
	n := uint64(len(slice))

	switch state {
	case batStateFullyPresent:
		physBlkOff := int64((entry >> 20) << 20)
		_, err := d.file.WriteAt(slice, physBlkOff+int64(inBlk))
		return err

	case batStateZero:
		// Child previously overrode parent with zeros; allocate a zero-filled block and keep it FULLY_PRESENT
		// so unwritten bytes remain zero rather than falling back to the parent.
		physBlkOff := d.fileEndOff
		newEnd := physBlkOff + int64(d.blockSize)
		if err := d.file.Truncate(newEnd); err != nil {
			return fmt.Errorf("vhdx: grow file for diff zero-to-present block %d: %w", blkIdx, err)
		}
		d.fileEndOff = newEnd
		if _, err := d.file.WriteAt(slice, physBlkOff+int64(inBlk)); err != nil {
			return err
		}
		newEntry := (uint64(physBlkOff/vhdxMiB) << 20) | batStateFullyPresent
		return d.writeBATEntryLocked(batIdx, newEntry)

	case batStateNotPresent, batStateUndefined, batStateUnmapped:
		// Full-block overwrite skips Sector Bitmap completely and transitions straight to FULLY_PRESENT.
		if inBlk == 0 && n == d.blockSize {
			physBlkOff := d.fileEndOff
			newEnd := physBlkOff + int64(d.blockSize)
			if err := d.file.Truncate(newEnd); err != nil {
				return fmt.Errorf("vhdx: grow file for diff full block %d: %w", blkIdx, err)
			}
			d.fileEndOff = newEnd
			if _, err := d.file.WriteAt(slice, physBlkOff); err != nil {
				return err
			}
			newEntry := (uint64(physBlkOff/vhdxMiB) << 20) | batStateFullyPresent
			return d.writeBATEntryLocked(batIdx, newEntry)
		}

		// Partial write: ensure chunk's Sector Bitmap block exists, allocate payload block,
		// write sector-aligned payload + update bitmap, then mark PARTIALLY_PRESENT.
		chunkIdx := blkIdx / d.chunkRatio
		bm, sbOff, err := d.loadSectorBitmapLocked(chunkIdx, true)
		if err != nil {
			return err
		}
		physBlkOff := d.fileEndOff
		newEnd := physBlkOff + int64(d.blockSize)
		if err := d.file.Truncate(newEnd); err != nil {
			return fmt.Errorf("vhdx: grow file for diff partial block %d: %w", blkIdx, err)
		}
		d.fileEndOff = newEnd

		if err := d.writePartialSectorsLocked(slice, curOff, inBlk, physBlkOff, bm, sbOff, true); err != nil {
			return err
		}
		newEntry := (uint64(physBlkOff/vhdxMiB) << 20) | batStatePartiallyPresent
		return d.writeBATEntryLocked(batIdx, newEntry)

	case batStatePartiallyPresent:
		physBlkOff := int64((entry >> 20) << 20)
		chunkIdx := blkIdx / d.chunkRatio
		bm, sbOff, err := d.loadSectorBitmapLocked(chunkIdx, false)
		if err != nil {
			return err
		}
		return d.writePartialSectorsLocked(slice, curOff, inBlk, physBlkOff, bm, sbOff, false)

	default:
		return fmt.Errorf("vhdx: unsupported differencing BAT state %d for block %d", state, blkIdx)
	}
}

func (d *Device) writePartialSectorsLocked(slice []byte, curOff, inBlk uint64, physBlkOff int64, bm []byte, sbOff int64, brandNewBlock bool) error {
	secSize := uint64(d.sectorSize)
	startSec := curOff / secSize
	endSec := (curOff + uint64(len(slice)) - 1) / secSize

	// Handle sub-sector head/tail read-modify-write so every sector with bit=1 holds complete valid bytes.
	if curOff%secSize != 0 {
		headSecOff := startSec * secSize
		secBuf := make([]byte, secSize)
		bitIdx := startSec & ((1 << 23) - 1)
		localExists := !brandNewBlock && (bm[bitIdx>>3]&(1<<(bitIdx&7))) != 0
		if localExists {
			if _, err := d.readRawAtLocked(secBuf, physBlkOff+int64(headSecOff%d.blockSize)); err != nil {
				return err
			}
		} else {
			if _, err := d.parent.ReadAt(secBuf, int64(headSecOff)); err != nil {
				return err
			}
		}
		if _, err := d.file.WriteAt(secBuf, physBlkOff+int64(headSecOff%d.blockSize)); err != nil {
			return err
		}
	}
	if (curOff+uint64(len(slice)))%secSize != 0 && (endSec != startSec || curOff%secSize == 0) {
		tailSecOff := endSec * secSize
		secBuf := make([]byte, secSize)
		bitIdx := endSec & ((1 << 23) - 1)
		localExists := !brandNewBlock && (bm[bitIdx>>3]&(1<<(bitIdx&7))) != 0
		if localExists {
			if _, err := d.readRawAtLocked(secBuf, physBlkOff+int64(tailSecOff%d.blockSize)); err != nil {
				return err
			}
		} else {
			if _, err := d.parent.ReadAt(secBuf, int64(tailSecOff)); err != nil {
				return err
			}
		}
		if _, err := d.file.WriteAt(secBuf, physBlkOff+int64(tailSecOff%d.blockSize)); err != nil {
			return err
		}
	}

	if _, err := d.file.WriteAt(slice, physBlkOff+int64(inBlk)); err != nil {
		return err
	}

	// Mark written sectors in the chunk's Sector Bitmap and flush only the touched byte span.
	firstByte := (startSec & ((1 << 23) - 1)) >> 3
	lastByte := (endSec & ((1 << 23) - 1)) >> 3
	dirty := false
	for s := startSec; s <= endSec; s++ {
		bitIdx := s & ((1 << 23) - 1)
		mask := byte(1 << (bitIdx & 7))
		if (bm[bitIdx>>3] & mask) == 0 {
			bm[bitIdx>>3] |= mask
			dirty = true
		}
	}
	if dirty {
		if _, err := d.file.WriteAt(bm[firstByte:lastByte+1], sbOff+int64(firstByte)); err != nil {
			return fmt.Errorf("vhdx: update sector bitmap at 0x%x: %w", sbOff+int64(firstByte), err)
		}
	}
	return nil
}
