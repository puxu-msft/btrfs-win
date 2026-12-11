package btrfs

import (
	"fmt"
	"math"
	"sort"
	"strings"
)

// IsCaseSensitiveXattrValue reports whether a raw user.casesensitive xattr value enables
// WinBtrfs-compatible per-directory case sensitivity (single ASCII byte '1').
func IsCaseSensitiveXattrValue(val []byte) bool {
	return len(val) == 1 && val[0] == '1'
}

// listXattrsWithValuesByInoLocked reads all XATTR_ITEM pairs for (subvolID, ino) while the
// caller ALREADY holds fs.mu.RLock() (never re-acquires fs.mu to avoid RWMutex deadlock).
func (fs *FS) listXattrsWithValuesByInoLocked(subvolID, ino uint64) ([]XattrPair, error) {
	if ino == emptySubvolDirObjectID {
		return emptyXattrs, nil
	}
	k := inodeKey{subvolID: subvolID, ino: ino}
	fs.xattrCacheMu.RLock()
	if cached, ok := fs.xattrCache[k]; ok {
		fs.xattrCacheMu.RUnlock()
		return cached, nil
	}
	snapGen := fs.xattrCacheGen
	fs.xattrCacheMu.RUnlock()

	rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
	if !ok {
		return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	var pairs []XattrPair
	minKey := DiskKey{ObjectID: ino, Type: XattrItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: ino, Type: XattrItemKey, Offset: math.MaxUint64}
	err := fs.ScanRange(rootBytenr, minKey, maxKey, func(item LeafItem) error {
		dis, perr := ParseDirItems(item.Data)
		if perr != nil {
			return perr
		}
		for _, di := range dis {
			val := make([]byte, len(di.Data))
			copy(val, di.Data)
			pairs = append(pairs, XattrPair{Name: di.Name, Value: val})
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	if len(pairs) == 0 {
		fs.xattrCachePublishIfCurrent(k, snapGen, emptyXattrs)
		return emptyXattrs, nil
	}
	sort.Slice(pairs, func(i, j int) bool { return pairs[i].Name < pairs[j].Name })
	fs.xattrCachePublishIfCurrent(k, snapGen, pairs)
	return pairs, nil
}

// isDirCaseSensitiveByInoLocked checks whether (subvolID, ino) has user.casesensitive = "1"
// while fs.mu.RLock() is already held.
func (fs *FS) isDirCaseSensitiveByInoLocked(subvolID, ino uint64) (bool, error) {
	if ino == emptySubvolDirObjectID {
		return false, nil
	}
	pairs, err := fs.listXattrsWithValuesByInoLocked(subvolID, ino)
	if err != nil {
		return false, err
	}
	for _, p := range pairs {
		if p.Name == XattrWinBtrfsCaseSensitive {
			return IsCaseSensitiveXattrValue(p.Value), nil
		}
	}
	return false, nil
}

// GetDirCaseSensitiveByIno returns whether directory (subvolID, ino) has persisted per-directory
// case sensitivity (user.casesensitive = "1"). Fails with ErrNotDir for non-directories.
func (fs *FS) GetDirCaseSensitiveByIno(subvolID, ino uint64) (bool, error) {
	if ino == emptySubvolDirObjectID {
		return false, nil
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	in, err := fs.getInode(subvolID, ino)
	if err != nil {
		return false, err
	}
	if !in.IsDir() {
		return false, fmt.Errorf("%w: inode %d is not a directory", ErrNotDir, ino)
	}
	return fs.isDirCaseSensitiveByInoLocked(subvolID, ino)
}

// GetDirCaseSensitive resolves p in the default subvolume and reports its persisted per-directory
// case-sensitivity flag.
func (fs *FS) GetDirCaseSensitive(p string) (bool, error) {
	return fs.GetDirCaseSensitiveInSubvol(fs.defaultSubvol, p)
}

// GetDirCaseSensitiveInSubvol resolves p in subvolID and reports its persisted per-directory
// case-sensitivity flag.
func (fs *FS) GetDirCaseSensitiveInSubvol(subvolID uint64, p string) (bool, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return false, err
	}
	if !r.item.IsDir() {
		return false, fmt.Errorf("%w: %s is not a directory", ErrNotDir, p)
	}
	if r.isEmptySubvolStub {
		return false, nil
	}
	return fs.isDirCaseSensitiveByInoLocked(r.subvolID, r.ino)
}

// FindCaseCollision checks whether names contains two distinct entries that fold to the same
// lowercase key. Returns the colliding pair and true if a collision exists.
func FindCaseCollision(names []string) (string, string, bool) {
	seen := make(map[string]string, len(names))
	for _, nm := range names {
		lk := strings.ToLower(nm)
		if prev, exists := seen[lk]; exists && prev != nm {
			return prev, nm, true
		}
		seen[lk] = nm
	}
	return "", "", false
}

// SetDirCaseSensitiveByIno atomically sets or clears WinBtrfs-compatible per-directory case
// sensitivity (user.casesensitive = "1") on directory (subvolID, ino):
//   - Rejects read-only filesystems/subvolumes and non-directories (ErrNotDir).
//   - Enabling on a non-empty directory fails closed with ErrNotEmpty (NTFS/Win10 rule).
//   - Disabling on a directory with case-colliding entries fails closed with ErrExist.
func (fs *FS) SetDirCaseSensitiveByIno(subvolID, ino uint64, enable bool) error {
	if ino == emptySubvolDirObjectID {
		return fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
	}
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.readOnly {
			return autoCommitDecision{}, ErrReadOnlyFS
		}
		return fs.setDirCaseSensitiveByInoLocked(subvolID, ino, enable)
	})
}

func (fs *FS) setDirCaseSensitiveByInoLocked(subvolID, ino uint64, enable bool) (autoCommitDecision, error) {
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return autoCommitDecision{}, err
	}
	fsTree, err := t.tree(subvolID)
	if err != nil {
		return autoCommitDecision{}, err
	}
	in, err := t.getInodeTx(fsTree, ino)
	if err != nil {
		return autoCommitDecision{}, err
	}
	if !in.IsDir() {
		return autoCommitDecision{}, fmt.Errorf("%w: inode %d is not a directory", ErrNotDir, ino)
	}

	// Read current user.casesensitive directly from the active tx tree.
	key := DiskKey{ObjectID: ino, Type: XattrItemKey, Offset: NameHash([]byte(XattrWinBtrfsCaseSensitive))}
	hasXattr := false
	currentlyEnabled := false
	if item, found, err := fsTree.Get(key); err != nil {
		return autoCommitDecision{}, err
	} else if found {
		dis, perr := ParseDirItems(item.Data)
		if perr != nil {
			return autoCommitDecision{}, perr
		}
		for _, di := range dis {
			if di.Name == XattrWinBtrfsCaseSensitive {
				hasXattr = true
				currentlyEnabled = IsCaseSensitiveXattrValue(di.Data)
				break
			}
		}
	}

	if enable {
		if currentlyEnabled {
			return autoCommitDecision{}, nil
		}
		names, err := fs.readDirNamesInTxLocked(fsTree, ino)
		if err != nil {
			return autoCommitDecision{}, err
		}
		if len(names) > 0 {
			return autoCommitDecision{}, fmt.Errorf("%w: cannot enable case sensitivity on non-empty directory (%d entries)", ErrNotEmpty, len(names))
		}
		return fs.setXattrByInoLocked(subvolID, ino, XattrWinBtrfsCaseSensitive, []byte{'1'})
	}

	// Disabling: check for case-colliding entries before clearing the flag.
	names, err := fs.readDirNamesInTxLocked(fsTree, ino)
	if err != nil {
		return autoCommitDecision{}, err
	}
	if a, b, collided := FindCaseCollision(names); collided {
		return autoCommitDecision{}, fmt.Errorf("%w: cannot disable case sensitivity on directory with case-colliding entries (%q vs %q)", ErrExist, a, b)
	}
	if !hasXattr {
		return autoCommitDecision{}, nil
	}
	return fs.removeXattrByInoLocked(subvolID, ino, XattrWinBtrfsCaseSensitive)
}

func (fs *FS) readDirNamesInTxLocked(fsTree *cowTree, dirIno uint64) ([]string, error) {
	var names []string
	minKey := DiskKey{ObjectID: dirIno, Type: DirIndexKey, Offset: 0}
	maxKey := DiskKey{ObjectID: dirIno, Type: DirIndexKey, Offset: math.MaxUint64}
	err := fsTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
		dis, perr := ParseDirItems(item.Data)
		if perr != nil {
			return perr
		}
		for _, di := range dis {
			names = append(names, di.Name)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return names, nil
}

// SetDirCaseSensitive sets or clears per-directory case sensitivity on directory path p in the default subvolume.
func (fs *FS) SetDirCaseSensitive(p string, enable bool) error {
	return fs.SetDirCaseSensitiveInSubvol(fs.defaultSubvol, p, enable)
}

// SetDirCaseSensitiveInSubvol sets or clears per-directory case sensitivity on directory path p in subvolID.
func (fs *FS) SetDirCaseSensitiveInSubvol(subvolID uint64, p string, enable bool) error {
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.readOnly {
			return autoCommitDecision{}, ErrReadOnlyFS
		}
		t, err := fs.ensureActiveTxLocked()
		if err != nil {
			return autoCommitDecision{}, err
		}
		target, err := t.resolvePathTx(subvolID, p)
		if err != nil {
			return autoCommitDecision{}, err
		}
		if !target.item.IsDir() {
			return autoCommitDecision{}, fmt.Errorf("%w: %s is not a directory", ErrNotDir, p)
		}
		if target.isEmptySubvolStub {
			return autoCommitDecision{}, fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
		}
		return fs.setDirCaseSensitiveByInoLocked(target.subvolID, target.ino, enable)
	})
}
