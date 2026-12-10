package btrfs

import (
	"encoding/binary"
	"fmt"
	"math"
	"strings"
	"time"
)

func (t *tx) allocSubvolID() (uint64, error) {
	rootTree, err := t.tree(RootTreeObjectID)
	if err != nil {
		return 0, err
	}
	var maxID uint64 = FirstFreeObjectID - 1
	minKey := DiskKey{ObjectID: FirstFreeObjectID, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: LastFreeObjectID, Type: math.MaxUint8, Offset: math.MaxUint64}
	if err := rootTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type == RootItemKey && item.Key.ObjectID > maxID {
			maxID = item.Key.ObjectID
		}
		return nil
	}); err != nil {
		return 0, err
	}
	next := maxID + 1
	if next < FirstFreeObjectID {
		next = FirstFreeObjectID
	}
	if next > LastFreeObjectID {
		return 0, fmt.Errorf("%w: subvolume ID space exhausted", ErrNoSpace)
	}
	return next, nil
}

func (t *tx) attachSubvolDirEntry(parentTree *cowTree, parentIno uint64, name string, childSubvolID uint64, now Timespec) (uint64, error) {
	dirIdx, err := t.nextDirIndexTx(parentTree, parentIno)
	if err != nil {
		return 0, err
	}
	di := DirItem{
		Location: DiskKey{ObjectID: childSubvolID, Type: RootItemKey, Offset: math.MaxUint64},
		TransID:  t.gen,
		Type:     FTDir,
		Name:     name,
	}

	diKey := DiskKey{ObjectID: parentIno, Type: DirItemKey, Offset: NameHash([]byte(name))}
	var existingDIs []DirItem
	if item, found, err := parentTree.Get(diKey); err != nil {
		return 0, err
	} else if found {
		existingDIs, err = ParseDirItems(item.Data)
		if err != nil {
			return 0, err
		}
		for _, e := range existingDIs {
			if e.Name == name {
				return 0, fmt.Errorf("%w: %s", ErrExist, name)
			}
		}
	}
	existingDIs = append(existingDIs, di)
	if err := parentTree.Put(diKey, MarshalDirItems(existingDIs)); err != nil {
		return 0, err
	}

	idxKey := DiskKey{ObjectID: parentIno, Type: DirIndexKey, Offset: dirIdx}
	if err := parentTree.Put(idxKey, MarshalDirItems([]DirItem{di})); err != nil {
		return 0, err
	}

	parentInode, err := t.getInodeTx(parentTree, parentIno)
	if err != nil {
		return 0, err
	}
	parentInode.Size += uint64(2 * len(name))
	parentInode.TransID = t.gen
	parentInode.Sequence++
	parentInode.MTime = now
	parentInode.CTime = now
	if err := parentTree.Put(DiskKey{ObjectID: parentIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(parentInode)); err != nil {
		return 0, err
	}
	t.fs.dirLowerAdd(parentTree.owner, parentIno, name)
	return dirIdx, nil
}

func (t *tx) detachSubvolDirEntry(parentTree *cowTree, parentIno uint64, name string, dirIdx uint64, now Timespec) error {
	diKey := DiskKey{ObjectID: parentIno, Type: DirItemKey, Offset: NameHash([]byte(name))}
	item, found, err := parentTree.Get(diKey)
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("%w: subvolume dir entry %q", ErrNotFound, name)
	}
	dis, err := ParseDirItems(item.Data)
	if err != nil {
		return err
	}
	var remaining []DirItem
	matched := false
	for _, di := range dis {
		if di.Name == name && !matched {
			matched = true
		} else {
			remaining = append(remaining, di)
		}
	}
	if !matched {
		return fmt.Errorf("%w: subvolume dir entry %q", ErrNotFound, name)
	}
	if len(remaining) == 0 {
		if _, err := parentTree.Delete(diKey); err != nil {
			return err
		}
	} else {
		if err := parentTree.Put(diKey, MarshalDirItems(remaining)); err != nil {
			return err
		}
	}

	if _, err := parentTree.Delete(DiskKey{ObjectID: parentIno, Type: DirIndexKey, Offset: dirIdx}); err != nil {
		return err
	}

	parentInode, err := t.getInodeTx(parentTree, parentIno)
	if err != nil {
		return err
	}
	delta := uint64(2 * len(name))
	if parentInode.Size >= delta {
		parentInode.Size -= delta
	} else {
		parentInode.Size = 0
	}
	parentInode.TransID = t.gen
	parentInode.Sequence++
	parentInode.MTime = now
	parentInode.CTime = now
	if err := parentTree.Put(DiskKey{ObjectID: parentIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(parentInode)); err != nil {
		return err
	}
	t.fs.dirLowerInvalidate(parentTree.owner, parentIno)
	return nil
}

func (t *tx) findRootItemKey(rootTree *cowTree, subvolID uint64) (DiskKey, RootItem, bool, error) {
	minKey := DiskKey{ObjectID: subvolID, Type: RootItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: subvolID, Type: RootItemKey, Offset: math.MaxUint64}
	var k DiskKey
	var ri RootItem
	var found bool
	err := rootTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
		parsed, err := ParseRootItem(item.Data)
		if err != nil {
			return err
		}
		k = item.Key
		ri = parsed
		found = true
		return nil
	})
	return k, ri, found, err
}

func (t *tx) putUUIDSubvolEntry(uuid [16]byte, subvolID uint64) error {
	if !t.fs.hasUUIDTree {
		return nil
	}
	uuidTree, err := t.tree(UUIDTreeObjectID)
	if err != nil {
		return err
	}
	var val [8]byte
	binary.LittleEndian.PutUint64(val[:], subvolID)
	if err := uuidTree.Put(UUIDKey(uuid), val[:]); err != nil {
		return err
	}
	t.uuidTreeDirty = true
	return nil
}

func (t *tx) deleteUUIDSubvolEntry(uuid [16]byte) error {
	var zero [16]byte
	if !t.fs.hasUUIDTree || uuid == zero {
		return nil
	}
	uuidTree, err := t.tree(UUIDTreeObjectID)
	if err != nil {
		return err
	}
	if _, err := uuidTree.Delete(UUIDKey(uuid)); err != nil {
		return err
	}
	t.uuidTreeDirty = true
	return nil
}

// SubvolCreate creates a new empty subvolume at p and returns its new subvolume ID.
func (fs *FS) SubvolCreate(p string) (uint64, error) {
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return 0, ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return 0, err
		}
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return 0, err
	}
	parent, name, err := t.resolveParent(fs.defaultSubvol, p)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	parentTree, err := t.tree(parent.subvolID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	if _, found, err := t.lookupInDirTx(parentTree, parent.ino, name); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	} else if found {
		fs.rollbackFailedCommitLocked()
		return 0, fmt.Errorf("%w: %s", ErrExist, p)
	}

	newID, err := t.allocSubvolID()
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	newUUID, err := NewRandomUUID()
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	now := TimespecFromTime(time.Now().UTC())
	nodeSize := uint64(fs.sb.NodeSize)

	// Allocate empty root leaf for new subvolume containing inode 256 and ".." INODE_REF.
	rootBytenr, err := t.allocTreeBlock(newID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	rootInode := InodeItem{
		Generation: t.gen,
		TransID:    t.gen,
		Size:       0,
		NBytes:     0,
		NLink:      1,
		Mode:       ModeDir | 0o755,
		Sequence:   1,
		ATime:      now,
		CTime:      now,
		MTime:      now,
		OTime:      now,
	}
	newRootNode := &TreeNode{
		Header: Header{
			FSID:          fs.sb.EffectiveMetadataUUID(),
			Bytenr:        rootBytenr,
			Flags:         HeaderFlagWritten | HeaderBackrefRev1,
			ChunkTreeUUID: fs.chunkTreeUUID,
			Generation:    t.gen,
			Owner:         newID,
			NrItems:       2,
			Level:         0,
		},
		Items: []LeafItem{
			{
				Key:  DiskKey{ObjectID: FirstFreeObjectID, Type: InodeItemKey, Offset: 0},
				Data: MarshalInodeItem(rootInode),
			},
			{
				Key:  DiskKey{ObjectID: FirstFreeObjectID, Type: InodeRefKey, Offset: FirstFreeObjectID},
				Data: MarshalInodeRefs([]InodeRef{{Index: 0, Name: ".."}}),
			},
		},
	}
	t.dirtyNodes[rootBytenr] = newRootNode
	t.queueTreeAlloc(rootBytenr, newID, 0, firstKeyOf(newRootNode))

	dirIdx, err := t.attachSubvolDirEntry(parentTree, parent.ino, name, newID, now)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	rootTree, err := t.tree(RootTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	ri := RootItem{
		Inode: InodeItem{
			Generation: 1,
			Size:       3,
			NBytes:     nodeSize,
			NLink:      1,
			Mode:       ModeDir | 0o755,
		},
		Generation:   t.gen,
		RootDirID:    FirstFreeObjectID,
		Bytenr:       rootBytenr,
		BytesUsed:    nodeSize,
		Refs:         1,
		Level:        0,
		IsV2:         true,
		GenerationV2: t.gen,
		UUID:         newUUID,
		CTransID:     t.gen,
		OTransID:     t.gen,
		CTime:        now,
		OTime:        now,
	}
	if err := rootTree.Put(DiskKey{ObjectID: newID, Type: RootItemKey, Offset: 0}, MarshalRootItem(ri)); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	rr := MarshalRootRef(RootRef{DirID: parent.ino, Sequence: dirIdx, Name: name})
	if err := rootTree.Put(DiskKey{ObjectID: parent.subvolID, Type: RootRefKey, Offset: newID}, rr); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	if err := rootTree.Put(DiskKey{ObjectID: newID, Type: RootBackrefKey, Offset: parent.subvolID}, rr); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	if err := t.putUUIDSubvolEntry(newUUID, newID); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
		return 0, err
	}
	if err := fs.loadRootTree(); err != nil {
		return 0, err
	}
	fs.dirLowerClear()
	return newID, nil
}

// SubvolSnapshot creates an O(1) COW snapshot of the subvolume at srcPath at dstPath.
// If readOnly is true, the snapshot is marked with RootSubvolReadOnly.
func (fs *FS) SubvolSnapshot(srcPath, dstPath string, readOnly bool) (uint64, error) {
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return 0, ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return 0, err
		}
	}

	srcRes, err := fs.resolvePath(fs.defaultSubvol, srcPath)
	if err != nil {
		return 0, err
	}
	if srcRes.isEmptySubvolStub {
		return 0, fmt.Errorf("%w: %s is an empty snapshot placeholder", ErrInvalidPath, srcPath)
	}
	srcRI, ok := fs.subvols[srcRes.subvolID]
	if !ok || srcRes.ino != srcRI.RootDirID {
		return 0, fmt.Errorf("%w: %s is not a subvolume root", ErrInvalidPath, srcPath)
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return 0, err
	}
	dstParent, dstName, err := t.resolveParent(fs.defaultSubvol, dstPath)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	parentTree, err := t.tree(dstParent.subvolID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	if _, found, err := t.lookupInDirTx(parentTree, dstParent.ino, dstName); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	} else if found {
		fs.rollbackFailedCommitLocked()
		return 0, fmt.Errorf("%w: %s", ErrExist, dstPath)
	}

	newID, err := t.allocSubvolID()
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	newUUID, err := NewRandomUUID()
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	now := TimespecFromTime(time.Now().UTC())

	// Read source subvolume root node and clone it as a fresh top-level root block for newID.
	// Note: if srcPath is the same subvolume as dstParent, snapshot reflects its committed pre-attach
	// state (matching Linux btrfs subvolume snapshot semantics), while parentTree is separately COWed.
	srcRootNode, err := t.readNodeAny(srcRI.Bytenr)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	snapRootBytenr, err := t.allocTreeBlock(newID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	snapRootNode := cloneTreeNode(srcRootNode)
	snapRootNode.Header.Bytenr = snapRootBytenr
	snapRootNode.Header.Generation = t.gen
	snapRootNode.Header.Owner = newID
	snapRootNode.Header.Flags = HeaderFlagWritten | HeaderBackrefRev1
	snapRootNode.Header.FSID = fs.sb.EffectiveMetadataUUID()
	snapRootNode.Header.ChunkTreeUUID = fs.chunkTreeUUID

	t.dirtyNodes[snapRootBytenr] = snapRootNode
	t.queueTreeAlloc(snapRootBytenr, newID, snapRootNode.Header.Level, firstKeyOf(snapRootNode))

	// Increment direct backrefs owned by newID on every immediate child (tree blocks or data extents).
	if err := t.addNodeChildrenRefs(snapRootNode, newID, false, 0); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	dirIdx, err := t.attachSubvolDirEntry(parentTree, dstParent.ino, dstName, newID, now)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	rootTree, err := t.tree(RootTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	// Update source ROOT_ITEM.LastSnapshot = t.gen
	srcKey, liveSrcRI, foundSrc, err := t.findRootItemKey(rootTree, srcRes.subvolID)
	if err != nil || !foundSrc {
		fs.rollbackFailedCommitLocked()
		return 0, fmt.Errorf("btrfs: source subvolume %d ROOT_ITEM not found", srcRes.subvolID)
	}
	liveSrcRI.LastSnapshot = t.gen
	if err := rootTree.Put(srcKey, MarshalRootItem(liveSrcRI)); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	// Insert new snapshot ROOT_ITEM at key (newID, ROOT_ITEM, t.gen)
	var snapFlags uint64
	if readOnly {
		snapFlags = RootSubvolReadOnly
	}
	snapRI := RootItem{
		Inode:        liveSrcRI.Inode,
		Generation:   t.gen,
		RootDirID:    liveSrcRI.RootDirID,
		Bytenr:       snapRootBytenr,
		ByteLimit:    liveSrcRI.ByteLimit,
		BytesUsed:    liveSrcRI.BytesUsed,
		LastSnapshot: t.gen,
		Flags:        snapFlags,
		Refs:         1,
		Level:        snapRootNode.Header.Level,
		IsV2:         true,
		GenerationV2: t.gen,
		UUID:         newUUID,
		ParentUUID:   liveSrcRI.UUID,
		CTransID:     t.gen,
		OTransID:     t.gen,
		CTime:        now,
		OTime:        now,
	}
	if err := rootTree.Put(DiskKey{ObjectID: newID, Type: RootItemKey, Offset: t.gen}, MarshalRootItem(snapRI)); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	rr := MarshalRootRef(RootRef{DirID: dstParent.ino, Sequence: dirIdx, Name: dstName})
	if err := rootTree.Put(DiskKey{ObjectID: dstParent.subvolID, Type: RootRefKey, Offset: newID}, rr); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	if err := rootTree.Put(DiskKey{ObjectID: newID, Type: RootBackrefKey, Offset: dstParent.subvolID}, rr); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}
	if err := t.putUUIDSubvolEntry(newUUID, newID); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
		return 0, err
	}
	if err := fs.loadRootTree(); err != nil {
		return 0, err
	}
	fs.dirLowerClear()
	return newID, nil
}

// SubvolDelete deletes a subvolume or snapshot at p, reclaiming all unshared tree blocks,
// data extents, and CSUM entries while preserving any blocks shared with sibling snapshots.
func (fs *FS) SubvolDelete(p string) error {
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

	targetRes, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		return err
	}
	if targetRes.isEmptySubvolStub {
		return fmt.Errorf("%w: %s is an empty snapshot placeholder", ErrInvalidPath, p)
	}
	targetID := targetRes.subvolID
	targetRI, ok := fs.subvols[targetID]
	if !ok || targetRes.ino != targetRI.RootDirID {
		return fmt.Errorf("%w: %s is not a subvolume root", ErrInvalidPath, p)
	}
	if targetID == FSTreeObjectID || targetID == fs.defaultSubvol {
		return fmt.Errorf("%w: cannot delete root/default subvolume %d", ErrInvalidPath, targetID)
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	rootTree, err := t.tree(RootTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}

	// Refuse deletion if target subvolume still owns nested child subvolumes.
	hasNested := false
	if err := rootTree.ScanRange(
		DiskKey{ObjectID: targetID, Type: RootRefKey, Offset: 0},
		DiskKey{ObjectID: targetID, Type: RootRefKey, Offset: math.MaxUint64},
		func(_ LeafItem) error {
			hasNested = true
			return errStopScan
		},
	); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if hasNested {
		fs.rollbackFailedCommitLocked()
		return fmt.Errorf("%w: subvolume %s contains nested subvolumes", ErrNotEmpty, p)
	}

	// Locate ROOT_BACKREF to find parent subvolume, parent dir inode, dirIndex, and exact name.
	var parentSubvolID uint64
	var backref RootRef
	var foundBR bool
	if err := rootTree.ScanRange(
		DiskKey{ObjectID: targetID, Type: RootBackrefKey, Offset: 0},
		DiskKey{ObjectID: targetID, Type: RootBackrefKey, Offset: math.MaxUint64},
		func(item LeafItem) error {
			rr, err := ParseRootRef(item.Data)
			if err != nil {
				return err
			}
			parentSubvolID = item.Key.Offset
			backref = rr
			foundBR = true
			return errStopScan
		},
	); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if !foundBR {
		fs.rollbackFailedCommitLocked()
		return fmt.Errorf("btrfs: ROOT_BACKREF for subvolume %d not found", targetID)
	}

	parentTree, err := t.tree(parentSubvolID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}

	now := TimespecFromTime(time.Now().UTC())
	if err := t.detachSubvolDirEntry(parentTree, backref.DirID, backref.Name, backref.Sequence, now); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}

	// Remove ROOT_REF, ROOT_BACKREF, ROOT_ITEM, and UUID_TREE entry.
	if _, err := rootTree.Delete(DiskKey{ObjectID: parentSubvolID, Type: RootRefKey, Offset: targetID}); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if _, err := rootTree.Delete(DiskKey{ObjectID: targetID, Type: RootBackrefKey, Offset: parentSubvolID}); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	rootItemKey, liveTargetRI, foundRI, err := t.findRootItemKey(rootTree, targetID)
	if err != nil || !foundRI {
		fs.rollbackFailedCommitLocked()
		return fmt.Errorf("btrfs: ROOT_ITEM for subvolume %d not found", targetID)
	}
	if _, err := rootTree.Delete(rootItemKey); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if err := t.deleteUUIDSubvolEntry(liveTargetRI.UUID); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	var zeroUUID [16]byte
	if fs.hasUUIDTree && liveTargetRI.ReceivedUUID != zeroUUID {
		if uuidTree, uerr := t.tree(UUIDTreeObjectID); uerr == nil {
			uk := UUIDKey(liveTargetRI.ReceivedUUID)
			uk.Type = UUIDKeyReceivedSubvol
			_, _ = uuidTree.Delete(uk)
			t.uuidTreeDirty = true
		}
	}

	// Ensure targetID isn't re-written by updateRootItem during commit.
	delete(t.trees, targetID)

	// Recursively drop target subvolume root block and all unshared descendant blocks & data extents.
	t.queueTreeFree(liveTargetRI.Bytenr, targetID, liveTargetRI.Level, liveTargetRI.Generation, true)

	if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
		return err
	}
	if err := fs.loadRootTree(); err != nil {
		return err
	}
	fs.dirLowerClear()
	return nil
}

// SubvolSetRO sets or clears the read-only flag on the subvolume at p.
func (fs *FS) SubvolSetRO(p string, readOnly bool) error {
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

	res, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		return err
	}
	if res.isEmptySubvolStub {
		return fmt.Errorf("%w: %s is an empty snapshot placeholder", ErrInvalidPath, p)
	}
	ri, ok := fs.subvols[res.subvolID]
	if !ok || res.ino != ri.RootDirID {
		return fmt.Errorf("%w: %s is not a subvolume root", ErrInvalidPath, p)
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	rootTree, err := t.tree(RootTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	key, liveRI, found, err := t.findRootItemKey(rootTree, res.subvolID)
	if err != nil || !found {
		fs.rollbackFailedCommitLocked()
		return fmt.Errorf("btrfs: ROOT_ITEM for subvolume %d not found", res.subvolID)
	}
	if readOnly {
		liveRI.Flags |= RootSubvolReadOnly
	} else {
		liveRI.Flags &^= RootSubvolReadOnly
	}
	// Do NOT bump liveRI.Generation / GenerationV2 since the root tree block itself was not COWed.
	if liveRI.IsV2 {
		liveRI.CTransID = t.gen
		liveRI.CTime = TimespecFromTime(time.Now().UTC())
	}
	if err := rootTree.Put(key, MarshalRootItem(liveRI)); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}

	if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
		return err
	}
	if err := fs.loadRootTree(); err != nil {
		return err
	}
	return nil
}

// renameSubvolInSameDir atomically renames subvolume targetID within its current parent directory
// (updating DIR_ITEM, DIR_INDEX, ROOT_REF, and ROOT_BACKREF in one COW transaction).
func (fs *FS) renameSubvolInSameDir(targetID uint64, newName string) error {
	if newName == "" || newName == "." || newName == ".." || strings.ContainsAny(newName, "/\\") {
		return fmt.Errorf("%w: invalid subvolume name %q", ErrInvalidPath, newName)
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

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	rootTree, err := t.tree(RootTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	var parentSubvolID uint64
	var backref RootRef
	var foundBR bool
	if err := rootTree.ScanRange(
		DiskKey{ObjectID: targetID, Type: RootBackrefKey, Offset: 0},
		DiskKey{ObjectID: targetID, Type: RootBackrefKey, Offset: math.MaxUint64},
		func(item LeafItem) error {
			rr, err := ParseRootRef(item.Data)
			if err != nil {
				return err
			}
			parentSubvolID = item.Key.Offset
			backref = rr
			foundBR = true
			return errStopScan
		},
	); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if !foundBR {
		fs.rollbackFailedCommitLocked()
		return fmt.Errorf("btrfs: ROOT_BACKREF for subvolume %d not found", targetID)
	}
	if backref.Name == newName {
		fs.activeTx = nil
		return nil
	}

	parentTree, err := t.tree(parentSubvolID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if _, exists, err := t.lookupInDirTx(parentTree, backref.DirID, newName); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	} else if exists {
		fs.rollbackFailedCommitLocked()
		return fmt.Errorf("%w: %s", ErrExist, newName)
	}

	now := TimespecFromTime(time.Now().UTC())
	if err := t.detachSubvolDirEntry(parentTree, backref.DirID, backref.Name, backref.Sequence, now); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	newSeq, err := t.attachSubvolDirEntry(parentTree, backref.DirID, newName, targetID, now)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	rr := MarshalRootRef(RootRef{DirID: backref.DirID, Sequence: newSeq, Name: newName})
	if err := rootTree.Put(DiskKey{ObjectID: parentSubvolID, Type: RootRefKey, Offset: targetID}, rr); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if err := rootTree.Put(DiskKey{ObjectID: targetID, Type: RootBackrefKey, Offset: parentSubvolID}, rr); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}

	if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
		return err
	}
	if err := fs.loadRootTree(); err != nil {
		return err
	}
	fs.dirLowerClear()
	return nil
}
