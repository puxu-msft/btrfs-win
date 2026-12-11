package btrfs

import (
	"crypto/rand"
	"fmt"
	"math"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

const minResizeDeviceBytes uint64 = 16 * 1024 * 1024 // 16 MiB minimum Btrfs member capacity

// ResizeReport summarizes an offline device resize operation.
type ResizeReport struct {
	DevID           uint64
	OldBytes        uint64
	NewBytes        uint64
	TotalBytes      uint64
	ChunksRelocated int
}

// DeviceAddReport summarizes an offline `device add` operation.
type DeviceAddReport struct {
	DevID      uint64
	UUID       [16]byte
	DevBytes   uint64
	NumDevices uint64
	TotalBytes uint64
}

// DeviceRemoveReport summarizes an offline `device remove` operation.
type DeviceRemoveReport struct {
	DevID            uint64
	ChunksRelocated  int
	SuperblocksWiped bool
	NumDevices       uint64
	TotalBytes       uint64
}

// SplitResizeSpec parses an optional Linux-style "<devid>:<spec>" prefix (e.g. "2:max" or "1:-32M").
// Returns (devID, sizeSpec, hasExplicitPrefix, err).
func SplitResizeSpec(raw string) (uint64, string, bool, error) {
	s := strings.TrimSpace(raw)
	if idx := strings.IndexByte(s, ':'); idx > 0 {
		idStr := strings.TrimSpace(s[:idx])
		rest := strings.TrimSpace(s[idx+1:])
		if id, err := strconv.ParseUint(idStr, 10, 64); err == nil && id > 0 && rest != "" {
			return id, rest, true, nil
		}
	}
	return 0, s, false, nil
}

// ParseResizeTargetBytes resolves "<size|+delta|-delta|max>" against curBytes and actualDevBytes,
// aligned downward to alignBytes (at least sectorsize and 1 MiB).
func ParseResizeTargetBytes(spec string, curBytes, actualDevBytes, alignBytes uint64) (uint64, error) {
	s := strings.TrimSpace(spec)
	if s == "" {
		return 0, fmt.Errorf("btrfs resize: empty size specification")
	}
	if alignBytes == 0 {
		alignBytes = 1024 * 1024
	}
	var target uint64
	if strings.EqualFold(s, "max") {
		target = actualDevBytes
	} else if strings.HasPrefix(s, "+") {
		delta, err := ParseByteSize(s[1:])
		if err != nil {
			return 0, fmt.Errorf("btrfs resize: invalid delta %q: %w", s, err)
		}
		if curBytes > math.MaxUint64-delta {
			return 0, fmt.Errorf("btrfs resize: size overflow (%d + %d)", curBytes, delta)
		}
		target = curBytes + delta
	} else if strings.HasPrefix(s, "-") {
		delta, err := ParseByteSize(s[1:])
		if err != nil {
			return 0, fmt.Errorf("btrfs resize: invalid delta %q: %w", s, err)
		}
		if delta >= curBytes {
			return 0, fmt.Errorf("btrfs resize: cannot shrink by %d bytes from current %d bytes", delta, curBytes)
		}
		target = curBytes - delta
	} else {
		val, err := ParseByteSize(s)
		if err != nil {
			return 0, fmt.Errorf("btrfs resize: invalid size %q: %w", s, err)
		}
		target = val
	}

	target = (target / alignBytes) * alignBytes
	if target < minResizeDeviceBytes {
		return 0, fmt.Errorf("btrfs resize: target size %d is below minimum %d bytes (16 MiB)", target, minResizeDeviceBytes)
	}
	if target > actualDevBytes {
		return 0, fmt.Errorf("btrfs resize: target size %d exceeds underlying device size %d (grow the image or run 'vhdx resize' first)", target, actualDevBytes)
	}
	return target, nil
}

func randomDevUUID() ([16]byte, error) {
	var u [16]byte
	if _, err := rand.Read(u[:]); err != nil {
		return u, err
	}
	u[6] = (u[6] & 0x0f) | 0x40
	u[8] = (u[8] & 0x3f) | 0x80
	return u, nil
}

// collectConflictingChunksLocked scans DEV_TREE for devID and returns unique chunk logical starts
// whose DEV_EXTENT ends strictly past limitOffset (pass limitOffset=0 to select ALL chunks on devID).
func (fs *FS) collectConflictingChunksLocked(devID uint64, limitOffset uint64) ([]uint64, error) {
	seen := make(map[uint64]bool)
	var out []uint64
	minKey := DiskKey{ObjectID: devID, Type: DevExtentKey, Offset: 0}
	maxKey := DiskKey{ObjectID: devID, Type: DevExtentKey, Offset: math.MaxUint64}
	err := fs.ScanRange(fs.devRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type != DevExtentKey {
			return nil
		}
		de, err := ParseDevExtent(item.Data)
		if err != nil {
			return err
		}
		if limitOffset == 0 || item.Key.Offset+de.Length > limitOffset {
			if !seen[de.ChunkOffset] {
				seen[de.ChunkOffset] = true
				out = append(out, de.ChunkOffset)
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out, nil
}

// evacuateChunksLocked relocates every chunk in targetLogicals (SYSTEM -> DATA/MIXED -> METADATA)
// under constraints rc so no relocated extent or newly created chunk violates rc.
func (fs *FS) evacuateChunksLocked(targetLogicals []uint64, rc *relocConstraints) (int, error) {
	if len(targetLogicals) == 0 {
		return 0, nil
	}
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		return 0, err
	}

	var sysTargets, dataTargets, mixedTargets, metaTargets []BlockGroupItem
	if rc.excludedBGs == nil {
		rc.excludedBGs = make(map[uint64]bool, len(targetLogicals))
	}
	for _, logical := range targetLogicals {
		rc.excludedBGs[logical] = true
		bg := alloc.findBG(logical)
		if bg == nil {
			continue
		}
		item := bg.item
		isMixed := (item.Flags&BlockGroupData != 0) && (item.Flags&BlockGroupMetadata != 0)
		switch {
		case item.Flags&BlockGroupSystem != 0:
			sysTargets = append(sysTargets, item)
		case isMixed:
			mixedTargets = append(mixedTargets, item)
		case item.Flags&BlockGroupData != 0:
			dataTargets = append(dataTargets, item)
		case item.Flags&BlockGroupMetadata != 0:
			metaTargets = append(metaTargets, item)
		}
	}

	relocated := 0

	// 0. Relocate SYSTEM chunks first so subsequent CHUNK_TREE mutations never land in an excluded SYSTEM chunk.
	for _, bg := range sysTargets {
		prof := bg.Flags & BlockGroupProfileMask
		removed, err := fs.relocateSystemBGWithConstraintsLocked(bg, prof, rc)
		if err != nil {
			return relocated, fmt.Errorf("btrfs: evacuate SYSTEM chunk 0x%x: %w", bg.Start, err)
		}
		if removed {
			relocated++
		}
	}

	// 1. Pre-allocate a clean METADATA chunk if ALL existing METADATA chunks are excluded (avoids
	//    DATA evacuation COWing metadata trees into an excluded METADATA BG).
	if len(metaTargets) > 0 {
		alloc, err = fs.ensureAllocatorLocked()
		if err != nil {
			return relocated, err
		}
		hasCleanMeta := false
		for _, g := range alloc.groups {
			if (g.item.Flags&BlockGroupMetadata != 0) && (g.item.Flags&BlockGroupData == 0) && !rc.isExcludedBG(g.item.Start) {
				hasCleanMeta = true
				break
			}
		}
		if !hasCleanMeta {
			tPre, err := fs.beginTxLocked()
			if err != nil {
				return relocated, err
			}
			rc.applyToTx(tPre)
			fs.activeTx = tPre
			prof := metaTargets[0].Flags & BlockGroupProfileMask
			if _, err := tPre.allocateNewChunkWithProfile(BlockGroupMetadata, prof); err != nil {
				fs.rollbackFailedCommitLocked()
				return relocated, fmt.Errorf("btrfs: pre-allocate safe METADATA chunk: %w", err)
			}
			if err := tPre.commit(); err != nil {
				fs.rollbackFailedCommitLocked()
				return relocated, err
			}
			fs.activeTx = nil
		}
	}

	// 2. Relocate MIXED (DATA|METADATA) chunks.
	for _, bg := range mixedTargets {
		prof := bg.Flags & BlockGroupProfileMask
		_, removed, err := fs.relocateMixedBGWithConstraintsLocked(bg, prof, rc)
		if err != nil {
			return relocated, fmt.Errorf("btrfs: evacuate MIXED chunk 0x%x: %w", bg.Start, err)
		}
		if removed {
			relocated++
		}
	}

	// 3. Relocate DATA chunks one by one (frees device space between chunks for tight shrinks!).
	for _, bg := range dataTargets {
		prof := bg.Flags & BlockGroupProfileMask
		_, removed, err := fs.relocateDataBGWithConstraintsLocked(bg, prof, rc)
		if err != nil {
			return relocated, fmt.Errorf("btrfs: evacuate DATA chunk 0x%x: %w", bg.Start, err)
		}
		if removed {
			relocated++
		}
	}

	// 4. Relocate METADATA chunks.
	for _, bg := range metaTargets {
		prof := bg.Flags & BlockGroupProfileMask
		removed, err := fs.relocateMetaBGWithConstraintsLocked(bg, prof, rc)
		if err != nil {
			return relocated, fmt.Errorf("btrfs: evacuate METADATA chunk 0x%x: %w", bg.Start, err)
		}
		if removed {
			relocated++
		}
	}

	return relocated, nil
}

// ResizeDevice resizes a member device offline to sizeSpec ("<size>", "+<delta>", "-<delta>", or "max").
// If devID == 0, selects the sole device on single-device volumes or devid=1 if present.
// When shrinking, all DEV_EXTENTs above newSize are COW-evacuated first; fails closed without
// truncating any allocated extent if space is insufficient.
func (fs *FS) ResizeDevice(devID uint64, sizeSpec string) (ResizeReport, error) {
	if fs.readOnly {
		return ResizeReport{}, ErrReadOnlyFS
	}
	if fs.Degraded() {
		return ResizeReport{}, fmt.Errorf("btrfs resize: cannot resize a degraded volume; run 'device remove missing' first")
	}

	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	if err := fs.getStickyWriteError(); err != nil {
		return ResizeReport{}, err
	}
	if err := fs.commitStagedAndDirtyUnderCommitMu(TriggerExplicitFlush, true); err != nil {
		return ResizeReport{}, err
	}

	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ResizeReport{}, ErrReadOnlyFS
	}
	if fs.needsDiskSync.Load() {
		if err := fs.devices.SyncAll(); err != nil {
			fs.recordStickyWriteError(err)
			return ResizeReport{}, err
		}
		fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
	}

	// Resolve target device ID.
	if devID == 0 {
		ids := fs.devices.DevIDs()
		if len(ids) == 1 {
			devID = ids[0]
		} else if fs.devices.Has(1) {
			devID = 1
		} else {
			return ResizeReport{}, fmt.Errorf("btrfs resize: multi-device volume has no devid=1; specify -devid ID")
		}
	}
	member, ok := fs.devices.Member(devID)
	if !ok {
		return ResizeReport{}, fmt.Errorf("btrfs resize: device devid=%d not found in volume", devID)
	}

	oldBytes := member.DevItem.TotalBytes
	actualBytes := uint64(member.Dev.Size())
	align := uint64(1024 * 1024)
	if uint64(fs.sb.SectorSize) > align {
		align = uint64(fs.sb.SectorSize)
	}
	newBytes, err := ParseResizeTargetBytes(sizeSpec, oldBytes, actualBytes, align)
	if err != nil {
		return ResizeReport{}, err
	}

	rep := ResizeReport{
		DevID:      devID,
		OldBytes:   oldBytes,
		NewBytes:   newBytes,
		TotalBytes: fs.sb.TotalBytes,
	}
	if newBytes == oldBytes {
		return rep, nil
	}

	// Shrink path: relocate all chunks owning DEV_EXTENTs above newBytes.
	if newBytes < oldBytes {
		rc := &relocConstraints{
			devMaxBytes: map[uint64]uint64{devID: newBytes},
		}
		// Loop up to 2 passes in case a pre-existing block group received metadata during pass 1.
		for pass := 0; pass < 2; pass++ {
			conflicts, err := fs.collectConflictingChunksLocked(devID, newBytes)
			if err != nil {
				return rep, err
			}
			if len(conflicts) == 0 {
				break
			}
			moved, err := fs.evacuateChunksLocked(conflicts, rc)
			rep.ChunksRelocated += moved
			if err != nil {
				return rep, fmt.Errorf("btrfs resize shrink devid=%d to %d: %w", devID, newBytes, err)
			}
		}
		// Final hard invariant check: zero DEV_EXTENTs may exceed newBytes.
		remaining, err := fs.collectConflictingChunksLocked(devID, newBytes)
		if err != nil {
			return rep, err
		}
		if len(remaining) > 0 {
			return rep, fmt.Errorf("btrfs resize: %d chunk(s) still have DEV_EXTENTs beyond %d on devid=%d; refusing to truncate", len(remaining), newBytes, devID)
		}
	}

	// Commit updated DEV_ITEM.TotalBytes and sb.TotalBytes atomically across all member superblocks.
	t, err := fs.beginTxLocked()
	if err != nil {
		return rep, err
	}
	if newBytes < oldBytes {
		t.devMaxTotalBytes = map[uint64]uint64{devID: newBytes}
	}
	fs.activeTx = t

	chunkTree, err := t.tree(ChunkTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return rep, err
	}

	prevDevTotal := member.DevItem.TotalBytes
	member.DevItem.TotalBytes = newBytes
	if fs.allDevItems != nil {
		fs.allDevItems[devID] = member.DevItem
	}
	devBuf := make([]byte, DevItemSize)
	PutDevItem(devBuf, member.DevItem)
	if err := chunkTree.Put(DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: devID}, devBuf); err != nil {
		member.DevItem.TotalBytes = prevDevTotal
		if fs.allDevItems != nil {
			fs.allDevItems[devID] = member.DevItem
		}
		fs.rollbackFailedCommitLocked()
		return rep, err
	}

	var newTotal uint64
	for _, m := range fs.devices.Members() {
		newTotal += m.DevItem.TotalBytes
	}
	t.overrideTotalBytes = &newTotal
	t.chunkTreeDirty = true
	t.forceCommit = true

	if err := t.commit(); err != nil {
		member.DevItem.TotalBytes = prevDevTotal
		if fs.allDevItems != nil {
			fs.allDevItems[devID] = member.DevItem
		}
		fs.rollbackFailedCommitLocked()
		return rep, err
	}
	fs.activeTx = nil

	// After durable superblock commit, clear any now-out-of-range backup superblocks when shrinking
	// below backup thresholds (64 MiB / 256 GiB).
	if newBytes < oldBytes {
		if err := WipeSuperblocksAbove(member.Dev, newBytes); err != nil {
			return rep, err
		}
	}

	rep.TotalBytes = fs.sb.TotalBytes
	if fs.opts.EventLog != nil {
		fs.opts.EventLog.LogDeviceLifecycleOp("device_resize", map[string]any{
			"dev_id":           devID,
			"old_bytes":        oldBytes,
			"new_bytes":        newBytes,
			"total_bytes":      rep.TotalBytes,
			"chunks_relocated": rep.ChunksRelocated,
		})
	}
	return rep, nil
}

// AddDevice adds a new block device to the Btrfs volume offline:
// checks for existing filesystem signatures unless force is true, allocates a new unique dev_id
// and random dev_uuid, inserts DEV_ITEM into CHUNK_TREE, updates sb.NumDevices & sb.TotalBytes,
// and writes consistent superblocks across all existing + new devices with strict barriers.
func (fs *FS) AddDevice(newDev blockdev.Device, newDevPath string, force bool) (DeviceAddReport, error) {
	if fs.readOnly {
		return DeviceAddReport{}, ErrReadOnlyFS
	}
	if fs.Degraded() {
		return DeviceAddReport{}, fmt.Errorf("btrfs device add: cannot add device to a degraded volume; run 'device remove missing' first")
	}
	if newDev == nil {
		return DeviceAddReport{}, fmt.Errorf("btrfs device add: nil device")
	}
	if newDev.ReadOnly() {
		return DeviceAddReport{}, ErrReadOnlyFS
	}

	const oneMiB uint64 = 1024 * 1024
	actualSize := uint64(newDev.Size())
	alignedSize := (actualSize / oneMiB) * oneMiB
	if alignedSize < minResizeDeviceBytes {
		return DeviceAddReport{}, fmt.Errorf("btrfs device add: device too small (%d bytes; minimum 16 MiB)", actualSize)
	}

	if !force {
		if sig, found := DetectExistingFilesystemSignature(newDev); found {
			return DeviceAddReport{}, fmt.Errorf("btrfs device add: %q appears to contain an existing %s (pass -force to overwrite)", newDevPath, sig)
		}
	}

	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	if err := fs.getStickyWriteError(); err != nil {
		return DeviceAddReport{}, err
	}
	if err := fs.commitStagedAndDirtyUnderCommitMu(TriggerExplicitFlush, true); err != nil {
		return DeviceAddReport{}, err
	}

	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return DeviceAddReport{}, ErrReadOnlyFS
	}
	if fs.needsDiskSync.Load() {
		if err := fs.devices.SyncAll(); err != nil {
			fs.recordStickyWriteError(err)
			return DeviceAddReport{}, err
		}
		fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
	}

	// Unconditionally reject adding a device that is already a live member of this volume
	// (even with -force, including via symlinks/hardlinks/aliases), checked by path AND FSID+DevID!
	if newDevPath != "" {
		if absNew, err := filepath.Abs(newDevPath); err == nil {
			for _, m := range fs.devices.Members() {
				if m.Path == "" {
					continue
				}
				if absOld, err := filepath.Abs(m.Path); err == nil && strings.EqualFold(absNew, absOld) {
					return DeviceAddReport{}, fmt.Errorf("btrfs device add: %q is already a member of this volume (devid=%d)", newDevPath, m.DevItem.DevID)
				}
			}
		}
	}
	if candSB, err := readBestSuperblock(newDev); err == nil {
		if candSB.FSID == fs.sb.FSID && fs.devices.Has(candSB.DevItem.DevID) {
			return DeviceAddReport{}, fmt.Errorf("btrfs device add: %q is already a live member of this volume (fsid=%s devid=%d); refusing even with -force",
				newDevPath, FormatUUID(candSB.FSID), candSB.DevItem.DevID)
		}
	}

	// Allocate strictly unique next dev_id above all known DEV_ITEMs.
	var maxDevID uint64
	for id := range fs.allDevItems {
		if id > maxDevID {
			maxDevID = id
		}
	}
	for _, id := range fs.devices.DevIDs() {
		if id > maxDevID {
			maxDevID = id
		}
	}
	newDevID := maxDevID + 1

	newUUID, err := randomDevUUID()
	if err != nil {
		return DeviceAddReport{}, err
	}

	// Clean reserved head [0, 1 MiB) and any stale backup superblocks on newDev before writing new superblocks.
	zeros := make([]byte, 128*1024)
	for off := int64(0); off < int64(oneMiB); off += int64(len(zeros)) {
		if _, err := newDev.WriteAt(zeros, off); err != nil {
			return DeviceAddReport{}, fmt.Errorf("btrfs device add: zero head at 0x%x: %w", off, err)
		}
	}
	if err := WipeSuperblocksAbove(newDev, oneMiB); err != nil {
		return DeviceAddReport{}, err
	}
	if err := newDev.Sync(); err != nil {
		return DeviceAddReport{}, fmt.Errorf("btrfs device add: sync prepared device: %w", err)
	}

	newDevItem := DevItem{
		DevID:      newDevID,
		TotalBytes: alignedSize,
		BytesUsed:  0,
		IOAlign:    fs.sb.SectorSize,
		IOWidth:    fs.sb.SectorSize,
		SectorSize: fs.sb.SectorSize,
		UUID:       newUUID,
		FSID:       fs.sb.FSID,
	}
	newMember := &DeviceMember{
		Dev:     newDev,
		Path:    newDevPath,
		DevItem: newDevItem,
	}

	// Register in DeviceSet so commit writes superblocks to both existing and new devices
	// with strict pre_sb_sync -> superblocks -> post_sb_sync barrier ordering.
	fs.devices.AddMember(newMember)
	if fs.allDevItems == nil {
		fs.allDevItems = make(map[uint64]DevItem)
	}
	fs.allDevItems[newDevID] = newDevItem

	rollbackAdd := func() {
		fs.devices.RemoveMember(newDevID)
		delete(fs.allDevItems, newDevID)
	}

	t, err := fs.beginTxLocked()
	if err != nil {
		rollbackAdd()
		return DeviceAddReport{}, err
	}
	// Avoid allocating chunks onto the brand-new device during the add transaction itself,
	// and write+sync the new device's superblock FIRST before updating existing members.
	t.excludedDevIDs = map[uint64]bool{newDevID: true}
	t.priorityFirstSbDevID = newDevID
	fs.activeTx = t

	chunkTree, err := t.tree(ChunkTreeObjectID)
	if err != nil {
		rollbackAdd()
		fs.rollbackFailedCommitLocked()
		return DeviceAddReport{}, err
	}
	devBuf := make([]byte, DevItemSize)
	PutDevItem(devBuf, newDevItem)
	if err := chunkTree.Put(DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: newDevID}, devBuf); err != nil {
		rollbackAdd()
		fs.rollbackFailedCommitLocked()
		return DeviceAddReport{}, err
	}

	newNumDevs := fs.sb.NumDevices + 1
	newTotalBytes := fs.sb.TotalBytes + alignedSize
	t.overrideNumDevices = &newNumDevs
	t.overrideTotalBytes = &newTotalBytes
	t.chunkTreeDirty = true
	t.forceCommit = true

	if err := t.commit(); err != nil {
		rollbackAdd()
		fs.rollbackFailedCommitLocked()
		return DeviceAddReport{}, err
	}
	fs.activeTx = nil

	rep := DeviceAddReport{
		DevID:      newDevID,
		UUID:       newUUID,
		DevBytes:   alignedSize,
		NumDevices: fs.sb.NumDevices,
		TotalBytes: fs.sb.TotalBytes,
	}
	if fs.opts.EventLog != nil {
		fs.opts.EventLog.LogDeviceLifecycleOp("device_add", map[string]any{
			"dev_id":      newDevID,
			"dev_uuid":    FormatUUID(newUUID),
			"dev_bytes":   alignedSize,
			"num_devices": rep.NumDevices,
			"total_bytes": rep.TotalBytes,
		})
	}
	return rep, nil
}

// ResolveDeviceTarget resolves a `device remove` target argument ("missing", numeric devid, or member path).
func (fs *FS) ResolveDeviceTarget(target string) (devID uint64, isMissing bool, err error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return 0, false, fmt.Errorf("btrfs device remove: empty target device")
	}
	if strings.EqualFold(t, "missing") {
		missing := fs.MissingDevIDs()
		if len(missing) == 0 {
			return 0, false, fmt.Errorf("btrfs device remove: no missing devices found in volume")
		}
		return missing[0], true, nil
	}
	if id, perr := strconv.ParseUint(t, 10, 64); perr == nil && id > 0 {
		fs.mu.RLock()
		defer fs.mu.RUnlock()
		if fs.devices.Has(id) {
			return id, false, nil
		}
		if _, known := fs.allDevItems[id]; known {
			return id, true, nil
		}
		return 0, false, fmt.Errorf("btrfs device remove: devid=%d not found in volume", id)
	}
	absTarget, err := filepath.Abs(t)
	if err != nil {
		absTarget = t
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	for _, m := range fs.devices.Members() {
		if m.Path == "" {
			continue
		}
		absM, merr := filepath.Abs(m.Path)
		if merr != nil {
			absM = m.Path
		}
		if strings.EqualFold(absM, absTarget) || strings.EqualFold(m.Path, t) {
			return m.DevItem.DevID, false, nil
		}
	}
	return 0, false, fmt.Errorf("btrfs device remove: target %q does not match any member device path or devid", target)
}

// RemoveDevice removes targetDevID (present or missing) from the Btrfs volume offline:
// validates remaining device count against all existing chunk profiles, COW-relocates every
// DEV_EXTENT on targetDevID to remaining healthy devices, deletes DEV_ITEM (and DEV_STATS if present),
// updates sb.NumDevices & sb.TotalBytes, commits superblocks on all remaining members, and wipes
// superblock magic (_BHRfS_M) on targetDevID if physically writable.
func (fs *FS) RemoveDevice(targetDevID uint64, isMissing bool) (DeviceRemoveReport, error) {
	if fs.readOnly {
		return DeviceRemoveReport{}, ErrReadOnlyFS
	}

	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	if err := fs.getStickyWriteError(); err != nil {
		return DeviceRemoveReport{}, err
	}
	if err := fs.commitStagedAndDirtyUnderCommitMu(TriggerExplicitFlush, true); err != nil {
		return DeviceRemoveReport{}, err
	}

	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return DeviceRemoveReport{}, ErrReadOnlyFS
	}
	if fs.needsDiskSync.Load() {
		if err := fs.devices.SyncAll(); err != nil {
			fs.recordStickyWriteError(err)
			return DeviceRemoveReport{}, err
		}
		fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
	}

	// Verify target exists and determine remaining healthy device count.
	targetMember, present := fs.devices.Member(targetDevID)
	var targetDevItem DevItem
	if present {
		targetDevItem = targetMember.DevItem
	} else if di, ok := fs.allDevItems[targetDevID]; ok {
		targetDevItem = di
		isMissing = true
	} else {
		return DeviceRemoveReport{}, fmt.Errorf("btrfs device remove: devid=%d not found in volume", targetDevID)
	}

	remainingHealthy := fs.devices.Count()
	if present {
		remainingHealthy--
	}
	if remainingHealthy < 1 {
		return DeviceRemoveReport{}, fmt.Errorf("btrfs device remove: cannot remove the last healthy device (devid=%d)", targetDevID)
	}

	// Enforce minimum device count for every existing chunk profile in the volume.
	for _, ch := range fs.chunks.Chunks() {
		prof := ch.Type & BlockGroupProfileMask
		minDevs := MinDevicesForProfile(prof)
		if remainingHealthy < minDevs {
			return DeviceRemoveReport{}, fmt.Errorf(
				"btrfs device remove: cannot remove devid=%d: %d remaining healthy device(s) cannot satisfy existing %s chunk 0x%x (requires >= %d); run 'balance -dconvert=.../-mconvert=...' first",
				targetDevID, remainingHealthy, BlockGroupFlagsString(ch.Type), ch.Logical, minDevs)
		}
	}

	// Ensure any other missing devices (if multiple were missing) still allow the remaining healthy
	// devices to serve the volume cleanly.
	rep := DeviceRemoveReport{DevID: targetDevID}

	rc := &relocConstraints{
		excludedDevs: map[uint64]bool{targetDevID: true},
	}

	// Evacuate all chunks with any DEV_EXTENT on targetDevID (2 passes to cover any incidental allocation).
	for pass := 0; pass < 2; pass++ {
		conflicts, err := fs.collectConflictingChunksLocked(targetDevID, 0)
		if err != nil {
			return rep, err
		}
		if len(conflicts) == 0 {
			break
		}
		moved, err := fs.evacuateChunksLocked(conflicts, rc)
		rep.ChunksRelocated += moved
		if err != nil {
			return rep, fmt.Errorf("btrfs device remove devid=%d: %w", targetDevID, err)
		}
	}

	// Hard invariant: zero DEV_EXTENTs and zero ChunkMap stripes may still reference targetDevID.
	remaining, err := fs.collectConflictingChunksLocked(targetDevID, 0)
	if err != nil {
		return rep, err
	}
	if len(remaining) > 0 {
		return rep, fmt.Errorf("btrfs device remove: %d chunk(s) still reference devid=%d after evacuation", len(remaining), targetDevID)
	}
	for _, ch := range fs.chunks.Chunks() {
		for _, s := range ch.Stripes {
			if s.DevID == targetDevID {
				return rep, fmt.Errorf("btrfs device remove: chunk 0x%x still has stripe on devid=%d", ch.Logical, targetDevID)
			}
		}
	}

	// Detach targetMember from live DeviceSet BEFORE final commit so the final superblock is
	// written ONLY to remaining healthy devices (restore on commit error).
	var removedMember *DeviceMember
	if present {
		removedMember, _ = fs.devices.RemoveMember(targetDevID)
	}
	savedDevItem, hadAllDev := fs.allDevItems[targetDevID]
	delete(fs.allDevItems, targetDevID)

	rollbackDetach := func() {
		if removedMember != nil {
			fs.devices.AddMember(removedMember)
		}
		if hadAllDev {
			fs.allDevItems[targetDevID] = savedDevItem
		}
	}

	t, err := fs.beginTxLocked()
	if err != nil {
		rollbackDetach()
		return rep, err
	}
	t.excludedDevIDs = map[uint64]bool{targetDevID: true}
	fs.activeTx = t

	// 1. Delete DEV_ITEM from CHUNK_TREE.
	chunkTree, err := t.tree(ChunkTreeObjectID)
	if err != nil {
		rollbackDetach()
		fs.rollbackFailedCommitLocked()
		return rep, err
	}
	if _, err := chunkTree.Delete(DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: targetDevID}); err != nil {
		rollbackDetach()
		fs.rollbackFailedCommitLocked()
		return rep, err
	}

	// 2. Delete DEV_STATS from DEV_TREE if present: key = (0, PERSISTENT_ITEM_KEY=249, targetDevID).
	devTree, err := t.tree(DevTreeObjectID)
	if err != nil {
		rollbackDetach()
		fs.rollbackFailedCommitLocked()
		return rep, err
	}
	if _, err := devTree.Delete(DiskKey{ObjectID: DevStatsObjectID, Type: DevStatsKey, Offset: targetDevID}); err != nil {
		rollbackDetach()
		fs.rollbackFailedCommitLocked()
		return rep, err
	}

	newNumDevs := uint64(len(fs.allDevItems))
	if newNumDevs == 0 {
		newNumDevs = uint64(fs.devices.Count())
	}
	var newTotal uint64
	for _, di := range fs.allDevItems {
		newTotal += di.TotalBytes
	}
	_ = targetDevItem
	t.overrideNumDevices = &newNumDevs
	t.overrideTotalBytes = &newTotal
	t.chunkTreeDirty = true
	t.forceCommit = true

	if err := t.commit(); err != nil {
		rollbackDetach()
		fs.rollbackFailedCommitLocked()
		return rep, err
	}
	fs.activeTx = nil

	// Update missingDevIDs list and clear degraded state if all remaining devices are present.
	if len(fs.missingDevIDs) > 0 {
		kept := fs.missingDevIDs[:0]
		for _, id := range fs.missingDevIDs {
			if id != targetDevID {
				kept = append(kept, id)
			}
		}
		fs.missingDevIDs = kept
		if len(fs.missingDevIDs) == 0 {
			fs.degraded = false
			fs.degradedRW = false
			fs.devices.AllowDegradedWrite = false
		}
	}

	// Only AFTER durable commit on all remaining members, wipe superblock magic on removed device if writable.
	if !isMissing && removedMember != nil && removedMember.Dev != nil && !removedMember.Dev.ReadOnly() {
		if err := WipeSuperblocks(removedMember.Dev); err != nil {
			return rep, fmt.Errorf("btrfs device remove: removed devid=%d from volume, but failed wiping its superblocks: %w", targetDevID, err)
		}
		rep.SuperblocksWiped = true
	}

	rep.NumDevices = fs.sb.NumDevices
	rep.TotalBytes = fs.sb.TotalBytes
	if fs.opts.EventLog != nil {
		fs.opts.EventLog.LogDeviceLifecycleOp("device_remove", map[string]any{
			"dev_id":            targetDevID,
			"was_missing":       isMissing,
			"chunks_relocated":  rep.ChunksRelocated,
			"superblocks_wiped": rep.SuperblocksWiped,
			"num_devices":       rep.NumDevices,
			"total_bytes":       rep.TotalBytes,
		})
	}
	return rep, nil
}
