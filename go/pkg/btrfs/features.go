package btrfs

import (
	"fmt"
	"math"
	"sort"
	"time"
)

// --- Reflink (Zero-copy COW extent cloning) ---

// CloneFile clones the entire contents of srcPath into dstPath (creating or truncating dstPath).
func (fs *FS) CloneFile(srcPath, dstPath string) error {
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

	srcRes, err := fs.resolvePath(fs.defaultSubvol, srcPath)
	if err != nil {
		return err
	}
	if srcRes.item.IsDir() {
		return fmt.Errorf("%w: %s", ErrIsDir, srcPath)
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	parent, name, err := t.resolveParent(fs.defaultSubvol, dstPath)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	dstTree, err := t.tree(parent.subvolID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}

	now := TimespecFromTime(time.Now().UTC())
	var dstIno uint64
	if di, found, err := t.lookupInDirTx(dstTree, parent.ino, name); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	} else if found {
		if di.Location.Type == RootItemKey || di.Type == FTDir {
			fs.rollbackFailedCommitLocked()
			return fmt.Errorf("%w: %s", ErrIsDir, dstPath)
		}
		dstIno = di.Location.ObjectID
		if parent.subvolID == srcRes.subvolID && dstIno == srcRes.ino {
			fs.rollbackFailedCommitLocked()
			return nil
		}
		if curDstIn, err := t.getInodeTx(dstTree, dstIno); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		} else if curDstIn.Flags&InodeROVerity != 0 {
			fs.rollbackFailedCommitLocked()
			return fmt.Errorf("%w: destination %s is protected by fs-verity", ErrReadOnlyFS, dstPath)
		}
		if err := t.truncateInodeTx(parent.subvolID, dstTree, dstIno, 0, now); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
	} else {
		dstIno, _, err = t.createInodeInDir(dstTree, parent.ino, name, srcRes.item.Mode&0o7777|ModeReg, FTRegFile, now)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
	}

	if srcRes.item.Size > 0 {
		if err := t.cloneRangeInoTx(srcRes.subvolID, srcRes.ino, parent.subvolID, dstIno, 0, 0, srcRes.item.Size, now); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
	}
	return fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush)
}

// CloneRange clones [srcOff, srcOff+length) from srcPath to [dstOff, dstOff+length) in existing dstPath.
// If length == 0, clones from srcOff to the end of srcPath.
func (fs *FS) CloneRange(srcPath, dstPath string, srcOff, dstOff, length uint64) error {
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

	srcRes, err := fs.resolvePath(fs.defaultSubvol, srcPath)
	if err != nil {
		return err
	}
	if srcRes.item.IsDir() {
		return fmt.Errorf("%w: %s", ErrIsDir, srcPath)
	}
	dstRes, err := fs.resolvePath(fs.defaultSubvol, dstPath)
	if err != nil {
		return err
	}
	if dstRes.item.IsDir() {
		return fmt.Errorf("%w: %s", ErrIsDir, dstPath)
	}

	return fs.cloneRangeLocked(srcRes.subvolID, srcRes.ino, dstRes.subvolID, dstRes.ino, srcOff, dstOff, length)
}

// CloneRangeByIno performs a zero-copy reflink clone directly by (subvolID, ino) handles.
func (fs *FS) CloneRangeByIno(srcSubvol, srcIno, dstSubvol, dstIno, srcOff, dstOff, length uint64) error {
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
	return fs.cloneRangeLocked(srcSubvol, srcIno, dstSubvol, dstIno, srcOff, dstOff, length)
}

func (fs *FS) cloneRangeLocked(srcSubvol, srcIno, dstSubvol, dstIno, srcOff, dstOff, length uint64) error {
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	now := TimespecFromTime(time.Now().UTC())
	if err := t.cloneRangeInoTx(srcSubvol, srcIno, dstSubvol, dstIno, srcOff, dstOff, length, now); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	return fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush)
}

func (t *tx) cloneRangeInoTx(srcSubvol, srcIno, dstSubvol, dstIno, srcOff, dstOff, length uint64, now Timespec) error {
	sectorSize := uint64(t.fs.sb.SectorSize)
	if srcOff%sectorSize != 0 || dstOff%sectorSize != 0 {
		return fmt.Errorf("%w: reflink offsets must be sector-aligned (srcOff=%d dstOff=%d sector=%d)",
			ErrInvalidPath, srcOff, dstOff, sectorSize)
	}

	srcTree, err := t.readOnlyOrActiveTree(srcSubvol)
	if err != nil {
		return err
	}
	srcInode, err := t.getInodeFromRoot(srcTree, srcIno)
	if err != nil {
		return err
	}
	if srcInode.IsDir() {
		return ErrIsDir
	}

	if length == 0 {
		if srcOff >= srcInode.Size {
			return nil
		}
		length = srcInode.Size - srcOff
	}
	if srcOff+length > srcInode.Size {
		return fmt.Errorf("%w: reflink range [%d, %d) exceeds source size %d",
			ErrInvalidPath, srcOff, srcOff+length, srcInode.Size)
	}
	if length == 0 {
		return nil
	}
	// Non-EOF lengths must be sector aligned; EOF lengths align up to sector boundary.
	if length%sectorSize != 0 && srcOff+length != srcInode.Size {
		return fmt.Errorf("%w: non-EOF reflink length %d must be sector-aligned", ErrInvalidPath, length)
	}

	// Self-clone overlap check.
	if srcSubvol == dstSubvol && srcIno == dstIno {
		alignedLen := alignUp(length, sectorSize)
		if srcOff < dstOff+alignedLen && dstOff < srcOff+alignedLen {
			return fmt.Errorf("%w: overlapping self-clone range", ErrInvalidPath)
		}
	}

	dstTree, err := t.tree(dstSubvol)
	if err != nil {
		return err
	}
	dstInode, err := t.getInodeTx(dstTree, dstIno)
	if err != nil {
		return err
	}
	if dstInode.IsDir() {
		return ErrIsDir
	}
	if dstInode.Flags&InodeROVerity != 0 {
		return fmt.Errorf("%w: destination inode %d is protected by fs-verity", ErrReadOnlyFS, dstIno)
	}

	// Btrfs requires source and destination of a reflink to share the same NODATASUM flag
	// because CSUM_TREE entries exist (or not) per physical extent. Inherit when dst is empty.
	if (srcInode.Flags & InodeNoDataSum) != (dstInode.Flags & InodeNoDataSum) {
		if dstInode.Size == 0 {
			dstInode.Flags = (dstInode.Flags &^ InodeNoDataSum) | (srcInode.Flags & InodeNoDataSum)
		} else {
			return fmt.Errorf("%w: cannot reflink between NODATASUM and checksummed non-empty files", ErrInvalidPath)
		}
	}

	// Snapshot source extents overlapping [srcOff, srcEndAligned) before mutating dstTree
	// (important when srcSubvol == dstSubvol).
	srcEndLogical := srcOff + length
	srcEndAligned := alignUp(srcEndLogical, sectorSize)
	srcExts, err := t.overlappingExtentsTx(srcTree, srcIno, srcOff, srcEndAligned)
	if err != nil {
		return err
	}

	// Fast path: cloning a single inline source extent into empty/offset-0 destination.
	if len(srcExts) == 1 && srcExts[0].Type == FileExtentInline {
		fe := srcExts[0]
		plain := fe.InlineData
		if fe.Compression != CompressNone {
			plain, err = DecompressExtent(fe.Compression, fe.InlineData, int(fe.RamBytes), int(sectorSize))
			if err != nil {
				return err
			}
		}
		if srcOff >= uint64(len(plain)) {
			return nil
		}
		end := min(srcOff+length, uint64(len(plain)))
		slice := append([]byte(nil), plain[srcOff:end]...)
		cloneComp := fe.Compression
		if cloneComp == CompressNone {
			cloneComp = t.fs.defaultCompress
		}
		return t.writeInodeDataTx(dstSubvol, dstTree, dstIno, slice, dstOff, now, cloneComp)
	}

	// Promote destination inline extent to regular if present.
	if item0, found0, err := dstTree.Get(DiskKey{ObjectID: dstIno, Type: ExtentDataKey, Offset: 0}); err != nil {
		return err
	} else if found0 {
		fe0, err := ParseFileExtent(0, item0.Data)
		if err != nil {
			return err
		}
		if fe0.Type == FileExtentInline {
			if err := t.promoteInlineToRegularTx(dstSubvol, dstTree, dstIno, &dstInode); err != nil {
				return err
			}
		}
	}

	winStart := dstOff
	winEnd := dstOff + alignUp(length, sectorSize)

	// Clear/split overlapping destination extents in [winStart, winEnd).
	dstExts, err := t.overlappingExtentsTx(dstTree, dstIno, winStart, winEnd)
	if err != nil {
		return err
	}
	for _, fe := range dstExts {
		extStart := fe.FileOffset
		extEnd := fe.FileOffset + fe.NumBytes
		if extEnd <= winStart || extStart >= winEnd {
			continue
		}
		isReal := (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0

		switch {
		case extStart >= winStart && extEnd <= winEnd:
			if _, err := dstTree.Delete(DiskKey{ObjectID: dstIno, Type: ExtentDataKey, Offset: extStart}); err != nil {
				return err
			}
			if isReal {
				t.queueDataFree(fe.DiskBytenr, fe.DiskNumBytes, dstSubvol, dstIno, extStart-fe.Offset)
			}
		case extStart < winStart && extEnd <= winEnd:
			trimmed := fe
			trimmed.Generation = t.gen
			trimmed.NumBytes = winStart - extStart
			if !isReal {
				trimmed.RamBytes = trimmed.NumBytes
			}
			if err := dstTree.Put(DiskKey{ObjectID: dstIno, Type: ExtentDataKey, Offset: extStart}, MarshalFileExtent(trimmed)); err != nil {
				return err
			}
		case extStart >= winStart && extEnd > winEnd:
			if _, err := dstTree.Delete(DiskKey{ObjectID: dstIno, Type: ExtentDataKey, Offset: extStart}); err != nil {
				return err
			}
			delta := winEnd - extStart
			trimmed := fe
			trimmed.FileOffset = winEnd
			trimmed.Generation = t.gen
			trimmed.NumBytes = extEnd - winEnd
			if isReal {
				trimmed.Offset += delta
			} else {
				trimmed.RamBytes = trimmed.NumBytes
			}
			if err := dstTree.Put(DiskKey{ObjectID: dstIno, Type: ExtentDataKey, Offset: winEnd}, MarshalFileExtent(trimmed)); err != nil {
				return err
			}
		default:
			leftFE := fe
			leftFE.Generation = t.gen
			leftFE.NumBytes = winStart - extStart
			if !isReal {
				leftFE.RamBytes = leftFE.NumBytes
			}
			if err := dstTree.Put(DiskKey{ObjectID: dstIno, Type: ExtentDataKey, Offset: extStart}, MarshalFileExtent(leftFE)); err != nil {
				return err
			}
			rightFE := fe
			rightFE.FileOffset = winEnd
			rightFE.Generation = t.gen
			rightFE.NumBytes = extEnd - winEnd
			if isReal {
				rightFE.Offset += winEnd - extStart
				t.queueDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, dstSubvol, dstIno, extStart-fe.Offset)
			} else {
				rightFE.RamBytes = rightFE.NumBytes
			}
			if err := dstTree.Put(DiskKey{ObjectID: dstIno, Type: ExtentDataKey, Offset: winEnd}, MarshalFileExtent(rightFE)); err != nil {
				return err
			}
		}
	}

	// Insert zero-copy shared extent references from source into destination.
	for _, fe := range srcExts {
		extStart := fe.FileOffset
		extEnd := fe.FileOffset + fe.NumBytes
		if extEnd <= srcOff || extStart >= srcEndAligned {
			continue
		}
		ovStart := max(extStart, srcOff)
		ovEnd := min(extEnd, srcEndAligned)
		sliceLen := ovEnd - ovStart
		dstFileOff := dstOff + (ovStart - srcOff)

		if (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0 {
			newOffset := fe.Offset + (ovStart - extStart)
			clonedFE := FileExtent{
				FileOffset:    dstFileOff,
				Generation:    t.gen,
				RamBytes:      fe.RamBytes,
				Compression:   fe.Compression,
				Encryption:    fe.Encryption,
				OtherEncoding: fe.OtherEncoding,
				Type:          fe.Type,
				DiskBytenr:    fe.DiskBytenr,
				DiskNumBytes:  fe.DiskNumBytes,
				Offset:        newOffset,
				NumBytes:      sliceLen,
			}
			if err := dstTree.Put(DiskKey{ObjectID: dstIno, Type: ExtentDataKey, Offset: dstFileOff}, MarshalFileExtent(clonedFE)); err != nil {
				return err
			}
			t.queueDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, dstSubvol, dstIno, dstFileOff-newOffset)
		}
	}

	newSize := max(dstInode.Size, dstOff+length)
	dstInode.Size = newSize
	if err := t.ensureExplicitHolesIfNeededTx(dstTree, dstIno, dstInode.Size); err != nil {
		return err
	}
	nbytes, err := t.computeInodeNBytesTx(dstTree, dstIno)
	if err != nil {
		return err
	}
	dstInode.NBytes = nbytes
	dstInode.TransID = t.gen
	dstInode.Sequence++
	dstInode.MTime = now
	dstInode.CTime = now
	return dstTree.Put(DiskKey{ObjectID: dstIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(dstInode))
}

// --- Hard Links ---

// Link creates a new hard link at newLinkPath pointing to the existing non-directory file at existingPath.
func (fs *FS) Link(existingPath, newLinkPath string) error {
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.readOnly {
			return autoCommitDecision{}, ErrReadOnlyFS
		}
		t, err := fs.ensureActiveTxLocked()
		if err != nil {
			return autoCommitDecision{}, err
		}
		srcRes, err := t.resolvePathTx(fs.defaultSubvol, existingPath)
		if err != nil {
			return autoCommitDecision{}, err
		}
		if srcRes.item.IsDir() {
			return autoCommitDecision{}, fmt.Errorf("%w: cannot hardlink directory %s", ErrIsDir, existingPath)
		}
		dstParent, dstName, err := t.resolveParent(fs.defaultSubvol, newLinkPath)
		if err != nil {
			return autoCommitDecision{}, err
		}
		if srcRes.subvolID != dstParent.subvolID {
			return autoCommitDecision{}, fmt.Errorf("%w: cross-subvolume hardlink", ErrUnsupported)
		}
		fsTree, err := t.tree(srcRes.subvolID)
		if err != nil {
			return autoCommitDecision{}, err
		}
		if _, found, err := t.lookupInDirTx(fsTree, dstParent.ino, dstName); err != nil {
			return autoCommitDecision{}, err
		} else if found {
			return autoCommitDecision{}, fmt.Errorf("%w: %s", ErrExist, newLinkPath)
		}

		now := TimespecFromTime(time.Now().UTC())
		ftype := modeToFileType(srcRes.item.Mode)
		if err := t.attachDirEntryTx(fsTree, dstParent.ino, dstName, srcRes.ino, ftype, now); err != nil {
			return autoCommitDecision{}, err
		}

		in, err := t.getInodeTx(fsTree, srcRes.ino)
		if err != nil {
			return autoCommitDecision{}, err
		}
		in.NLink++
		in.CTime = now
		in.TransID = t.gen
		in.Sequence++
		if err := fsTree.Put(DiskKey{ObjectID: srcRes.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
			return autoCommitDecision{}, err
		}
		fs.wbMu.Lock()
		if df, ok := fs.dirtyFiles[inodeKey{subvolID: srcRes.subvolID, ino: srcRes.ino}]; ok {
			df.baseInode.NLink = in.NLink
			df.ctime = now
			df.baseInode.CTime = now
			df.hasTimes = true
		}
		fs.wbMu.Unlock()
		fs.dirtyMetaOps++
		return fs.checkAutoCommitLocked(), nil
	})
}

// --- Extended Attributes (XATTR_ITEM) ---

// ListXattrs returns all extended attribute names on path p in sorted order.
func (fs *FS) ListXattrs(p string) ([]string, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		return nil, err
	}
	if r.isEmptySubvolStub {
		return nil, nil
	}
	rootBytenr, ok := fs.liveSubvolRootLocked(r.subvolID)
	if !ok {
		return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, r.subvolID)
	}
	var names []string
	minKey := DiskKey{ObjectID: r.ino, Type: XattrItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: r.ino, Type: XattrItemKey, Offset: math.MaxUint64}
	err = fs.ScanRange(rootBytenr, minKey, maxKey, func(item LeafItem) error {
		dis, err := ParseDirItems(item.Data)
		if err != nil {
			return err
		}
		for _, di := range dis {
			names = append(names, di.Name)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Strings(names)
	return names, nil
}

// GetXattr returns the value of extended attribute name on path p (returns ErrNotFound if absent).
func (fs *FS) GetXattr(p, name string) ([]byte, error) {
	if name == "" {
		return nil, fmt.Errorf("%w: empty xattr name", ErrInvalidPath)
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		return nil, err
	}
	if r.isEmptySubvolStub {
		return nil, fmt.Errorf("%w: xattr %s", ErrNotFound, name)
	}
	rootBytenr, ok := fs.liveSubvolRootLocked(r.subvolID)
	if !ok {
		return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, r.subvolID)
	}
	key := DiskKey{ObjectID: r.ino, Type: XattrItemKey, Offset: NameHash([]byte(name))}
	item, found, err := fs.Search(rootBytenr, key)
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, fmt.Errorf("%w: xattr %s", ErrNotFound, name)
	}
	dis, err := ParseDirItems(item.Data)
	if err != nil {
		return nil, err
	}
	for _, di := range dis {
		if di.Name == name {
			if di.Data == nil {
				return []byte{}, nil
			}
			return di.Data, nil
		}
	}
	return nil, fmt.Errorf("%w: xattr %s", ErrNotFound, name)
}

// SetXattr creates or updates extended attribute name on path p.
func (fs *FS) SetXattr(p, name string, value []byte) error {
	if name == "" {
		return fmt.Errorf("%w: empty xattr name", ErrInvalidPath)
	}
	if len(name) > 255 {
		return fmt.Errorf("%w: xattr name too long (%d bytes)", ErrInvalidPath, len(name))
	}
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.readOnly {
			return autoCommitDecision{}, ErrReadOnlyFS
		}
		t, err := fs.ensureActiveTxLocked()
		if err != nil {
			return autoCommitDecision{}, err
		}
		r, err := t.resolvePathTx(fs.defaultSubvol, p)
		if err != nil {
			return autoCommitDecision{}, err
		}
		if r.isEmptySubvolStub {
			return autoCommitDecision{}, fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
		}
		return fs.setXattrByInoLocked(r.subvolID, r.ino, name, value)
	})
}

// RemoveXattr deletes extended attribute name from path p (returns ErrNotFound if absent).
func (fs *FS) RemoveXattr(p, name string) error {
	if name == "" {
		return fmt.Errorf("%w: empty xattr name", ErrInvalidPath)
	}
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.readOnly {
			return autoCommitDecision{}, ErrReadOnlyFS
		}
		t, err := fs.ensureActiveTxLocked()
		if err != nil {
			return autoCommitDecision{}, err
		}
		r, err := t.resolvePathTx(fs.defaultSubvol, p)
		if err != nil {
			return autoCommitDecision{}, err
		}
		if r.isEmptySubvolStub {
			return autoCommitDecision{}, fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
		}
		return fs.removeXattrByInoLocked(r.subvolID, r.ino, name)
	})
}

// --- Inode Flags (NODATACOW / NODATASUM / NOCOMPRESS) ---

// SetInodeFlags atomically sets addFlags and clears clearFlags on the inode at path p.
func (fs *FS) SetInodeFlags(p string, addFlags, clearFlags uint64) error {
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.readOnly {
			return autoCommitDecision{}, ErrReadOnlyFS
		}
		if fs.zoned && (addFlags&InodeNoDataCow) != 0 {
			return autoCommitDecision{}, fmt.Errorf("%w: NOCOW (chattr +C / INODE_NODATACOW) is not allowed on zoned Btrfs filesystems", ErrUnsupported)
		}
		t, err := fs.ensureActiveTxLocked()
		if err != nil {
			return autoCommitDecision{}, err
		}
		r, err := t.resolvePathTx(fs.defaultSubvol, p)
		if err != nil {
			return autoCommitDecision{}, err
		}
		if r.isEmptySubvolStub {
			return autoCommitDecision{}, fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
		}
		fsTree, err := t.tree(r.subvolID)
		if err != nil {
			return autoCommitDecision{}, err
		}
		in, err := t.getInodeTx(fsTree, r.ino)
		if err != nil {
			return autoCommitDecision{}, err
		}
		in.Flags = (in.Flags &^ clearFlags) | addFlags
		if in.IsRegular() && (in.Flags&(InodeNoDataCow|InodeNoDataSum)) != 0 {
			if _, isInline, ierr := t.tryGetInlineExtentTx(fsTree, r.ino); ierr != nil {
				return autoCommitDecision{}, ierr
			} else if isInline {
				if err := t.promoteInlineToRegularTx(r.subvolID, fsTree, r.ino, &in); err != nil {
					return autoCommitDecision{}, err
				}
			}
		}
		now := TimespecFromTime(time.Now().UTC())
		in.CTime = now
		in.TransID = t.gen
		in.Sequence++
		if err := fsTree.Put(DiskKey{ObjectID: r.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
			return autoCommitDecision{}, err
		}
		fs.wbMu.Lock()
		if df, ok := fs.dirtyFiles[inodeKey{subvolID: r.subvolID, ino: r.ino}]; ok {
			df.baseInode.Flags = in.Flags
			df.ctime = now
			df.baseInode.CTime = now
			df.hasTimes = true
		}
		fs.wbMu.Unlock()
		fs.dirtyMetaOps++
		return fs.checkAutoCommitLocked(), nil
	})
}

// --- Dirty Log Tree (log_root) Recovery & Cleanup ---

// inspectLogRootLocked inspects sb.LogRoot without clearing or modifying it on disk.
// Until full Linux tree-log replay (extents, dir entries, new inodes, unlinks) is implemented,
// any non-zero log_root forces read-only mode so fsynced Linux updates are never discarded.
func (fs *FS) inspectLogRootLocked() error {
	if fs.sb.LogRoot == 0 {
		return nil
	}
	if _, err := fs.readNode(fs.sb.LogRoot); err != nil {
		return fmt.Errorf("corrupt/unreplayable log_root 0x%x: %w", fs.sb.LogRoot, err)
	}
	return fmt.Errorf("non-empty Linux tree log (log_root 0x%x) preserved; mounted read-only until full log replay", fs.sb.LogRoot)
}
