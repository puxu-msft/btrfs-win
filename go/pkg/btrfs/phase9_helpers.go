package btrfs

import (
	"fmt"
	"path"
	"strconv"
	"strings"
	"time"
)

// SetVolumeLabel atomically updates the Btrfs superblock volume label across all valid
// superblock mirrors on every member device and syncs them to disk.
func (fs *FS) SetVolumeLabel(label string) error {
	if len(label) > 255 {
		return fmt.Errorf("%w: volume label exceeds 255 bytes", ErrInvalidPath)
	}
	if strings.ContainsRune(label, 0) {
		return fmt.Errorf("%w: volume label cannot contain NUL byte", ErrInvalidPath)
	}
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	// Hold commitMu across SetVolumeLabel (strict commitMu -> fs.mu order) so no background
	// writeback batch can interleave with superblock mirror writes.
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	if err := fs.getStickyWriteError(); err != nil {
		return err
	}
	if err := fs.commitStagedAndDirtyUnderCommitMu(TriggerExplicitFlush, true); err != nil {
		return err
	}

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

	newSB := *fs.sb
	clear(newSB.Label[:])
	copy(newSB.Label[:], label)

	for _, m := range fs.devices.Members() {
		devSB := newSB
		devSB.DevItem = m.DevItem
		for _, sbOff := range SuperblockOffsets {
			if sbOff+SuperblockSize > m.Dev.Size() {
				continue
			}
			raw, err := devSB.Marshal(uint64(sbOff))
			if err != nil {
				return fmt.Errorf("btrfs: marshal superblock for SetVolumeLabel: %w", err)
			}
			if _, err := m.Dev.WriteAt(raw, sbOff); err != nil {
				return fmt.Errorf("btrfs: write superblock devid=%d at 0x%x: %w", m.DevItem.DevID, sbOff, err)
			}
		}
		cp := devSB
		cp.Bytenr = SuperblockOffset0
		m.Superblock = &cp
	}
	if err := fs.devices.SyncAll(); err != nil {
		return fmt.Errorf("btrfs: sync superblocks after SetVolumeLabel: %w", err)
	}
	fs.sb = &newSB
	if newSB.Generation > fs.lastWrittenSbGen {
		fs.lastWrittenSbGen = newSB.Generation
	}
	fs.onSuperblocksSyncedUpToLocked(newSB.Generation)
	return nil
}

// ResolveSubvolSpec resolves a subvolume specification (numeric ID like "256" or path/name like "@", "/@", "/sub1")
// into its subvolume object ID.
func (fs *FS) ResolveSubvolSpec(spec string) (uint64, error) {
	s := strings.TrimSpace(spec)
	if s == "" {
		return fs.DefaultSubvolID(), nil
	}
	if id, err := strconv.ParseUint(s, 10, 64); err == nil {
		fs.mu.RLock()
		_, ok := fs.subvols[id]
		fs.mu.RUnlock()
		if !ok {
			return 0, fmt.Errorf("%w: subvolume ID %d", ErrNotFound, id)
		}
		return id, nil
	}
	norm := "/" + strings.Trim(strings.ReplaceAll(s, `\`, "/"), "/")
	if norm == "/" {
		return FSTreeObjectID, nil
	}
	svs, err := fs.ListSubvolumes()
	if err != nil {
		return 0, err
	}
	for _, sv := range svs {
		svPath := "/" + strings.Trim(sv.Path, "/")
		if svPath == norm {
			return sv.ID, nil
		}
	}
	// Convenience match by bare top-level name (e.g. "@" or "@work") if unique.
	trimmed := strings.TrimPrefix(norm, "/")
	for _, sv := range svs {
		if sv.Name == trimmed && sv.ParentID == FSTreeObjectID {
			return sv.ID, nil
		}
	}
	return 0, fmt.Errorf("%w: subvolume %q", ErrNotFound, spec)
}

// SetMountRootSubvol pins the active root subvolume for path resolution on this opened FS handle
// (used by `mount -subvol <id|path>` so the subvolume becomes `\` without escaping to parent subvolumes).
func (fs *FS) SetMountRootSubvol(subvolID uint64) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if _, ok := fs.subvols[subvolID]; !ok {
		return fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	fs.defaultSubvol = subvolID
	fs.dirLowerClear()
	return nil
}

// ResolveExact performs a strict case-sensitive path lookup from the current mount root subvolume,
// returning (canonicalPath, FileInfo, parentMissing, err) matching ResolveCaseInsensitive's signature.
func (fs *FS) ResolveExact(p string) (string, FileInfo, bool, error) {
	parts, err := splitPath(p)
	if err != nil {
		return "", FileInfo{}, false, err
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()

	curSubvol := fs.defaultSubvol
	ri, ok := fs.subvols[curSubvol]
	if !ok {
		return "", FileInfo{}, false, fmt.Errorf("%w: subvolume %d", ErrNotFound, curSubvol)
	}
	curIno := ri.RootDirID
	curName := "/"
	canonicalParts := make([]string, 0, len(parts))

	for i, comp := range parts {
		curInode, err := fs.getInode(curSubvol, curIno)
		if err != nil {
			return "", FileInfo{}, false, err
		}
		if !curInode.IsDir() {
			return "", FileInfo{}, i < len(parts)-1, fmt.Errorf("%w: %s", ErrNotDir, comp)
		}
		di, found, err := fs.lookupInDir(curSubvol, curIno, comp)
		if err != nil {
			return "", FileInfo{}, false, err
		}
		if !found {
			return "", FileInfo{}, i < len(parts)-1, fmt.Errorf("%w: %s", ErrNotFound, p)
		}
		canonicalParts = append(canonicalParts, di.Name)
		curName = di.Name

		if di.Location.Type == RootItemKey {
			// Enforce parent ROOT_BACKREF mount-link check (WFS-04): nested subvolume placeholders
			// inside a snapshot have no ROOT_BACKREF link and must remain empty read-only stubs!
			if linkedID, ok := fs.subvolLinks[subvolLinkKey{parentSubvol: curSubvol, dirID: curIno, name: di.Name}]; ok && linkedID == di.Location.ObjectID {
				if childSV, exists := fs.subvols[linkedID]; exists {
					curSubvol = linkedID
					curIno = childSV.RootDirID
				} else {
					curIno = emptySubvolDirObjectID
				}
			} else {
				curIno = emptySubvolDirObjectID
			}
		} else {
			curIno = di.Location.ObjectID
		}
	}

	in, err := fs.getInode(curSubvol, curIno)
	if err != nil {
		return "", FileInfo{}, false, err
	}
	canonical := "/"
	if len(canonicalParts) > 0 {
		canonical = "/" + strings.Join(canonicalParts, "/")
	}
	return canonical, fileInfoFromResolved(resolvedInode{subvolID: curSubvol, ino: curIno, name: curName, item: in}), false, nil
}

// LookupDirEntryByName performs an O(1) lookup of a single child entry within (subvolID, dirIno)
// without enumerating the entire directory (backs WinFsp GetDirInfoByName).
func (fs *FS) LookupDirEntryByName(subvolID, dirIno uint64, name string, caseSensitive bool) (DirEntry, FileInfo, error) {
	if name == "" {
		return DirEntry{}, FileInfo{}, ErrInvalidPath
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()

	var (
		di    DirItem
		found bool
		err   error
	)
	if caseSensitive {
		di, found, err = fs.lookupInDir(subvolID, dirIno, name)
	} else {
		di, found, err = fs.lookupInDirCaseInsensitiveLocked(subvolID, dirIno, name)
	}
	if err != nil {
		return DirEntry{}, FileInfo{}, err
	}
	if !found {
		return DirEntry{}, FileInfo{}, fmt.Errorf("%w: %s", ErrNotFound, name)
	}

	entry := DirEntry{
		Name:     di.Name,
		FileType: di.Type,
	}
	targetSubvol := subvolID
	targetIno := di.Location.ObjectID
	if di.Location.Type == RootItemKey {
		entry.IsSubvol = true
		entry.SubvolID = di.Location.ObjectID
		if linkedID, ok := fs.subvolLinks[subvolLinkKey{parentSubvol: subvolID, dirID: dirIno, name: di.Name}]; ok && linkedID == di.Location.ObjectID {
			if childSV, exists := fs.subvols[linkedID]; exists {
				targetSubvol = linkedID
				targetIno = childSV.RootDirID
				entry.Ino = targetIno
			} else {
				targetIno = emptySubvolDirObjectID
				entry.Ino = emptySubvolDirObjectID
			}
		} else {
			targetIno = emptySubvolDirObjectID
			entry.Ino = emptySubvolDirObjectID
		}
	} else {
		entry.Ino = targetIno
	}

	in, err := fs.getInode(targetSubvol, targetIno)
	if err != nil {
		return DirEntry{}, FileInfo{}, err
	}
	return entry, fileInfoFromResolved(resolvedInode{subvolID: targetSubvol, ino: targetIno, name: di.Name, item: in}), nil
}

// ReadLinkByIno reads the POSIX symlink target directly by (subvolID, ino).
func (fs *FS) ReadLinkByIno(subvolID, ino uint64) (string, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	in, err := fs.getInode(subvolID, ino)
	if err != nil {
		return "", err
	}
	if !in.IsSymlink() {
		return "", fmt.Errorf("%w: inode %d", ErrNotSymlink, ino)
	}
	if in.Size == 0 {
		return "", nil
	}
	buf := make([]byte, in.Size)
	n, err := fs.readInodeDataRaw(subvolID, ino, in, buf, 0)
	if err != nil {
		return "", err
	}
	return string(buf[:n]), nil
}

// ConvertToSymlink converts an existing empty regular file or empty directory at path p
// into a Btrfs symbolic link pointing to target IN PLACE (preserving its subvolID and ino
// so open WinFsp handles remain valid across SetReparsePoint -> Cleanup -> Close).
func (fs *FS) ConvertToSymlink(p, target string) error {
	if target == "" {
		return fmt.Errorf("%w: empty symlink target", ErrInvalidPath)
	}
	if uint64(len(target)) >= uint64(fs.sb.SectorSize) {
		return fmt.Errorf("%w: symlink target too long (%d bytes)", ErrInvalidPath, len(target))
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

	parentPath := path.Dir(path.Clean("/" + strings.ReplaceAll(p, `\`, "/")))
	baseName := path.Base(path.Clean("/" + strings.ReplaceAll(p, `\`, "/")))

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	res, err := t.resolvePathTx(fs.defaultSubvol, p)
	if err != nil {
		return err
	}
	parentRes, err := t.resolvePathTx(fs.defaultSubvol, parentPath)
	if err != nil {
		return err
	}
	if res.isEmptySubvolStub || parentRes.subvolID != res.subvolID {
		return fmt.Errorf("%w: cannot convert subvolume root to symlink", ErrUnsupported)
	}
	fsTree, err := t.tree(res.subvolID)
	if err != nil {
		return err
	}

	in, err := t.getInodeTx(fsTree, res.ino)
	if err != nil {
		return err
	}
	// Per MS-FSA (WFS-03): reject converting non-empty directories OR non-empty regular files
	// into a symbolic link so existing user data is never silently discarded!
	if in.IsDir() {
		entries, err := fs.readDirByIno(res.subvolID, res.ino)
		if err != nil {
			return err
		}
		if len(entries) > 0 {
			return fmt.Errorf("%w: %s", ErrNotEmpty, p)
		}
	} else if !in.IsSymlink() && (in.Size > 0 || in.NBytes > 0) {
		return fmt.Errorf("%w: cannot set reparse point on non-empty file %s", ErrNotEmpty, p)
	}
	if in.IsSymlink() {
		if err := t.freeAllInodeExtentsTx(res.subvolID, fsTree, res.ino); err != nil {
			return err
		}
	}

	now := TimespecFromTime(time.Now().UTC())
	targetBytes := []byte(target)
	fe := FileExtent{
		FileOffset:  0,
		Generation:  t.gen,
		RamBytes:    uint64(len(targetBytes)),
		Compression: CompressNone,
		Type:        FileExtentInline,
		InlineData:  targetBytes,
	}
	if err := fsTree.Put(DiskKey{ObjectID: res.ino, Type: ExtentDataKey, Offset: 0}, MarshalFileExtent(fe)); err != nil {
		return err
	}

	in.Mode = ModeSymlink | 0o777
	in.Size = uint64(len(targetBytes))
	in.NBytes = uint64(len(targetBytes))
	in.MTime = now
	in.CTime = now
	in.TransID = t.gen
	in.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: res.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
		return err
	}

	// Update parent DIR_ITEM and DIR_INDEX entry type to FTSymlink.
	if err := updateDirEntryTypeTx(fsTree, parentRes.ino, baseName, FTSymlink); err != nil {
		return err
	}

	fs.dirtyMetaOps++
	return fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush)
}

// ConvertSymlinkToFile converts a Btrfs symlink at path p back into an empty regular file in place.
func (fs *FS) ConvertSymlinkToFile(p string) error {
	return fs.ConvertSymlinkToObject(p, false)
}

// ConvertSymlinkToObject converts a Btrfs symlink at path p back into either an empty regular file
// or an empty directory (when asDir is true, restoring directory symlinks per WFS-10).
func (fs *FS) ConvertSymlinkToObject(p string, asDir bool) error {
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

	parentPath := path.Dir(path.Clean("/" + strings.ReplaceAll(p, `\`, "/")))
	baseName := path.Base(path.Clean("/" + strings.ReplaceAll(p, `\`, "/")))

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	res, err := t.resolvePathTx(fs.defaultSubvol, p)
	if err != nil {
		return err
	}
	parentRes, err := t.resolvePathTx(fs.defaultSubvol, parentPath)
	if err != nil {
		return err
	}
	fsTree, err := t.tree(res.subvolID)
	if err != nil {
		return err
	}
	in, err := t.getInodeTx(fsTree, res.ino)
	if err != nil {
		return err
	}
	if !in.IsSymlink() {
		return fmt.Errorf("%w: %s", ErrNotSymlink, p)
	}
	if err := t.freeAllInodeExtentsTx(res.subvolID, fsTree, res.ino); err != nil {
		return err
	}

	now := TimespecFromTime(time.Now().UTC())
	var newFT uint8 = FTRegFile
	if asDir {
		in.Mode = ModeDir | 0o755
		newFT = FTDir
	} else {
		in.Mode = ModeReg | 0o644
	}
	in.Size = 0
	in.NBytes = 0
	in.MTime = now
	in.CTime = now
	in.TransID = t.gen
	in.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: res.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
		return err
	}
	if err := updateDirEntryTypeTx(fsTree, parentRes.ino, baseName, newFT); err != nil {
		return err
	}
	fs.dirtyMetaOps++
	return fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush)
}

func updateDirEntryTypeTx(fsTree *cowTree, dirIno uint64, name string, newType uint8) error {
	// Update DIR_ITEM
	diKey := DiskKey{ObjectID: dirIno, Type: DirItemKey, Offset: NameHash([]byte(name))}
	if item, found, err := fsTree.Get(diKey); err != nil {
		return err
	} else if found {
		dis, err := ParseDirItems(item.Data)
		if err != nil {
			return err
		}
		for i := range dis {
			if dis[i].Name == name {
				dis[i].Type = newType
			}
		}
		if err := fsTree.Put(diKey, MarshalDirItems(dis)); err != nil {
			return err
		}
	}

	// Update matching DIR_INDEX
	minK := DiskKey{ObjectID: dirIno, Type: DirIndexKey, Offset: 0}
	maxK := DiskKey{ObjectID: dirIno, Type: DirIndexKey, Offset: ^uint64(0)}
	var idxKey DiskKey
	var idxUpdated []byte
	var foundIdx bool
	if err := fsTree.ScanRange(minK, maxK, func(item LeafItem) error {
		dis, err := ParseDirItems(item.Data)
		if err != nil {
			return err
		}
		for i := range dis {
			if dis[i].Name == name {
				dis[i].Type = newType
				idxKey = item.Key
				idxUpdated = MarshalDirItems(dis)
				foundIdx = true
				return errStopScan
			}
		}
		return nil
	}); err != nil {
		return err
	}
	if foundIdx {
		return fsTree.Put(idxKey, idxUpdated)
	}
	return nil
}

func (t *tx) freeAllInodeExtentsTx(subvolID uint64, fsTree *cowTree, ino uint64) error {
	minK := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}
	maxK := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: ^uint64(0)}
	var items []LeafItem
	if err := fsTree.ScanRange(minK, maxK, func(item LeafItem) error {
		items = append(items, item)
		return nil
	}); err != nil {
		return err
	}
	for _, it := range items {
		fe, err := ParseFileExtent(it.Key.Offset, it.Data)
		if err == nil && (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0 {
			t.queueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolID, ino, fe.FileOffset-fe.Offset)
		}
		if _, err := fsTree.Delete(it.Key); err != nil {
			return err
		}
	}
	return nil
}
