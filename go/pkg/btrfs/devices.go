package btrfs

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
)

// openBlockPath opens a raw disk/partition, a VHDX 1.0 container, or a regular image file.
func openBlockPath(path string, readOnly bool) (blockdev.Device, error) {
	return openBlockPathWithOptions(path, readOnly, vhdx.OpenOptions{}, 0)
}

// OpenRawBlockDevice opens the underlying raw/file/VHDX block device without partition slicing
// (used by `inspect -partitions` and REST `POST /api/v1/volumes/probe`).
func OpenRawBlockDevice(path string, readOnly bool) (blockdev.Device, error) {
	if vhdx.IsVHDXPath(path) || vhdx.HasVHDXSignature(path) {
		return vhdx.OpenDeviceWithOptions(path, readOnly, vhdx.OpenOptions{})
	}
	return blockdev.Open(path, readOnly)
}

func openBlockPathWithOptions(path string, readOnly bool, vhdxOpts vhdx.OpenOptions, partIndex int) (blockdev.Device, error) {
	var base blockdev.Device
	var err error
	if vhdx.IsVHDXPath(path) || vhdx.HasVHDXSignature(path) {
		base, err = vhdx.OpenDeviceWithOptions(path, readOnly, vhdxOpts)
	} else {
		base, err = blockdev.Open(path, readOnly)
	}
	if err != nil {
		return nil, err
	}

	if partIndex > 0 {
		tbl, serr := blockdev.ScanPartitions(base)
		if serr != nil {
			_ = base.Close()
			return nil, fmt.Errorf("btrfs: scan partitions on %q: %w", path, serr)
		}
		for _, pt := range tbl.Partitions {
			if pt.Index == partIndex {
				if pt.Scheme == "raw" && pt.StartOffset == 0 && pt.Length == base.Size() {
					return base, nil
				}
				sliced, slerr := blockdev.NewSliceDevice(base, pt.StartOffset, pt.Length)
				if slerr != nil {
					_ = base.Close()
					return nil, slerr
				}
				return sliced, nil
			}
		}
		_ = base.Close()
		return nil, fmt.Errorf("btrfs: partition %d not found in %q (scheme=%s, partitions=%d)", partIndex, path, tbl.Scheme, len(tbl.Partitions))
	}

	// Fast path: if offset 0x10040 already contains Btrfs magic, use the whole device with zero partition overhead.
	if blockdev.HasBtrfsMagicAt(base, 0) {
		return base, nil
	}

	// Auto-detect single Btrfs partition inside a partitioned MBR/GPT disk or image.
	tbl, serr := blockdev.ScanPartitions(base)
	if serr == nil && (tbl.Scheme == "gpt" || tbl.Scheme == "mbr") {
		var btrfsParts []blockdev.PartitionInfo
		for _, pt := range tbl.Partitions {
			if pt.IsBtrfs {
				btrfsParts = append(btrfsParts, pt)
			}
		}
		if len(btrfsParts) == 1 {
			sliced, slerr := blockdev.NewSliceDevice(base, btrfsParts[0].StartOffset, btrfsParts[0].Length)
			if slerr != nil {
				_ = base.Close()
				return nil, slerr
			}
			return sliced, nil
		}
		if len(btrfsParts) > 1 {
			var idxs []string
			for _, bp := range btrfsParts {
				idxs = append(idxs, fmt.Sprintf("%d", bp.Index))
			}
			_ = base.Close()
			return nil, fmt.Errorf("btrfs: multiple Btrfs partitions found on %q (indices: %s); specify -part N", path, strings.Join(idxs, ", "))
		}
	}
	return base, nil
}

// DeviceMember pairs an open block device with its Btrfs DEV_ITEM metadata and latest superblock.
type DeviceMember struct {
	Dev        blockdev.Device
	DevItem    DevItem
	Superblock *Superblock
}

// DeviceSet manages all member devices of a single- or multi-device Btrfs volume, indexed by DevID.
type DeviceSet struct {
	fsid           [16]byte
	singleDev      blockdev.Device // fast path when len(members) == 1
	singleDevID    uint64
	members        map[uint64]*DeviceMember
	order          []uint64 // sorted ascending by DevID
	openDurationNs int64
}

// OpenDurationNs returns the wall-clock duration in nanoseconds spent opening and probing devices.
func (ds *DeviceSet) OpenDurationNs() int64 {
	if ds == nil {
		return 0
	}
	return ds.openDurationNs
}

// DevIDs returns all member device IDs sorted ascending.
func (ds *DeviceSet) DevIDs() []uint64 {
	if ds == nil {
		return nil
	}
	return ds.order
}

// Close closes every member block device in the set.
func (ds *DeviceSet) Close() error {
	if ds == nil {
		return nil
	}
	var firstErr error
	for _, id := range ds.order {
		if err := ds.members[id].Dev.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// NewDeviceSet inspects superblocks on all provided devices, validates matching FSID and unique DevIDs,
// and returns the assembled DeviceSet plus the highest-generation authoritative Superblock.
func NewDeviceSet(devs []blockdev.Device) (*DeviceSet, *Superblock, error) {
	if len(devs) == 0 {
		return nil, nil, fmt.Errorf("btrfs: no block devices provided")
	}
	ds := &DeviceSet{
		members: make(map[uint64]*DeviceMember, len(devs)),
		order:   make([]uint64, 0, len(devs)),
	}
	var bestSB *Superblock
	var fsid [16]byte

	for i, dev := range devs {
		if dev == nil {
			return nil, nil, fmt.Errorf("btrfs: device[%d] is nil", i)
		}
		sb, err := readBestSuperblock(dev)
		if err != nil {
			return nil, nil, fmt.Errorf("btrfs: device[%d] superblock: %w", i, err)
		}
		if i == 0 {
			fsid = sb.FSID
		} else if sb.FSID != fsid {
			return nil, nil, fmt.Errorf("btrfs: device[%d] FSID mismatch: got %s want %s",
				i, FormatUUID(sb.FSID), FormatUUID(fsid))
		}
		devID := sb.DevItem.DevID
		if _, dup := ds.members[devID]; dup {
			return nil, nil, fmt.Errorf("btrfs: duplicate device ID %d in device list", devID)
		}
		ds.members[devID] = &DeviceMember{
			Dev:        dev,
			DevItem:    sb.DevItem,
			Superblock: sb,
		}
		ds.order = append(ds.order, devID)
		if bestSB == nil || sb.Generation > bestSB.Generation {
			cp := *sb
			bestSB = &cp
		}
	}

	sort.Slice(ds.order, func(i, j int) bool { return ds.order[i] < ds.order[j] })
	ds.fsid = fsid
	if len(ds.order) == 1 {
		ds.singleDevID = ds.order[0]
		ds.singleDev = ds.members[ds.singleDevID].Dev
	}
	return ds, bestSB, nil
}

// Count returns the number of member devices.
func (ds *DeviceSet) Count() int { return len(ds.order) }

// AnyReadOnly returns true if any member device is opened read-only.
func (ds *DeviceSet) AnyReadOnly() bool {
	for _, id := range ds.order {
		if ds.members[id].Dev.ReadOnly() {
			return true
		}
	}
	return false
}

// Primary returns the lowest-DevID member device.
func (ds *DeviceSet) Primary() blockdev.Device {
	if ds.singleDev != nil {
		return ds.singleDev
	}
	return ds.members[ds.order[0]].Dev
}

// Get returns the blockdev.Device for devID.
func (ds *DeviceSet) Get(devID uint64) (blockdev.Device, error) {
	if ds.singleDev != nil && devID == ds.singleDevID {
		return ds.singleDev, nil
	}
	m, ok := ds.members[devID]
	if !ok {
		return nil, fmt.Errorf("btrfs: missing member device devid=%d", devID)
	}
	return m.Dev, nil
}

// Member returns the DeviceMember for devID.
func (ds *DeviceSet) Member(devID uint64) (*DeviceMember, bool) {
	m, ok := ds.members[devID]
	return m, ok
}

// Members returns all members sorted by ascending DevID.
func (ds *DeviceSet) Members() []*DeviceMember {
	out := make([]*DeviceMember, len(ds.order))
	for i, id := range ds.order {
		out[i] = ds.members[id]
	}
	return out
}

// SyncAll flushes all member devices to stable storage.
func (ds *DeviceSet) SyncAll() error {
	if ds.singleDev != nil {
		return ds.singleDev.Sync()
	}
	for _, id := range ds.order {
		if err := ds.members[id].Dev.Sync(); err != nil {
			return fmt.Errorf("btrfs: sync devid=%d: %w", id, err)
		}
	}
	return nil
}

// SplitDevicePaths parses a comma-separated device specification (e.g. "d1.img,d2.img").
func SplitDevicePaths(spec string) []string {
	parts := strings.Split(spec, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

// OpenDevices opens one or more comma-separated device paths, optionally scanning scanDir
// for additional member images sharing the same Btrfs FSID.
func OpenDevices(spec string, scanDir string, readOnly bool) ([]blockdev.Device, error) {
	return OpenDevicesFull(spec, scanDir, readOnly, vhdx.OpenOptions{}, 0)
}

// OpenDevicesWithOptions is like OpenDevices but forwards explicit VHDX open options (such as EnableWriteLog).
func OpenDevicesWithOptions(spec string, scanDir string, readOnly bool, vhdxOpts vhdx.OpenOptions) ([]blockdev.Device, error) {
	return OpenDevicesFull(spec, scanDir, readOnly, vhdxOpts, 0)
}

// OpenDevicesFull opens devices with explicit VHDX options and optional 1-based partition index (-part N).
func OpenDevicesFull(spec string, scanDir string, readOnly bool, vhdxOpts vhdx.OpenOptions, partIndex int) ([]blockdev.Device, error) {
	paths := SplitDevicePaths(spec)
	if len(paths) == 0 {
		return nil, fmt.Errorf("btrfs: empty device specification")
	}

	var devs []blockdev.Device
	openedAbs := make(map[string]struct{}, len(paths))
	seenDevID := make(map[uint64]struct{}, len(paths))
	var targetFSID [16]byte
	var expectedNum uint64

	closeAll := func() {
		for _, d := range devs {
			_ = d.Close()
		}
	}

	for i, p := range paths {
		d, err := openBlockPathWithOptions(p, readOnly, vhdxOpts, partIndex)
		if err != nil {
			closeAll()
			return nil, err
		}
		sb, err := readBestSuperblock(d)
		if err != nil {
			_ = d.Close()
			closeAll()
			return nil, fmt.Errorf("btrfs: open %q: %w", p, err)
		}
		if i == 0 {
			targetFSID = sb.FSID
			expectedNum = sb.NumDevices
		} else if sb.FSID != targetFSID {
			_ = d.Close()
			closeAll()
			return nil, fmt.Errorf("btrfs: %q FSID %s does not match %s", p, FormatUUID(sb.FSID), FormatUUID(targetFSID))
		}
		devs = append(devs, d)
		seenDevID[sb.DevItem.DevID] = struct{}{}
		if abs, err := filepath.Abs(p); err == nil {
			openedAbs[strings.ToLower(abs)] = struct{}{}
		}
	}

	// If scanDir is specified and additional members are still missing, scan regular files in scanDir.
	if scanDir != "" && uint64(len(devs)) < expectedNum {
		entries, err := os.ReadDir(scanDir)
		if err != nil {
			closeAll()
			return nil, fmt.Errorf("btrfs: scan-dir %q: %w", scanDir, err)
		}
		for _, e := range entries {
			if e.IsDir() {
				continue
			}
			full := filepath.Join(scanDir, e.Name())
			abs, err := filepath.Abs(full)
			if err == nil {
				if _, already := openedAbs[strings.ToLower(abs)]; already {
					continue
				}
			}
			info, err := e.Info()
			if err != nil || info.Size() < SuperblockOffset0+SuperblockSize {
				continue
			}
			probeDev, err := openBlockPath(full, true)
			if err != nil {
				continue
			}
			sb, err := readBestSuperblock(probeDev)
			_ = probeDev.Close()
			if err != nil || sb.FSID != targetFSID {
				continue
			}
			if _, dup := seenDevID[sb.DevItem.DevID]; dup {
				continue
			}
			d, err := openBlockPathWithOptions(full, readOnly, vhdxOpts, partIndex)
			if err != nil {
				closeAll()
				return nil, err
			}
			devs = append(devs, d)
			seenDevID[sb.DevItem.DevID] = struct{}{}
			if abs != "" {
				openedAbs[strings.ToLower(abs)] = struct{}{}
			}
			if uint64(len(devs)) >= expectedNum {
				break
			}
		}
	}

	return devs, nil
}

// OpenDeviceSetFull opens all member devices in spec (plus optional scanDir discovery),
// reuses the superblocks read during discovery (zero redundant superblock reads), and
// records the open duration on the returned DeviceSet.
func OpenDeviceSetFull(spec string, scanDir string, readOnly bool, vhdxOpts vhdx.OpenOptions, partIndex int) (*DeviceSet, *Superblock, error) {
	openT0 := time.Now()
	paths := SplitDevicePaths(spec)
	if len(paths) == 0 {
		return nil, nil, fmt.Errorf("btrfs: empty device specification")
	}

	type openedDev struct {
		dev blockdev.Device
		sb  *Superblock
	}
	opened := make([]openedDev, 0, len(paths))
	openedAbs := make(map[string]struct{}, len(paths))
	seenDevID := make(map[uint64]struct{}, len(paths))
	var targetFSID [16]byte
	var expectedNum uint64

	closeAll := func() {
		for _, o := range opened {
			_ = o.dev.Close()
		}
	}

	for i, p := range paths {
		d, err := openBlockPathWithOptions(p, readOnly, vhdxOpts, partIndex)
		if err != nil {
			closeAll()
			return nil, nil, err
		}
		sb, err := readBestSuperblock(d)
		if err != nil {
			_ = d.Close()
			closeAll()
			return nil, nil, fmt.Errorf("btrfs: open %q: %w", p, err)
		}
		if i == 0 {
			targetFSID = sb.FSID
			expectedNum = sb.NumDevices
		} else if sb.FSID != targetFSID {
			_ = d.Close()
			closeAll()
			return nil, nil, fmt.Errorf("btrfs: %q FSID %s does not match %s", p, FormatUUID(sb.FSID), FormatUUID(targetFSID))
		}
		if _, dup := seenDevID[sb.DevItem.DevID]; dup {
			_ = d.Close()
			continue
		}
		opened = append(opened, openedDev{dev: d, sb: sb})
		seenDevID[sb.DevItem.DevID] = struct{}{}
		if abs, err := filepath.Abs(p); err == nil {
			openedAbs[strings.ToLower(abs)] = struct{}{}
		}
	}

	// Fast path for single-device volumes: skip scanDir and redundant superblock re-read.
	if len(opened) == 1 && expectedNum == 1 {
		sb := opened[0].sb
		devID := sb.DevItem.DevID
		cp := *sb
		ds := &DeviceSet{
			fsid:           sb.FSID,
			singleDev:      opened[0].dev,
			singleDevID:    devID,
			members:        map[uint64]*DeviceMember{devID: {Dev: opened[0].dev, DevItem: sb.DevItem, Superblock: sb}},
			order:          []uint64{devID},
			openDurationNs: time.Since(openT0).Nanoseconds(),
		}
		return ds, &cp, nil
	}

	if scanDir != "" && uint64(len(opened)) < expectedNum {
		entries, err := os.ReadDir(scanDir)
		if err != nil {
			closeAll()
			return nil, nil, fmt.Errorf("btrfs: scan-dir %q: %w", scanDir, err)
		}
		for _, e := range entries {
			if e.IsDir() {
				continue
			}
			full := filepath.Join(scanDir, e.Name())
			abs, err := filepath.Abs(full)
			if err == nil {
				if _, already := openedAbs[strings.ToLower(abs)]; already {
					continue
				}
			}
			info, err := e.Info()
			if err != nil || info.Size() < SuperblockOffset0+SuperblockSize {
				continue
			}
			probeDev, err := openBlockPath(full, true)
			if err != nil {
				continue
			}
			sb, err := readBestSuperblock(probeDev)
			_ = probeDev.Close()
			if err != nil || sb.FSID != targetFSID {
				continue
			}
			if _, dup := seenDevID[sb.DevItem.DevID]; dup {
				continue
			}
			d, err := openBlockPathWithOptions(full, readOnly, vhdxOpts, partIndex)
			if err != nil {
				closeAll()
				return nil, nil, err
			}
			opened = append(opened, openedDev{dev: d, sb: sb})
			seenDevID[sb.DevItem.DevID] = struct{}{}
			if abs != "" {
				openedAbs[strings.ToLower(abs)] = struct{}{}
			}
			if uint64(len(opened)) >= expectedNum {
				break
			}
		}
	}

	ds := &DeviceSet{
		fsid:           targetFSID,
		members:        make(map[uint64]*DeviceMember, len(opened)),
		order:          make([]uint64, 0, len(opened)),
		openDurationNs: time.Since(openT0).Nanoseconds(),
	}
	var bestSB *Superblock
	for _, o := range opened {
		devID := o.sb.DevItem.DevID
		ds.members[devID] = &DeviceMember{
			Dev:        o.dev,
			DevItem:    o.sb.DevItem,
			Superblock: o.sb,
		}
		ds.order = append(ds.order, devID)
		if bestSB == nil || o.sb.Generation > bestSB.Generation ||
			(o.sb.Generation == bestSB.Generation && devID < bestSB.DevItem.DevID) {
			cp := *o.sb
			bestSB = &cp
		}
	}
	sort.Slice(ds.order, func(i, j int) bool { return ds.order[i] < ds.order[j] })
	if len(ds.order) == 1 {
		ds.singleDevID = ds.order[0]
		ds.singleDev = ds.members[ds.singleDevID].Dev
	}
	return ds, bestSB, nil
}
