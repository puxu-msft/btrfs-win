package btrfs

import (
	"fmt"
	"math"
	"sort"
	"time"
)

// XattrPair holds a Btrfs extended attribute name and raw value.
type XattrPair struct {
	Name  string
	Value []byte
}

// emptyXattrs is a shared sentinel for inodes known to have zero xattrs (zero heap allocations).
var emptyXattrs = []XattrPair{}

func (fs *FS) xattrCacheSet(k inodeKey, pairs []XattrPair) {
	if fs.xattrCache == nil {
		return
	}
	fs.xattrCacheMu.Lock()
	fs.xattrCacheGen++
	fs.xattrCache[k] = pairs
	fs.xattrCacheMu.Unlock()
}

func (fs *FS) xattrCachePublishIfCurrent(k inodeKey, expectedGen uint64, pairs []XattrPair) {
	if fs.xattrCache == nil {
		return
	}
	fs.xattrCacheMu.Lock()
	if fs.xattrCacheGen == expectedGen {
		fs.xattrCache[k] = pairs
	}
	fs.xattrCacheMu.Unlock()
}

func (fs *FS) xattrCacheInvalidate(k inodeKey) {
	if fs.xattrCache == nil {
		return
	}
	fs.xattrCacheMu.Lock()
	fs.xattrCacheGen++
	delete(fs.xattrCache, k)
	fs.xattrCacheMu.Unlock()
}

func (fs *FS) xattrCacheClear() {
	if fs.xattrCache == nil {
		return
	}
	fs.xattrCacheMu.Lock()
	fs.xattrCacheGen++
	clear(fs.xattrCache)
	fs.xattrCacheMu.Unlock()
}

// ListXattrsWithValuesByIno returns all XATTR_ITEM pairs on (subvolID, ino) sorted by Name.
// Results are cached in memory per inode using generation-validated publication so concurrent
// Fine-mode WinFsp readers never overwrite newer EA/ACL writes.
func (fs *FS) ListXattrsWithValuesByIno(subvolID, ino uint64) ([]XattrPair, error) {
	if ino == emptySubvolDirObjectID {
		return emptyXattrs, nil
	}
	k := inodeKey{subvolID: subvolID, ino: ino}
	fs.xattrCacheMu.RLock()
	if cached, ok := fs.xattrCache[k]; ok {
		fs.xattrCacheMu.RUnlock()
		return cached, nil
	}
	fs.xattrCacheMu.RUnlock()

	fs.mu.RLock()
	// Capture cache generation under fs.mu.RLock (after any concurrent writer has released fs.mu.Lock
	// and bumped xattrCacheGen) so we never publish a scan from an older snapshot over a newer write.
	fs.xattrCacheMu.RLock()
	snapGen := fs.xattrCacheGen
	fs.xattrCacheMu.RUnlock()

	rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
	if !ok {
		fs.mu.RUnlock()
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
	fs.mu.RUnlock()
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

// SetXattrByIno creates or replaces extended attribute name on (subvolID, ino).
func (fs *FS) SetXattrByIno(subvolID, ino uint64, name string, value []byte) error {
	if name == "" {
		return fmt.Errorf("%w: empty xattr name", ErrInvalidPath)
	}
	if len(name) > 255 {
		return fmt.Errorf("%w: xattr name too long (%d bytes)", ErrInvalidPath, len(name))
	}
	if ino == emptySubvolDirObjectID {
		return fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
	}
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.readOnly {
			return autoCommitDecision{}, ErrReadOnlyFS
		}
		return fs.setXattrByInoLocked(subvolID, ino, name, value)
	})
}

func (fs *FS) setXattrByInoLocked(subvolID, ino uint64, name string, value []byte) (autoCommitDecision, error) {
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return autoCommitDecision{}, err
	}
	fsTree, err := t.tree(subvolID)
	if err != nil {
		return autoCommitDecision{}, err
	}
	key := DiskKey{ObjectID: ino, Type: XattrItemKey, Offset: NameHash([]byte(name))}
	var dis []DirItem
	if item, found, err := fsTree.Get(key); err != nil {
		return autoCommitDecision{}, err
	} else if found {
		dis, err = ParseDirItems(item.Data)
		if err != nil {
			return autoCommitDecision{}, err
		}
	}

	valCopy := append([]byte(nil), value...)
	entry := DirItem{
		Location: DiskKey{},
		TransID:  t.gen,
		DataLen:  uint16(len(valCopy)),
		NameLen:  uint16(len(name)),
		Type:     FTXattr,
		Name:     name,
		Data:     valCopy,
	}
	replaced := false
	for i := range dis {
		if dis[i].Name == name {
			dis[i] = entry
			replaced = true
			break
		}
	}
	if !replaced {
		dis = append(dis, entry)
	}
	payload := MarshalDirItems(dis)
	if ItemSize+len(payload) > fsTree.maxLeafPayload() {
		return autoCommitDecision{}, fmt.Errorf("%w: xattr payload too large", ErrNoSpace)
	}
	if err := fsTree.Put(key, payload); err != nil {
		return autoCommitDecision{}, err
	}

	now := TimespecFromTime(time.Now().UTC())
	in, err := t.getInodeTx(fsTree, ino)
	if err != nil {
		return autoCommitDecision{}, err
	}
	in.CTime = now
	in.TransID = t.gen
	in.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
		return autoCommitDecision{}, err
	}
	k := inodeKey{subvolID: subvolID, ino: ino}
	fs.wbMu.Lock()
	if df, ok := fs.dirtyFiles[k]; ok {
		df.ctime = now
		df.baseInode.CTime = now
		df.hasTimes = true
	}
	fs.wbMu.Unlock()
	fs.xattrCacheInvalidate(k)
	fs.dirtyMetaOps++
	return fs.checkAutoCommitLocked(), nil
}

// RemoveXattrByIno deletes extended attribute name on (subvolID, ino) (returns ErrNotFound if absent).
func (fs *FS) RemoveXattrByIno(subvolID, ino uint64, name string) error {
	if name == "" {
		return fmt.Errorf("%w: empty xattr name", ErrInvalidPath)
	}
	if ino == emptySubvolDirObjectID {
		return fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
	}
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.readOnly {
			return autoCommitDecision{}, ErrReadOnlyFS
		}
		return fs.removeXattrByInoLocked(subvolID, ino, name)
	})
}

func (fs *FS) removeXattrByInoLocked(subvolID, ino uint64, name string) (autoCommitDecision, error) {
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return autoCommitDecision{}, err
	}
	fsTree, err := t.tree(subvolID)
	if err != nil {
		return autoCommitDecision{}, err
	}
	key := DiskKey{ObjectID: ino, Type: XattrItemKey, Offset: NameHash([]byte(name))}
	item, found, err := fsTree.Get(key)
	if err != nil {
		return autoCommitDecision{}, err
	}
	if !found {
		return autoCommitDecision{}, fmt.Errorf("%w: xattr %s", ErrNotFound, name)
	}
	dis, err := ParseDirItems(item.Data)
	if err != nil {
		return autoCommitDecision{}, err
	}
	var rem []DirItem
	removed := false
	for _, di := range dis {
		if di.Name == name && !removed {
			removed = true
		} else {
			rem = append(rem, di)
		}
	}
	if !removed {
		return autoCommitDecision{}, fmt.Errorf("%w: xattr %s", ErrNotFound, name)
	}
	if len(rem) == 0 {
		if _, err := fsTree.Delete(key); err != nil {
			return autoCommitDecision{}, err
		}
	} else {
		if err := fsTree.Put(key, MarshalDirItems(rem)); err != nil {
			return autoCommitDecision{}, err
		}
	}

	now := TimespecFromTime(time.Now().UTC())
	in, err := t.getInodeTx(fsTree, ino)
	if err != nil {
		return autoCommitDecision{}, err
	}
	in.CTime = now
	in.TransID = t.gen
	in.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
		return autoCommitDecision{}, err
	}
	k := inodeKey{subvolID: subvolID, ino: ino}
	fs.wbMu.Lock()
	if df, ok := fs.dirtyFiles[k]; ok {
		df.ctime = now
		df.baseInode.CTime = now
		df.hasTimes = true
	}
	fs.wbMu.Unlock()
	fs.xattrCacheInvalidate(k)
	fs.dirtyMetaOps++
	return fs.checkAutoCommitLocked(), nil
}
