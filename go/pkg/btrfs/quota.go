package btrfs

import (
	"encoding/binary"
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
)

// QgroupStatus represents btrfs_qgroup_status_item (40 bytes).
type QgroupStatus struct {
	Version    uint64
	Generation uint64
	Flags      uint64
	Rescan     uint64
	EnableGen  uint64
}

func ParseQgroupStatus(b []byte) (QgroupStatus, error) {
	if len(b) < QgroupStatusItemSize {
		return QgroupStatus{}, fmt.Errorf("btrfs: qgroup_status item too short (%d)", len(b))
	}
	return QgroupStatus{
		Version:    binary.LittleEndian.Uint64(b[0:8]),
		Generation: binary.LittleEndian.Uint64(b[8:16]),
		Flags:      binary.LittleEndian.Uint64(b[16:24]),
		Rescan:     binary.LittleEndian.Uint64(b[24:32]),
		EnableGen:  binary.LittleEndian.Uint64(b[32:40]),
	}, nil
}

func MarshalQgroupStatus(s QgroupStatus) []byte {
	b := make([]byte, QgroupStatusItemSize)
	binary.LittleEndian.PutUint64(b[0:8], s.Version)
	binary.LittleEndian.PutUint64(b[8:16], s.Generation)
	binary.LittleEndian.PutUint64(b[16:24], s.Flags)
	binary.LittleEndian.PutUint64(b[24:32], s.Rescan)
	binary.LittleEndian.PutUint64(b[32:40], s.EnableGen)
	return b
}

// QgroupInfo represents btrfs_qgroup_info_item (40 bytes).
type QgroupInfo struct {
	Generation           uint64
	Referenced           uint64
	ReferencedCompressed uint64
	Exclusive            uint64
	ExclusiveCompressed  uint64
}

func ParseQgroupInfo(b []byte) (QgroupInfo, error) {
	if len(b) < QgroupInfoItemSize {
		return QgroupInfo{}, fmt.Errorf("btrfs: qgroup_info item too short (%d)", len(b))
	}
	return QgroupInfo{
		Generation:           binary.LittleEndian.Uint64(b[0:8]),
		Referenced:           binary.LittleEndian.Uint64(b[8:16]),
		ReferencedCompressed: binary.LittleEndian.Uint64(b[16:24]),
		Exclusive:            binary.LittleEndian.Uint64(b[24:32]),
		ExclusiveCompressed:  binary.LittleEndian.Uint64(b[32:40]),
	}, nil
}

func MarshalQgroupInfo(info QgroupInfo) []byte {
	b := make([]byte, QgroupInfoItemSize)
	binary.LittleEndian.PutUint64(b[0:8], info.Generation)
	binary.LittleEndian.PutUint64(b[8:16], info.Referenced)
	binary.LittleEndian.PutUint64(b[16:24], info.ReferencedCompressed)
	binary.LittleEndian.PutUint64(b[24:32], info.Exclusive)
	binary.LittleEndian.PutUint64(b[32:40], info.ExclusiveCompressed)
	return b
}

// QgroupLimit represents btrfs_qgroup_limit_item (40 bytes).
type QgroupLimit struct {
	Flags         uint64
	MaxReferenced uint64
	MaxExclusive  uint64
	RsvReferenced uint64
	RsvExclusive  uint64
}

func ParseQgroupLimit(b []byte) (QgroupLimit, error) {
	if len(b) < QgroupLimitItemSize {
		return QgroupLimit{}, fmt.Errorf("btrfs: qgroup_limit item too short (%d)", len(b))
	}
	return QgroupLimit{
		Flags:         binary.LittleEndian.Uint64(b[0:8]),
		MaxReferenced: binary.LittleEndian.Uint64(b[8:16]),
		MaxExclusive:  binary.LittleEndian.Uint64(b[16:24]),
		RsvReferenced: binary.LittleEndian.Uint64(b[24:32]),
		RsvExclusive:  binary.LittleEndian.Uint64(b[32:40]),
	}, nil
}

func MarshalQgroupLimit(l QgroupLimit) []byte {
	b := make([]byte, QgroupLimitItemSize)
	binary.LittleEndian.PutUint64(b[0:8], l.Flags)
	binary.LittleEndian.PutUint64(b[8:16], l.MaxReferenced)
	binary.LittleEndian.PutUint64(b[16:24], l.MaxExclusive)
	binary.LittleEndian.PutUint64(b[24:32], l.RsvReferenced)
	binary.LittleEndian.PutUint64(b[32:40], l.RsvExclusive)
	return b
}

// QgroupEntry combines a qgroup ID with its info and limit records for display.
type QgroupEntry struct {
	QgroupID uint64
	Info     QgroupInfo
	Limit    QgroupLimit
}

// QuotaReport summarizes the filesystem's quota mode and all qgroups.
type QuotaReport struct {
	Enabled    bool
	SimpleMode bool
	Status     QgroupStatus
	Groups     []QgroupEntry
}

// FormatQgroupID renders a Btrfs 64-bit qgroupid as "level/id" (e.g. "0/5", "0/256").
func FormatQgroupID(qgroupid uint64) string {
	return fmt.Sprintf("%d/%d", qgroupid>>48, qgroupid&((1<<48)-1))
}

func isSubvolOwner(owner uint64) bool {
	return owner == FSTreeObjectID || (owner >= FirstFreeObjectID && owner <= LastFreeObjectID)
}

func (fs *FS) loadQuotaTreeLocked() error {
	fs.quotaStatus = QgroupStatus{}
	fs.qgroupInfos = make(map[uint64]QgroupInfo)
	fs.qgroupLimits = make(map[uint64]QgroupLimit)
	fs.simpleQuotaEnabled = false
	if !fs.hasQuotaTree || fs.quotaRoot.Bytenr == 0 {
		return nil
	}
	minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
	err := fs.ScanRange(fs.quotaRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
		switch item.Key.Type {
		case QgroupStatusKey:
			st, err := ParseQgroupStatus(item.Data)
			if err != nil {
				return err
			}
			fs.quotaStatus = st
			if (st.Flags&QgroupStatusFlagOn != 0) &&
				((st.Flags&QgroupStatusFlagSimpleMode != 0) || (fs.sb.IncompatFlags&IncompatSimpleQuota != 0)) {
				fs.simpleQuotaEnabled = true
			}
		case QgroupInfoKey:
			info, err := ParseQgroupInfo(item.Data)
			if err != nil {
				return err
			}
			fs.qgroupInfos[item.Key.Offset] = info
		case QgroupLimitKey:
			lim, err := ParseQgroupLimit(item.Data)
			if err != nil {
				return err
			}
			fs.qgroupLimits[item.Key.Offset] = lim
		}
		return nil
	})
	return err
}

// QuotaShow returns the current quota mode, status, and all qgroups sorted by qgroup ID.
func (fs *FS) QuotaShow() (QuotaReport, error) {
	if !fs.readOnly {
		if err := fs.Sync(); err != nil {
			return QuotaReport{}, err
		}
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()

	if !fs.hasQuotaTree {
		return QuotaReport{Enabled: false}, nil
	}
	idSet := make(map[uint64]struct{}, len(fs.qgroupInfos)+len(fs.qgroupLimits))
	for id := range fs.qgroupInfos {
		idSet[id] = struct{}{}
	}
	for id := range fs.qgroupLimits {
		idSet[id] = struct{}{}
	}
	ids := make([]uint64, 0, len(idSet))
	for id := range idSet {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })

	groups := make([]QgroupEntry, 0, len(ids))
	for _, id := range ids {
		groups = append(groups, QgroupEntry{
			QgroupID: id,
			Info:     fs.qgroupInfos[id],
			Limit:    fs.qgroupLimits[id],
		})
	}
	enabled := (fs.quotaStatus.Flags & QgroupStatusFlagOn) != 0
	simple := enabled && ((fs.quotaStatus.Flags&QgroupStatusFlagSimpleMode != 0) || (fs.sb.IncompatFlags&IncompatSimpleQuota != 0))
	return QuotaReport{
		Enabled:    enabled,
		SimpleMode: simple,
		Status:     fs.quotaStatus,
		Groups:     groups,
	}, nil
}

// QuotaEnable enables simple quota (squota) on the filesystem, creating QUOTA_TREE (8) if needed,
// setting IncompatSimpleQuota, and initializing QGROUP_STATUS / QGROUP_INFO / QGROUP_LIMIT items.
func (fs *FS) QuotaEnable(simple bool) error {
	if !simple {
		return fmt.Errorf("%w: only simple quota (-simple / squota) is supported", ErrUnsupported)
	}
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return err
		}
	}
	if fs.simpleQuotaEnabled {
		return nil
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}

	nodeSize := uint64(fs.sb.NodeSize)
	var qt *cowTree
	if !fs.hasQuotaTree {
		// Allocate a brand-new empty leaf for QUOTA_TREE (objectid 8).
		qBytenr, err := t.allocTreeBlock(QuotaTreeObjectID)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		qLeaf := &TreeNode{
			Header: Header{
				FSID:          fs.sb.EffectiveMetadataUUID(),
				Bytenr:        qBytenr,
				Flags:         HeaderFlagWritten | HeaderBackrefRev1,
				ChunkTreeUUID: fs.chunkTreeUUID,
				Generation:    t.gen,
				Owner:         QuotaTreeObjectID,
				Level:         0,
			},
		}
		t.dirtyNodes[qBytenr] = qLeaf
		t.queueTreeAlloc(qBytenr, QuotaTreeObjectID, 0, DiskKey{})

		qt = &cowTree{
			tx:        t,
			owner:     QuotaTreeObjectID,
			root:      qBytenr,
			level:     0,
			bytesUsed: nodeSize,
			dirty:     true,
		}
		t.trees[QuotaTreeObjectID] = qt

		rootTree, err := t.tree(RootTreeObjectID)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		qRootItem := RootItem{
			Inode: InodeItem{
				Generation: 1,
				Size:       3,
				NBytes:     nodeSize,
				NLink:      1,
				Mode:       ModeDir | 0o755,
			},
			Generation:   t.gen,
			RootDirID:    0,
			Bytenr:       qBytenr,
			BytesUsed:    nodeSize,
			Refs:         1,
			Level:        0,
			IsV2:         true,
			GenerationV2: t.gen,
		}
		if err := rootTree.Put(DiskKey{ObjectID: QuotaTreeObjectID, Type: RootItemKey, Offset: 0}, MarshalRootItem(qRootItem)); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		fs.quotaRoot = qRootItem
		fs.hasQuotaTree = true
	} else {
		qt, err = t.tree(QuotaTreeObjectID)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
	}

	st := QgroupStatus{
		Version:    1,
		Generation: t.gen,
		Flags:      QgroupStatusFlagOn | QgroupStatusFlagSimpleMode,
		Rescan:     0,
		EnableGen:  t.gen,
	}
	if err := qt.Put(DiskKey{ObjectID: 0, Type: QgroupStatusKey, Offset: 0}, MarshalQgroupStatus(st)); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}

	subvolIDs := make([]uint64, 0, len(fs.subvols))
	for id := range fs.subvols {
		subvolIDs = append(subvolIDs, id)
	}
	sort.Slice(subvolIDs, func(i, j int) bool { return subvolIDs[i] < subvolIDs[j] })

	for _, id := range subvolIDs {
		info := QgroupInfo{Generation: t.gen}
		lim := QgroupLimit{}
		if err := qt.Put(DiskKey{ObjectID: 0, Type: QgroupInfoKey, Offset: id}, MarshalQgroupInfo(info)); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		if err := qt.Put(DiskKey{ObjectID: 0, Type: QgroupLimitKey, Offset: id}, MarshalQgroupLimit(lim)); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		fs.qgroupInfos[id] = info
		fs.qgroupLimits[id] = lim
	}

	fs.quotaStatus = st
	fs.simpleQuotaEnabled = true
	t.usedSimpleQuota = true

	return fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush)
}

// QuotaSetLimit configures max_referenced and optional max_exclusive byte limits for a subvolume
// (identified by path like "/sv1", "/" or numeric subvol ID like "5"/"256"). Passing 0 clears that limit.
func (fs *FS) QuotaSetLimit(subvolPathOrID string, maxRef uint64, hasMaxExcl bool, maxExcl uint64) (uint64, error) {
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return 0, ErrReadOnlyFS
	}
	if !fs.hasQuotaTree || !fs.simpleQuotaEnabled {
		return 0, fmt.Errorf("btrfs: simple quota is not enabled (run 'quota enable -simple' first)")
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return 0, err
		}
	}

	var targetID uint64
	s := strings.TrimSpace(subvolPathOrID)
	if id, err := strconv.ParseUint(s, 10, 64); err == nil {
		if _, ok := fs.subvols[id]; !ok {
			return 0, fmt.Errorf("%w: subvolume %d", ErrNotFound, id)
		}
		targetID = id
	} else {
		res, err := fs.resolvePath(FSTreeObjectID, s)
		if err != nil {
			return 0, err
		}
		ri, ok := fs.subvols[res.subvolID]
		if !ok || res.ino != ri.RootDirID {
			return 0, fmt.Errorf("btrfs: %q is not a subvolume root", subvolPathOrID)
		}
		targetID = res.subvolID
	}

	lim := fs.qgroupLimits[targetID]
	if maxRef > 0 {
		lim.Flags |= QgroupLimitMaxRfer
		lim.MaxReferenced = maxRef
	} else {
		lim.Flags &^= QgroupLimitMaxRfer
		lim.MaxReferenced = 0
	}
	if hasMaxExcl {
		if maxExcl > 0 {
			lim.Flags |= QgroupLimitMaxExcl
			lim.MaxExclusive = maxExcl
		} else {
			lim.Flags &^= QgroupLimitMaxExcl
			lim.MaxExclusive = 0
		}
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return 0, err
	}
	qt, err := t.tree(QuotaTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	if err := qt.Put(DiskKey{ObjectID: 0, Type: QgroupLimitKey, Offset: targetID}, MarshalQgroupLimit(lim)); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	if _, exists := fs.qgroupInfos[targetID]; !exists {
		info := QgroupInfo{Generation: t.gen}
		if err := qt.Put(DiskKey{ObjectID: 0, Type: QgroupInfoKey, Offset: targetID}, MarshalQgroupInfo(info)); err != nil {
			fs.rollbackFailedCommitLocked()
			return 0, err
		}
		fs.qgroupInfos[targetID] = info
	}
	fs.qgroupLimits[targetID] = lim

	if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
		return 0, err
	}
	return targetID, nil
}

// checkQuotaLimitLocked validates that adding deltaBytes to subvolID will not exceed its configured QGROUP_LIMIT.
// Zero-overhead fast path when simpleQuotaEnabled == false.
func (fs *FS) checkQuotaLimitLocked(subvolID uint64, deltaBytes uint64) error {
	if !fs.simpleQuotaEnabled || deltaBytes == 0 || !isSubvolOwner(subvolID) {
		return nil
	}
	lim, ok := fs.qgroupLimits[subvolID]
	if !ok || (lim.Flags&(QgroupLimitMaxRfer|QgroupLimitMaxExcl)) == 0 {
		return nil
	}
	info := fs.qgroupInfos[subvolID]
	var pending int64
	if fs.activeTx != nil && fs.activeTx.quotaDeltas != nil {
		pending = fs.activeTx.quotaDeltas[subvolID]
	}
	// Include buffered dirty + flushing bytes for this subvolume not yet flushed into activeTx.
	var dirtyBuf uint64
	fs.wbMu.Lock()
	for k, df := range fs.dirtyFiles {
		if k.subvolID == subvolID {
			dirtyBuf += df.dirtyBytes
		}
	}
	for k, df := range fs.flushingFiles {
		if k.subvolID == subvolID {
			dirtyBuf += df.dirtyBytes
		}
	}
	fs.wbMu.Unlock()
	curRfer := applySignedDelta(info.Referenced, pending) + dirtyBuf
	curExcl := applySignedDelta(info.Exclusive, pending) + dirtyBuf

	if lim.Flags&QgroupLimitMaxRfer != 0 && curRfer+deltaBytes > lim.MaxReferenced {
		return fmt.Errorf("%w: qgroup 0/%d max_referenced limit exceeded (%d + %d > %d)",
			ErrNoSpace, subvolID, curRfer, deltaBytes, lim.MaxReferenced)
	}
	if lim.Flags&QgroupLimitMaxExcl != 0 && curExcl+deltaBytes > lim.MaxExclusive {
		return fmt.Errorf("%w: qgroup 0/%d max_exclusive limit exceeded (%d + %d > %d)",
			ErrNoSpace, subvolID, curExcl, deltaBytes, lim.MaxExclusive)
	}
	return nil
}

func applySignedDelta(base uint64, delta int64) uint64 {
	if delta >= 0 {
		return base + uint64(delta)
	}
	sub := uint64(-delta)
	if base >= sub {
		return base - sub
	}
	return 0
}

func (t *tx) addQuotaDelta(subvolID uint64, delta int64) {
	if !t.fs.simpleQuotaEnabled || delta == 0 || !isSubvolOwner(subvolID) {
		return
	}
	if t.quotaDeltas == nil {
		t.quotaDeltas = make(map[uint64]int64)
	}
	t.quotaDeltas[subvolID] += delta
}

// syncQuotaTreeTx flushes accumulated simple-quota deltas and status generation to QUOTA_TREE.
func (t *tx) syncQuotaTreeTx(appliedDeltas map[uint64]int64) (bool, error) {
	if !t.fs.simpleQuotaEnabled || !t.fs.hasQuotaTree {
		return false, nil
	}
	changed := false
	qt, err := t.tree(QuotaTreeObjectID)
	if err != nil {
		return false, err
	}

	// Update QGROUP_INFO for every qgroup whose cumulative delta changed since last iteration.
	if len(t.quotaDeltas) > 0 {
		ids := make([]uint64, 0, len(t.quotaDeltas))
		for id := range t.quotaDeltas {
			ids = append(ids, id)
		}
		sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
		for _, id := range ids {
			curDelta := t.quotaDeltas[id]
			if prev, seen := appliedDeltas[id]; seen && prev == curDelta {
				continue
			}
			base := t.fs.qgroupInfos[id]
			updated := base
			updated.Generation = t.gen
			updated.Referenced = applySignedDelta(base.Referenced, curDelta)
			updated.Exclusive = applySignedDelta(base.Exclusive, curDelta)
			if err := qt.Put(DiskKey{ObjectID: 0, Type: QgroupInfoKey, Offset: id}, MarshalQgroupInfo(updated)); err != nil {
				return false, err
			}
			if _, hasLim := t.fs.qgroupLimits[id]; !hasLim {
				if err := qt.Put(DiskKey{ObjectID: 0, Type: QgroupLimitKey, Offset: id}, MarshalQgroupLimit(QgroupLimit{})); err != nil {
					return false, err
				}
			}
			appliedDeltas[id] = curDelta
			changed = true
		}
	}

	// Ensure QGROUP_STATUS.Generation matches t.gen.
	if !t.quotaStatusSynced {
		st := t.fs.quotaStatus
		st.Version = 1
		st.Generation = t.gen
		st.Flags = QgroupStatusFlagOn | QgroupStatusFlagSimpleMode
		if err := qt.Put(DiskKey{ObjectID: 0, Type: QgroupStatusKey, Offset: 0}, MarshalQgroupStatus(st)); err != nil {
			return false, err
		}
		t.quotaStatusSynced = true
		changed = true
	}

	return changed, nil
}
