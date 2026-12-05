package btrfs

import (
	"fmt"
	"math"
	"strings"
	"time"
)

const (
	defaultFileMode uint32 = ModeReg | 0o644
	defaultDirMode  uint32 = ModeDir | 0o755
	maxDataExtent   uint64 = 1024 * 1024 // 1 MiB per allocated data extent
)

func (fs *FS) maxInlineSize() uint64 {
	m := uint64(fs.sb.SectorSize) - 1
	if m > 2048 {
		return 2048
	}
	return m
}

// runTx executes fn inside a serialized, atomic COW transaction on fs.
func (fs *FS) runTx(fn func(t *tx) error) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()

	t, err := fs.beginTx()
	if err != nil {
		return err
	}
	if err := fn(t); err != nil {
		if t.chunkTreeDirty {
			// Restore ChunkMap from committed CHUNK_TREE on aborted chunk allocation.
			fs.chunks = NewChunkMap(fs.sb.DevItem.DevID)
			_ = fs.chunks.LoadSysChunkArray(fs.sb.SysChunkArray[:fs.sb.SysChunkArraySize])
			_ = fs.loadChunkTree()
		}
		return err
	}
	if err := t.commit(); err != nil {
		if t.chunkTreeDirty {
			fs.chunks = NewChunkMap(fs.sb.DevItem.DevID)
			_ = fs.chunks.LoadSysChunkArray(fs.sb.SysChunkArray[:fs.sb.SysChunkArraySize])
			_ = fs.loadChunkTree()
		}
		return err
	}
	return nil
}

// CreateFile creates a new empty regular file at p (returns ErrExist if p already exists).
func (fs *FS) CreateFile(p string, mode uint32) error {
	return fs.CreateFileInSubvol(fs.defaultSubvol, p, mode)
}

func (fs *FS) CreateFileInSubvol(subvolID uint64, p string, mode uint32) error {
	if mode == 0 {
		mode = defaultFileMode
	} else {
		mode = ModeReg | (mode & 0o7777)
	}
	return fs.runTx(func(t *tx) error {
		parent, name, err := t.resolveParent(subvolID, p)
		if err != nil {
			return err
		}
		fsTree, err := t.tree(parent.subvolID)
		if err != nil {
			return err
		}
		if _, found, err := t.lookupInDirTx(fsTree, parent.ino, name); err != nil {
			return err
		} else if found {
			return fmt.Errorf("%w: %s", ErrExist, p)
		}
		now := TimespecFromTime(time.Now().UTC())
		_, err = t.createInodeInDir(fsTree, parent.ino, name, mode, FTRegFile, now)
		return err
	})
}

// WriteFile creates or truncates file p and writes data atomically in one transaction.
func (fs *FS) WriteFile(p string, data []byte, mode uint32) error {
	return fs.WriteFileInSubvol(fs.defaultSubvol, p, data, mode)
}

func (fs *FS) WriteFileInSubvol(subvolID uint64, p string, data []byte, mode uint32) error {
	if mode == 0 {
		mode = defaultFileMode
	} else {
		mode = ModeReg | (mode & 0o7777)
	}
	return fs.runTx(func(t *tx) error {
		parent, name, err := t.resolveParent(subvolID, p)
		if err != nil {
			return err
		}
		fsTree, err := t.tree(parent.subvolID)
		if err != nil {
			return err
		}
		now := TimespecFromTime(time.Now().UTC())
		var ino uint64
		di, found, err := t.lookupInDirTx(fsTree, parent.ino, name)
		if err != nil {
			return err
		}
		if found {
			if di.Location.Type == RootItemKey || di.Type == FTDir {
				return fmt.Errorf("%w: %s", ErrIsDir, p)
			}
			ino = di.Location.ObjectID
			if err := t.truncateInodeTx(parent.subvolID, fsTree, ino, 0, now); err != nil {
				return err
			}
		} else {
			ino, err = t.createInodeInDir(fsTree, parent.ino, name, mode, FTRegFile, now)
			if err != nil {
				return err
			}
		}
		if len(data) > 0 {
			return t.writeInodeDataTx(parent.subvolID, fsTree, ino, data, 0, now)
		}
		return nil
	})
}

// WriteAt writes data to existing file p at byte offset off (extending the file if needed).
func (fs *FS) WriteAt(p string, data []byte, off int64) (int, error) {
	return fs.WriteAtInSubvol(fs.defaultSubvol, p, data, off)
}

func (fs *FS) WriteAtInSubvol(subvolID uint64, p string, data []byte, off int64) (int, error) {
	if off < 0 {
		return 0, fmt.Errorf("btrfs: negative write offset %d", off)
	}
	if len(data) == 0 {
		return 0, nil
	}
	err := fs.runTx(func(t *tx) error {
		r, err := t.resolvePathTx(subvolID, p)
		if err != nil {
			return err
		}
		if r.item.IsDir() {
			return fmt.Errorf("%w: %s", ErrIsDir, p)
		}
		fsTree, err := t.tree(r.subvolID)
		if err != nil {
			return err
		}
		now := TimespecFromTime(time.Now().UTC())
		return t.writeInodeDataTx(r.subvolID, fsTree, r.ino, data, uint64(off), now)
	})
	if err != nil {
		return 0, err
	}
	return len(data), nil
}

// Truncate resizes regular file p to size bytes (shrinking frees tail extents; growing zero-extends).
func (fs *FS) Truncate(p string, size uint64) error {
	return fs.TruncateInSubvol(fs.defaultSubvol, p, size)
}

func (fs *FS) TruncateInSubvol(subvolID uint64, p string, size uint64) error {
	return fs.runTx(func(t *tx) error {
		r, err := t.resolvePathTx(subvolID, p)
		if err != nil {
			return err
		}
		if r.item.IsDir() {
			return fmt.Errorf("%w: %s", ErrIsDir, p)
		}
		fsTree, err := t.tree(r.subvolID)
		if err != nil {
			return err
		}
		now := TimespecFromTime(time.Now().UTC())
		return t.truncateInodeTx(r.subvolID, fsTree, r.ino, size, now)
	})
}

// Mkdir creates a new directory at p.
func (fs *FS) Mkdir(p string, mode uint32) error {
	return fs.MkdirInSubvol(fs.defaultSubvol, p, mode)
}

func (fs *FS) MkdirInSubvol(subvolID uint64, p string, mode uint32) error {
	if mode == 0 {
		mode = defaultDirMode
	} else {
		mode = ModeDir | (mode & 0o7777)
	}
	return fs.runTx(func(t *tx) error {
		parent, name, err := t.resolveParent(subvolID, p)
		if err != nil {
			return err
		}
		fsTree, err := t.tree(parent.subvolID)
		if err != nil {
			return err
		}
		if _, found, err := t.lookupInDirTx(fsTree, parent.ino, name); err != nil {
			return err
		} else if found {
			return fmt.Errorf("%w: %s", ErrExist, p)
		}
		now := TimespecFromTime(time.Now().UTC())
		_, err = t.createInodeInDir(fsTree, parent.ino, name, mode, FTDir, now)
		return err
	})
}

// Symlink creates a symbolic link at linkPath pointing to target.
func (fs *FS) Symlink(target, linkPath string) error {
	return fs.SymlinkInSubvol(fs.defaultSubvol, target, linkPath)
}

func (fs *FS) SymlinkInSubvol(subvolID uint64, target, linkPath string) error {
	if uint64(len(target)) >= uint64(fs.sb.SectorSize) {
		return fmt.Errorf("btrfs: symlink target too long (%d bytes)", len(target))
	}
	return fs.runTx(func(t *tx) error {
		parent, name, err := t.resolveParent(subvolID, linkPath)
		if err != nil {
			return err
		}
		fsTree, err := t.tree(parent.subvolID)
		if err != nil {
			return err
		}
		if _, found, err := t.lookupInDirTx(fsTree, parent.ino, name); err != nil {
			return err
		} else if found {
			return fmt.Errorf("%w: %s", ErrExist, linkPath)
		}
		now := TimespecFromTime(time.Now().UTC())
		ino, err := t.createInodeInDir(fsTree, parent.ino, name, ModeSymlink|0o777, FTSymlink, now)
		if err != nil {
			return err
		}
		targetBytes := []byte(target)
		fe := FileExtent{
			FileOffset:  0,
			Generation:  t.gen,
			RamBytes:    uint64(len(targetBytes)),
			Compression: CompressNone,
			Type:        FileExtentInline,
			InlineData:  targetBytes,
		}
		if err := fsTree.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}, MarshalFileExtent(fe)); err != nil {
			return err
		}
		in, err := t.getInodeTx(fsTree, ino)
		if err != nil {
			return err
		}
		in.Size = uint64(len(targetBytes))
		in.NBytes = uint64(len(targetBytes))
		return fsTree.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in))
	})
}

// Remove deletes a file, symlink, or empty directory at p.
func (fs *FS) Remove(p string) error {
	return fs.RemoveInSubvol(fs.defaultSubvol, p)
}

func (fs *FS) RemoveInSubvol(subvolID uint64, p string) error {
	return fs.runTx(func(t *tx) error {
		parent, name, err := t.resolveParent(subvolID, p)
		if err != nil {
			return err
		}
		fsTree, err := t.tree(parent.subvolID)
		if err != nil {
			return err
		}
		now := TimespecFromTime(time.Now().UTC())
		return t.unlinkInDirTx(parent.subvolID, fsTree, parent.ino, name, now)
	})
}

// Rename moves oldPath to newPath (same directory or cross-directory within the same subvolume),
// atomically replacing an existing target file or empty target directory.
func (fs *FS) Rename(oldPath, newPath string) error {
	return fs.RenameInSubvol(fs.defaultSubvol, oldPath, newPath)
}

func (fs *FS) RenameInSubvol(subvolID uint64, oldPath, newPath string) error {
	return fs.runTx(func(t *tx) error {
		oldParent, oldName, err := t.resolveParent(subvolID, oldPath)
		if err != nil {
			return err
		}
		newParent, newName, err := t.resolveParent(subvolID, newPath)
		if err != nil {
			return err
		}
		if oldParent.subvolID != newParent.subvolID {
			return fmt.Errorf("%w: cross-subvolume rename", ErrUnsupported)
		}
		if oldParent.ino == newParent.ino && oldName == newName {
			return nil
		}

		subvol := oldParent.subvolID
		fsTree, err := t.tree(subvol)
		if err != nil {
			return err
		}

		srcDI, found, err := t.lookupInDirTx(fsTree, oldParent.ino, oldName)
		if err != nil {
			return err
		}
		if !found {
			return fmt.Errorf("%w: %s", ErrNotFound, oldPath)
		}
		if srcDI.Location.Type == RootItemKey {
			return fmt.Errorf("%w: renaming subvolumes", ErrUnsupported)
		}
		srcIno := srcDI.Location.ObjectID
		srcInode, err := t.getInodeTx(fsTree, srcIno)
		if err != nil {
			return err
		}

		// Prevent moving a directory into its own subtree.
		if srcInode.IsDir() {
			cur := newParent.ino
			rootDirID := t.fs.subvols[subvol].RootDirID
			for depth := 0; depth < 256; depth++ {
				if cur == srcIno {
					return fmt.Errorf("%w: cannot move directory %q into its own descendant %q", ErrInvalidPath, oldPath, newPath)
				}
				if cur == rootDirID {
					break
				}
				pIno, ok := t.parentOfDirTx(fsTree, cur)
				if !ok || pIno == cur {
					break
				}
				cur = pIno
			}
		}

		now := TimespecFromTime(time.Now().UTC())

		// Handle existing destination entry (atomic overwrite).
		if dstDI, dstFound, err := t.lookupInDirTx(fsTree, newParent.ino, newName); err != nil {
			return err
		} else if dstFound {
			if dstDI.Location.Type == RootItemKey {
				return fmt.Errorf("%w: overwriting subvolume", ErrUnsupported)
			}
			dstIno := dstDI.Location.ObjectID
			if dstIno == srcIno {
				// Hardlinks to same inode: POSIX rename is a no-op.
				return nil
			}
			dstInode, err := t.getInodeTx(fsTree, dstIno)
			if err != nil {
				return err
			}
			if srcInode.IsDir() && !dstInode.IsDir() {
				return fmt.Errorf("%w: %s", ErrNotDir, newPath)
			}
			if !srcInode.IsDir() && dstInode.IsDir() {
				return fmt.Errorf("%w: %s", ErrIsDir, newPath)
			}
			if err := t.unlinkInDirTx(subvol, fsTree, newParent.ino, newName, now); err != nil {
				return err
			}
		}

		// Detach old entry from oldParent (without decrementing srcInode.NLink).
		if _, _, err := t.detachDirEntryTx(fsTree, oldParent.ino, oldName, now); err != nil {
			return err
		}
		// Attach to newParent.
		if err := t.attachDirEntryTx(fsTree, newParent.ino, newName, srcIno, srcDI.Type, now); err != nil {
			return err
		}
		// Update srcInode ctime & transid.
		srcInode, err = t.getInodeTx(fsTree, srcIno)
		if err != nil {
			return err
		}
		srcInode.CTime = now
		srcInode.TransID = t.gen
		srcInode.Sequence++
		return fsTree.Put(DiskKey{ObjectID: srcIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(srcInode))
	})
}

// SetTimes updates atime, mtime, and ctime on path p (zero time.Time leaves that timestamp unchanged).
func (fs *FS) SetTimes(p string, atime, mtime, ctime time.Time) error {
	return fs.SetTimesInSubvol(fs.defaultSubvol, p, atime, mtime, ctime)
}

func (fs *FS) SetTimesInSubvol(subvolID uint64, p string, atime, mtime, ctime time.Time) error {
	return fs.runTx(func(t *tx) error {
		r, err := t.resolvePathTx(subvolID, p)
		if err != nil {
			return err
		}
		if r.isEmptySubvolStub {
			return fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
		}
		fsTree, err := t.tree(r.subvolID)
		if err != nil {
			return err
		}
		in := r.item
		if !atime.IsZero() {
			in.ATime = TimespecFromTime(atime.UTC())
		}
		if !mtime.IsZero() {
			in.MTime = TimespecFromTime(mtime.UTC())
		}
		if !ctime.IsZero() {
			in.CTime = TimespecFromTime(ctime.UTC())
		} else {
			in.CTime = TimespecFromTime(time.Now().UTC())
		}
		in.TransID = t.gen
		in.Sequence++
		return fsTree.Put(DiskKey{ObjectID: r.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in))
	})
}

// Chmod updates POSIX permission bits (0o7777) while preserving file type bits.
func (fs *FS) Chmod(p string, perm uint32) error {
	return fs.ChmodInSubvol(fs.defaultSubvol, p, perm)
}

func (fs *FS) ChmodInSubvol(subvolID uint64, p string, perm uint32) error {
	return fs.runTx(func(t *tx) error {
		r, err := t.resolvePathTx(subvolID, p)
		if err != nil {
			return err
		}
		if r.isEmptySubvolStub {
			return fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
		}
		fsTree, err := t.tree(r.subvolID)
		if err != nil {
			return err
		}
		in := r.item
		in.Mode = (in.Mode & ModeTypeMask) | (perm & 0o7777)
		in.CTime = TimespecFromTime(time.Now().UTC())
		in.TransID = t.gen
		in.Sequence++
		return fsTree.Put(DiskKey{ObjectID: r.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in))
	})
}

// --- Internal tx helpers ---

func (t *tx) resolveParent(startSubvol uint64, p string) (resolvedInode, string, error) {
	parts, err := splitPath(p)
	if err != nil {
		return resolvedInode{}, "", err
	}
	if len(parts) == 0 {
		return resolvedInode{}, "", fmt.Errorf("%w: cannot target root directory %q", ErrInvalidPath, p)
	}
	name := parts[len(parts)-1]
	parentPath := "/"
	if len(parts) > 1 {
		parentPath = "/" + strings.Join(parts[:len(parts)-1], "/")
	}
	parent, err := t.resolvePathTx(startSubvol, parentPath)
	if err != nil {
		return resolvedInode{}, "", err
	}
	if !parent.item.IsDir() {
		return resolvedInode{}, "", fmt.Errorf("%w: %s", ErrNotDir, parentPath)
	}
	if parent.isEmptySubvolStub {
		return resolvedInode{}, "", fmt.Errorf("%w: empty subvolume placeholder", ErrReadOnlyFS)
	}
	return parent, name, nil
}

func (t *tx) resolvePathTx(startSubvol uint64, p string) (resolvedInode, error) {
	parts, err := splitPath(p)
	if err != nil {
		return resolvedInode{}, err
	}
	curSubvol := startSubvol
	ri, ok := t.fs.subvols[curSubvol]
	if !ok {
		return resolvedInode{}, fmt.Errorf("%w: subvolume %d", ErrNotFound, curSubvol)
	}
	curIno := ri.RootDirID
	curName := "/"
	curStub := false

	for _, comp := range parts {
		if curStub {
			return resolvedInode{}, fmt.Errorf("%w: %s", ErrNotFound, p)
		}
		fsTree, err := t.readOnlyOrActiveTree(curSubvol)
		if err != nil {
			return resolvedInode{}, err
		}
		in, err := t.getInodeFromRoot(fsTree, curIno)
		if err != nil {
			return resolvedInode{}, err
		}
		if !in.IsDir() {
			return resolvedInode{}, fmt.Errorf("%w: %s", ErrNotDir, comp)
		}
		di, found, err := t.lookupInDirFromRoot(fsTree, curIno, comp)
		if err != nil {
			return resolvedInode{}, err
		}
		if !found {
			return resolvedInode{}, fmt.Errorf("%w: %s", ErrNotFound, p)
		}
		if di.Location.Type == RootItemKey {
			linkID, linked := t.fs.subvolLinks[subvolLinkKey{
				parentSubvol: curSubvol,
				dirID:        curIno,
				name:         comp,
			}]
			if linked && linkID == di.Location.ObjectID {
				childSV, ok := t.fs.subvols[di.Location.ObjectID]
				if !ok {
					return resolvedInode{}, fmt.Errorf("%w: subvolume %d", ErrNotFound, di.Location.ObjectID)
				}
				curSubvol = di.Location.ObjectID
				curIno = childSV.RootDirID
				curStub = false
			} else {
				curIno = emptySubvolDirObjectID
				curStub = true
			}
		} else if di.Location.ObjectID == emptySubvolDirObjectID {
			curIno = emptySubvolDirObjectID
			curStub = true
		} else {
			curIno = di.Location.ObjectID
			curStub = false
		}
		curName = comp
	}

	if curStub {
		return resolvedInode{
			subvolID:          curSubvol,
			ino:               emptySubvolDirObjectID,
			name:              curName,
			item:              InodeItem{Mode: ModeDir | 0o555, NLink: 2},
			isEmptySubvolStub: true,
		}, nil
	}
	fsTree, err := t.readOnlyOrActiveTree(curSubvol)
	if err != nil {
		return resolvedInode{}, err
	}
	in, err := t.getInodeFromRoot(fsTree, curIno)
	if err != nil {
		return resolvedInode{}, err
	}
	return resolvedInode{
		subvolID: curSubvol,
		ino:      curIno,
		name:     curName,
		item:     in,
	}, nil
}

// readOnlyOrActiveTree returns the active cowTree if already opened, or a lightweight read wrapper for traversal.
func (t *tx) readOnlyOrActiveTree(subvolID uint64) (*cowTree, error) {
	if ct, ok := t.trees[subvolID]; ok {
		return ct, nil
	}
	ri, ok := t.fs.subvols[subvolID]
	if !ok {
		return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	return &cowTree{tx: t, owner: subvolID, root: ri.Bytenr, level: ri.Level, bytesUsed: ri.BytesUsed}, nil
}

func (t *tx) getInodeFromRoot(ct *cowTree, ino uint64) (InodeItem, error) {
	item, found, err := ct.Get(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0})
	if err != nil {
		return InodeItem{}, err
	}
	if !found {
		return InodeItem{}, fmt.Errorf("%w: inode %d", ErrNotFound, ino)
	}
	return ParseInodeItem(item.Data)
}

func (t *tx) getInodeTx(ct *cowTree, ino uint64) (InodeItem, error) {
	return t.getInodeFromRoot(ct, ino)
}

func (t *tx) lookupInDirFromRoot(ct *cowTree, dirIno uint64, name string) (DirItem, bool, error) {
	key := DiskKey{ObjectID: dirIno, Type: DirItemKey, Offset: NameHash([]byte(name))}
	item, found, err := ct.Get(key)
	if err != nil || !found {
		return DirItem{}, false, err
	}
	dis, err := ParseDirItems(item.Data)
	if err != nil {
		return DirItem{}, false, err
	}
	for _, di := range dis {
		if di.Name == name {
			return di, true, nil
		}
	}
	return DirItem{}, false, nil
}

func (t *tx) lookupInDirTx(ct *cowTree, dirIno uint64, name string) (DirItem, bool, error) {
	return t.lookupInDirFromRoot(ct, dirIno, name)
}

func (t *tx) parentOfDirTx(ct *cowTree, dirIno uint64) (uint64, bool) {
	minKey := DiskKey{ObjectID: dirIno, Type: InodeRefKey, Offset: 0}
	maxKey := DiskKey{ObjectID: dirIno, Type: InodeRefKey, Offset: math.MaxUint64}
	var parent uint64
	var ok bool
	_ = ct.ScanRange(minKey, maxKey, func(item LeafItem) error {
		parent = item.Key.Offset
		ok = true
		return errStopScan
	})
	return parent, ok
}

func (t *tx) allocInodeNumberTx(ct *cowTree) (uint64, error) {
	prev, ok, err := ct.SearchLower(DiskKey{ObjectID: LastFreeObjectID, Type: math.MaxUint8, Offset: math.MaxUint64})
	if err != nil {
		return 0, err
	}
	if !ok || prev.Key.ObjectID < FirstFreeObjectID {
		return FirstFreeObjectID, nil
	}
	next := prev.Key.ObjectID + 1
	if next > LastFreeObjectID {
		return 0, fmt.Errorf("%w: inode space exhausted", ErrNoSpace)
	}
	return next, nil
}

func (t *tx) nextDirIndexTx(ct *cowTree, dirIno uint64) (uint64, error) {
	prev, ok, err := ct.SearchLower(DiskKey{ObjectID: dirIno, Type: DirIndexKey, Offset: math.MaxUint64})
	if err != nil {
		return 0, err
	}
	if ok && prev.Key.ObjectID == dirIno && prev.Key.Type == DirIndexKey && prev.Key.Offset >= 2 {
		return prev.Key.Offset + 1, nil
	}
	return 2, nil
}

func (t *tx) createInodeInDir(ct *cowTree, parentIno uint64, name string, mode uint32, ftype uint8, now Timespec) (uint64, error) {
	ino, err := t.allocInodeNumberTx(ct)
	if err != nil {
		return 0, err
	}
	// In Btrfs, both regular files and directories start with nlink = 1.
	newInode := InodeItem{
		Generation: t.gen,
		TransID:    t.gen,
		Size:       0,
		NBytes:     0,
		NLink:      1,
		Mode:       mode,
		Sequence:   1,
		ATime:      now,
		CTime:      now,
		MTime:      now,
		OTime:      now,
	}
	if err := ct.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(newInode)); err != nil {
		return 0, err
	}
	if err := t.attachDirEntryTx(ct, parentIno, name, ino, ftype, now); err != nil {
		return 0, err
	}
	return ino, nil
}

func (t *tx) attachDirEntryTx(ct *cowTree, parentIno uint64, name string, childIno uint64, ftype uint8, now Timespec) error {
	dirIdx, err := t.nextDirIndexTx(ct, parentIno)
	if err != nil {
		return err
	}
	di := DirItem{
		Location: DiskKey{ObjectID: childIno, Type: InodeItemKey, Offset: 0},
		TransID:  t.gen,
		Type:     ftype,
		Name:     name,
	}

	// 1. DIR_ITEM (handling potential CRC32C hash collisions)
	diKey := DiskKey{ObjectID: parentIno, Type: DirItemKey, Offset: NameHash([]byte(name))}
	var existingDIs []DirItem
	if item, found, err := ct.Get(diKey); err != nil {
		return err
	} else if found {
		existingDIs, err = ParseDirItems(item.Data)
		if err != nil {
			return err
		}
		for _, e := range existingDIs {
			if e.Name == name {
				return fmt.Errorf("%w: %s", ErrExist, name)
			}
		}
	}
	existingDIs = append(existingDIs, di)
	if err := ct.Put(diKey, MarshalDirItems(existingDIs)); err != nil {
		return err
	}

	// 2. DIR_INDEX
	idxKey := DiskKey{ObjectID: parentIno, Type: DirIndexKey, Offset: dirIdx}
	if err := ct.Put(idxKey, MarshalDirItems([]DirItem{di})); err != nil {
		return err
	}

	// 3. INODE_REF
	refKey := DiskKey{ObjectID: childIno, Type: InodeRefKey, Offset: parentIno}
	var refs []InodeRef
	if item, found, err := ct.Get(refKey); err != nil {
		return err
	} else if found {
		refs, err = ParseInodeRefs(item.Data)
		if err != nil {
			return err
		}
	}
	refs = append(refs, InodeRef{Index: dirIdx, Name: name})
	if err := ct.Put(refKey, MarshalInodeRefs(refs)); err != nil {
		return err
	}

	// 4. Update parent directory inode size += 2*len(name) and timestamps
	parentInode, err := t.getInodeTx(ct, parentIno)
	if err != nil {
		return err
	}
	parentInode.Size += uint64(2 * len(name))
	parentInode.TransID = t.gen
	parentInode.Sequence++
	parentInode.MTime = now
	parentInode.CTime = now
	return ct.Put(DiskKey{ObjectID: parentIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(parentInode))
}

func (t *tx) detachDirEntryTx(ct *cowTree, parentIno uint64, name string, now Timespec) (uint64, uint8, error) {
	diKey := DiskKey{ObjectID: parentIno, Type: DirItemKey, Offset: NameHash([]byte(name))}
	item, found, err := ct.Get(diKey)
	if err != nil {
		return 0, 0, err
	}
	if !found {
		return 0, 0, fmt.Errorf("%w: %s", ErrNotFound, name)
	}
	dis, err := ParseDirItems(item.Data)
	if err != nil {
		return 0, 0, err
	}
	var target DirItem
	var remaining []DirItem
	matched := false
	for _, di := range dis {
		if di.Name == name && !matched {
			target = di
			matched = true
		} else {
			remaining = append(remaining, di)
		}
	}
	if !matched {
		return 0, 0, fmt.Errorf("%w: %s", ErrNotFound, name)
	}
	if target.Location.Type == RootItemKey {
		return 0, 0, fmt.Errorf("%w: removing subvolume entry", ErrUnsupported)
	}
	childIno := target.Location.ObjectID

	// 1. Update or delete DIR_ITEM
	if len(remaining) == 0 {
		if _, err := ct.Delete(diKey); err != nil {
			return 0, 0, err
		}
	} else {
		if err := ct.Put(diKey, MarshalDirItems(remaining)); err != nil {
			return 0, 0, err
		}
	}

	// 2. Remove from INODE_REF and capture dirIndex
	var dirIdx uint64
	foundIdx := false
	refKey := DiskKey{ObjectID: childIno, Type: InodeRefKey, Offset: parentIno}
	if refItem, ok, err := ct.Get(refKey); err != nil {
		return 0, 0, err
	} else if ok {
		refs, err := ParseInodeRefs(refItem.Data)
		if err != nil {
			return 0, 0, err
		}
		var remRefs []InodeRef
		for _, r := range refs {
			if r.Name == name && !foundIdx {
				dirIdx = r.Index
				foundIdx = true
			} else {
				remRefs = append(remRefs, r)
			}
		}
		if foundIdx {
			if len(remRefs) == 0 {
				if _, err := ct.Delete(refKey); err != nil {
					return 0, 0, err
				}
			} else {
				if err := ct.Put(refKey, MarshalInodeRefs(remRefs)); err != nil {
					return 0, 0, err
				}
			}
		}
	}

	// Fallback: locate DIR_INDEX by scanning parent if INODE_REF didn't have it (e.g. INODE_EXTREF).
	if !foundIdx {
		minKey := DiskKey{ObjectID: parentIno, Type: DirIndexKey, Offset: 0}
		maxKey := DiskKey{ObjectID: parentIno, Type: DirIndexKey, Offset: math.MaxUint64}
		if err := ct.ScanRange(minKey, maxKey, func(it LeafItem) error {
			list, err := ParseDirItems(it.Data)
			if err != nil {
				return err
			}
			for _, d := range list {
				if d.Name == name {
					dirIdx = it.Key.Offset
					foundIdx = true
					return errStopScan
				}
			}
			return nil
		}); err != nil {
			return 0, 0, err
		}
	}

	// 3. Delete DIR_INDEX
	if foundIdx {
		if _, err := ct.Delete(DiskKey{ObjectID: parentIno, Type: DirIndexKey, Offset: dirIdx}); err != nil {
			return 0, 0, err
		}
	}

	// 4. Update parent directory inode size -= 2*len(name) and timestamps
	parentInode, err := t.getInodeTx(ct, parentIno)
	if err != nil {
		return 0, 0, err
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
	if err := ct.Put(DiskKey{ObjectID: parentIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(parentInode)); err != nil {
		return 0, 0, err
	}
	return childIno, target.Type, nil
}

func (t *tx) unlinkInDirTx(subvolID uint64, ct *cowTree, parentIno uint64, name string, now Timespec) error {
	// Pre-check directory emptiness before mutating parent.
	di, found, err := t.lookupInDirTx(ct, parentIno, name)
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("%w: %s", ErrNotFound, name)
	}
	if di.Location.Type == RootItemKey {
		return fmt.Errorf("%w: cannot remove subvolume via Remove", ErrUnsupported)
	}
	childIno := di.Location.ObjectID
	childInode, err := t.getInodeTx(ct, childIno)
	if err != nil {
		return err
	}
	if childInode.IsDir() {
		// Check if directory has any DIR_INDEX entries.
		hasChild := false
		minKey := DiskKey{ObjectID: childIno, Type: DirIndexKey, Offset: 0}
		maxKey := DiskKey{ObjectID: childIno, Type: DirIndexKey, Offset: math.MaxUint64}
		if err := ct.ScanRange(minKey, maxKey, func(_ LeafItem) error {
			hasChild = true
			return errStopScan
		}); err != nil {
			return err
		}
		if hasChild {
			return fmt.Errorf("%w: %s", ErrNotEmpty, name)
		}
	}

	if _, _, err := t.detachDirEntryTx(ct, parentIno, name, now); err != nil {
		return err
	}

	if childInode.NLink > 1 {
		childInode.NLink--
		childInode.CTime = now
		childInode.TransID = t.gen
		childInode.Sequence++
		return ct.Put(DiskKey{ObjectID: childIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(childInode))
	}

	// NLink reached 0: free all file extents and delete all items belonging to childIno.
	var toDelete []DiskKey
	minKey := DiskKey{ObjectID: childIno, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: childIno, Type: math.MaxUint8, Offset: math.MaxUint64}
	if err := ct.ScanRange(minKey, maxKey, func(item LeafItem) error {
		toDelete = append(toDelete, item.Key)
		if item.Key.Type == ExtentDataKey {
			fe, err := ParseFileExtent(item.Key.Offset, item.Data)
			if err != nil {
				return err
			}
			if (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0 {
				t.queueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolID, childIno, fe.FileOffset-fe.Offset)
			}
		}
		return nil
	}); err != nil {
		return err
	}
	for _, k := range toDelete {
		if _, err := ct.Delete(k); err != nil {
			return err
		}
	}
	return nil
}

// readInodeRangeTx reads [off, off+length) from ino's live in-transaction extents (zero-filling holes/EOF).
func (t *tx) readInodeRangeTx(ct *cowTree, ino uint64, inode InodeItem, off, length uint64) ([]byte, error) {
	out := make([]byte, length)
	if length == 0 || off >= inode.Size {
		return out, nil
	}
	endOff := min(off+length, inode.Size)
	sectorSize := uint64(t.fs.sb.SectorSize)
	verifyCsum := (inode.Flags & InodeNoDataSum) == 0

	var extents []FileExtent
	if prev, ok, err := ct.SearchLower(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: off}); err != nil {
		return nil, err
	} else if ok && prev.Key.ObjectID == ino && prev.Key.Type == ExtentDataKey {
		fe, err := ParseFileExtent(prev.Key.Offset, prev.Data)
		if err != nil {
			return nil, err
		}
		if fe.FileOffset+fe.NumBytes > off {
			extents = append(extents, fe)
		}
	}
	scanStart := off + 1
	if len(extents) == 0 {
		scanStart = off
	}
	if endOff > scanStart {
		minKey := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: scanStart}
		maxKey := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: endOff - 1}
		if err := ct.ScanRange(minKey, maxKey, func(item LeafItem) error {
			fe, err := ParseFileExtent(item.Key.Offset, item.Data)
			if err != nil {
				return err
			}
			extents = append(extents, fe)
			return nil
		}); err != nil {
			return nil, err
		}
	}

	readExtentBuf := func(logical uint64, buf []byte) error {
		// Check pendingDataIO first in case this extent was written earlier in the same tx.
		for _, dw := range t.pendingDataIO {
			if logical >= dw.logical && logical+uint64(len(buf)) <= dw.logical+uint64(len(dw.data)) {
				rel := logical - dw.logical
				copy(buf, dw.data[rel:rel+uint64(len(buf))])
				return nil
			}
		}
		return t.fs.readExtentVerified(logical, buf, verifyCsum)
	}

	for _, fe := range extents {
		extStart := fe.FileOffset
		extEnd := fe.FileOffset + fe.NumBytes
		if extEnd <= off || extStart >= endOff {
			continue
		}
		ovStart := max(extStart, off)
		ovEnd := min(extEnd, endOff)
		dstSlice := out[ovStart-off : ovEnd-off]
		inExtOff := ovStart - extStart
		inExtLen := ovEnd - ovStart

		switch fe.Type {
		case FileExtentPrealloc:
			continue
		case FileExtentInline:
			plain := fe.InlineData
			if fe.Compression != CompressNone {
				var err error
				plain, err = DecompressExtent(fe.Compression, fe.InlineData, int(fe.RamBytes), int(sectorSize))
				if err != nil {
					return nil, err
				}
			}
			if int(inExtOff) < len(plain) {
				copy(dstSlice, plain[inExtOff:])
			}
		case FileExtentReg:
			if fe.DiskBytenr == 0 {
				continue
			}
			if fe.Compression != CompressNone {
				compBuf := make([]byte, fe.DiskNumBytes)
				if err := readExtentBuf(fe.DiskBytenr, compBuf); err != nil {
					return nil, err
				}
				plain, err := DecompressExtent(fe.Compression, compBuf, int(fe.RamBytes), int(sectorSize))
				if err != nil {
					return nil, err
				}
				sStart := fe.Offset + inExtOff
				sEnd := min(sStart+inExtLen, uint64(len(plain)))
				if int(sStart) < len(plain) {
					copy(dstSlice, plain[sStart:sEnd])
				}
			} else {
				logicalStart := fe.DiskBytenr + fe.Offset + inExtOff
				logicalEnd := logicalStart + inExtLen
				aStart := (logicalStart / sectorSize) * sectorSize
				aEnd := alignUp(logicalEnd, sectorSize)
				buf := make([]byte, aEnd-aStart)
				if err := readExtentBuf(aStart, buf); err != nil {
					return nil, err
				}
				lead := logicalStart - aStart
				copy(dstSlice, buf[lead:lead+inExtLen])
			}
		}
	}
	return out, nil
}

func (t *tx) listInodeExtentsTx(ct *cowTree, ino uint64) ([]FileExtent, error) {
	var list []FileExtent
	minKey := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}
	maxKey := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: math.MaxUint64}
	err := ct.ScanRange(minKey, maxKey, func(item LeafItem) error {
		fe, err := ParseFileExtent(item.Key.Offset, item.Data)
		if err != nil {
			return err
		}
		list = append(list, fe)
		return nil
	})
	return list, err
}

func (t *tx) promoteInlineToRegularTx(subvolID uint64, ct *cowTree, ino uint64, inode InodeItem) error {
	item, found, err := ct.Get(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0})
	if err != nil || !found {
		return err
	}
	fe, err := ParseFileExtent(0, item.Data)
	if err != nil || fe.Type != FileExtentInline {
		return err
	}
	sectorSize := uint64(t.fs.sb.SectorSize)
	plain := fe.InlineData
	if fe.Compression != CompressNone {
		plain, err = DecompressExtent(fe.Compression, fe.InlineData, int(fe.RamBytes), int(sectorSize))
		if err != nil {
			return err
		}
	}
	block := make([]byte, sectorSize)
	copy(block, plain)
	withCsum := (inode.Flags & InodeNoDataSum) == 0
	addr, err := t.allocDataExtent(block, subvolID, ino, 0, withCsum)
	if err != nil {
		return err
	}
	regFE := FileExtent{
		FileOffset:   0,
		Generation:   t.gen,
		RamBytes:     sectorSize,
		Compression:  CompressNone,
		Type:         FileExtentReg,
		DiskBytenr:   addr,
		DiskNumBytes: sectorSize,
		Offset:       0,
		NumBytes:     sectorSize,
	}
	return ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}, MarshalFileExtent(regFE))
}

func (t *tx) writeInodeDataTx(subvolID uint64, ct *cowTree, ino uint64, data []byte, off uint64, now Timespec) error {
	inode, err := t.getInodeTx(ct, ino)
	if err != nil {
		return err
	}
	newSize := max(inode.Size, off+uint64(len(data)))
	maxInline := t.fs.maxInlineSize()
	sectorSize := uint64(t.fs.sb.SectorSize)

	// Check if eligible for fast inline extent path.
	exts, err := t.listInodeExtentsTx(ct, ino)
	if err != nil {
		return err
	}
	canInline := newSize <= maxInline && (len(exts) == 0 || (len(exts) == 1 && exts[0].Type == FileExtentInline && exts[0].FileOffset == 0))
	if canInline {
		buf := make([]byte, newSize)
		if len(exts) == 1 {
			plain := exts[0].InlineData
			if exts[0].Compression != CompressNone {
				plain, err = DecompressExtent(exts[0].Compression, exts[0].InlineData, int(exts[0].RamBytes), int(sectorSize))
				if err != nil {
					return err
				}
			}
			copy(buf, plain)
		}
		copy(buf[off:], data)
		inlineFE := FileExtent{
			FileOffset:  0,
			Generation:  t.gen,
			RamBytes:    newSize,
			Compression: CompressNone,
			Type:        FileExtentInline,
			InlineData:  buf,
		}
		if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}, MarshalFileExtent(inlineFE)); err != nil {
			return err
		}
		inode.Size = newSize
		inode.NBytes = newSize
		inode.TransID = t.gen
		inode.Sequence++
		inode.MTime = now
		inode.CTime = now
		return ct.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(inode))
	}

	// Regular extent COW path: promote any existing inline extent first.
	if len(exts) == 1 && exts[0].Type == FileExtentInline {
		if err := t.promoteInlineToRegularTx(subvolID, ct, ino, inode); err != nil {
			return err
		}
		exts, err = t.listInodeExtentsTx(ct, ino)
		if err != nil {
			return err
		}
	}

	winStart := (off / sectorSize) * sectorSize
	winEnd := alignUp(off+uint64(len(data)), sectorSize)
	winLen := winEnd - winStart

	// Read existing bytes for unaligned head/tail sectors before modifying extents.
	winBuf := make([]byte, winLen)
	if winStart < off || off+uint64(len(data)) < winEnd {
		if winStart < off {
			head, err := t.readInodeRangeTx(ct, ino, inode, winStart, sectorSize)
			if err != nil {
				return err
			}
			copy(winBuf[:sectorSize], head)
		}
		if off+uint64(len(data)) < winEnd {
			tailStart := winEnd - sectorSize
			tail, err := t.readInodeRangeTx(ct, ino, inode, tailStart, sectorSize)
			if err != nil {
				return err
			}
			copy(winBuf[tailStart-winStart:], tail)
		}
	}
	copy(winBuf[off-winStart:], data)

	// Split / trim / drop existing extents overlapping [winStart, winEnd).
	for _, fe := range exts {
		extStart := fe.FileOffset
		extEnd := fe.FileOffset + fe.NumBytes
		if extEnd <= winStart || extStart >= winEnd {
			continue
		}
		isRealExtent := (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0

		switch {
		case extStart >= winStart && extEnd <= winEnd:
			// Completely overwritten: delete key and release data ref.
			if _, err := ct.Delete(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: extStart}); err != nil {
				return err
			}
			if isRealExtent {
				t.queueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolID, ino, extStart-fe.Offset)
			}

		case extStart < winStart && extEnd <= winEnd:
			// Trim right side: keep [extStart, winStart).
			trimmed := fe
			trimmed.Generation = t.gen
			trimmed.NumBytes = winStart - extStart
			if !isRealExtent {
				trimmed.RamBytes = trimmed.NumBytes
			}
			if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: extStart}, MarshalFileExtent(trimmed)); err != nil {
				return err
			}

		case extStart >= winStart && extEnd > winEnd:
			// Trim left side: move key from extStart to winEnd.
			if _, err := ct.Delete(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: extStart}); err != nil {
				return err
			}
			delta := winEnd - extStart
			trimmed := fe
			trimmed.FileOffset = winEnd
			trimmed.Generation = t.gen
			trimmed.NumBytes = extEnd - winEnd
			if isRealExtent {
				trimmed.Offset += delta
			} else {
				trimmed.RamBytes = trimmed.NumBytes
			}
			if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: winEnd}, MarshalFileExtent(trimmed)); err != nil {
				return err
			}

		default:
			// extStart < winStart && extEnd > winEnd: split into left [extStart, winStart) and right [winEnd, extEnd).
			leftFE := fe
			leftFE.Generation = t.gen
			leftFE.NumBytes = winStart - extStart
			if !isRealExtent {
				leftFE.RamBytes = leftFE.NumBytes
			}
			if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: extStart}, MarshalFileExtent(leftFE)); err != nil {
				return err
			}

			rightFE := fe
			rightFE.FileOffset = winEnd
			rightFE.Generation = t.gen
			rightFE.NumBytes = extEnd - winEnd
			if isRealExtent {
				rightFE.Offset += winEnd - extStart
				t.queueDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, subvolID, ino, extStart-fe.Offset)
			} else {
				rightFE.RamBytes = rightFE.NumBytes
			}
			if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: winEnd}, MarshalFileExtent(rightFE)); err != nil {
				return err
			}
		}
	}

	// Allocate new data extents for winBuf (chunked to maxDataExtent).
	withCsum := (inode.Flags & InodeNoDataSum) == 0
	for pos := uint64(0); pos < winLen; pos += maxDataExtent {
		chunkLen := min(maxDataExtent, winLen-pos)
		fileOff := winStart + pos
		addr, err := t.allocDataExtent(winBuf[pos:pos+chunkLen], subvolID, ino, fileOff, withCsum)
		if err != nil {
			return err
		}
		fe := FileExtent{
			FileOffset:   fileOff,
			Generation:   t.gen,
			RamBytes:     chunkLen,
			Compression:  CompressNone,
			Type:         FileExtentReg,
			DiskBytenr:   addr,
			DiskNumBytes: chunkLen,
			Offset:       0,
			NumBytes:     chunkLen,
		}
		if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: fileOff}, MarshalFileExtent(fe)); err != nil {
			return err
		}
	}

	inode.Size = newSize
	if err := t.ensureExplicitHolesIfNeededTx(ct, ino, inode.Size); err != nil {
		return err
	}
	nbytes, err := t.computeInodeNBytesTx(ct, ino)
	if err != nil {
		return err
	}
	inode.NBytes = nbytes
	inode.TransID = t.gen
	inode.Sequence++
	inode.MTime = now
	inode.CTime = now
	return ct.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(inode))
}

func (t *tx) truncateInodeTx(subvolID uint64, ct *cowTree, ino uint64, newSize uint64, now Timespec) error {
	inode, err := t.getInodeTx(ct, ino)
	if err != nil {
		return err
	}
	oldSize := inode.Size
	if newSize == oldSize {
		return nil
	}
	sectorSize := uint64(t.fs.sb.SectorSize)
	exts, err := t.listInodeExtentsTx(ct, ino)
	if err != nil {
		return err
	}

	if newSize == 0 {
		for _, fe := range exts {
			if _, err := ct.Delete(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: fe.FileOffset}); err != nil {
				return err
			}
			if (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0 {
				t.queueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolID, ino, fe.FileOffset-fe.Offset)
			}
		}
		inode.Size = 0
		inode.NBytes = 0
		inode.TransID = t.gen
		inode.Sequence++
		inode.MTime = now
		inode.CTime = now
		return ct.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(inode))
	}

	// Inline-extent fast path for shrink or small grow.
	if len(exts) == 1 && exts[0].Type == FileExtentInline {
		if newSize <= t.fs.maxInlineSize() {
			plain := exts[0].InlineData
			if exts[0].Compression != CompressNone {
				plain, err = DecompressExtent(exts[0].Compression, exts[0].InlineData, int(exts[0].RamBytes), int(sectorSize))
				if err != nil {
					return err
				}
			}
			buf := make([]byte, newSize)
			copy(buf, plain)
			fe := FileExtent{
				FileOffset:  0,
				Generation:  t.gen,
				RamBytes:    newSize,
				Compression: CompressNone,
				Type:        FileExtentInline,
				InlineData:  buf,
			}
			if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}, MarshalFileExtent(fe)); err != nil {
				return err
			}
			inode.Size = newSize
			inode.NBytes = newSize
			inode.TransID = t.gen
			inode.Sequence++
			inode.MTime = now
			inode.CTime = now
			return ct.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(inode))
		}
		// Growing beyond maxInlineSize: promote inline extent to regular first.
		if err := t.promoteInlineToRegularTx(subvolID, ct, ino, inode); err != nil {
			return err
		}
		exts, err = t.listInodeExtentsTx(ct, ino)
		if err != nil {
			return err
		}
	}

	if newSize < oldSize {
		keepEnd := alignUp(newSize, sectorSize)
		// If newSize falls mid-sector, zero the trailing bytes [newSize, keepEnd) via COW write
		// so a subsequent grow never exposes stale pre-truncate data.
		if newSize%sectorSize != 0 {
			zeros := make([]byte, keepEnd-newSize)
			if err := t.writeInodeDataTx(subvolID, ct, ino, zeros, newSize, now); err != nil {
				return err
			}
			exts, err = t.listInodeExtentsTx(ct, ino)
			if err != nil {
				return err
			}
			inode, err = t.getInodeTx(ct, ino)
			if err != nil {
				return err
			}
		}

		for _, fe := range exts {
			extStart := fe.FileOffset
			extEnd := fe.FileOffset + fe.NumBytes
			isReal := (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0
			if extStart >= keepEnd {
				if _, err := ct.Delete(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: extStart}); err != nil {
					return err
				}
				if isReal {
					t.queueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolID, ino, extStart-fe.Offset)
				}
			} else if extEnd > keepEnd {
				trimmed := fe
				trimmed.Generation = t.gen
				trimmed.NumBytes = keepEnd - extStart
				if !isReal {
					trimmed.RamBytes = trimmed.NumBytes
				}
				if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: extStart}, MarshalFileExtent(trimmed)); err != nil {
					return err
				}
			}
		}
	}

	inode.Size = newSize
	if err := t.ensureExplicitHolesIfNeededTx(ct, ino, inode.Size); err != nil {
		return err
	}
	nbytes, err := t.computeInodeNBytesTx(ct, ino)
	if err != nil {
		return err
	}
	inode.NBytes = nbytes
	inode.TransID = t.gen
	inode.Sequence++
	inode.MTime = now
	inode.CTime = now
	return ct.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(inode))
}

// ensureExplicitHolesIfNeededTx fills gaps in [0, alignUp(size, sectorSize)) with explicit DiskBytenr=0
// hole extents when INCOMPAT_NO_HOLES is NOT set (classic layout).
func (t *tx) ensureExplicitHolesIfNeededTx(ct *cowTree, ino uint64, fileSize uint64) error {
	if (t.fs.sb.IncompatFlags&IncompatNoHoles) != 0 || fileSize == 0 {
		return nil
	}
	sectorSize := uint64(t.fs.sb.SectorSize)
	targetEnd := alignUp(fileSize, sectorSize)
	exts, err := t.listInodeExtentsTx(ct, ino)
	if err != nil {
		return err
	}
	if len(exts) == 1 && exts[0].Type == FileExtentInline {
		return nil
	}

	cur := uint64(0)
	for _, fe := range exts {
		if fe.FileOffset > cur {
			gap := fe.FileOffset - cur
			hole := FileExtent{
				FileOffset:  cur,
				Generation:  t.gen,
				RamBytes:    gap,
				Compression: CompressNone,
				Type:        FileExtentReg,
				DiskBytenr:  0,
				NumBytes:    gap,
			}
			if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: cur}, MarshalFileExtent(hole)); err != nil {
				return err
			}
		}
		if end := fe.FileOffset + fe.NumBytes; end > cur {
			cur = end
		}
	}
	if cur < targetEnd {
		gap := targetEnd - cur
		hole := FileExtent{
			FileOffset:  cur,
			Generation:  t.gen,
			RamBytes:    gap,
			Compression: CompressNone,
			Type:        FileExtentReg,
			DiskBytenr:  0,
			NumBytes:    gap,
		}
		if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: cur}, MarshalFileExtent(hole)); err != nil {
			return err
		}
	}
	return nil
}

func (t *tx) computeInodeNBytesTx(ct *cowTree, ino uint64) (uint64, error) {
	exts, err := t.listInodeExtentsTx(ct, ino)
	if err != nil {
		return 0, err
	}
	var total uint64
	for _, fe := range exts {
		switch fe.Type {
		case FileExtentInline:
			total += fe.RamBytes
		case FileExtentReg:
			if fe.DiskBytenr != 0 {
				total += fe.NumBytes
			}
		case FileExtentPrealloc:
			total += fe.NumBytes
		}
	}
	return total, nil
}
