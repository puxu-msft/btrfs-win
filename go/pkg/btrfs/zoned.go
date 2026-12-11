package btrfs

import (
	"errors"
	"fmt"
	"math"
	"sort"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

const (
	// Linux 6.x Zoned Btrfs zone size limits and superblock log zone offsets.
	ZonedMinZoneSize        uint64 = 4 * 1024 * 1024                // 4 MiB
	ZonedMaxZoneSize        uint64 = 8 * 1024 * 1024 * 1024         // 8 GiB
	ZonedNrSbLogZones       uint32 = 2
	ZonedSbLogPrimaryOffset uint64 = 0
	ZonedSbLogFirstOffset   uint64 = 512 * 1024 * 1024 * 1024       // 512 GiB
	ZonedSbLogSecondOffset  uint64 = 4096 * 1024 * 1024 * 1024      // 4 TiB
	ZonedStripeAlign        uint64 = 65536
)

// ZonedSbZoneNumber returns the starting zone index of the 2-zone superblock log pair for mirror (0, 1, or 2).
func ZonedSbZoneNumber(zoneSize uint64, mirror int) uint32 {
	switch mirror {
	case 0:
		return 0
	case 1:
		return uint32(ZonedSbLogFirstOffset / zoneSize)
	case 2:
		return uint32(ZonedSbLogSecondOffset / zoneSize)
	default:
		return math.MaxUint32
	}
}

// ZonedSbLogExists reports whether both zones of mirror's 2-zone superblock log fit inside the device.
func ZonedSbLogExists(zinfo blockdev.ZonedInfo, mirror int) bool {
	if zinfo.ZoneSize == 0 || mirror < 0 || mirror >= len(SuperblockOffsets) {
		return false
	}
	z := uint64(ZonedSbZoneNumber(zinfo.ZoneSize, mirror))
	return z+uint64(ZonedNrSbLogZones) <= uint64(zinfo.NumZones)
}

// IsReservedZonedZone reports whether the zone at [zoneStart, zoneStart+zoneSize) is reserved
// for superblock log pairs (0, 512 GiB, 4 TiB) or contains a legacy superblock offset (64 KiB, 64 MiB, 256 GiB).
func IsReservedZonedZone(zoneStart, zoneSize uint64) bool {
	if zoneSize == 0 {
		return true
	}
	zno := zoneStart / zoneSize
	zoneEnd := zoneStart + zoneSize
	for mirror := 0; mirror < len(SuperblockOffsets); mirror++ {
		sbZone := uint64(ZonedSbZoneNumber(zoneSize, mirror))
		if zno >= sbZone && zno < sbZone+uint64(ZonedNrSbLogZones) {
			return true
		}
		legacyOff := uint64(SuperblockOffsets[mirror])
		if legacyOff < zoneEnd && legacyOff+SuperblockSize > zoneStart {
			return true
		}
	}
	return false
}

// ZonedProfileSupported checks Linux 6.x Zoned Btrfs profile compatibility rules:
//   - No mixed-bg (DATA|METADATA)
//   - No RAID5/RAID6
//   - DATA: SINGLE always; DUP/RAID0/RAID1/RAID1C3/RAID1C4/RAID10 require RAID_STRIPE_TREE
//   - METADATA/SYSTEM: SINGLE/DUP/RAID0/RAID1/RAID1C3/RAID1C4/RAID10
func ZonedProfileSupported(mapType uint64, hasRST bool) bool {
	isData := (mapType & BlockGroupData) != 0
	isMeta := (mapType & BlockGroupMetadata) != 0
	if isData && isMeta {
		return false
	}
	profile := mapType & BlockGroupProfileMask
	if profile&(BlockGroupRAID5|BlockGroupRAID6) != 0 {
		return false
	}
	if profile == 0 {
		return true
	}
	if isData {
		switch profile {
		case BlockGroupDUP, BlockGroupRAID0, BlockGroupRAID1, BlockGroupRAID1C3, BlockGroupRAID1C4, BlockGroupRAID10:
			return hasRST
		default:
			return false
		}
	}
	switch profile {
	case BlockGroupDUP, BlockGroupRAID0, BlockGroupRAID1, BlockGroupRAID1C3, BlockGroupRAID1C4, BlockGroupRAID10:
		return true
	default:
		return false
	}
}

func validateZonedZoneSize(zoneSize uint64) error {
	if zoneSize == 0 || (zoneSize&(zoneSize-1)) != 0 {
		return fmt.Errorf("btrfs zoned: zone size %d is not a power of 2", zoneSize)
	}
	if zoneSize < ZonedMinZoneSize || zoneSize > ZonedMaxZoneSize {
		return fmt.Errorf("btrfs zoned: zone size %d out of supported range [%d, %d]", zoneSize, ZonedMinZoneSize, ZonedMaxZoneSize)
	}
	if zoneSize%ZonedStripeAlign != 0 {
		return fmt.Errorf("btrfs zoned: zone size %d not aligned to 64 KiB stripe length", zoneSize)
	}
	return nil
}

// sbLogWritePointer implements the exact Linux 6.x / btrfs-progs dual-zone superblock ring state machine.
// Returns (wpByte, resetZoneIdx, emptyBoth, err).
// resetZoneIdx is 0 or 1 when both zones are FULL and the older zone must be reset before the next write, or -1.
func sbLogWritePointer(dev blockdev.Device, zones []blockdev.ZoneInfo, expectedBytenr uint64) (wp uint64, resetIdx int, emptyBoth bool, err error) {
	if len(zones) < 2 {
		return 0, -1, false, fmt.Errorf("btrfs zoned: need 2 superblock log zones, got %d", len(zones))
	}
	z0, z1 := zones[0], zones[1]
	empty0 := z0.Condition == blockdev.ZoneCondEmpty
	empty1 := z1.Condition == blockdev.ZoneCondEmpty
	full0 := z0.Condition == blockdev.ZoneCondFull
	full1 := z1.Condition == blockdev.ZoneCondFull

	if empty0 && empty1 {
		return z0.Start, -1, true, nil
	}
	if full0 && full1 {
		// Compare generation of the last 4 KiB slot in each zone.
		raw0 := make([]byte, SuperblockSize)
		raw1 := make([]byte, SuperblockSize)
		off0 := z0.Start + z0.Capacity - SuperblockSize
		off1 := z1.Start + z1.Capacity - SuperblockSize
		_, err0 := dev.ReadAt(raw0, int64(off0))
		_, err1 := dev.ReadAt(raw1, int64(off1))
		var sb0, sb1 *Superblock
		if err0 == nil {
			sb0, _ = ParseSuperblock(raw0, expectedBytenr)
		}
		if err1 == nil {
			sb1, _ = ParseSuperblock(raw1, expectedBytenr)
		}
		switch {
		case sb0 != nil && sb1 != nil:
			if sb0.Generation > sb1.Generation {
				return z1.Start, 1, false, nil
			}
			return z0.Start, 0, false, nil
		case sb0 != nil:
			return z1.Start, 1, false, nil
		case sb1 != nil:
			return z0.Start, 0, false, nil
		default:
			return 0, -1, false, fmt.Errorf("btrfs zoned: both full SB log zones [0x%x, 0x%x] have corrupt tail superblocks", z0.Start, z1.Start)
		}
	}
	if !full0 && (empty1 || full1) {
		return z0.WritePointer, -1, false, nil
	}
	if full0 {
		return z1.WritePointer, -1, false, nil
	}
	return 0, -1, false, fmt.Errorf("btrfs zoned: invalid SB log zone state (z0=%s wp=0x%x, z1=%s wp=0x%x)",
		z0.Condition, z0.WritePointer, z1.Condition, z1.WritePointer)
}

// readZonedSuperblockMirror reads the latest valid superblock from mirror (0, 1, or 2) on a ZonedDevice.
func readZonedSuperblockMirror(dev blockdev.Device, zd blockdev.ZonedDevice, mirror int) (*Superblock, bool, error) {
	zinfo := zd.ZonedInfo()
	if !ZonedSbLogExists(zinfo, mirror) {
		return nil, false, nil
	}
	expectedBytenr := uint64(SuperblockOffsets[mirror])
	sbZoneStart := uint64(ZonedSbZoneNumber(zinfo.ZoneSize, mirror)) * zinfo.ZoneSize
	zones, err := zd.ReportZones(sbZoneStart, ZonedNrSbLogZones)
	if err != nil {
		return nil, true, fmt.Errorf("btrfs zoned: report SB mirror %d zones: %w", mirror, err)
	}
	if len(zones) < 2 {
		return nil, false, nil
	}

	buf := make([]byte, SuperblockSize)
	// Case 1: Conventional zone present in pair.
	if zones[0].Type == blockdev.ZoneTypeConventional || zones[1].Type == blockdev.ZoneTypeConventional {
		conv := zones[0]
		if zones[0].Type != blockdev.ZoneTypeConventional {
			conv = zones[1]
		}
		var best *Superblock
		var lastErr error
		probeOffsets := []uint64{conv.Start}
		if mirror == 0 && conv.Start == 0 && SuperblockOffset0+SuperblockSize <= conv.Start+conv.Capacity {
			probeOffsets = append(probeOffsets, uint64(SuperblockOffset0))
		}
		for _, off := range probeOffsets {
			if _, rerr := dev.ReadAt(buf, int64(off)); rerr != nil {
				lastErr = rerr
				continue
			}
			sb, perr := ParseSuperblock(buf, expectedBytenr)
			if perr != nil {
				lastErr = perr
				continue
			}
			if best == nil || sb.Generation > best.Generation {
				best = sb
			}
		}
		if best == nil {
			if lastErr != nil {
				return nil, true, lastErr
			}
			return nil, true, fmt.Errorf("btrfs zoned: no valid superblock in conventional SB mirror %d", mirror)
		}
		return best, true, nil
	}

	// Case 2: Both zones are Sequential Write Required (dual-zone circular log).
	wp, _, emptyBoth, err := sbLogWritePointer(dev, zones, expectedBytenr)
	if err != nil {
		// Recovery fallback: scan backward from write pointers in both zones for highest valid generation.
		sb, serr := scanBestZonedSBInPair(dev, zones, expectedBytenr)
		if serr == nil && sb != nil {
			return sb, true, nil
		}
		return nil, true, err
	}
	if emptyBoth {
		return nil, true, fmt.Errorf("btrfs zoned: SB mirror %d log zones are empty", mirror)
	}

	var readOff uint64
	switch wp {
	case zones[0].Start:
		readOff = zones[1].Start + zones[1].Capacity - SuperblockSize
	case zones[1].Start:
		readOff = zones[0].Start + zones[0].Capacity - SuperblockSize
	default:
		if wp < SuperblockSize {
			return nil, true, fmt.Errorf("btrfs zoned: invalid SB write pointer 0x%x", wp)
		}
		readOff = wp - SuperblockSize
	}

	if _, rerr := dev.ReadAt(buf, int64(readOff)); rerr != nil {
		return nil, true, rerr
	}
	sb, perr := ParseSuperblock(buf, expectedBytenr)
	if perr != nil {
		// Fallback scan in case the latest slot was torn during a power loss.
		if rec, serr := scanBestZonedSBInPair(dev, zones, expectedBytenr); serr == nil && rec != nil {
			return rec, true, nil
		}
		return nil, true, perr
	}
	return sb, true, nil
}

func scanBestZonedSBInPair(dev blockdev.Device, zones []blockdev.ZoneInfo, expectedBytenr uint64) (*Superblock, error) {
	buf := make([]byte, SuperblockSize)
	var best *Superblock
	for _, z := range zones {
		if z.Condition == blockdev.ZoneCondEmpty || z.Condition == blockdev.ZoneCondOffline {
			continue
		}
		end := z.WritePointer
		if z.Condition == blockdev.ZoneCondFull || end > z.Start+z.Capacity {
			end = z.Start + z.Capacity
		}
		if end < z.Start+SuperblockSize {
			continue
		}
		// Binary/tail probe: check the latest 16 slots backward from end (handles torn tail writes in O(1)).
		slots := (end - z.Start) / SuperblockSize
		checkCount := min(slots, uint64(16))
		for k := uint64(1); k <= checkCount; k++ {
			off := end - k*SuperblockSize
			if _, err := dev.ReadAt(buf, int64(off)); err != nil {
				continue
			}
			sb, err := ParseSuperblock(buf, expectedBytenr)
			if err != nil {
				continue
			}
			if best == nil || sb.Generation > best.Generation {
				best = sb
			}
			break
		}
	}
	if best == nil {
		return nil, fmt.Errorf("btrfs zoned: no valid superblock found in log pair")
	}
	return best, nil
}

// readZonedSuperblock reads the highest-generation valid superblock across all present zoned log mirrors.
func readZonedSuperblock(dev blockdev.Device, zd blockdev.ZonedDevice) (*Superblock, error) {
	var best *Superblock
	var lastErr error
	for mirror := 0; mirror < len(SuperblockOffsets); mirror++ {
		sb, exists, err := readZonedSuperblockMirror(dev, zd, mirror)
		if !exists {
			continue
		}
		if err != nil {
			lastErr = err
			continue
		}
		if sb != nil && (best == nil || sb.Generation > best.Generation) {
			best = sb
		}
	}
	if best == nil {
		if lastErr != nil {
			return nil, fmt.Errorf("btrfs zoned: no valid superblock found: %w", lastErr)
		}
		return nil, fmt.Errorf("btrfs zoned: no superblock log zones available on device")
	}
	return best, nil
}

// ensureOpenZoneSlot closes one idle non-target open SWR zone if opening targetZoneStart would exceed MaxOpenZones.
func ensureOpenZoneSlot(zd blockdev.ZonedDevice, targetZoneStart uint64) error {
	zinfo := zd.ZonedInfo()
	if zinfo.MaxOpenZones == 0 {
		return nil
	}
	zones, err := zd.ReportZones(0, zinfo.NumZones)
	if err != nil {
		return err
	}
	var openZones []blockdev.ZoneInfo
	targetAlreadyOpen := false
	for _, z := range zones {
		if z.Type == blockdev.ZoneTypeConventional {
			continue
		}
		if z.Condition.IsOpen() {
			if z.Start == targetZoneStart {
				targetAlreadyOpen = true
			}
			openZones = append(openZones, z)
		}
	}
	if targetAlreadyOpen || uint32(len(openZones)) < zinfo.MaxOpenZones {
		return nil
	}
	// Prefer closing a non-SB-log open zone first, otherwise any open zone other than targetZoneStart.
	victim := ^uint64(0)
	for _, z := range openZones {
		if z.Start == targetZoneStart {
			continue
		}
		if !IsReservedZonedZone(z.Start, zinfo.ZoneSize) {
			victim = z.Start
			break
		}
		if victim == ^uint64(0) {
			victim = z.Start
		}
	}
	if victim == ^uint64(0) {
		return nil
	}
	return zd.CloseZone(victim)
}

// writeZonedSuperblock writes sb to every valid zoned superblock mirror on dev.
// On Conventional Zone 0, mirror 0 is written to both offset 0 (real zoned Linux convention)
// and offset 64 KiB (so regular-file `btrfs check --readonly --check-data-csum` reads the exact latest SB).
// On SWR Zone 0/1 pairs, appends strictly at wp and resets the full paired zone upon wrap.
func writeZonedSuperblock(dev blockdev.Device, zd blockdev.ZonedDevice, sb Superblock, metrics *Metrics, ev *EventLog) error {
	zinfo := zd.ZonedInfo()
	devID := sb.DevItem.DevID
	for mirror := 0; mirror < len(SuperblockOffsets); mirror++ {
		if !ZonedSbLogExists(zinfo, mirror) {
			break
		}
		expectedBytenr := uint64(SuperblockOffsets[mirror])
		rawSB, err := sb.Marshal(expectedBytenr)
		if err != nil {
			return fmt.Errorf("btrfs zoned: marshal superblock mirror %d: %w", mirror, err)
		}
		sbZoneNum := ZonedSbZoneNumber(zinfo.ZoneSize, mirror)
		sbZoneStart := uint64(sbZoneNum) * zinfo.ZoneSize
		zones, err := zd.ReportZones(sbZoneStart, ZonedNrSbLogZones)
		if err != nil {
			return fmt.Errorf("btrfs zoned: report SB mirror %d zones: %w", mirror, err)
		}
		if len(zones) < 2 {
			break
		}

		if zones[0].Type == blockdev.ZoneTypeConventional {
			if _, err := dev.WriteAt(rawSB, int64(zones[0].Start)); err != nil {
				return fmt.Errorf("btrfs zoned: write conventional SB mirror %d at 0x%x: %w", mirror, zones[0].Start, err)
			}
			if mirror == 0 && zones[0].Start == 0 && SuperblockOffset0+SuperblockSize <= zones[0].Start+zones[0].Capacity {
				if _, err := dev.WriteAt(rawSB, SuperblockOffset0); err != nil {
					return fmt.Errorf("btrfs zoned: write conventional SB mirror 0 compat copy at 0x%x: %w", SuperblockOffset0, err)
				}
			}
			if metrics != nil {
				metrics.ZonedSbLogWrites.Add(1)
			}
			continue
		}
		if zones[1].Type == blockdev.ZoneTypeConventional {
			if _, err := dev.WriteAt(rawSB, int64(zones[1].Start)); err != nil {
				return fmt.Errorf("btrfs zoned: write conventional SB mirror %d at 0x%x: %w", mirror, zones[1].Start, err)
			}
			if metrics != nil {
				metrics.ZonedSbLogWrites.Add(1)
			}
			continue
		}

		// Both zones are SWR: append at write pointer, resetting the older FULL zone on wrap.
		wp, resetIdx, _, err := sbLogWritePointer(dev, zones, expectedBytenr)
		if err != nil {
			return err
		}
		var targetZone blockdev.ZoneInfo
		if wp >= zones[1].Start && wp <= zones[1].Start+zones[1].Capacity {
			targetZone = zones[1]
		} else {
			targetZone = zones[0]
		}
		if resetIdx >= 0 {
			rz := zones[resetIdx]
			if err := zd.ResetZone(rz.Start); err != nil {
				return fmt.Errorf("btrfs zoned: reset wrapped SB log zone 0x%x: %w", rz.Start, err)
			}
			if metrics != nil {
				metrics.ZonedResets.Add(1)
			}
			if ev != nil {
				ev.LogZonedZoneReset(devID, rz.Start, rz.Start/zinfo.ZoneSize, "sb_log_wrap")
			}
			targetZone = rz
			wp = rz.Start
		} else if wp == targetZone.Start && targetZone.Condition != blockdev.ZoneCondEmpty {
			if err := zd.ResetZone(targetZone.Start); err != nil {
				return fmt.Errorf("btrfs zoned: reset SB log zone 0x%x: %w", targetZone.Start, err)
			}
			if metrics != nil {
				metrics.ZonedResets.Add(1)
			}
			if ev != nil {
				ev.LogZonedZoneReset(devID, targetZone.Start, targetZone.Start/zinfo.ZoneSize, "sb_log_wrap")
			}
		}

		if err := ensureOpenZoneSlot(zd, targetZone.Start); err != nil {
			return fmt.Errorf("btrfs zoned: make room for SB log zone 0x%x: %w", targetZone.Start, err)
		}
		if _, err := dev.WriteAt(rawSB, int64(wp)); err != nil {
			if isZonedWriteErr(err) {
				if metrics != nil {
					metrics.ZonedWpErrors.Add(1)
				}
				if ev != nil {
					ev.LogZonedWpError(devID, wp, targetZone.WritePointer, SuperblockSize, err)
				}
			}
			return fmt.Errorf("btrfs zoned: append SB mirror %d at 0x%x: %w", mirror, wp, err)
		}
		if metrics != nil {
			metrics.ZonedSbLogWrites.Add(1)
		}
	}
	return nil
}

func isZonedWriteErr(err error) bool {
	return errors.Is(err, blockdev.ErrZoneUnalignedWrite) ||
		errors.Is(err, blockdev.ErrZoneBoundaryViolation) ||
		errors.Is(err, blockdev.ErrZoneReadOnlyOrOffline) ||
		errors.Is(err, blockdev.ErrZoneResourceLimit)
}

// writeZonedPhysical writes data to physical offset physOff on a ZonedDevice.
// For Conventional zones it writes directly; for SWR zones it strictly preserves
// the hardware write pointer by zero-padding any in-zone gap [wp, physOff) and
// managing MaxOpenZones before issuing the sequential write.
func writeZonedPhysical(dev blockdev.Device, zd blockdev.ZonedDevice, devID uint64, physOff uint64, data []byte, metrics *Metrics, ev *EventLog) error {
	if len(data) == 0 {
		return nil
	}
	zinfo := zd.ZonedInfo()
	zoneStart := (physOff / zinfo.ZoneSize) * zinfo.ZoneSize
	zones, err := zd.ReportZones(zoneStart, 1)
	if err != nil {
		return fmt.Errorf("btrfs zoned: report zone 0x%x: %w", zoneStart, err)
	}
	if len(zones) == 0 || zones[0].Start != zoneStart {
		return fmt.Errorf("btrfs zoned: zone 0x%x not found on devid=%d", zoneStart, devID)
	}
	z := zones[0]
	if z.Type == blockdev.ZoneTypeConventional {
		_, err := dev.WriteAt(data, int64(physOff))
		return err
	}

	if physOff < z.WritePointer {
		werr := fmt.Errorf("%w: devid=%d zone 0x%x write at 0x%x behind wp 0x%x",
			blockdev.ErrZoneUnalignedWrite, devID, zoneStart, physOff, z.WritePointer)
		if metrics != nil {
			metrics.ZonedWpErrors.Add(1)
		}
		if ev != nil {
			ev.LogZonedWpError(devID, physOff, z.WritePointer, uint64(len(data)), werr)
		}
		return werr
	}

	if err := ensureOpenZoneSlot(zd, zoneStart); err != nil {
		return fmt.Errorf("btrfs zoned: free open zone slot for devid=%d zone 0x%x: %w", devID, zoneStart, err)
	}

	// Zero-fill any skipped gap [wp, physOff) sequentially (e.g. a block allocated then freed before commit).
	if physOff > z.WritePointer {
		gap := physOff - z.WritePointer
		const padChunk = 256 * 1024
		zeros := make([]byte, min(gap, uint64(padChunk)))
		cur := z.WritePointer
		for cur < physOff {
			step := min(uint64(len(zeros)), physOff-cur)
			if _, err := dev.WriteAt(zeros[:step], int64(cur)); err != nil {
				if isZonedWriteErr(err) {
					if metrics != nil {
						metrics.ZonedWpErrors.Add(1)
					}
					if ev != nil {
						ev.LogZonedWpError(devID, cur, cur, step, err)
					}
				}
				return fmt.Errorf("btrfs zoned: pad gap [0x%x, +0x%x) on devid=%d: %w", cur, step, devID, err)
			}
			cur += step
		}
	}

	if _, err := dev.WriteAt(data, int64(physOff)); err != nil {
		if isZonedWriteErr(err) {
			if metrics != nil {
				metrics.ZonedWpErrors.Add(1)
			}
			if ev != nil {
				ev.LogZonedWpError(devID, physOff, z.WritePointer, uint64(len(data)), err)
			}
		}
		return err
	}
	return nil
}

// writeLogicalZonedAware writes data to all mapped physical targets of [logical, logical+len(data)),
// applying strict SWR gap-padding & open-zone quota management when fs.zoned is true.
func (fs *FS) writeLogicalZonedAware(logical uint64, data []byte) error {
	if !fs.zoned {
		return fs.chunks.WriteLogical(fs.devices, logical, data)
	}
	segs, err := fs.chunks.MapSegments(logical, uint64(len(data)))
	if err != nil {
		return err
	}
	var pos uint64
	for _, seg := range segs {
		chunk := data[pos : pos+seg.Length]
		for _, tgt := range seg.Targets {
			dev, err := fs.devices.Get(tgt.DevID)
			if err != nil {
				return err
			}
			zd, ok := blockdev.AsZoned(dev)
			if !ok {
				if _, err := dev.WriteAt(chunk, tgt.Offset); err != nil {
					return err
				}
				continue
			}
			if err := writeZonedPhysical(dev, zd, tgt.DevID, uint64(tgt.Offset), chunk, fs.metrics, fs.opts.EventLog); err != nil {
				return err
			}
		}
		pos += seg.Length
	}
	return nil
}

// isPhysicalOffsetSequential reports whether physOff on dev resides inside a SeqWriteRequired zone.
func isPhysicalOffsetSequential(dev blockdev.Device, physOff uint64) bool {
	zd, ok := blockdev.AsZoned(dev)
	if !ok {
		return false
	}
	zinfo := zd.ZonedInfo()
	zoneStart := (physOff / zinfo.ZoneSize) * zinfo.ZoneSize
	zones, err := zd.ReportZones(zoneStart, 1)
	if err != nil || len(zones) == 0 {
		return true // fail closed: do not attempt in-place overwrite if zone report fails
	}
	return zones[0].Type.IsSequential()
}

// refreshZonedActiveCount updates the ZonedActiveZones metric across all member devices.
func (fs *FS) refreshZonedActiveCount() {
	if !fs.zoned || fs.metrics == nil || fs.devices == nil {
		return
	}
	var active int64
	for _, m := range fs.devices.Members() {
		zd, ok := blockdev.AsZoned(m.Dev)
		if !ok {
			continue
		}
		zones, err := zd.ReportZones(0, zd.ZonedInfo().NumZones)
		if err != nil {
			continue
		}
		for _, z := range zones {
			if z.Type != blockdev.ZoneTypeConventional && z.Condition.IsActive() {
				active++
			}
		}
	}
	fs.metrics.ZonedActiveZones.Store(active)
}

// initZonedBGState populates isSequential, allocOffset, and zoneCapacity for bg on a Zoned filesystem.
func (fs *FS) initZonedBGState(bg *bgState) error {
	if !fs.zoned {
		return nil
	}
	chunk, err := fs.chunks.FindChunk(bg.item.Start, bg.item.Length)
	if err != nil {
		return fmt.Errorf("btrfs zoned: find chunk for BG 0x%x: %w", bg.item.Start, err)
	}
	if !ZonedProfileSupported(chunk.Type, fs.hasRaidStripe) {
		return fmt.Errorf("%w: zoned block group 0x%x has unsupported profile %s",
			ErrUnsupported, bg.item.Start, BlockGroupFlagsString(chunk.Type))
	}
	if bg.item.Length%fs.zoneSize != 0 {
		return fmt.Errorf("btrfs zoned: unaligned block group 0x%x length 0x%x (zone_size=0x%x)",
			bg.item.Start, bg.item.Length, fs.zoneSize)
	}

	var maxAllocEnd uint64
	if len(bg.allocated) > 0 {
		maxAllocEnd = bg.allocated[len(bg.allocated)-1].end - bg.item.Start
	}

	var minCap uint64 = bg.item.Length
	hasSeq := false
	var seqAllocOff uint64
	seqSet := false
	numConv := 0

	for _, s := range chunk.Stripes {
		dev, err := fs.devices.Get(s.DevID)
		if err != nil {
			return err
		}
		zd, ok := blockdev.AsZoned(dev)
		if !ok {
			return fmt.Errorf("btrfs zoned: member devid=%d is not a ZonedDevice", s.DevID)
		}
		if s.Offset%fs.zoneSize != 0 {
			return fmt.Errorf("btrfs zoned: BG 0x%x stripe devid=%d offset 0x%x not aligned to zone_size 0x%x",
				bg.item.Start, s.DevID, s.Offset, fs.zoneSize)
		}
		zones, err := zd.ReportZones(s.Offset, 1)
		if err != nil || len(zones) == 0 {
			return fmt.Errorf("btrfs zoned: report zone 0x%x on devid=%d: %w", s.Offset, s.DevID, err)
		}
		z := zones[0]
		if z.Condition == blockdev.ZoneCondOffline {
			return fmt.Errorf("btrfs zoned: BG 0x%x stripe zone 0x%x on devid=%d is offline", bg.item.Start, s.Offset, s.DevID)
		}
		// Scale single-zone capacity for RAID0/RAID10 where logical BG spans multiple stripe zones.
		stripeCap := z.Capacity
		if chunk.Type&BlockGroupRAID0 != 0 && len(chunk.Stripes) > 0 {
			stripeCap = z.Capacity * uint64(len(chunk.Stripes))
		} else if chunk.Type&BlockGroupRAID10 != 0 && chunk.SubStripes > 0 {
			stripeCap = z.Capacity * uint64(len(chunk.Stripes)/int(chunk.SubStripes))
		}
		if stripeCap < minCap {
			minCap = stripeCap
		}
		if !z.Type.IsSequential() {
			numConv++
			continue
		}
		hasSeq = true
		var off uint64
		switch z.Condition {
		case blockdev.ZoneCondEmpty:
			off = 0
		case blockdev.ZoneCondFull:
			off = z.Capacity
		default:
			if z.WritePointer > z.Start {
				off = z.WritePointer - z.Start
			}
		}
		if chunk.Type&BlockGroupRAID0 != 0 && len(chunk.Stripes) > 0 {
			off = maxAllocEnd
		} else if chunk.Type&BlockGroupRAID10 != 0 && chunk.SubStripes > 0 {
			off = maxAllocEnd
		}
		if !seqSet || off > seqAllocOff {
			seqAllocOff = off
			seqSet = true
		}
	}

	bg.isSequential = hasSeq
	bg.zoneCapacity = minCap
	if hasSeq {
		if maxAllocEnd > seqAllocOff {
			return fmt.Errorf("btrfs zoned: BG 0x%x highest allocated offset 0x%x exceeds physical write pointer 0x%x",
				bg.item.Start, maxAllocEnd, seqAllocOff)
		}
		bg.allocOffset = seqAllocOff
	} else {
		bg.allocOffset = maxAllocEnd
	}
	bg.hintCursor = bg.item.Start + bg.allocOffset
	_ = numConv
	return nil
}

// reclaimEmptyZonedBGsLocked removes any completely empty, unpinned, already-written SWR Block Groups
// and calls ResetZone on their physical zones so space is recycled immediately after deletes/unlinks.
// Caller must hold commitMu -> fs.mu.Lock() and have no pending activeTx.
func (fs *FS) reclaimEmptyZonedBGsLocked() (int, error) {
	if !fs.zoned || fs.readOnly || fs.commitBroken || fs.activeTx != nil || fs.alloc == nil {
		return 0, nil
	}
	if fs.needsDiskSync.Load() {
		return 0, nil
	}
	// Count BGs by type so we never remove the sole SYSTEM BG (or sole METADATA BG while dirtying).
	sysCount := 0
	metaCount := 0
	for _, bg := range fs.alloc.groups {
		if bg.item.Flags&BlockGroupSystem != 0 {
			sysCount++
		}
		if bg.item.Flags&BlockGroupMetadata != 0 {
			metaCount++
		}
	}

	var emptyStarts []uint64
	for _, bg := range fs.alloc.groups {
		if !bg.isSequential || bg.noAlloc {
			continue
		}
		if bg.item.Used != 0 || bg.allocOffset == 0 {
			continue
		}
		if len(bg.allocated) != 0 || len(bg.pinned) != 0 || len(bg.pinnedInFlight) != 0 || len(bg.pinnedAwaiting) != 0 {
			continue
		}
		if bg.item.Flags&BlockGroupSystem != 0 {
			if sysCount <= 1 {
				continue
			}
			sysCount--
		}
		if bg.item.Flags&BlockGroupMetadata != 0 {
			if metaCount <= 1 {
				continue
			}
			metaCount--
		}
		emptyStarts = append(emptyStarts, bg.item.Start)
	}
	if len(emptyStarts) == 0 {
		return 0, nil
	}

	sort.Slice(emptyStarts, func(i, j int) bool { return emptyStarts[i] < emptyStarts[j] })
	reclaimed := 0
	for _, start := range emptyStarts {
		// Re-check liveness before each removal (previous commit may have allocated into another BG).
		bg := fs.alloc.findBG(start)
		if bg == nil || bg.item.Used != 0 || len(bg.allocated) != 0 ||
			len(bg.pinned) != 0 || len(bg.pinnedInFlight) != 0 || len(bg.pinnedAwaiting) != 0 {
			continue
		}
		if err := fs.removeEmptyBlockGroupLocked(start); err != nil {
			return reclaimed, err
		}
		reclaimed++
	}
	return reclaimed, nil
}
