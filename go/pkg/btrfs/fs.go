package btrfs

import (
	"errors"
	"fmt"
	"io"
	"math"
	"path"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

var (
	ErrNotFound     = errors.New("btrfs: not found")
	ErrNotDir       = errors.New("btrfs: not a directory")
	ErrIsDir        = errors.New("btrfs: is a directory")
	ErrExist        = errors.New("btrfs: already exists")
	ErrNotEmpty     = errors.New("btrfs: directory not empty")
	ErrReadOnlyFS   = errors.New("btrfs: filesystem is read-only")
	ErrInvalidPath  = errors.New("btrfs: invalid path")
	ErrNoSpace      = errors.New("btrfs: no space left on device")
	ErrUnsupported  = errors.New("btrfs: unsupported feature")
	ErrNotSymlink   = errors.New("btrfs: not a symlink")
)

const emptySubvolDirObjectID uint64 = 2

// FileInfo describes a file, directory, symlink, or subvolume entry.
type FileInfo struct {
	SubvolID uint64
	Ino      uint64
	Name     string
	Size     uint64
	NBytes   uint64
	NLink    uint32
	UID      uint32
	GID      uint32
	Mode     uint32
	Flags    uint64
	FileType uint8
	ATime    time.Time
	MTime    time.Time
	CTime    time.Time
	OTime    time.Time
}

func (fi FileInfo) IsDir() bool     { return (fi.Mode & ModeTypeMask) == ModeDir }
func (fi FileInfo) IsRegular() bool { return (fi.Mode & ModeTypeMask) == ModeReg }
func (fi FileInfo) IsSymlink() bool { return (fi.Mode & ModeTypeMask) == ModeSymlink }

// DirEntry represents a directory listing entry.
type DirEntry struct {
	Name      string
	Ino       uint64
	SubvolID  uint64 // non-zero if entry crosses into a child subvolume
	FileType  uint8
	IsSubvol  bool
	DirIndex  uint64
}

// DirEntryWithStat bundles a directory entry with its resolved FileInfo (avoids per-entry locking in ReadDirectory).
type DirEntryWithStat struct {
	Entry DirEntry
	Info  FileInfo
}

// SubvolInfo describes a subvolume present in the ROOT_TREE.
type SubvolInfo struct {
	ID         uint64
	ParentID   uint64
	DirID      uint64
	Name       string
	Path       string
	Generation uint64
	ReadOnly   bool
	UUID       [16]byte
	ParentUUID [16]byte
	RootBytenr uint64
	RootLevel  uint8
}

// StatFSInfo contains filesystem capacity and usage statistics.
type StatFSInfo struct {
	TotalBytes uint64
	UsedBytes  uint64
	FreeBytes  uint64
	SectorSize uint32
	NodeSize   uint32
	Label      string
	FSID       [16]byte
	CsumType   uint16
	Generation uint64
}

// VerifyReport summarizes a full filesystem verification pass.
type VerifyReport struct {
	TreeBlocksChecked int
	RootsChecked      int
	FilesChecked      int
	DataSectorsChecked int
}

const (
	defaultDirtyByteLimit uint64 = 32 * 1024 * 1024 // 32 MiB dirty data triggers automatic COW commit
	defaultDirtyMetaLimit int    = 2048             // 2048 dirty metadata ops triggers automatic COW commit
	defaultFlushInterval         = 1 * time.Second  // background writeback flush interval
)

// FS represents an opened Btrfs filesystem (single- or multi-device).
type FS struct {
	mu             sync.RWMutex
	devices        *DeviceSet
	readOnly       bool
	readOnlyForced bool
	readOnlyReason string

	sb            *Superblock
	chunks        *ChunkMap
	chunkTreeUUID [16]byte

	// Cached system tree roots from ROOT_TREE
	extentRoot     RootItem
	devRoot        RootItem
	csumRoot       RootItem
	quotaRoot      RootItem
	hasQuotaTree   bool
	uuidRoot       RootItem
	hasUUIDTree    bool
	freeSpaceRoot  RootItem
	hasFreeSpace   bool
	blockGroupRoot RootItem
	hasBlockGroup  bool
	raidStripeRoot RootItem
	hasRaidStripe  bool

	// Simple quota (squota) cached state (zero overhead when simpleQuotaEnabled == false)
	simpleQuotaEnabled bool
	quotaStatus        QgroupStatus
	qgroupInfos        map[uint64]QgroupInfo
	qgroupLimits       map[uint64]QgroupLimit

	// Subvolume roots keyed by subvolume objectid (5, 256, ...)
	subvols map[uint64]RootItem
	// Valid subvolume mount links from ROOT_BACKREF: (parentSubvol, dirID, name) -> childSubvolID
	subvolLinks   map[subvolLinkKey]uint64
	defaultSubvol uint64

	// Default compression algorithm for new writes (CompressNone|CompressZlib|CompressLZO|CompressZstd)
	defaultCompress uint8
	// Online discard/TRIM after transaction commits (mount -discard)
	discardOnCommit bool
	// Suppresses automatic RW read-time self-healing during read-only scrub inspection
	suppressSelfHeal bool

	// Concurrent sharded LRU caches (safe under RLock without taking mu.Lock)
	nodeCache *shardedNodeCache
	compCache *shardedCompCache

	// Concurrent per-directory lowercase name index for O(1) case-insensitive lookups on Windows
	dirLowerMu sync.RWMutex
	dirLower   map[inodeKey]map[string]string

	// Concurrent per-inode xattr cache for zero-overhead WinFsp EA/DOSATTRIB lookups
	xattrCacheMu  sync.RWMutex
	xattrCache    map[inodeKey][]XattrPair
	xattrCacheGen uint64 // bumped on every mutation/invalidation to prevent stale concurrent readers from publishing old values

	// Persistent writeback & group-commit state (guarded by mu.Lock)
	alloc           *spaceAllocator
	activeTx        *tx
	dirtyFiles      map[inodeKey]*dirtyFile
	totalDirtyBytes uint64
	dirtyMetaOps    int
	syncMode        bool
	dirtyByteLimit  uint64
	dirtyMetaLimit  int
	lastDirtyTime   time.Time
	wbErr           error // sticky writeback/async flush failure returned by Sync/Close/writes
	commitBroken    bool  // latched when superblock publication outcome is ambiguous; permanently blocks writes
	commitBrokenErr error

	bgStop    chan struct{}
	bgDone    chan struct{}
	closeOnce sync.Once
}

type subvolLinkKey struct {
	parentSubvol uint64
	dirID        uint64
	name         string
}

// OpenOptions customizes filesystem open behavior.
type OpenOptions struct {
	// SuppressSelfHeal disables automatic read-time self-healing (used by scrub so all bad replicas are reported).
	SuppressSelfHeal bool
}

// Open mounts a single-device Btrfs filesystem from blockdev.Device.
func Open(dev blockdev.Device) (*FS, error) {
	return OpenMulti([]blockdev.Device{dev})
}

// OpenMulti mounts a single- or multi-device Btrfs volume from all member devices.
func OpenMulti(devs []blockdev.Device) (*FS, error) {
	return OpenMultiWithOptions(devs, OpenOptions{})
}

// OpenMultiWithOptions mounts a single- or multi-device Btrfs volume with custom open options.
func OpenMultiWithOptions(devs []blockdev.Device, opts OpenOptions) (*FS, error) {
	ds, sb, err := NewDeviceSet(devs)
	if err != nil {
		return nil, err
	}
	if uint64(ds.Count()) < sb.NumDevices {
		return nil, fmt.Errorf("btrfs: incomplete multi-device volume (provided %d of %d devices)", ds.Count(), sb.NumDevices)
	}
	if unknownIncompat := sb.IncompatFlags &^ IncompatSupportedMask; unknownIncompat != 0 {
		return nil, fmt.Errorf("%w: unsupported incompat_flags 0x%x", ErrUnsupported, unknownIncompat)
	}

	readOnlyForced := false
	readOnlyReason := ""
	if unknownCompatRO := sb.CompatROFlags &^ CompatROSupportedMask; unknownCompatRO != 0 {
		readOnlyForced = true
		readOnlyReason = fmt.Sprintf("unknown compat_ro_flags 0x%x", unknownCompatRO)
	}

	fs := &FS{
		devices:          ds,
		readOnly:         ds.AnyReadOnly() || readOnlyForced,
		readOnlyForced:   readOnlyForced,
		readOnlyReason:   readOnlyReason,
		sb:               sb,
		chunks:           NewChunkMap(0),
		subvols:          make(map[uint64]RootItem),
		suppressSelfHeal: opts.SuppressSelfHeal,
		nodeCache:        newShardedNodeCache(defaultNodeCacheCap),
		compCache:        newShardedCompCache(defaultCompCacheMaxByte),
		dirLower:         make(map[inodeKey]map[string]string),
		xattrCache:       make(map[inodeKey][]XattrPair),
		dirtyFiles:       make(map[inodeKey]*dirtyFile),
		dirtyByteLimit:   defaultDirtyByteLimit,
		dirtyMetaLimit:   defaultDirtyMetaLimit,
	}

	// Bootstrap system chunks from superblock, then read full CHUNK_TREE.
	if err := fs.chunks.LoadSysChunkArray(sb.SysChunkArray[:sb.SysChunkArraySize]); err != nil {
		return nil, err
	}
	if err := fs.loadChunkTree(); err != nil {
		return nil, err
	}
	if err := fs.loadRootTree(); err != nil {
		return nil, err
	}
	if err := fs.loadQuotaTreeLocked(); err != nil {
		return nil, err
	}

	if fs.sb.LogRoot != 0 {
		// Never discard or partially replay a non-zero Linux tree log: preserve log_root on disk
		// and degrade gracefully to read-only so fsynced Linux updates are never lost.
		if lerr := fs.inspectLogRootLocked(); lerr != nil {
			fs.readOnly = true
			if !fs.readOnlyForced {
				fs.readOnlyForced = true
				fs.readOnlyReason = lerr.Error()
			}
		}
	}

	if fs.hasRaidStripe && fs.raidStripeRoot.Bytenr != 0 {
		if rerr := fs.probeRaidStripeCompatLocked(); rerr != nil {
			fs.readOnly = true
			if !fs.readOnlyForced {
				fs.readOnlyForced = true
				fs.readOnlyReason = rerr.Error()
			}
		}
	}

	if !fs.readOnly {
		fs.bgStop = make(chan struct{})
		fs.bgDone = make(chan struct{})
		go fs.bgFlusher()
	}
	return fs, nil
}

// ReadOnly reports whether the filesystem is mounted read-only (including forced read-only fallback).
func (fs *FS) ReadOnly() bool { return fs.readOnly }

// ReadOnlyForced reports whether the engine degraded the volume to read-only due to unknown
// CompatROFlags or an unreplayable log_root.
func (fs *FS) ReadOnlyForced() bool { return fs.readOnlyForced }

// ReadOnlyReason returns the human-readable reason when ReadOnlyForced() is true.
func (fs *FS) ReadOnlyReason() string { return fs.readOnlyReason }

// Devices returns a snapshot of all member DevItems sorted by ascending DevID.
func (fs *FS) Devices() []DevItem {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	members := fs.devices.Members()
	out := make([]DevItem, len(members))
	for i, m := range members {
		out[i] = m.DevItem
	}
	return out
}

// SetDiscard enables or disables online discard/TRIM of freed extents after commit.
func (fs *FS) SetDiscard(enabled bool) {
	fs.mu.Lock()
	fs.discardOnCommit = enabled
	fs.mu.Unlock()
}

func (fs *FS) bgFlusher() {
	defer close(fs.bgDone)
	ticker := time.NewTicker(defaultFlushInterval)
	defer ticker.Stop()
	for {
		select {
		case <-fs.bgStop:
			return
		case <-ticker.C:
			fs.mu.Lock()
			if !fs.commitBroken && fs.wbErr == nil && fs.hasDirtyLocked() && !fs.syncMode {
				if err := fs.commitLocked(); err != nil && fs.wbErr == nil {
					fs.wbErr = err
				}
			}
			fs.mu.Unlock()
		}
	}
}

// SetCompression sets the default transparent compression algorithm for subsequent file writes.
func (fs *FS) SetCompression(algo uint8) error {
	switch algo {
	case CompressNone, CompressZlib, CompressLZO, CompressZstd:
		fs.mu.Lock()
		fs.defaultCompress = algo
		fs.mu.Unlock()
		return nil
	default:
		return fmt.Errorf("btrfs: unsupported compression algorithm %d", algo)
	}
}

// Compression returns the current default transparent compression algorithm.
func (fs *FS) Compression() uint8 {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	return fs.defaultCompress
}

// SetSyncMode switches between writeback group-commit mode (false, default) and
// strict synchronous per-operation commit mode (true).
func (fs *FS) SetSyncMode(syncMode bool) error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	fs.syncMode = syncMode
	if syncMode && fs.hasDirtyLocked() {
		return fs.commitLocked()
	}
	return nil
}

// Sync atomically commits all buffered writeback data and dirty metadata to disk.
func (fs *FS) Sync() error {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.commitBroken {
		return fs.commitBrokenErr
	}
	if fs.wbErr != nil {
		return fs.wbErr
	}
	if fs.readOnly || !fs.hasDirtyLocked() {
		return nil
	}
	return fs.commitLocked()
}

func (fs *FS) hasDirtyLocked() bool {
	return fs.activeTx != nil || len(fs.dirtyFiles) > 0
}

func (fs *FS) ensureAllocatorLocked() (*spaceAllocator, error) {
	if fs.alloc != nil {
		return fs.alloc, nil
	}
	a, err := newSpaceAllocator(fs)
	if err != nil {
		return nil, err
	}
	fs.alloc = a
	return a, nil
}

func (fs *FS) liveSubvolRootLocked(subvolID uint64) (uint64, bool) {
	if fs.activeTx != nil {
		if ct, ok := fs.activeTx.trees[subvolID]; ok {
			return ct.root, true
		}
	}
	ri, ok := fs.subvols[subvolID]
	if !ok {
		return 0, false
	}
	return ri.Bytenr, true
}

func (fs *FS) liveCsumRootLocked() uint64 {
	if fs.activeTx != nil {
		if ct, ok := fs.activeTx.trees[CsumTreeObjectID]; ok {
			return ct.root
		}
	}
	return fs.csumRoot.Bytenr
}

func readBestSuperblock(dev blockdev.Device) (*Superblock, error) {
	var best *Superblock
	var lastErr error
	buf := make([]byte, SuperblockSize)
	for _, off := range SuperblockOffsets {
		if off+SuperblockSize > dev.Size() {
			continue
		}
		if _, err := dev.ReadAt(buf, off); err != nil {
			lastErr = err
			continue
		}
		sb, err := ParseSuperblock(buf, uint64(off))
		if err != nil {
			lastErr = err
			continue
		}
		if best == nil || sb.Generation > best.Generation {
			best = sb
		}
	}
	if best == nil {
		if lastErr != nil {
			return nil, fmt.Errorf("btrfs: no valid superblock found: %w", lastErr)
		}
		return nil, fmt.Errorf("btrfs: device too small (%d bytes) for superblock", dev.Size())
	}
	return best, nil
}

func (fs *FS) loadChunkTree() error {
	rootNode, err := fs.readNode(fs.sb.ChunkRoot)
	if err != nil {
		return err
	}
	fs.chunkTreeUUID = rootNode.Header.ChunkTreeUUID

	// Load authoritative DEV_ITEMs for all devices and verify every expected device is open.
	devMin := DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: 0}
	devMax := DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: math.MaxUint64}
	if err := fs.ScanRange(fs.sb.ChunkRoot, devMin, devMax, func(item LeafItem) error {
		di, err := ParseDevItem(item.Data)
		if err != nil {
			return err
		}
		m, ok := fs.devices.Member(di.DevID)
		if !ok {
			return fmt.Errorf("btrfs: missing member device devid=%d (%s)", di.DevID, FormatUUID(di.UUID))
		}
		m.DevItem = di
		return nil
	}); err != nil {
		return err
	}

	minKey := DiskKey{ObjectID: FirstChunkTreeObjectID, Type: ChunkItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: FirstChunkTreeObjectID, Type: ChunkItemKey, Offset: math.MaxUint64}
	return fs.ScanRange(fs.sb.ChunkRoot, minKey, maxKey, func(item LeafItem) error {
		chunk, _, err := ParseChunkItem(item.Key.Offset, item.Data)
		if err != nil {
			return err
		}
		fs.chunks.Add(chunk)
		return nil
	})
}

func (fs *FS) loadRootTree() error {
	minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}

	fs.subvols = make(map[uint64]RootItem)
	fs.subvolLinks = make(map[subvolLinkKey]uint64)
	fs.hasQuotaTree = false
	fs.hasUUIDTree = false
	fs.hasFreeSpace = false
	fs.hasBlockGroup = false
	fs.hasRaidStripe = false

	err := fs.ScanRange(fs.sb.Root, minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type == RootBackrefKey {
			rr, err := ParseRootRef(item.Data)
			if err != nil {
				return err
			}
			fs.subvolLinks[subvolLinkKey{
				parentSubvol: item.Key.Offset,
				dirID:        rr.DirID,
				name:         rr.Name,
			}] = item.Key.ObjectID
			return nil
		}
		if item.Key.Type != RootItemKey {
			return nil
		}
		ri, err := ParseRootItem(item.Data)
		if err != nil {
			return err
		}
		switch item.Key.ObjectID {
		case ExtentTreeObjectID:
			fs.extentRoot = ri
		case DevTreeObjectID:
			fs.devRoot = ri
		case CsumTreeObjectID:
			fs.csumRoot = ri
		case QuotaTreeObjectID:
			fs.quotaRoot = ri
			fs.hasQuotaTree = true
		case UUIDTreeObjectID:
			fs.uuidRoot = ri
			fs.hasUUIDTree = true
		case FreeSpaceTreeObjectID:
			fs.freeSpaceRoot = ri
			fs.hasFreeSpace = true
		case BlockGroupTreeObjectID:
			fs.blockGroupRoot = ri
			fs.hasBlockGroup = true
		case RaidStripeTreeObjectID:
			fs.raidStripeRoot = ri
			fs.hasRaidStripe = true
		default:
			if item.Key.ObjectID == FSTreeObjectID ||
				(item.Key.ObjectID >= FirstFreeObjectID && item.Key.ObjectID <= LastFreeObjectID) {
				// Keep the highest-offset RootItem for each subvolume id.
				fs.subvols[item.Key.ObjectID] = ri
			}
		}
		return nil
	})
	if err != nil {
		return err
	}

	// Resolve default subvolume via ROOT_TREE_DIR_OBJECTID ("default" dir item).
	fs.defaultSubvol = FSTreeObjectID
	defHash := NameHash([]byte("default"))
	defKey := DiskKey{ObjectID: fs.sb.RootDirObjectID, Type: DirItemKey, Offset: defHash}
	if item, ok, err := fs.Search(fs.sb.Root, defKey); err == nil && ok {
		if dis, err := ParseDirItems(item.Data); err == nil {
			for _, di := range dis {
				if di.Name == "default" && di.Location.Type == RootItemKey {
					fs.defaultSubvol = di.Location.ObjectID
					break
				}
			}
		}
	}
	if _, ok := fs.subvols[fs.defaultSubvol]; !ok {
		return fmt.Errorf("btrfs: default subvolume %d not found in root tree", fs.defaultSubvol)
	}
	return nil
}

// Superblock returns a copy of the active superblock.
func (fs *FS) Superblock() Superblock {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	return *fs.sb
}

// Chunks returns all loaded chunks from the chunk tree.
func (fs *FS) Chunks() []ChunkItem {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	return fs.chunks.Chunks()
}

// DefaultSubvolID returns the default subvolume objectid (usually 5).
func (fs *FS) DefaultSubvolID() uint64 {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	return fs.defaultSubvol
}

// Close flushes any pending writeback transactions and releases cached resources
// (does not close the underlying blockdev.Device).
func (fs *FS) Close() error {
	var commitErr error
	fs.closeOnce.Do(func() {
		if fs.bgStop != nil {
			close(fs.bgStop)
			<-fs.bgDone
		}
		fs.mu.Lock()
		defer fs.mu.Unlock()
		if fs.commitBroken {
			commitErr = fs.commitBrokenErr
		} else if fs.wbErr != nil {
			commitErr = fs.wbErr
		} else if !fs.readOnly && fs.hasDirtyLocked() {
			commitErr = fs.commitLocked()
		}
		if fs.nodeCache != nil {
			fs.nodeCache.Clear()
		}
		if fs.compCache != nil {
			fs.compCache.Clear()
		}
	})
	return commitErr
}

// ListSubvolumes returns all non-root subvolumes (and snapshots) with their relative paths.
func (fs *FS) ListSubvolumes() ([]SubvolInfo, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()

	type backref struct {
		parentID uint64
		dirID    uint64
		name     string
	}
	backrefs := make(map[uint64]backref)

	minKey := DiskKey{ObjectID: FirstFreeObjectID, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: LastFreeObjectID, Type: math.MaxUint8, Offset: math.MaxUint64}
	err := fs.ScanRange(fs.sb.Root, minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type != RootBackrefKey {
			return nil
		}
		rr, err := ParseRootRef(item.Data)
		if err != nil {
			return err
		}
		backrefs[item.Key.ObjectID] = backref{
			parentID: item.Key.Offset,
			dirID:    rr.DirID,
			name:     rr.Name,
		}
		return nil
	})
	if err != nil {
		return nil, err
	}

	var resolvePath func(id uint64, depth int) string
	resolvePath = func(id uint64, depth int) string {
		if id == FSTreeObjectID || depth > 64 {
			return ""
		}
		br, ok := backrefs[id]
		if !ok {
			return ""
		}
		parentSubvolPath := resolvePath(br.parentID, depth+1)
		dirPath := fs.resolveDirPathInSubvol(br.parentID, br.dirID)
		parts := []string{}
		if parentSubvolPath != "" {
			parts = append(parts, parentSubvolPath)
		}
		if dirPath != "" {
			parts = append(parts, dirPath)
		}
		parts = append(parts, br.name)
		return strings.Join(parts, "/")
	}

	var ids []uint64
	for id := range fs.subvols {
		if id == FSTreeObjectID {
			continue
		}
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })

	res := make([]SubvolInfo, 0, len(ids))
	for _, id := range ids {
		ri := fs.subvols[id]
		br := backrefs[id]
		res = append(res, SubvolInfo{
			ID:         id,
			ParentID:   br.parentID,
			DirID:      br.dirID,
			Name:       br.name,
			Path:       resolvePath(id, 0),
			Generation: ri.Generation,
			ReadOnly:   ri.Flags&RootSubvolReadOnly != 0,
			UUID:       ri.UUID,
			ParentUUID: ri.ParentUUID,
			RootBytenr: ri.Bytenr,
			RootLevel:  ri.Level,
		})
	}
	return res, nil
}

func (fs *FS) resolveDirPathInSubvol(subvolID, dirIno uint64) string {
	ri, ok := fs.subvols[subvolID]
	if !ok || dirIno == ri.RootDirID {
		return ""
	}
	var segs []string
	cur := dirIno
	for depth := 0; depth < 64 && cur != ri.RootDirID; depth++ {
		minKey := DiskKey{ObjectID: cur, Type: InodeRefKey, Offset: 0}
		maxKey := DiskKey{ObjectID: cur, Type: InodeRefKey, Offset: math.MaxUint64}
		var parent uint64
		var name string
		_ = fs.ScanRange(ri.Bytenr, minKey, maxKey, func(item LeafItem) error {
			refs, err := ParseInodeRefs(item.Data)
			if err == nil && len(refs) > 0 {
				parent = item.Key.Offset
				name = refs[0].Name
				return errStopScan
			}
			return nil
		})
		if name == "" || parent == cur {
			break
		}
		segs = append(segs, name)
		cur = parent
	}
	for i, j := 0, len(segs)-1; i < j; i, j = i+1, j-1 {
		segs[i], segs[j] = segs[j], segs[i]
	}
	return strings.Join(segs, "/")
}

// cleanRelPath normalizes a POSIX/Windows-style path into clean components relative to root.
func splitPath(p string) ([]string, error) {
	p = strings.ReplaceAll(p, "\\", "/")
	cleaned := path.Clean("/" + p)
	if cleaned == "/" {
		return nil, nil
	}
	trimmed := strings.TrimPrefix(cleaned, "/")
	if trimmed == "" {
		return nil, nil
	}
	parts := strings.Split(trimmed, "/")
	for _, part := range parts {
		if part == "" || part == "." || part == ".." {
			return nil, fmt.Errorf("%w: %q", ErrInvalidPath, p)
		}
	}
	return parts, nil
}

type resolvedInode struct {
	subvolID uint64
	ino      uint64
	name     string
	item     InodeItem
	isEmptySubvolStub bool
}

func (fs *FS) lookupInDir(subvolID, dirIno uint64, name string) (DirItem, bool, error) {
	rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
	if !ok {
		return DirItem{}, false, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	key := DiskKey{ObjectID: dirIno, Type: DirItemKey, Offset: NameHash([]byte(name))}
	item, found, err := fs.Search(rootBytenr, key)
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

func (fs *FS) getInode(subvolID, ino uint64) (InodeItem, error) {
	if ino == emptySubvolDirObjectID {
		return InodeItem{Mode: ModeDir | 0o555, NLink: 2}, nil
	}
	if df, ok := fs.dirtyFiles[inodeKey{subvolID: subvolID, ino: ino}]; ok && df.hasBase {
		return df.liveInode(), nil
	}
	rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
	if !ok {
		return InodeItem{}, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	key := DiskKey{ObjectID: ino, Type: InodeItemKey, Offset: 0}
	item, found, err := fs.Search(rootBytenr, key)
	if err != nil {
		return InodeItem{}, err
	}
	if !found {
		return InodeItem{}, fmt.Errorf("%w: inode %d in subvol %d", ErrNotFound, ino, subvolID)
	}
	in, err := ParseInodeItem(item.Data)
	if err != nil {
		return InodeItem{}, err
	}
	if df, ok := fs.dirtyFiles[inodeKey{subvolID: subvolID, ino: ino}]; ok {
		in.Size = df.size
		if df.hasTimes {
			in.MTime = df.mtime
			in.CTime = df.ctime
		}
	}
	return in, nil
}

// lookupInDirCaseInsensitiveLocked finds an entry by exact match first, then O(1) via cached lowercase map.
func (fs *FS) lookupInDirCaseInsensitiveLocked(subvolID, dirIno uint64, name string) (DirItem, bool, error) {
	if di, found, err := fs.lookupInDir(subvolID, dirIno, name); err != nil || found {
		return di, found, err
	}
	k := inodeKey{subvolID: subvolID, ino: dirIno}
	lowerName := strings.ToLower(name)

	fs.dirLowerMu.RLock()
	m, ok := fs.dirLower[k]
	var exact string
	var exists bool
	if ok {
		exact, exists = m[lowerName]
	}
	fs.dirLowerMu.RUnlock()

	if !ok {
		entries, err := fs.readDirByIno(subvolID, dirIno)
		if err != nil {
			return DirItem{}, false, err
		}
		built := make(map[string]string, len(entries))
		for _, e := range entries {
			lk := strings.ToLower(e.Name)
			if _, dup := built[lk]; !dup {
				built[lk] = e.Name
			}
		}
		fs.dirLowerMu.Lock()
		// Keep bounded memory footprint if many directories are scanned.
		if len(fs.dirLower) > 1024 {
			clear(fs.dirLower)
		}
		fs.dirLower[k] = built
		exact, exists = built[lowerName]
		fs.dirLowerMu.Unlock()
	}

	if !exists {
		return DirItem{}, false, nil
	}
	return fs.lookupInDir(subvolID, dirIno, exact)
}

func (fs *FS) dirLowerAdd(subvolID, dirIno uint64, name string) {
	k := inodeKey{subvolID: subvolID, ino: dirIno}
	fs.dirLowerMu.Lock()
	if m, ok := fs.dirLower[k]; ok {
		lk := strings.ToLower(name)
		if _, dup := m[lk]; !dup {
			m[lk] = name
		}
	}
	fs.dirLowerMu.Unlock()
}

func (fs *FS) dirLowerInvalidate(subvolID, dirIno uint64) {
	k := inodeKey{subvolID: subvolID, ino: dirIno}
	fs.dirLowerMu.Lock()
	delete(fs.dirLower, k)
	fs.dirLowerMu.Unlock()
}

func (fs *FS) dirLowerClear() {
	fs.dirLowerMu.Lock()
	clear(fs.dirLower)
	fs.dirLowerMu.Unlock()
}

// ResolveCaseInsensitive resolves p case-insensitively under a single RLock using O(1) directory caches.
// Returns (canonicalBtrfsPath, FileInfo, parentMissing, err).
func (fs *FS) ResolveCaseInsensitive(p string) (string, FileInfo, bool, error) {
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
	curStub := false
	resolvedParts := make([]string, 0, len(parts))

	for i, comp := range parts {
		if curStub {
			return "", FileInfo{}, i < len(parts)-1, fmt.Errorf("%w: %s", ErrNotFound, p)
		}
		in, err := fs.getInode(curSubvol, curIno)
		if err != nil {
			return "", FileInfo{}, i < len(parts)-1, err
		}
		if !in.IsDir() {
			return "", FileInfo{}, false, fmt.Errorf("%w: %s", ErrNotDir, comp)
		}
		di, found, err := fs.lookupInDirCaseInsensitiveLocked(curSubvol, curIno, comp)
		if err != nil {
			return "", FileInfo{}, false, err
		}
		if !found {
			return "", FileInfo{}, i < len(parts)-1, fmt.Errorf("%w: %s", ErrNotFound, p)
		}
		if di.Location.Type == RootItemKey {
			linkID, linked := fs.subvolLinks[subvolLinkKey{
				parentSubvol: curSubvol,
				dirID:        curIno,
				name:         di.Name,
			}]
			if linked && linkID == di.Location.ObjectID {
				childSV, ok := fs.subvols[di.Location.ObjectID]
				if !ok {
					return "", FileInfo{}, false, fmt.Errorf("%w: subvolume %d", ErrNotFound, di.Location.ObjectID)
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
		curName = di.Name
		resolvedParts = append(resolvedParts, di.Name)
	}

	in, err := fs.getInode(curSubvol, curIno)
	if err != nil {
		return "", FileInfo{}, false, err
	}
	canonical := "/"
	if len(resolvedParts) > 0 {
		canonical = "/" + strings.Join(resolvedParts, "/")
	}
	fi := fileInfoFromResolved(resolvedInode{
		subvolID:          curSubvol,
		ino:               curIno,
		name:              curName,
		item:              in,
		isEmptySubvolStub: curStub,
	})
	return canonical, fi, false, nil
}

func (fs *FS) resolvePath(startSubvol uint64, p string) (resolvedInode, error) {
	parts, err := splitPath(p)
	if err != nil {
		return resolvedInode{}, err
	}
	curSubvol := startSubvol
	ri, ok := fs.subvols[curSubvol]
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
		in, err := fs.getInode(curSubvol, curIno)
		if err != nil {
			return resolvedInode{}, err
		}
		if !in.IsDir() {
			return resolvedInode{}, fmt.Errorf("%w: %s", ErrNotDir, comp)
		}
		di, found, err := fs.lookupInDir(curSubvol, curIno, comp)
		if err != nil {
			return resolvedInode{}, err
		}
		if !found {
			return resolvedInode{}, fmt.Errorf("%w: %s", ErrNotFound, p)
		}
		if di.Location.Type == RootItemKey {
			linkID, linked := fs.subvolLinks[subvolLinkKey{
				parentSubvol: curSubvol,
				dirID:        curIno,
				name:         comp,
			}]
			if linked && linkID == di.Location.ObjectID {
				childSV, ok := fs.subvols[di.Location.ObjectID]
				if !ok {
					return resolvedInode{}, fmt.Errorf("%w: subvolume %d", ErrNotFound, di.Location.ObjectID)
				}
				curSubvol = di.Location.ObjectID
				curIno = childSV.RootDirID
				curStub = false
			} else {
				// Snapshot placeholder for an un-snapshotted nested subvolume.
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

	in, err := fs.getInode(curSubvol, curIno)
	if err != nil {
		return resolvedInode{}, err
	}
	return resolvedInode{
		subvolID:          curSubvol,
		ino:               curIno,
		name:              curName,
		item:              in,
		isEmptySubvolStub: curStub,
	}, nil
}

func fileInfoFromResolved(r resolvedInode) FileInfo {
	ft := modeToFileType(r.item.Mode)
	return FileInfo{
		SubvolID: r.subvolID,
		Ino:      r.ino,
		Name:     r.name,
		Size:     r.item.Size,
		NBytes:   r.item.NBytes,
		NLink:    r.item.NLink,
		UID:      r.item.UID,
		GID:      r.item.GID,
		Mode:     r.item.Mode,
		Flags:    r.item.Flags,
		FileType: ft,
		ATime:    r.item.ATime.Time(),
		MTime:    r.item.MTime.Time(),
		CTime:    r.item.CTime.Time(),
		OTime:    r.item.OTime.Time(),
	}
}

func modeToFileType(mode uint32) uint8 {
	switch mode & ModeTypeMask {
	case ModeReg:
		return FTRegFile
	case ModeDir:
		return FTDir
	case ModeSymlink:
		return FTSymlink
	case ModeFifo:
		return FTFifo
	case ModeChrDev:
		return FTChrDev
	case ModeBlkDev:
		return FTBlkDev
	case ModeSock:
		return FTSock
	default:
		return FTUnknown
	}
}

// Stat returns metadata for path relative to the default subvolume (lstat semantics; does not follow final symlink).
func (fs *FS) Stat(p string) (FileInfo, error) {
	return fs.StatInSubvol(fs.defaultSubvol, p)
}

// StatInSubvol returns metadata for path starting in subvolID.
func (fs *FS) StatInSubvol(subvolID uint64, p string) (FileInfo, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return FileInfo{}, err
	}
	return fileInfoFromResolved(r), nil
}

// StatByIno returns metadata directly by (subvolID, ino) without path resolution.
func (fs *FS) StatByIno(subvolID, ino uint64, name string) (FileInfo, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	in, err := fs.getInode(subvolID, ino)
	if err != nil {
		return FileInfo{}, err
	}
	return fileInfoFromResolved(resolvedInode{
		subvolID: subvolID,
		ino:      ino,
		name:     name,
		item:     in,
	}), nil
}

// ReadDirByIno lists directory entries directly by (subvolID, dirIno).
func (fs *FS) ReadDirByIno(subvolID, dirIno uint64) ([]DirEntry, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	if dirIno == emptySubvolDirObjectID {
		return nil, nil
	}
	return fs.readDirByIno(subvolID, dirIno)
}

// ReadDirWithStatByIno lists directory entries along with their FileInfo under a single RLock.
func (fs *FS) ReadDirWithStatByIno(subvolID, dirIno uint64) ([]DirEntryWithStat, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	if dirIno == emptySubvolDirObjectID {
		return nil, nil
	}
	entries, err := fs.readDirByIno(subvolID, dirIno)
	if err != nil {
		return nil, err
	}
	out := make([]DirEntryWithStat, 0, len(entries))
	for _, e := range entries {
		in, err := fs.getInode(e.SubvolID, e.Ino)
		if err != nil {
			continue
		}
		out = append(out, DirEntryWithStat{
			Entry: e,
			Info: fileInfoFromResolved(resolvedInode{
				subvolID: e.SubvolID,
				ino:      e.Ino,
				name:     e.Name,
				item:     in,
			}),
		})
	}
	return out, nil
}

// ReadDir lists directory entries at path relative to the default subvolume.
func (fs *FS) ReadDir(p string) ([]DirEntry, error) {
	return fs.ReadDirInSubvol(fs.defaultSubvol, p)
}

// ReadDirInSubvol lists directory entries at path starting in subvolID.
func (fs *FS) ReadDirInSubvol(subvolID uint64, p string) ([]DirEntry, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return nil, err
	}
	if !r.item.IsDir() {
		return nil, fmt.Errorf("%w: %s", ErrNotDir, p)
	}
	if r.isEmptySubvolStub {
		return nil, nil
	}
	return fs.readDirByIno(r.subvolID, r.ino)
}

func (fs *FS) readDirByIno(subvolID, dirIno uint64) ([]DirEntry, error) {
	rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
	if !ok {
		return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	minKey := DiskKey{ObjectID: dirIno, Type: DirIndexKey, Offset: 0}
	maxKey := DiskKey{ObjectID: dirIno, Type: DirIndexKey, Offset: math.MaxUint64}

	var entries []DirEntry
	err := fs.ScanRange(rootBytenr, minKey, maxKey, func(item LeafItem) error {
		dis, err := ParseDirItems(item.Data)
		if err != nil {
			return err
		}
		for _, di := range dis {
			de := DirEntry{
				Name:     di.Name,
				FileType: di.Type,
				DirIndex: item.Key.Offset,
			}
			if di.Location.Type == RootItemKey {
				linkID, linked := fs.subvolLinks[subvolLinkKey{
					parentSubvol: subvolID,
					dirID:        dirIno,
					name:         di.Name,
				}]
				if linked && linkID == di.Location.ObjectID {
					de.IsSubvol = true
					de.SubvolID = di.Location.ObjectID
					if child, ok := fs.subvols[di.Location.ObjectID]; ok {
						de.Ino = child.RootDirID
					}
				} else {
					de.SubvolID = subvolID
					de.Ino = emptySubvolDirObjectID
				}
			} else {
				de.SubvolID = subvolID
				de.Ino = di.Location.ObjectID
			}
			entries = append(entries, de)
		}
		return nil
	})
	return entries, err
}

// ReadLink returns the target of a symbolic link.
func (fs *FS) ReadLink(p string) (string, error) {
	return fs.ReadLinkInSubvol(fs.defaultSubvol, p)
}

// ReadLinkInSubvol returns the target of a symbolic link starting in subvolID.
func (fs *FS) ReadLinkInSubvol(subvolID uint64, p string) (string, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return "", err
	}
	if !r.item.IsSymlink() {
		return "", fmt.Errorf("%w: %s", ErrNotSymlink, p)
	}
	buf := make([]byte, r.item.Size)
	if len(buf) == 0 {
		return "", nil
	}
	n, err := fs.readInodeData(r.subvolID, r.ino, r.item, buf, 0)
	if err != nil && !errors.Is(err, io.EOF) {
		return "", err
	}
	return string(buf[:n]), nil
}

// ReadFile reads the complete contents of a regular file.
func (fs *FS) ReadFile(p string) ([]byte, error) {
	return fs.ReadFileInSubvol(fs.defaultSubvol, p)
}

// ReadFileInSubvol reads the complete contents of a regular file starting in subvolID.
func (fs *FS) ReadFileInSubvol(subvolID uint64, p string) ([]byte, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return nil, err
	}
	if r.item.IsDir() {
		return nil, fmt.Errorf("%w: %s", ErrIsDir, p)
	}
	if r.item.Size == 0 {
		return []byte{}, nil
	}
	buf := make([]byte, r.item.Size)
	n, err := fs.readInodeData(r.subvolID, r.ino, r.item, buf, 0)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, err
	}
	return buf[:n], nil
}

// ReadAt reads len(dst) bytes from file p starting at byte offset off.
func (fs *FS) ReadAt(p string, dst []byte, off int64) (int, error) {
	return fs.ReadAtInSubvol(fs.defaultSubvol, p, dst, off)
}

// ReadAtInSubvol reads len(dst) bytes from file p in subvolID starting at byte offset off.
func (fs *FS) ReadAtInSubvol(subvolID uint64, p string, dst []byte, off int64) (int, error) {
	if off < 0 {
		return 0, fmt.Errorf("btrfs: negative read offset %d", off)
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(subvolID, p)
	if err != nil {
		return 0, err
	}
	if r.item.IsDir() {
		return 0, fmt.Errorf("%w: %s", ErrIsDir, p)
	}
	return fs.readInodeData(r.subvolID, r.ino, r.item, dst, uint64(off))
}

// ReadAtByIno reads len(dst) bytes directly from (subvolID, ino) without path resolution.
func (fs *FS) ReadAtByIno(subvolID, ino uint64, dst []byte, off int64) (int, error) {
	if off < 0 {
		return 0, fmt.Errorf("btrfs: negative read offset %d", off)
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	in, err := fs.getInode(subvolID, ino)
	if err != nil {
		return 0, err
	}
	if in.IsDir() {
		return 0, ErrIsDir
	}
	return fs.readInodeData(subvolID, ino, in, dst, uint64(off))
}

func (fs *FS) readInodeData(subvolID, ino uint64, inode InodeItem, dst []byte, off uint64) (int, error) {
	if inode.Flags&InodeROVerity == 0 {
		return fs.readInodeDataRaw(subvolID, ino, inode, dst, off)
	}
	// Verity-protected read path: verify every touched 4 KiB page against the SHA-256 Merkle tree.
	if len(dst) == 0 {
		return 0, nil
	}
	if off >= inode.Size {
		return 0, io.EOF
	}
	toRead := uint64(len(dst))
	eof := false
	if off+toRead > inode.Size {
		toRead = inode.Size - off
		eof = true
	}
	startBlock := off / fsVerityBlockSize
	endBlock := (off + toRead + fsVerityBlockSize - 1) / fsVerityBlockSize
	alignedStart := startBlock * fsVerityBlockSize
	alignedLen := (endBlock - startBlock) * fsVerityBlockSize

	alignedBuf := make([]byte, alignedLen)
	readLimit := alignedLen
	if alignedStart+readLimit > inode.Size {
		readLimit = inode.Size - alignedStart
	}
	if readLimit > 0 {
		if _, err := fs.readInodeDataRaw(subvolID, ino, inode, alignedBuf[:readLimit], alignedStart); err != nil && !errors.Is(err, io.EOF) {
			return 0, err
		}
	}
	if err := fs.verifyVerityBlocksLocked(subvolID, ino, inode, startBlock, endBlock, alignedBuf); err != nil {
		return 0, err
	}
	lead := off - alignedStart
	copy(dst[:toRead], alignedBuf[lead:lead+toRead])
	if eof {
		return int(toRead), io.EOF
	}
	return int(toRead), nil
}

func (fs *FS) readInodeDataRaw(subvolID, ino uint64, inode InodeItem, dst []byte, off uint64) (int, error) {
	if len(dst) == 0 {
		return 0, nil
	}
	if off >= inode.Size {
		return 0, io.EOF
	}
	toRead := uint64(len(dst))
	eof := false
	if off+toRead > inode.Size {
		toRead = inode.Size - off
		eof = true
	}
	out := dst[:toRead]

	// Fast path: check in-memory writeback dirty buffer before touching B-tree or disk.
	df := fs.dirtyFiles[inodeKey{subvolID: subvolID, ino: ino}]
	if df != nil {
		if covered, ok := df.fullyCovered(off, toRead); ok {
			copy(out, covered)
			if eof {
				return int(toRead), io.EOF
			}
			return int(toRead), nil
		}
	}

	// Pre-zero output so gaps (NO_HOLES / sparse / prealloc / post-truncate) naturally read as zero.
	clear(out)

	endOff := off + toRead
	diskEnd := endOff
	if df != nil && df.hasTruncate && df.truncatedTo < diskEnd {
		diskEnd = df.truncatedTo
	}

	if off < diskEnd {
		rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
		if !ok {
			return 0, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
		}
		verifyDataCsum := (inode.Flags & InodeNoDataSum) == 0

		// Collect extents overlapping [off, diskEnd) (stack-allocated fast path for <= 4 extents).
		var stackExts [4]FileExtent
		extents := stackExts[:0]
		if prev, ok, err := fs.SearchLower(rootBytenr, DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: off}); err != nil {
			return 0, err
		} else if ok && prev.Key.ObjectID == ino && prev.Key.Type == ExtentDataKey {
			fe, err := ParseFileExtent(prev.Key.Offset, prev.Data)
			if err != nil {
				return 0, err
			}
			if fe.FileOffset+fe.NumBytes > off {
				extents = append(extents, fe)
			}
		}

		scanStart := off + 1
		if len(extents) == 0 {
			scanStart = off
		}
		if diskEnd > scanStart {
			minKey := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: scanStart}
			maxKey := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: diskEnd - 1}
			err := fs.ScanRange(rootBytenr, minKey, maxKey, func(item LeafItem) error {
				fe, err := ParseFileExtent(item.Key.Offset, item.Data)
				if err != nil {
					return err
				}
				extents = append(extents, fe)
				return nil
			})
			if err != nil {
				return 0, err
			}
		}

		sectorSize := uint64(fs.sb.SectorSize)
		for _, fe := range extents {
			extStart := fe.FileOffset
			extEnd := fe.FileOffset + fe.NumBytes
			if extEnd <= off || extStart >= diskEnd {
				continue
			}
			ovStart := max(extStart, off)
			ovEnd := min(extEnd, diskEnd)
			dstSlice := out[ovStart-off : ovEnd-off]
			inExtOff := ovStart - extStart
			inExtLen := ovEnd - ovStart

			switch fe.Type {
			case FileExtentPrealloc:
				continue
			case FileExtentInline:
				var plain []byte
				if fe.Compression != CompressNone {
					var err error
					plain, err = DecompressExtent(fe.Compression, fe.InlineData, int(fe.RamBytes), int(sectorSize))
					if err != nil {
						return 0, fmt.Errorf("btrfs: inline extent decompress (ino=%d): %w", ino, err)
					}
				} else {
					plain = fe.InlineData
				}
				if int(inExtOff) < len(plain) {
					copy(dstSlice, plain[inExtOff:])
				}
			case FileExtentReg:
				if fe.DiskBytenr == 0 {
					continue
				}
				if fe.Compression != CompressNone {
					plain, hit := fs.compCache.Get(fe.DiskBytenr, fe.DiskNumBytes)
					if !hit {
						pComp, compBuf := getIOBuf(int(fe.DiskNumBytes))
						err := fs.readExtentVerified(fe.DiskBytenr, compBuf, verifyDataCsum)
						if err != nil {
							putIOBuf(pComp)
							return 0, fmt.Errorf("btrfs: read compressed extent 0x%x (ino=%d): %w", fe.DiskBytenr, ino, err)
						}
						plain, err = DecompressExtent(fe.Compression, compBuf, int(fe.RamBytes), int(sectorSize))
						putIOBuf(pComp)
						if err != nil {
							return 0, fmt.Errorf("btrfs: decompress extent 0x%x (ino=%d algo=%d): %w", fe.DiskBytenr, ino, fe.Compression, err)
						}
						fs.compCache.Put(fe.DiskBytenr, fe.DiskNumBytes, plain)
					}
					sliceStart := fe.Offset + inExtOff
					sliceEnd := sliceStart + inExtLen
					if int(sliceStart) < len(plain) {
						if int(sliceEnd) > len(plain) {
							sliceEnd = uint64(len(plain))
						}
						copy(dstSlice, plain[sliceStart:sliceEnd])
					}
				} else {
					logicalStart := fe.DiskBytenr + fe.Offset + inExtOff
					logicalEnd := logicalStart + inExtLen
					alignedStart := (logicalStart / sectorSize) * sectorSize
					alignedEnd := ((logicalEnd + sectorSize - 1) / sectorSize) * sectorSize
					// Zero-copy aligned read directly into dstSlice!
					if logicalStart == alignedStart && logicalEnd == alignedEnd {
						if err := fs.readExtentVerified(alignedStart, dstSlice, verifyDataCsum); err != nil {
							return 0, fmt.Errorf("btrfs: read extent 0x%x (ino=%d): %w", alignedStart, ino, err)
						}
					} else {
						pBuf, buf := getIOBuf(int(alignedEnd - alignedStart))
						err := fs.readExtentVerified(alignedStart, buf, verifyDataCsum)
						if err != nil {
							putIOBuf(pBuf)
							return 0, fmt.Errorf("btrfs: read extent 0x%x (ino=%d): %w", alignedStart, ino, err)
						}
						lead := logicalStart - alignedStart
						copy(dstSlice, buf[lead:lead+inExtLen])
						putIOBuf(pBuf)
					}
				}
			}
		}
	}

	if df != nil {
		df.overlayRead(out, off)
	}

	if eof {
		return int(toRead), io.EOF
	}
	return int(toRead), nil
}

// mapLogicalForRead maps [logical, logical+length), consulting RAID_STRIPE_TREE when applicable.
func (fs *FS) mapLogicalForRead(logical, length uint64) ([]MappedSegment, error) {
	if fs.hasRaidStripe {
		if c, err := fs.chunks.FindChunk(logical, length); err == nil && fs.needsRaidStripe(c.Type) {
			return fs.lookupRaidStripeSegments(logical, length)
		}
	}
	return fs.chunks.MapSegments(logical, length)
}

// readExtentVerified reads sector-aligned data at logical across stripes/mirrors,
// verifying every sector against CSUM_TREE if verifyCsum is true and automatically
// self-healing corrupted replicas in RW mode.
func (fs *FS) readExtentVerified(logical uint64, buf []byte, verifyCsum bool) error {
	if len(buf) == 0 {
		return nil
	}
	segs, err := fs.mapLogicalForRead(logical, uint64(len(buf)))
	if err != nil {
		return err
	}
	sectorSize := uint64(fs.sb.SectorSize)
	csumRoot := fs.liveCsumRootLocked()
	if !verifyCsum || csumRoot == 0 {
		return ReadSegmentsWhole(fs.devices, segs, buf, nil, false)
	}
	csumSz, err := CsumSize(fs.sb.CsumType)
	if err != nil {
		return err
	}
	numSectors := int((uint64(len(buf)) + sectorSize - 1) / sectorSize)
	var stackCsums [128 * 32]byte
	var expectedCsums []byte
	if numSectors <= 128 {
		expectedCsums = stackCsums[:numSectors*csumSz]
	} else {
		expectedCsums = make([]byte, numSectors*csumSz)
	}
	if err := fs.lookupDataCsumsInto(csumRoot, logical, numSectors, csumSz, expectedCsums); err != nil {
		return err
	}
	heal := !fs.readOnly && !fs.suppressSelfHeal
	return fs.readSegmentsVerified(segs, buf, expectedCsums, csumSz, sectorSize, heal)
}

func (fs *FS) readSegmentsVerified(segs []MappedSegment, buf, expectedCsums []byte, csumSz int, sectorSize uint64, heal bool) error {
	verifySlice := func(bufOff uint64, cand []byte) error {
		for off := uint64(0); off < uint64(len(cand)); off += sectorSize {
			secIdx := int((bufOff + off) / sectorSize)
			exp := expectedCsums[secIdx*csumSz : (secIdx+1)*csumSz]
			end := off + sectorSize
			if end > uint64(len(cand)) {
				end = uint64(len(cand))
			}
			if err := VerifyCsum(fs.sb.CsumType, cand[off:end], exp); err != nil {
				return fmt.Errorf("data sector at +0x%x: %w", bufOff+off, err)
			}
		}
		return nil
	}

	healedDevs := make(map[uint64]struct{})
	for _, seg := range segs {
		dst := buf[seg.BufOff : seg.BufOff+seg.Length]
		var lastErr error
		var badTargets []PhysTarget
		segOK := false

		for _, tgt := range seg.Targets {
			dev, err := fs.devices.Get(tgt.DevID)
			if err != nil {
				lastErr = err
				continue
			}
			if _, err := dev.ReadAt(dst, tgt.Offset); err != nil {
				lastErr = err
				badTargets = append(badTargets, tgt)
				continue
			}
			if err := verifySlice(seg.BufOff, dst); err != nil {
				lastErr = err
				badTargets = append(badTargets, tgt)
				continue
			}
			segOK = true
			if heal && len(badTargets) > 0 {
				for _, bt := range badTargets {
					if bdev, err := fs.devices.Get(bt.DevID); err == nil && !bdev.ReadOnly() {
						if _, werr := bdev.WriteAt(dst, bt.Offset); werr == nil {
							healedDevs[bt.DevID] = struct{}{}
						}
					}
				}
			}
			break
		}

		if segOK {
			continue
		}

		// Sector-by-sector recovery fallback when different mirrors have different bad sectors.
		if len(seg.Targets) > 1 {
			secBuf := make([]byte, sectorSize)
			allSectorsOK := true
			for off := uint64(0); off < seg.Length; off += sectorSize {
				sLen := min(sectorSize, seg.Length-off)
				secIdx := int((seg.BufOff + off) / sectorSize)
				exp := expectedCsums[secIdx*csumSz : (secIdx+1)*csumSz]
				var good []byte
				var badSecTargets []PhysTarget
				for _, tgt := range seg.Targets {
					dev, err := fs.devices.Get(tgt.DevID)
					if err != nil {
						continue
					}
					if _, err := dev.ReadAt(secBuf[:sLen], tgt.Offset+int64(off)); err != nil {
						badSecTargets = append(badSecTargets, PhysTarget{DevID: tgt.DevID, Offset: tgt.Offset + int64(off)})
						continue
					}
					if err := VerifyCsum(fs.sb.CsumType, secBuf[:sLen], exp); err != nil {
						badSecTargets = append(badSecTargets, PhysTarget{DevID: tgt.DevID, Offset: tgt.Offset + int64(off)})
						continue
					}
					if good == nil {
						good = append([]byte(nil), secBuf[:sLen]...)
					}
				}
				if good == nil {
					allSectorsOK = false
					break
				}
				copy(dst[off:off+sLen], good)
				if heal && len(badSecTargets) > 0 {
					for _, bt := range badSecTargets {
						if bdev, err := fs.devices.Get(bt.DevID); err == nil && !bdev.ReadOnly() {
							if _, werr := bdev.WriteAt(good, bt.Offset); werr == nil {
								healedDevs[bt.DevID] = struct{}{}
							}
						}
					}
				}
			}
			if allSectorsOK {
				continue
			}
		}

		return fmt.Errorf("btrfs: segment logical 0x%x: %w", seg.Logical, lastErr)
	}

	for devID := range healedDevs {
		if dev, err := fs.devices.Get(devID); err == nil {
			_ = dev.Sync()
		}
	}
	return nil
}

// lookupDataCsumsInto fills out with concatenated expected checksums for numSectors starting at logical.
func (fs *FS) lookupDataCsumsInto(csumRoot, logical uint64, numSectors, csumSz int, out []byte) error {
	sectorSize := uint64(fs.sb.SectorSize)
	var stackFilled [128]bool
	var filled []bool
	if numSectors <= len(stackFilled) {
		filled = stackFilled[:numSectors]
	} else {
		filled = make([]bool, numSectors)
	}

	endAddr := logical + uint64(numSectors)*sectorSize
	filledCount := 0

	fillFromItem := func(item LeafItem) {
		if item.Key.ObjectID != ExtentCsumObjectID || item.Key.Type != ExtentCsumKey {
			return
		}
		itemStart := item.Key.Offset
		itemSectors := uint64(len(item.Data) / csumSz)
		itemEnd := itemStart + itemSectors*sectorSize
		if itemEnd <= logical || itemStart >= endAddr {
			return
		}
		ovStart := max(itemStart, logical)
		ovEnd := min(itemEnd, endAddr)
		srcOff := int((ovStart-itemStart)/sectorSize) * csumSz
		dstOff := int((ovStart-logical)/sectorSize) * csumSz
		cnt := int((ovEnd - ovStart) / sectorSize)
		copy(out[dstOff:dstOff+cnt*csumSz], item.Data[srcOff:srcOff+cnt*csumSz])
		baseIdx := int((ovStart - logical) / sectorSize)
		for i := 0; i < cnt; i++ {
			if !filled[baseIdx+i] {
				filled[baseIdx+i] = true
				filledCount++
			}
		}
	}

	if prev, ok, err := fs.SearchLower(csumRoot, DiskKey{
		ObjectID: ExtentCsumObjectID,
		Type:     ExtentCsumKey,
		Offset:   logical,
	}); err != nil {
		return err
	} else if ok {
		fillFromItem(prev)
		if filledCount == numSectors {
			return nil
		}
	}

	if endAddr > logical+1 {
		minKey := DiskKey{ObjectID: ExtentCsumObjectID, Type: ExtentCsumKey, Offset: logical + 1}
		maxKey := DiskKey{ObjectID: ExtentCsumObjectID, Type: ExtentCsumKey, Offset: endAddr - 1}
		if err := fs.ScanRange(csumRoot, minKey, maxKey, func(item LeafItem) error {
			fillFromItem(item)
			if filledCount == numSectors {
				return errStopScan
			}
			return nil
		}); err != nil {
			return err
		}
	}

	if filledCount != numSectors {
		for i, ok := range filled {
			if !ok {
				return fmt.Errorf("btrfs: missing data checksum in CSUM_TREE for logical 0x%x", logical+uint64(i)*sectorSize)
			}
		}
	}
	return nil
}

// FileExtents returns the on-disk FileExtent items for regular file p (flushing dirty data first if writable).
func (fs *FS) FileExtents(p string) ([]FileExtent, error) {
	if !fs.readOnly {
		if err := fs.Sync(); err != nil {
			return nil, err
		}
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		return nil, err
	}
	rootBytenr, ok := fs.liveSubvolRootLocked(r.subvolID)
	if !ok {
		return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, r.subvolID)
	}
	var exts []FileExtent
	minKey := DiskKey{ObjectID: r.ino, Type: ExtentDataKey, Offset: 0}
	maxKey := DiskKey{ObjectID: r.ino, Type: ExtentDataKey, Offset: math.MaxUint64}
	err = fs.ScanRange(rootBytenr, minKey, maxKey, func(item LeafItem) error {
		fe, err := ParseFileExtent(item.Key.Offset, item.Data)
		if err != nil {
			return err
		}
		exts = append(exts, fe)
		return nil
	})
	return exts, err
}

// BlockGroups returns all block groups (reading from BLOCK_GROUP_TREE or EXTENT_TREE as appropriate).
func (fs *FS) BlockGroups() ([]BlockGroupItem, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	return fs.loadBlockGroupsLocked()
}

func (fs *FS) loadBlockGroupsLocked() ([]BlockGroupItem, error) {
	treeRoot := fs.extentRoot.Bytenr
	if fs.sb.CompatROFlags&CompatROBlockGroupTree != 0 && fs.hasBlockGroup {
		treeRoot = fs.blockGroupRoot.Bytenr
	}
	minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}

	var bgs []BlockGroupItem
	err := fs.ScanRange(treeRoot, minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type != BlockGroupItemKey {
			return nil
		}
		bg, err := ParseBlockGroupItem(item.Key, item.Data)
		if err != nil {
			return err
		}
		bgs = append(bgs, bg)
		return nil
	})
	return bgs, err
}

// StatFS returns filesystem capacity and usage statistics.
func (fs *FS) StatFS() (StatFSInfo, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()

	total := fs.sb.TotalBytes
	used := fs.sb.BytesUsed
	if fs.alloc != nil {
		used = fs.alloc.totalUsedBytes() + fs.totalDirtyBytes
	}
	var free uint64
	if total > used {
		free = total - used
	}
	return StatFSInfo{
		TotalBytes: total,
		UsedBytes:  used,
		FreeBytes:  free,
		SectorSize: fs.sb.SectorSize,
		NodeSize:   fs.sb.NodeSize,
		Label:      fs.sb.LabelString(),
		FSID:       fs.sb.FSID,
		CsumType:   fs.sb.CsumType,
		Generation: fs.sb.Generation,
	}, nil
}

// Verify flushes any uncommitted writes and checks all reachable B-tree blocks
// (checksums + headers) and verifies all regular file data checksums.
func (fs *FS) Verify() (VerifyReport, error) {
	if !fs.readOnly {
		if err := fs.Sync(); err != nil {
			return VerifyReport{}, err
		}
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()

	var report VerifyReport
	visited := make(map[uint64]bool)

	checkRoot := func(name string, bytenr uint64) error {
		if bytenr == 0 {
			return nil
		}
		report.RootsChecked++
		return fs.walkTreeBlocks(bytenr, visited, func(_ *TreeNode) error {
			report.TreeBlocksChecked++
			return nil
		})
	}

	if err := checkRoot("ROOT_TREE", fs.sb.Root); err != nil {
		return report, err
	}
	if err := checkRoot("CHUNK_TREE", fs.sb.ChunkRoot); err != nil {
		return report, err
	}
	if err := checkRoot("EXTENT_TREE", fs.extentRoot.Bytenr); err != nil {
		return report, err
	}
	if err := checkRoot("DEV_TREE", fs.devRoot.Bytenr); err != nil {
		return report, err
	}
	if err := checkRoot("CSUM_TREE", fs.csumRoot.Bytenr); err != nil {
		return report, err
	}
	if fs.hasFreeSpace {
		if err := checkRoot("FREE_SPACE_TREE", fs.freeSpaceRoot.Bytenr); err != nil {
			return report, err
		}
	}
	if fs.hasBlockGroup {
		if err := checkRoot("BLOCK_GROUP_TREE", fs.blockGroupRoot.Bytenr); err != nil {
			return report, err
		}
	}
	if fs.hasQuotaTree {
		if err := checkRoot("QUOTA_TREE", fs.quotaRoot.Bytenr); err != nil {
			return report, err
		}
	}
	if fs.hasUUIDTree {
		if err := checkRoot("UUID_TREE", fs.uuidRoot.Bytenr); err != nil {
			return report, err
		}
	}
	if fs.hasRaidStripe {
		if err := checkRoot("RAID_STRIPE_TREE", fs.raidStripeRoot.Bytenr); err != nil {
			return report, err
		}
	}

	sectorSize := uint64(fs.sb.SectorSize)
	for id, ri := range fs.subvols {
		if err := checkRoot(fmt.Sprintf("SUBVOL_%d", id), ri.Bytenr); err != nil {
			return report, err
		}
		// Verify all file extents in this subvolume
		inodeFlags := make(map[uint64]uint64)
		minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
		maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
		err := fs.ScanRange(ri.Bytenr, minKey, maxKey, func(item LeafItem) error {
			switch item.Key.Type {
			case InodeItemKey:
				in, err := ParseInodeItem(item.Data)
				if err != nil {
					return err
				}
				inodeFlags[item.Key.ObjectID] = in.Flags
				if in.IsRegular() {
					report.FilesChecked++
				}
			case ExtentDataKey:
				fe, err := ParseFileExtent(item.Key.Offset, item.Data)
				if err != nil {
					return err
				}
				if fe.Type != FileExtentReg || fe.DiskBytenr == 0 {
					return nil
				}
				verifyCsum := (inodeFlags[item.Key.ObjectID] & InodeNoDataSum) == 0
				if fe.Compression != CompressNone {
					buf := make([]byte, fe.DiskNumBytes)
					if err := fs.readExtentVerified(fe.DiskBytenr, buf, verifyCsum); err != nil {
						return err
					}
					if _, err := DecompressExtent(fe.Compression, buf, int(fe.RamBytes), int(sectorSize)); err != nil {
						return err
					}
					report.DataSectorsChecked += int((fe.DiskNumBytes + sectorSize - 1) / sectorSize)
				} else {
					logical := fe.DiskBytenr + fe.Offset
					buf := make([]byte, fe.NumBytes)
					if err := fs.readExtentVerified(logical, buf, verifyCsum); err != nil {
						return err
					}
					report.DataSectorsChecked += int((fe.NumBytes + sectorSize - 1) / sectorSize)
				}
			}
			return nil
		})
		if err != nil {
			return report, err
		}
	}

	return report, nil
}
