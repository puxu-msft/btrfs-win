package btrfs

import (
	"errors"
	"fmt"
	"math"
	"sort"
	"strings"
	"time"
)

const (
	defaultFileMode uint32 = ModeReg | 0o644
	defaultDirMode  uint32 = ModeDir | 0o755
	maxDataExtent   uint64 = 4 * 1024 * 1024 // 4 MiB per allocated data extent
)

func (fs *FS) maxInlineSize() uint64 {
	m := uint64(fs.sb.SectorSize) - 1
	if m > 2048 {
		m = 2048
	}
	maxLeaf := uint64(fs.sb.NodeSize) - HeaderSize
	if half := maxLeaf/2 - 128; m > half {
		m = half
	}
	return m
}

func (fs *FS) ensureActiveTxLocked() (*tx, error) {
	if fs.commitBroken {
		return nil, fs.commitBrokenErr
	}
	if fs.wbErr != nil {
		return nil, fs.wbErr
	}
	if fs.activeTx != nil {
		return fs.activeTx, nil
	}
	t, err := fs.beginTxLocked()
	if err != nil {
		return nil, err
	}
	fs.activeTx = t
	return t, nil
}

func (fs *FS) latchCommitBrokenLocked(cause error) {
	fs.commitBroken = true
	fs.commitBrokenErr = fmt.Errorf("btrfs: filesystem writes halted after ambiguous/unrecoverable commit failure: %w", cause)
	fs.readOnly = true
	fs.readOnlyForced = true
	fs.readOnlyReason = fs.commitBrokenErr.Error()
	fs.activeTx = nil
	fs.dirtyFiles = make(map[inodeKey]*dirtyFile)
	fs.totalDirtyBytes = 0
	fs.dirtyMetaOps = 0
	fs.alloc = nil
	fs.nodeCache.Clear()
	fs.compCache.Clear()
	fs.dirLowerClear()
	fs.xattrCacheClear()
}

func (fs *FS) rollbackFailedCommitLocked() {
	fs.activeTx = nil
	fs.dirtyFiles = make(map[inodeKey]*dirtyFile)
	fs.totalDirtyBytes = 0
	fs.dirtyMetaOps = 0
	fs.alloc = nil
	fs.nodeCache.Clear()
	fs.compCache.Clear()
	fs.dirLowerClear()
	fs.xattrCacheClear()
	fs.chunks = NewChunkMap(0)
	if err := fs.chunks.LoadSysChunkArray(fs.sb.SysChunkArray[:fs.sb.SysChunkArraySize]); err != nil {
		fs.latchCommitBrokenLocked(err)
		return
	}
	if err := fs.loadChunkTree(); err != nil {
		fs.latchCommitBrokenLocked(err)
		return
	}
	if err := fs.loadRootTree(); err != nil {
		fs.latchCommitBrokenLocked(err)
		return
	}
	if err := fs.loadQuotaTreeLocked(); err != nil {
		fs.latchCommitBrokenLocked(err)
		return
	}
}

// commitLocked flushes all buffered dirtyFiles into activeTx and commits one atomic COW transaction.
// Caller must hold fs.mu.Lock().
func (fs *FS) commitLocked() error {
	if fs.commitBroken {
		return fs.commitBrokenErr
	}
	if fs.wbErr != nil {
		return fs.wbErr
	}
	if fs.readOnly || !fs.hasDirtyLocked() {
		return nil
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		fs.wbErr = err
		fs.rollbackFailedCommitLocked()
		return err
	}

	if len(fs.dirtyFiles) > 0 {
		keys := make([]inodeKey, 0, len(fs.dirtyFiles))
		for k := range fs.dirtyFiles {
			keys = append(keys, k)
		}
		sort.Slice(keys, func(i, j int) bool {
			if keys[i].subvolID != keys[j].subvolID {
				return keys[i].subvolID < keys[j].subvolID
			}
			return keys[i].ino < keys[j].ino
		})
		for _, k := range keys {
			df := fs.dirtyFiles[k]
			if err := fs.flushDirtyFileLocked(t, k, df); err != nil {
				fs.wbErr = err
				fs.rollbackFailedCommitLocked()
				return err
			}
		}
		clear(fs.dirtyFiles)
		fs.totalDirtyBytes = 0
	}

	fs.dirtyMetaOps = 0
	if err := t.commit(); err != nil {
		if t.sbPublishAmbiguous {
			fs.latchCommitBrokenLocked(err)
			return fs.commitBrokenErr
		}
		fs.wbErr = err
		fs.rollbackFailedCommitLocked()
		return err
	}
	fs.activeTx = nil
	return nil
}

func (fs *FS) flushDirtyFileLocked(t *tx, k inodeKey, df *dirtyFile) error {
	fsTree, err := t.tree(k.subvolID)
	if err != nil {
		return err
	}
	inode, err := t.getInodeTx(fsTree, k.ino)
	if err != nil {
		return nil
	}
	now := df.mtime
	if !df.hasTimes {
		now = TimespecFromTime(time.Now().UTC())
	}

	if df.hasTruncate && df.truncatedTo < inode.Size {
		if err := t.truncateInodeTx(k.subvolID, fsTree, k.ino, df.truncatedTo, now); err != nil {
			return err
		}
		inode, err = t.getInodeTx(fsTree, k.ino)
		if err != nil {
			return err
		}
	}

	for _, seg := range df.segs {
		algo := fs.defaultCompress
		if df.hasCompressOverride {
			algo = df.compressOverride
		}
		if err := t.writeInodeDataTx(k.subvolID, fsTree, k.ino, seg.data, seg.off, now, algo); err != nil {
			return err
		}
	}

	inode, err = t.getInodeTx(fsTree, k.ino)
	if err != nil {
		return err
	}
	if inode.Size != df.size {
		if err := t.truncateInodeTx(k.subvolID, fsTree, k.ino, df.size, now); err != nil {
			return err
		}
		inode, err = t.getInodeTx(fsTree, k.ino)
		if err != nil {
			return err
		}
	}
	if df.hasTimes && (inode.MTime != df.mtime || inode.CTime != df.ctime) {
		inode.MTime = df.mtime
		inode.CTime = df.ctime
		inode.TransID = t.gen
		inode.Sequence++
		if err := fsTree.Put(DiskKey{ObjectID: k.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(inode)); err != nil {
			return err
		}
	}
	return nil
}

func (fs *FS) maybeAutoCommitLocked() error {
	fs.lastDirtyTime = time.Now()
	if fs.syncMode || fs.totalDirtyBytes >= fs.dirtyByteLimit || fs.dirtyMetaOps >= fs.dirtyMetaLimit {
		return fs.commitLocked()
	}
	return nil
}

func (fs *FS) dropDirtyFileLocked(subvolID, ino uint64) {
	k := inodeKey{subvolID: subvolID, ino: ino}
	if df, ok := fs.dirtyFiles[k]; ok {
		if fs.activeTx != nil && fs.activeTx.opUndo != nil {
			if _, saved := fs.activeTx.opUndo.droppedDirtyFiles[k]; !saved {
				fs.activeTx.opUndo.droppedDirtyFiles[k] = df
			}
		}
		if fs.totalDirtyBytes >= df.dirtyBytes {
			fs.totalDirtyBytes -= df.dirtyBytes
		} else {
			fs.totalDirtyBytes = 0
		}
		delete(fs.dirtyFiles, k)
	}
}

func (fs *FS) getOrCreateDirtyFileLocked(subvolID, ino uint64, in InodeItem) *dirtyFile {
	k := inodeKey{subvolID: subvolID, ino: ino}
	if df, ok := fs.dirtyFiles[k]; ok {
		return df
	}
	df := newDirtyFile(in)
	fs.dirtyFiles[k] = df
	return df
}

func (fs *FS) addDirtyBytesLocked(delta int64) {
	if delta >= 0 {
		fs.totalDirtyBytes += uint64(delta)
	} else {
		sub := uint64(-delta)
		if fs.totalDirtyBytes >= sub {
			fs.totalDirtyBytes -= sub
		} else {
			fs.totalDirtyBytes = 0
		}
	}
}

// CreateFile creates a new empty regular file at p (returns ErrExist if p already exists).
func (fs *FS) CreateFile(p string, mode uint32) error {
	_, err := fs.CreateFileInSubvolReturnInfo(fs.defaultSubvol, p, mode)
	return err
}

func (fs *FS) CreateFileInSubvol(subvolID uint64, p string, mode uint32) error {
	_, err := fs.CreateFileInSubvolReturnInfo(subvolID, p, mode)
	return err
}

// CreateFileReturnInfo creates a new empty regular file at p and returns its FileInfo under one lock.
func (fs *FS) CreateFileReturnInfo(p string, mode uint32) (FileInfo, error) {
	return fs.CreateFileInSubvolReturnInfo(fs.defaultSubvol, p, mode)
}

func (fs *FS) CreateFileInSubvolReturnInfo(subvolID uint64, p string, mode uint32) (FileInfo, error) {
	if mode == 0 {
		mode = defaultFileMode
	} else {
		mode = ModeReg | (mode & 0o7777)
	}
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return FileInfo{}, ErrReadOnlyFS
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return FileInfo{}, err
	}
	parent, name, err := t.resolveParent(subvolID, p)
	if err != nil {
		return FileInfo{}, err
	}
	fsTree, err := t.tree(parent.subvolID)
	if err != nil {
		return FileInfo{}, err
	}
	if _, found, err := t.lookupInDirTx(fsTree, parent.ino, name); err != nil {
		return FileInfo{}, err
	} else if found {
		return FileInfo{}, fmt.Errorf("%w: %s", ErrExist, p)
	}
	now := TimespecFromTime(time.Now().UTC())
	t.beginOp()
	ino, in, err := t.createInodeInDir(fsTree, parent.ino, name, mode, FTRegFile, now)
	if err != nil {
		t.rollbackOp()
		return FileInfo{}, err
	}
	t.commitOp()
	fs.dirtyMetaOps++
	if err := fs.maybeAutoCommitLocked(); err != nil {
		return FileInfo{}, err
	}
	return fileInfoFromResolved(resolvedInode{subvolID: parent.subvolID, ino: ino, name: name, item: in}), nil
}

// CreateSpecialInSubvol creates a special inode (FIFO, socket, char device, block device) with exact
// POSIX file type, permissions, and rdev (used by btrfs receive for MKFIFO/MKSOCK/MKNOD).
func (fs *FS) CreateSpecialInSubvol(subvolID uint64, p string, mode uint32, rdev uint64) (FileInfo, error) {
	var ftype uint8
	switch mode & ModeTypeMask {
	case ModeFifo:
		ftype = FTFifo
	case ModeSock:
		ftype = FTSock
	case ModeChrDev:
		ftype = FTChrDev
	case ModeBlkDev:
		ftype = FTBlkDev
	case ModeReg:
		ftype = FTRegFile
	default:
		return FileInfo{}, fmt.Errorf("%w: unsupported special inode mode 0%o", ErrUnsupported, mode)
	}
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return FileInfo{}, ErrReadOnlyFS
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return FileInfo{}, err
	}
	parent, name, err := t.resolveParent(subvolID, p)
	if err != nil {
		return FileInfo{}, err
	}
	fsTree, err := t.tree(parent.subvolID)
	if err != nil {
		return FileInfo{}, err
	}
	if _, found, err := t.lookupInDirTx(fsTree, parent.ino, name); err != nil {
		return FileInfo{}, err
	} else if found {
		return FileInfo{}, fmt.Errorf("%w: %s", ErrExist, p)
	}
	now := TimespecFromTime(time.Now().UTC())
	t.beginOp()
	ino, in, err := t.createInodeInDir(fsTree, parent.ino, name, mode, ftype, now)
	if err != nil {
		t.rollbackOp()
		return FileInfo{}, err
	}
	if rdev != 0 {
		in.RDev = rdev
		if err := fsTree.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
			t.rollbackOp()
			return FileInfo{}, err
		}
	}
	t.commitOp()
	fs.dirtyMetaOps++
	if err := fs.maybeAutoCommitLocked(); err != nil {
		return FileInfo{}, err
	}
	return fileInfoFromResolved(resolvedInode{subvolID: parent.subvolID, ino: ino, name: name, item: in}), nil
}

// WriteOptions controls per-file compression and NOCOW attributes on WriteFileWithOptions.
type WriteOptions struct {
	HasCompress bool
	Compress    uint8
	NoCOW       bool
}

// WriteFile creates or truncates file p and writes data (buffered under writeback, immediate under -sync).
func (fs *FS) WriteFile(p string, data []byte, mode uint32) error {
	return fs.WriteFileInSubvol(fs.defaultSubvol, p, data, mode)
}

func (fs *FS) WriteFileInSubvol(subvolID uint64, p string, data []byte, mode uint32) error {
	return fs.WriteFileWithOptionsInSubvol(subvolID, p, data, mode, WriteOptions{})
}

// WriteFileWithOptions creates or overwrites file p with optional per-write compression or NOCOW flags.
func (fs *FS) WriteFileWithOptions(p string, data []byte, mode uint32, opts WriteOptions) error {
	return fs.WriteFileWithOptionsInSubvol(fs.defaultSubvol, p, data, mode, opts)
}

func (fs *FS) WriteFileWithOptionsInSubvol(subvolID uint64, p string, data []byte, mode uint32, opts WriteOptions) error {
	if mode == 0 {
		mode = defaultFileMode
	} else {
		mode = ModeReg | (mode & 0o7777)
	}
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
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
	var baseInode InodeItem
	di, found, err := t.lookupInDirTx(fsTree, parent.ino, name)
	if err != nil {
		return err
	}
	// Pre-validate quota BEFORE mutating activeTx so a quota rejection never discards prior dirty work!
	if len(data) > 0 && fs.simpleQuotaEnabled {
		if err := fs.checkQuotaLimitLocked(parent.subvolID, alignUp(uint64(len(data)), uint64(fs.sb.SectorSize))); err != nil {
			if len(t.dirtyNodes) == 0 && len(t.pendingDataIO) == 0 && len(t.delayedRefs) == 0 && fs.activeTx == t {
				fs.activeTx = nil
			}
			return err
		}
	}
	if found {
		if di.Location.Type == RootItemKey || di.Type == FTDir {
			return fmt.Errorf("%w: %s", ErrIsDir, p)
		}
		ino = di.Location.ObjectID
		baseInode, err = t.getInodeTx(fsTree, ino)
		if err != nil {
			return err
		}
		if baseInode.Flags&InodeROVerity != 0 {
			if len(t.dirtyNodes) == 0 && len(t.pendingDataIO) == 0 && len(t.delayedRefs) == 0 {
				fs.activeTx = nil
			}
			return fmt.Errorf("%w: file %s is protected by fs-verity", ErrReadOnlyFS, p)
		}
		if opts.NoCOW {
			t.beginOp()
			baseInode.Flags |= InodeNoDataCow | InodeNoDataSum
			baseInode.TransID = t.gen
			baseInode.Sequence++
			if err := fsTree.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(baseInode)); err != nil {
				t.rollbackOp()
				return err
			}
			t.commitOp()
		}
		df := fs.getOrCreateDirtyFileLocked(parent.subvolID, ino, baseInode)
		if opts.NoCOW {
			df.baseInode.Flags = baseInode.Flags
		}
		fs.addDirtyBytesLocked(df.truncate(0, now))
	} else {
		t.beginOp()
		ino, baseInode, err = t.createInodeInDir(fsTree, parent.ino, name, mode, FTRegFile, now)
		if err != nil {
			t.rollbackOp()
			return err
		}
		if opts.NoCOW {
			baseInode.Flags |= InodeNoDataCow | InodeNoDataSum
			if err := fsTree.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(baseInode)); err != nil {
				t.rollbackOp()
				return err
			}
		}
		t.commitOp()
		fs.dirtyMetaOps++
	}
	if len(data) > 0 {
		df := fs.getOrCreateDirtyFileLocked(parent.subvolID, ino, baseInode)
		if opts.HasCompress {
			df.hasCompressOverride = true
			df.compressOverride = opts.Compress
		}
		fs.addDirtyBytesLocked(df.write(0, data, now))
	}
	return fs.maybeAutoCommitLocked()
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
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return 0, ErrReadOnlyFS
	}
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return 0, err
	}
	if r.item.IsDir() {
		return 0, fmt.Errorf("%w: %s", ErrIsDir, p)
	}
	if _, err := fs.writeInodeBufferedLocked(r.subvolID, r.ino, r.item, data, uint64(off)); err != nil {
		return 0, err
	}
	return len(data), nil
}

// WriteAtByIno writes data directly to (subvolID, ino) without path resolution.
func (fs *FS) WriteAtByIno(subvolID, ino uint64, data []byte, off int64) (int, error) {
	n, _, err := fs.WriteAtByInoReturnInfo(subvolID, ino, "", data, off)
	return n, err
}

// WriteAtByInoReturnInfo writes data directly to (subvolID, ino) and returns updated FileInfo under one lock.
func (fs *FS) WriteAtByInoReturnInfo(subvolID, ino uint64, name string, data []byte, off int64) (int, FileInfo, error) {
	if off < 0 {
		return 0, FileInfo{}, fmt.Errorf("btrfs: negative write offset %d", off)
	}
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.commitBroken {
		return 0, FileInfo{}, fs.commitBrokenErr
	}
	if fs.wbErr != nil {
		return 0, FileInfo{}, fs.wbErr
	}
	if fs.readOnly {
		return 0, FileInfo{}, ErrReadOnlyFS
	}
	if ri, ok := fs.subvols[subvolID]; !ok {
		return 0, FileInfo{}, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	} else if ri.Flags&RootSubvolReadOnly != 0 {
		return 0, FileInfo{}, fmt.Errorf("%w: subvolume %d is read-only", ErrReadOnlyFS, subvolID)
	}
	k := inodeKey{subvolID: subvolID, ino: ino}
	if df, ok := fs.dirtyFiles[k]; ok && df.hasBase {
		if len(data) > 0 {
			if fs.simpleQuotaEnabled {
				if err := fs.checkQuotaLimitLocked(subvolID, alignUp(uint64(len(data)), uint64(fs.sb.SectorSize))); err != nil {
					return 0, FileInfo{}, err
				}
			}
			now := TimespecFromTime(time.Now().UTC())
			fs.addDirtyBytesLocked(df.write(uint64(off), data, now))
		}
		live := df.liveInode()
		if err := fs.maybeAutoCommitLocked(); err != nil {
			return 0, FileInfo{}, err
		}
		return len(data), fileInfoFromResolved(resolvedInode{subvolID: subvolID, ino: ino, name: name, item: live}), nil
	}
	in, err := fs.getInode(subvolID, ino)
	if err != nil {
		return 0, FileInfo{}, err
	}
	if in.IsDir() {
		return 0, FileInfo{}, ErrIsDir
	}
	if len(data) == 0 {
		return 0, fileInfoFromResolved(resolvedInode{subvolID: subvolID, ino: ino, name: name, item: in}), nil
	}
	live, err := fs.writeInodeBufferedLocked(subvolID, ino, in, data, uint64(off))
	if err != nil {
		return 0, FileInfo{}, err
	}
	return len(data), fileInfoFromResolved(resolvedInode{subvolID: subvolID, ino: ino, name: name, item: live}), nil
}

func (fs *FS) writeInodeBufferedLocked(subvolID, ino uint64, curInode InodeItem, data []byte, off uint64) (InodeItem, error) {
	if curInode.Flags&InodeROVerity != 0 {
		return InodeItem{}, fmt.Errorf("%w: inode %d is protected by fs-verity", ErrReadOnlyFS, ino)
	}
	if ri, ok := fs.subvols[subvolID]; !ok {
		return InodeItem{}, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	} else if ri.Flags&RootSubvolReadOnly != 0 {
		return InodeItem{}, fmt.Errorf("%w: subvolume %d is read-only", ErrReadOnlyFS, subvolID)
	}
	if fs.simpleQuotaEnabled && len(data) > 0 {
		if err := fs.checkQuotaLimitLocked(subvolID, alignUp(uint64(len(data)), uint64(fs.sb.SectorSize))); err != nil {
			return InodeItem{}, err
		}
	}
	now := TimespecFromTime(time.Now().UTC())
	df := fs.getOrCreateDirtyFileLocked(subvolID, ino, curInode)
	fs.addDirtyBytesLocked(df.write(off, data, now))
	live := df.liveInode()
	if err := fs.maybeAutoCommitLocked(); err != nil {
		return InodeItem{}, err
	}
	return live, nil
}

// Truncate resizes regular file p to size bytes (shrinking frees tail extents; growing zero-extends).
func (fs *FS) Truncate(p string, size uint64) error {
	return fs.TruncateInSubvol(fs.defaultSubvol, p, size)
}

func (fs *FS) TruncateInSubvol(subvolID uint64, p string, size uint64) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return err
	}
	if r.item.IsDir() {
		return fmt.Errorf("%w: %s", ErrIsDir, p)
	}
	return fs.truncateInodeBufferedLocked(r.subvolID, r.ino, r.item, size)
}

// TruncateByIno resizes regular file (subvolID, ino) directly without path resolution.
func (fs *FS) TruncateByIno(subvolID, ino, size uint64) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	in, err := fs.getInode(subvolID, ino)
	if err != nil {
		return err
	}
	if in.IsDir() {
		return ErrIsDir
	}
	return fs.truncateInodeBufferedLocked(subvolID, ino, in, size)
}

func (fs *FS) truncateInodeBufferedLocked(subvolID, ino uint64, curInode InodeItem, newSize uint64) error {
	if curInode.Flags&InodeROVerity != 0 {
		return fmt.Errorf("%w: inode %d is protected by fs-verity", ErrReadOnlyFS, ino)
	}
	if ri, ok := fs.subvols[subvolID]; !ok {
		return fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	} else if ri.Flags&RootSubvolReadOnly != 0 {
		return fmt.Errorf("%w: subvolume %d is read-only", ErrReadOnlyFS, subvolID)
	}
	if newSize == curInode.Size {
		return nil
	}
	now := TimespecFromTime(time.Now().UTC())
	df := fs.getOrCreateDirtyFileLocked(subvolID, ino, curInode)
	fs.addDirtyBytesLocked(df.truncate(newSize, now))
	return fs.maybeAutoCommitLocked()
}

// Mkdir creates a new directory at p.
func (fs *FS) Mkdir(p string, mode uint32) error {
	_, err := fs.MkdirInSubvolReturnInfo(fs.defaultSubvol, p, mode)
	return err
}

func (fs *FS) MkdirInSubvol(subvolID uint64, p string, mode uint32) error {
	_, err := fs.MkdirInSubvolReturnInfo(subvolID, p, mode)
	return err
}

// MkdirReturnInfo creates a new directory at p and returns its FileInfo under one lock.
func (fs *FS) MkdirReturnInfo(p string, mode uint32) (FileInfo, error) {
	return fs.MkdirInSubvolReturnInfo(fs.defaultSubvol, p, mode)
}

func (fs *FS) MkdirInSubvolReturnInfo(subvolID uint64, p string, mode uint32) (FileInfo, error) {
	if mode == 0 {
		mode = defaultDirMode
	} else {
		mode = ModeDir | (mode & 0o7777)
	}
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return FileInfo{}, ErrReadOnlyFS
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return FileInfo{}, err
	}
	parent, name, err := t.resolveParent(subvolID, p)
	if err != nil {
		return FileInfo{}, err
	}
	fsTree, err := t.tree(parent.subvolID)
	if err != nil {
		return FileInfo{}, err
	}
	if _, found, err := t.lookupInDirTx(fsTree, parent.ino, name); err != nil {
		return FileInfo{}, err
	} else if found {
		return FileInfo{}, fmt.Errorf("%w: %s", ErrExist, p)
	}
	now := TimespecFromTime(time.Now().UTC())
	t.beginOp()
	ino, in, err := t.createInodeInDir(fsTree, parent.ino, name, mode, FTDir, now)
	if err != nil {
		t.rollbackOp()
		return FileInfo{}, err
	}
	t.commitOp()
	fs.dirtyMetaOps++
	if err := fs.maybeAutoCommitLocked(); err != nil {
		return FileInfo{}, err
	}
	return fileInfoFromResolved(resolvedInode{subvolID: parent.subvolID, ino: ino, name: name, item: in}), nil
}

// Symlink creates a symbolic link at linkPath pointing to target.
func (fs *FS) Symlink(target, linkPath string) error {
	return fs.SymlinkInSubvol(fs.defaultSubvol, target, linkPath)
}

func (fs *FS) SymlinkInSubvol(subvolID uint64, target, linkPath string) error {
	if uint64(len(target)) >= uint64(fs.sb.SectorSize) {
		return fmt.Errorf("btrfs: symlink target too long (%d bytes)", len(target))
	}
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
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
	t.beginOp()
	ino, in, err := t.createInodeInDir(fsTree, parent.ino, name, ModeSymlink|0o777, FTSymlink, now)
	if err != nil {
		t.rollbackOp()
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
		t.rollbackOp()
		return err
	}
	in.Size = uint64(len(targetBytes))
	in.NBytes = uint64(len(targetBytes))
	if err := fsTree.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
		t.rollbackOp()
		return err
	}
	t.commitOp()
	fs.dirtyMetaOps++
	return fs.maybeAutoCommitLocked()
}

// Remove deletes a file, symlink, or empty directory at p.
func (fs *FS) Remove(p string) error {
	return fs.RemoveInSubvol(fs.defaultSubvol, p)
}

func (fs *FS) RemoveInSubvol(subvolID uint64, p string) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	parent, name, err := t.resolveParent(subvolID, p)
	if err != nil {
		return err
	}
	fsTree, err := t.tree(parent.subvolID)
	if err != nil {
		return err
	}
	now := TimespecFromTime(time.Now().UTC())
	t.beginOp()
	if err := t.unlinkInDirTx(parent.subvolID, fsTree, parent.ino, name, now); err != nil {
		t.rollbackOp()
		return err
	}
	t.commitOp()
	fs.dirtyMetaOps++
	return fs.maybeAutoCommitLocked()
}

// RemoveKeepOrphan detaches the directory entry at p. If the inode's NLink drops to 0 AND
// keepOrphan is true (e.g. another WinFsp handle still holds the inode open under POSIX unlink
// semantics), the inode's INODE_ITEM, extents, xattrs, and dirtyFile remain alive with NLink=0
// (preventing inode number reuse) until the caller invokes ReleaseOrphanInode on final Close.
func (fs *FS) RemoveKeepOrphan(p string, keepOrphan bool) (subvolID, ino uint64, keptOrphan bool, err error) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return 0, 0, false, ErrReadOnlyFS
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return 0, 0, false, err
	}
	parent, name, err := t.resolveParent(fs.defaultSubvol, p)
	if err != nil {
		return 0, 0, false, err
	}
	fsTree, err := t.tree(parent.subvolID)
	if err != nil {
		return 0, 0, false, err
	}
	now := TimespecFromTime(time.Now().UTC())
	t.beginOp()
	childIno, orphan, err := t.unlinkInDirMaybeOrphanTx(parent.subvolID, fsTree, parent.ino, name, now, keepOrphan)
	if err != nil {
		t.rollbackOp()
		return 0, 0, false, err
	}
	t.commitOp()
	fs.dirtyMetaOps++
	if err := fs.maybeAutoCommitLocked(); err != nil {
		return 0, 0, false, err
	}
	return parent.subvolID, childIno, orphan, nil
}

// ReleaseOrphanInode permanently deletes a previously unlinked NLink==0 orphan inode,
// reclaiming its extents, xattrs, and INODE_ITEM cleanly (called on last Close / unmount).
func (fs *FS) ReleaseOrphanInode(subvolID, ino uint64) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return nil
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	fsTree, err := t.tree(subvolID)
	if err != nil {
		return err
	}
	in, err := t.getInodeTx(fsTree, ino)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			return nil
		}
		return err
	}
	if in.NLink > 0 {
		return nil
	}
	t.beginOp()
	if err := t.destroyInodeItemsTx(subvolID, fsTree, ino); err != nil {
		t.rollbackOp()
		return err
	}
	t.commitOp()
	fs.dirtyMetaOps++
	return fs.maybeAutoCommitLocked()
}

// RenameKeepOrphan moves oldPath to newPath; if newPath exists and keepReplacedOrphan is true
// (an open handle references the target), the replaced target inode is detached as an NLink=0
// orphan until ReleaseOrphanInode is called on its final Close.
func (fs *FS) RenameKeepOrphan(oldPath, newPath string, keepReplacedOrphan bool) (replacedSubvol, replacedIno uint64, keptOrphan bool, err error) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return 0, 0, false, ErrReadOnlyFS
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return 0, 0, false, err
	}
	oldParent, oldName, err := t.resolveParent(fs.defaultSubvol, oldPath)
	if err != nil {
		return 0, 0, false, err
	}
	newParent, newName, err := t.resolveParent(fs.defaultSubvol, newPath)
	if err != nil {
		return 0, 0, false, err
	}
	if oldParent.subvolID != newParent.subvolID {
		return 0, 0, false, fmt.Errorf("%w: cross-subvolume rename", ErrUnsupported)
	}
	if oldParent.ino == newParent.ino && oldName == newName {
		return 0, 0, false, nil
	}

	subvol := oldParent.subvolID
	fsTree, err := t.tree(subvol)
	if err != nil {
		return 0, 0, false, err
	}
	srcDI, found, err := t.lookupInDirTx(fsTree, oldParent.ino, oldName)
	if err != nil {
		return 0, 0, false, err
	}
	if !found {
		return 0, 0, false, fmt.Errorf("%w: %s", ErrNotFound, oldPath)
	}
	if srcDI.Location.Type == RootItemKey {
		return 0, 0, false, fmt.Errorf("%w: renaming subvolumes", ErrUnsupported)
	}
	srcIno := srcDI.Location.ObjectID
	srcInode, err := t.getInodeTx(fsTree, srcIno)
	if err != nil {
		return 0, 0, false, err
	}
	if srcInode.IsDir() {
		cur := newParent.ino
		rootDirID := t.fs.subvols[subvol].RootDirID
		visited := make(map[uint64]struct{})
		for {
			if cur == srcIno {
				return 0, 0, false, fmt.Errorf("%w: cannot move directory %q into its own descendant %q", ErrInvalidPath, oldPath, newPath)
			}
			if cur == rootDirID {
				break
			}
			if _, seen := visited[cur]; seen {
				return 0, 0, false, fmt.Errorf("btrfs: corrupt directory cycle detected while checking ancestry of %q (ino=%d)", newPath, cur)
			}
			visited[cur] = struct{}{}
			pIno, ok, perr := t.parentOfDirTx(fsTree, cur)
			if perr != nil {
				return 0, 0, false, fmt.Errorf("btrfs: failed to verify directory ancestry for %q: %w", newPath, perr)
			}
			if !ok || pIno == cur {
				return 0, 0, false, fmt.Errorf("btrfs: corrupt directory ancestry for %q", newPath)
			}
			cur = pIno
		}
	}

	now := TimespecFromTime(time.Now().UTC())
	t.beginOp()
	if dstDI, dstFound, err := t.lookupInDirTx(fsTree, newParent.ino, newName); err != nil {
		t.rollbackOp()
		return 0, 0, false, err
	} else if dstFound {
		if dstDI.Location.Type == RootItemKey {
			t.rollbackOp()
			return 0, 0, false, fmt.Errorf("%w: overwriting subvolume", ErrUnsupported)
		}
		dstIno := dstDI.Location.ObjectID
		if dstIno == srcIno {
			t.commitOp()
			return 0, 0, false, nil
		}
		dstInode, err := t.getInodeTx(fsTree, dstIno)
		if err != nil {
			t.rollbackOp()
			return 0, 0, false, err
		}
		if srcInode.IsDir() && !dstInode.IsDir() {
			t.rollbackOp()
			return 0, 0, false, fmt.Errorf("%w: %s", ErrNotDir, newPath)
		}
		if !srcInode.IsDir() && dstInode.IsDir() {
			t.rollbackOp()
			return 0, 0, false, fmt.Errorf("%w: %s", ErrIsDir, newPath)
		}
		delIno, orphan, uerr := t.unlinkInDirMaybeOrphanTx(subvol, fsTree, newParent.ino, newName, now, keepReplacedOrphan)
		if uerr != nil {
			t.rollbackOp()
			return 0, 0, false, uerr
		}
		if orphan {
			replacedSubvol = subvol
			replacedIno = delIno
			keptOrphan = true
		}
	}
	if _, _, err := t.detachDirEntryTx(fsTree, oldParent.ino, oldName, now); err != nil {
		t.rollbackOp()
		return 0, 0, false, err
	}
	if err := t.attachDirEntryTx(fsTree, newParent.ino, newName, srcIno, srcDI.Type, now); err != nil {
		t.rollbackOp()
		return 0, 0, false, err
	}
	srcInode, err = t.getInodeTx(fsTree, srcIno)
	if err != nil {
		t.rollbackOp()
		return 0, 0, false, err
	}
	srcInode.CTime = now
	srcInode.TransID = t.gen
	srcInode.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: srcIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(srcInode)); err != nil {
		t.rollbackOp()
		return 0, 0, false, err
	}
	t.commitOp()
	if df, ok := fs.dirtyFiles[inodeKey{subvolID: subvol, ino: srcIno}]; ok {
		df.ctime = now
		df.hasTimes = true
	}
	fs.dirtyMetaOps++
	if err := fs.maybeAutoCommitLocked(); err != nil {
		return 0, 0, false, err
	}
	return replacedSubvol, replacedIno, keptOrphan, nil
}

// Rename moves oldPath to newPath (same directory or cross-directory within the same subvolume),
// atomically replacing an existing target file or empty target directory.
func (fs *FS) Rename(oldPath, newPath string) error {
	return fs.RenameInSubvol(fs.defaultSubvol, oldPath, newPath)
}

func (fs *FS) RenameInSubvol(subvolID uint64, oldPath, newPath string) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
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

	if srcInode.IsDir() {
		cur := newParent.ino
		rootDirID := t.fs.subvols[subvol].RootDirID
		visited := make(map[uint64]struct{})
		for {
			if cur == srcIno {
				return fmt.Errorf("%w: cannot move directory %q into its own descendant %q", ErrInvalidPath, oldPath, newPath)
			}
			if cur == rootDirID {
				break
			}
			if _, seen := visited[cur]; seen {
				return fmt.Errorf("btrfs: corrupt directory cycle detected while checking ancestry of %q (ino=%d)", newPath, cur)
			}
			visited[cur] = struct{}{}
			pIno, ok, perr := t.parentOfDirTx(fsTree, cur)
			if perr != nil {
				return fmt.Errorf("btrfs: failed to verify directory ancestry for %q: %w", newPath, perr)
			}
			if !ok || pIno == cur {
				return fmt.Errorf("btrfs: corrupt directory ancestry for %q (ino=%d does not reach subvol root %d)", newPath, cur, rootDirID)
			}
			cur = pIno
		}
	}

	now := TimespecFromTime(time.Now().UTC())

	t.beginOp()
	if dstDI, dstFound, err := t.lookupInDirTx(fsTree, newParent.ino, newName); err != nil {
		t.rollbackOp()
		return err
	} else if dstFound {
		if dstDI.Location.Type == RootItemKey {
			t.rollbackOp()
			return fmt.Errorf("%w: overwriting subvolume", ErrUnsupported)
		}
		dstIno := dstDI.Location.ObjectID
		if dstIno == srcIno {
			t.commitOp()
			return nil
		}
		dstInode, err := t.getInodeTx(fsTree, dstIno)
		if err != nil {
			t.rollbackOp()
			return err
		}
		if srcInode.IsDir() && !dstInode.IsDir() {
			t.rollbackOp()
			return fmt.Errorf("%w: %s", ErrNotDir, newPath)
		}
		if !srcInode.IsDir() && dstInode.IsDir() {
			t.rollbackOp()
			return fmt.Errorf("%w: %s", ErrIsDir, newPath)
		}
		if err := t.unlinkInDirTx(subvol, fsTree, newParent.ino, newName, now); err != nil {
			t.rollbackOp()
			return err
		}
	}

	if _, _, err := t.detachDirEntryTx(fsTree, oldParent.ino, oldName, now); err != nil {
		t.rollbackOp()
		return err
	}
	if err := t.attachDirEntryTx(fsTree, newParent.ino, newName, srcIno, srcDI.Type, now); err != nil {
		t.rollbackOp()
		return err
	}
	srcInode, err = t.getInodeTx(fsTree, srcIno)
	if err != nil {
		t.rollbackOp()
		return err
	}
	srcInode.CTime = now
	srcInode.TransID = t.gen
	srcInode.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: srcIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(srcInode)); err != nil {
		t.rollbackOp()
		return err
	}
	t.commitOp()
	if df, ok := fs.dirtyFiles[inodeKey{subvolID: subvol, ino: srcIno}]; ok {
		df.ctime = now
		df.hasTimes = true
	}
	fs.dirtyMetaOps++
	return fs.maybeAutoCommitLocked()
}

// SetTimes updates atime, mtime, and ctime on path p (zero time.Time leaves that timestamp unchanged).
func (fs *FS) SetTimes(p string, atime, mtime, ctime time.Time) error {
	return fs.SetTimesInSubvol(fs.defaultSubvol, p, atime, mtime, ctime)
}

func (fs *FS) SetTimesInSubvol(subvolID uint64, p string, atime, mtime, ctime time.Time) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return err
	}
	if r.isEmptySubvolStub {
		return fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
	}
	return fs.setTimesByInoLocked(r.subvolID, r.ino, atime, mtime, ctime)
}

// SetTimesByIno updates timestamps directly by (subvolID, ino).
func (fs *FS) SetTimesByIno(subvolID, ino uint64, atime, mtime, ctime time.Time) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	if ino == emptySubvolDirObjectID {
		return fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
	}
	return fs.setTimesByInoLocked(subvolID, ino, atime, mtime, ctime)
}

func (fs *FS) setTimesByInoLocked(subvolID, ino uint64, atime, mtime, ctime time.Time) error {
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	fsTree, err := t.tree(subvolID)
	if err != nil {
		return err
	}
	in, err := t.getInodeTx(fsTree, ino)
	if err != nil {
		return err
	}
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
	if err := fsTree.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
		return err
	}
	if df, ok := fs.dirtyFiles[inodeKey{subvolID: subvolID, ino: ino}]; ok {
		df.baseInode.ATime = in.ATime
		if !mtime.IsZero() {
			df.mtime = in.MTime
			df.baseInode.MTime = in.MTime
		}
		df.ctime = in.CTime
		df.baseInode.CTime = in.CTime
		df.hasTimes = true
	}
	fs.dirtyMetaOps++
	return fs.maybeAutoCommitLocked()
}

// Chmod updates POSIX permission bits (0o7777) while preserving file type bits.
func (fs *FS) Chmod(p string, perm uint32) error {
	return fs.ChmodInSubvol(fs.defaultSubvol, p, perm)
}

func (fs *FS) ChmodInSubvol(subvolID uint64, p string, perm uint32) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return err
	}
	if r.isEmptySubvolStub {
		return fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
	}
	return fs.chmodByInoLocked(r.subvolID, r.ino, perm)
}

// ChmodByIno updates POSIX permission bits directly by (subvolID, ino).
func (fs *FS) ChmodByIno(subvolID, ino uint64, perm uint32) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return ErrReadOnlyFS
	}
	if ino == emptySubvolDirObjectID {
		return fmt.Errorf("%w: empty subvol stub", ErrReadOnlyFS)
	}
	return fs.chmodByInoLocked(subvolID, ino, perm)
}

func (fs *FS) chmodByInoLocked(subvolID, ino uint64, perm uint32) error {
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	fsTree, err := t.tree(subvolID)
	if err != nil {
		return err
	}
	in, err := t.getInodeTx(fsTree, ino)
	if err != nil {
		return err
	}
	in.Mode = (in.Mode & ModeTypeMask) | (perm & 0o7777)
	in.CTime = TimespecFromTime(time.Now().UTC())
	in.TransID = t.gen
	in.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
		return err
	}
	if df, ok := fs.dirtyFiles[inodeKey{subvolID: subvolID, ino: ino}]; ok {
		df.baseInode.Mode = in.Mode
		df.ctime = in.CTime
		df.baseInode.CTime = in.CTime
		df.hasTimes = true
	}
	fs.dirtyMetaOps++
	return fs.maybeAutoCommitLocked()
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

func (t *tx) parentOfDirTx(ct *cowTree, dirIno uint64) (uint64, bool, error) {
	minKey := DiskKey{ObjectID: dirIno, Type: InodeRefKey, Offset: 0}
	maxKey := DiskKey{ObjectID: dirIno, Type: InodeRefKey, Offset: math.MaxUint64}
	var parent uint64
	var ok bool
	err := ct.ScanRange(minKey, maxKey, func(item LeafItem) error {
		parent = item.Key.Offset
		ok = true
		return errStopScan
	})
	if err != nil {
		return 0, false, err
	}
	return parent, ok, nil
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

func (t *tx) createInodeInDir(ct *cowTree, parentIno uint64, name string, mode uint32, ftype uint8, now Timespec) (uint64, InodeItem, error) {
	ino, err := t.allocInodeNumberTx(ct)
	if err != nil {
		return 0, InodeItem{}, err
	}
	var inheritedFlags uint64
	if parentInode, perr := t.getInodeTx(ct, parentIno); perr == nil {
		inheritedFlags = parentInode.Flags & (InodeNoDataCow | InodeNoDataSum | InodeNoCompress)
	}
	// In Btrfs, both regular files and directories start with nlink = 1.
	newInode := InodeItem{
		Generation: t.gen,
		TransID:    t.gen,
		Size:       0,
		NBytes:     0,
		NLink:      1,
		Mode:       mode,
		Flags:      inheritedFlags,
		Sequence:   1,
		ATime:      now,
		CTime:      now,
		MTime:      now,
		OTime:      now,
	}
	if err := ct.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(newInode)); err != nil {
		return 0, InodeItem{}, err
	}
	if err := t.attachDirEntryTx(ct, parentIno, name, ino, ftype, now); err != nil {
		return 0, InodeItem{}, err
	}
	// Newly created inodes have zero xattrs; seed the cache to eliminate B-tree xattr scans on hot creates.
	t.fs.xattrCacheSet(inodeKey{subvolID: ct.owner, ino: ino}, emptyXattrs)
	return ino, newInode, nil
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

	// 3. INODE_REF (spill to INODE_EXTREF when INODE_REF payload would exceed 2048 bytes)
	refKey := DiskKey{ObjectID: childIno, Type: InodeRefKey, Offset: parentIno}
	var refs []InodeRef
	existingLen := 0
	if item, found, err := ct.Get(refKey); err != nil {
		return err
	} else if found {
		existingLen = len(item.Data)
		refs, err = ParseInodeRefs(item.Data)
		if err != nil {
			return err
		}
	}
	if existingLen+InodeRefHdrSize+len(name) <= 2048 {
		refs = append(refs, InodeRef{Index: dirIdx, Name: name})
		if err := ct.Put(refKey, MarshalInodeRefs(refs)); err != nil {
			return err
		}
	} else {
		extKey := DiskKey{ObjectID: childIno, Type: InodeExtRefKey, Offset: ExtRefHash(parentIno, []byte(name))}
		var extRefs []InodeExtRef
		if item, found, err := ct.Get(extKey); err != nil {
			return err
		} else if found {
			extRefs, err = ParseInodeExtRefs(item.Data)
			if err != nil {
				return err
			}
		}
		extRefs = append(extRefs, InodeExtRef{ParentObjectID: parentIno, Index: dirIdx, Name: name})
		if err := ct.Put(extKey, MarshalInodeExtRefs(extRefs)); err != nil {
			return err
		}
		t.usedExtRef = true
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
	if err := ct.Put(DiskKey{ObjectID: parentIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(parentInode)); err != nil {
		return err
	}
	t.fs.dirLowerAdd(ct.owner, parentIno, name)
	return nil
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

	if !foundIdx {
		// Check INODE_EXTREF_KEY before falling back to scanning DIR_INDEX.
		extKey := DiskKey{ObjectID: childIno, Type: InodeExtRefKey, Offset: ExtRefHash(parentIno, []byte(name))}
		if extItem, ok, err := ct.Get(extKey); err != nil {
			return 0, 0, err
		} else if ok {
			extRefs, err := ParseInodeExtRefs(extItem.Data)
			if err != nil {
				return 0, 0, err
			}
			var remExt []InodeExtRef
			for _, er := range extRefs {
				if er.ParentObjectID == parentIno && er.Name == name && !foundIdx {
					dirIdx = er.Index
					foundIdx = true
				} else {
					remExt = append(remExt, er)
				}
			}
			if foundIdx {
				if len(remExt) == 0 {
					if _, err := ct.Delete(extKey); err != nil {
						return 0, 0, err
					}
				} else {
					if err := ct.Put(extKey, MarshalInodeExtRefs(remExt)); err != nil {
						return 0, 0, err
					}
				}
			}
		}
	}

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
	t.fs.dirLowerInvalidate(ct.owner, parentIno)
	return childIno, target.Type, nil
}

func (t *tx) unlinkInDirTx(subvolID uint64, ct *cowTree, parentIno uint64, name string, now Timespec) error {
	_, _, err := t.unlinkInDirMaybeOrphanTx(subvolID, ct, parentIno, name, now, false)
	return err
}

func (t *tx) unlinkInDirMaybeOrphanTx(subvolID uint64, ct *cowTree, parentIno uint64, name string, now Timespec, keepOrphan bool) (uint64, bool, error) {
	// Pre-check directory emptiness before mutating parent.
	di, found, err := t.lookupInDirTx(ct, parentIno, name)
	if err != nil {
		return 0, false, err
	}
	if !found {
		return 0, false, fmt.Errorf("%w: %s", ErrNotFound, name)
	}
	if di.Location.Type == RootItemKey {
		return 0, false, fmt.Errorf("%w: cannot remove subvolume via Remove", ErrUnsupported)
	}
	childIno := di.Location.ObjectID
	childInode, err := t.getInodeTx(ct, childIno)
	if err != nil {
		return 0, false, err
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
			return 0, false, err
		}
		if hasChild {
			return 0, false, fmt.Errorf("%w: %s", ErrNotEmpty, name)
		}
	}

	if _, _, err := t.detachDirEntryTx(ct, parentIno, name, now); err != nil {
		return 0, false, err
	}

	if childInode.NLink > 1 {
		childInode.NLink--
		childInode.CTime = now
		childInode.TransID = t.gen
		childInode.Sequence++
		if err := ct.Put(DiskKey{ObjectID: childIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(childInode)); err != nil {
			return 0, false, err
		}
		return childIno, false, nil
	}

	if keepOrphan && !childInode.IsDir() {
		// Keep orphan inode, extents, xattrs, and dirtyFile intact with NLink=0 until final Close.
		childInode.NLink = 0
		childInode.CTime = now
		childInode.TransID = t.gen
		childInode.Sequence++
		if err := ct.Put(DiskKey{ObjectID: childIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(childInode)); err != nil {
			return 0, false, err
		}
		return childIno, true, nil
	}

	if err := t.destroyInodeItemsTx(subvolID, ct, childIno); err != nil {
		return 0, false, err
	}
	return childIno, false, nil
}

func (t *tx) destroyInodeItemsTx(subvolID uint64, ct *cowTree, childIno uint64) error {
	// NLink reached 0: discard any buffered writeback data and free all on-disk file extents.
	t.fs.dropDirtyFileLocked(subvolID, childIno)
	t.fs.xattrCacheInvalidate(inodeKey{subvolID: subvolID, ino: childIno})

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

// overlappingExtentsTx returns only EXTENT_DATA items overlapping [start, end) in O(log N + K).
func (t *tx) overlappingExtentsTx(ct *cowTree, ino, start, end uint64) ([]FileExtent, error) {
	var list []FileExtent
	if prev, ok, err := ct.SearchLower(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: start}); err != nil {
		return nil, err
	} else if ok && prev.Key.ObjectID == ino && prev.Key.Type == ExtentDataKey {
		fe, err := ParseFileExtent(prev.Key.Offset, prev.Data)
		if err != nil {
			return nil, err
		}
		if fe.FileOffset+fe.NumBytes > start {
			list = append(list, fe)
		}
	}
	scanStart := start + 1
	if len(list) == 0 {
		scanStart = start
	}
	if end > scanStart {
		minKey := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: scanStart}
		maxKey := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: end - 1}
		if err := ct.ScanRange(minKey, maxKey, func(item LeafItem) error {
			fe, err := ParseFileExtent(item.Key.Offset, item.Data)
			if err != nil {
				return err
			}
			list = append(list, fe)
			return nil
		}); err != nil {
			return nil, err
		}
	}
	return list, nil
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

	extents, err := t.overlappingExtentsTx(ct, ino, off, endOff)
	if err != nil {
		return nil, err
	}

	readExtentBuf := func(logical uint64, buf []byte) error {
		// Check pendingDataIO in reverse so latest writes within this tx match immediately.
		for i := len(t.pendingDataIO) - 1; i >= 0; i-- {
			dw := t.pendingDataIO[i]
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

func (t *tx) promoteInlineToRegularTx(subvolID uint64, ct *cowTree, ino uint64, inode *InodeItem) error {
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
	if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}, MarshalFileExtent(regFE)); err != nil {
		return err
	}
	inode.NBytes = sectorSize
	return nil
}

func (t *tx) writeInodeDataTx(subvolID uint64, ct *cowTree, ino uint64, data []byte, off uint64, now Timespec, compressAlgo uint8) error {
	inode, err := t.getInodeTx(ct, ino)
	if err != nil {
		return err
	}
	newSize := max(inode.Size, off+uint64(len(data)))
	maxInline := t.fs.maxInlineSize()
	sectorSize := uint64(t.fs.sb.SectorSize)

	// Respect INODE_NOCOMPRESS and INODE_NODATACOW (neither uses compression).
	if inode.Flags&(InodeNoCompress|InodeNoDataCow) != 0 {
		compressAlgo = CompressNone
	}
	noCOW := (inode.Flags & InodeNoDataCow) != 0

	var firstExt *FileExtent
	if item0, found0, err := ct.Get(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}); err != nil {
		return err
	} else if found0 {
		fe0, err := ParseFileExtent(0, item0.Data)
		if err != nil {
			return err
		}
		firstExt = &fe0
	}

	// Inline fast path: fits in maxInline AND file has no regular/sparse extents (skip inline for NOCOW files).
	if !noCOW && newSize <= maxInline {
		hasAnyExtent := firstExt != nil
		if !hasAnyExtent {
			if last, ok, err := ct.SearchLower(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: math.MaxUint64}); err != nil {
				return err
			} else if ok && last.Key.ObjectID == ino && last.Key.Type == ExtentDataKey {
				hasAnyExtent = true
			}
		}
		if !hasAnyExtent || (firstExt != nil && firstExt.Type == FileExtentInline) {
			buf := make([]byte, newSize)
			if firstExt != nil {
				plain := firstExt.InlineData
				if firstExt.Compression != CompressNone {
					plain, err = DecompressExtent(firstExt.Compression, firstExt.InlineData, int(firstExt.RamBytes), int(sectorSize))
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
	}

	if firstExt != nil && firstExt.Type == FileExtentInline {
		if err := t.promoteInlineToRegularTx(subvolID, ct, ino, &inode); err != nil {
			return err
		}
	}

	winStart := (off / sectorSize) * sectorSize
	winEnd := alignUp(off+uint64(len(data)), sectorSize)
	winLen := winEnd - winStart

	exts, err := t.overlappingExtentsTx(ct, ino, winStart, winEnd)
	if err != nil {
		return err
	}

	var winBuf []byte
	if winStart == off && uint64(len(data)) == winLen {
		// Sector-aligned full window write: reuse data directly with zero allocation or copy.
		winBuf = data
	} else {
		winBuf = make([]byte, winLen)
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
		copy(winBuf[off-winStart:], data)
	}

	// NOCOW in-place overwrite fast path: ONLY allowed when BOTH the entire B-tree ancestor path
	// down to this extent's leaf is exclusively owned by ct.owner (never shared with any snapshot)
	// AND the physical data extent itself has refcount == 1! Otherwise fall back to full COW.
	if noCOW && len(exts) == 1 {
		fe := exts[0]
		extStart := fe.FileOffset
		extEnd := fe.FileOffset + fe.NumBytes
		if fe.Type == FileExtentReg && fe.DiskBytenr != 0 && fe.Compression == CompressNone &&
			extStart <= winStart && extEnd >= winEnd {
			pathExcl, perr := ct.isLeafPathExclusive(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: fe.FileOffset})
			if perr != nil {
				return perr
			}
			var refs uint64
			if pathExcl {
				refs, perr = t.inspectDataExtentRefs(fe.DiskBytenr, fe.DiskNumBytes)
				if perr != nil {
					return perr
				}
			}
			if pathExcl && refs == 1 {
				logicalAddr := fe.DiskBytenr + fe.Offset + (winStart - extStart)
				cp := make([]byte, len(winBuf))
				copy(cp, winBuf)
				t.pendingDataIO = append(t.pendingDataIO, dataWrite{logical: logicalAddr, data: cp})
				if (inode.Flags & InodeNoDataSum) == 0 {
					csumSz, err := CsumSize(t.fs.sb.CsumType)
					if err != nil {
						return err
					}
					numSectors := int(winLen / sectorSize)
					csums := make([]byte, numSectors*csumSz)
					for i := 0; i < numSectors; i++ {
						sum, _, err := ComputeCsum(t.fs.sb.CsumType, cp[uint64(i)*sectorSize:uint64(i+1)*sectorSize])
						if err != nil {
							return err
						}
						copy(csums[i*csumSz:(i+1)*csumSz], sum[:csumSz])
					}
					t.csumWrites = append(t.csumWrites, csumWrite{logical: logicalAddr, csums: csums})
				}
				inode.Size = newSize
				inode.TransID = t.gen
				inode.Sequence++
				inode.MTime = now
				inode.CTime = now
				return ct.Put(DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(inode))
			}
		}
	}

	nbytes := inode.NBytes
	for _, fe := range exts {
		extStart := fe.FileOffset
		extEnd := fe.FileOffset + fe.NumBytes
		if extEnd <= winStart || extStart >= winEnd {
			continue
		}
		isRealExtent := (fe.Type == FileExtentReg || fe.Type == FileExtentPrealloc) && fe.DiskBytenr != 0
		if isRealExtent {
			ov := min(extEnd, winEnd) - max(extStart, winStart)
			if nbytes >= ov {
				nbytes -= ov
			} else {
				nbytes = 0
			}
		}

		switch {
		case extStart >= winStart && extEnd <= winEnd:
			if _, err := ct.Delete(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: extStart}); err != nil {
				return err
			}
			if isRealExtent {
				t.queueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolID, ino, extStart-fe.Offset)
			}

		case extStart < winStart && extEnd <= winEnd:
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

	// Allocate new data extents: 128 KiB compressed chunks when compressAlgo != CompressNone,
	// or up to 4 MiB uncompressed extents otherwise.
	withCsum := (inode.Flags & InodeNoDataSum) == 0
	step := maxDataExtent
	if compressAlgo != CompressNone {
		step = MaxCompressedExtentSize
	}
	for pos := uint64(0); pos < winLen; pos += step {
		chunkLen := min(step, winLen-pos)
		fileOff := winStart + pos
		chunk := winBuf[pos : pos+chunkLen]

		if compressAlgo != CompressNone {
			compBytes, compressed, err := CompressExtent(compressAlgo, chunk, int(sectorSize))
			if err != nil {
				return err
			}
			if compressed {
				diskLen := alignUp(uint64(len(compBytes)), sectorSize)
				addr, err := t.allocDataExtent(compBytes, subvolID, ino, fileOff, withCsum)
				if err != nil {
					return err
				}
				t.usedCompressMask |= 1 << compressAlgo
				fe := FileExtent{
					FileOffset:   fileOff,
					Generation:   t.gen,
					RamBytes:     chunkLen,
					Compression:  compressAlgo,
					Type:         FileExtentReg,
					DiskBytenr:   addr,
					DiskNumBytes: diskLen,
					Offset:       0,
					NumBytes:     chunkLen,
				}
				if err := ct.Put(DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: fileOff}, MarshalFileExtent(fe)); err != nil {
					return err
				}
				continue
			}
		}

		addr, err := t.allocDataExtent(chunk, subvolID, ino, fileOff, withCsum)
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
	nbytes += winLen

	inode.Size = newSize
	if err := t.ensureExplicitHolesIfNeededTx(ct, ino, inode.Size); err != nil {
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
		if err := t.promoteInlineToRegularTx(subvolID, ct, ino, &inode); err != nil {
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
			if err := t.writeInodeDataTx(subvolID, ct, ino, zeros, newSize, now, CompressNone); err != nil {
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
