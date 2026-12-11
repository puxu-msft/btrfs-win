package btrfs

import (
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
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
	ErrClosed       = errors.New("btrfs: filesystem is closed")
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

// DirStamp captures a directory inode's immutable change-detection tuple for WinFspDirCaseCache validation.
type DirStamp struct {
	InodeGen  uint64
	Sequence  uint64
	Size      uint64
	MTimeSec  int64
	MTimeNsec uint32
}

// DirStampFromInode builds a DirStamp from an InodeItem.
func DirStampFromInode(in InodeItem) DirStamp {
	return DirStamp{
		InodeGen:  in.Generation,
		Sequence:  in.Sequence,
		Size:      in.Size,
		MTimeSec:  in.MTime.Sec,
		MTimeNsec: in.MTime.Nsec,
	}
}

// DirMutationStamp reports a parent directory's sequence transition after an atomic mutation.
type DirMutationStamp struct {
	SubvolID uint64
	DirIno   uint64
	PrevSeq  uint64
	NewStamp DirStamp
}

// CaseInsensitiveDirLookup resolves a name inside a directory using an external bounded LRU cache.
type CaseInsensitiveDirLookup func(
	subvolID uint64,
	dirIno uint64,
	stamp DirStamp,
	requestedName string,
	scanDirNames func() ([]string, error),
) (matchedName string, found bool, err error)

// PerDirCaseLookup resolves requestedName inside (subvolID, dirIno) while caching the directory's
// persisted user.casesensitive boolean alongside its DirStamp-validated case map.
// Returns (matchedName, found, dirIsCaseSensitive, err).
type PerDirCaseLookup func(
	subvolID uint64,
	dirIno uint64,
	stamp DirStamp,
	requestedName string,
	loadCaseSensitive func() (bool, error),
	scanDirNames func() ([]string, error),
) (matchedName string, found bool, dirCaseSensitive bool, err error)

const (
	defaultDirtyByteLimit uint64 = 64 * 1024 * 1024 // 64 MiB dirty data triggers automatic COW commit
	defaultDirtyMetaLimit int    = 4096             // 4096 dirty metadata ops triggers automatic COW commit
	defaultFlushInterval         = 5 * time.Second  // background writeback flush interval
)

// FS represents an opened Btrfs filesystem (single- or multi-device).
// Lock hierarchy (strictly acyclic): commitMu -> mu -> wbMu.
type FS struct {
	commitMu       sync.Mutex // serializes disk commits/flushes without blocking wbMu or concurrent reads
	mu             sync.RWMutex
	devices        *DeviceSet
	opts           FSOptions
	metrics        *Metrics
	maint          *OnlineMaintenanceManager
	maintInitOnce  sync.Once
	readOnly       bool
	openReadOnly   bool // immutable after Open; distinguishes mounted-RO from runtime forced-RO after commitBroken
	readOnlyForced bool
	readOnlyReason string

	sb               *Superblock
	chunks           *ChunkMap
	chunkTreeUUID    [16]byte
	allDevItems      map[uint64]DevItem // all DEV_ITEMs from CHUNK_TREE (including missing members in degraded mode)
	degraded         bool
	degradedRW       bool
	missingDevIDs    []uint64
	zoned            bool
	zoneSize         uint64
	highWaterLogical uint64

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
	// Records startup tree nodes that needed replica fallback while startup SyncAll barrier was pending.
	deferStartupHeal bool
	startupHealQueue []startupHealNode

	// Concurrent sharded LRU caches (safe under RLock without taking mu.Lock)
	nodeCache            *shardedNodeCache
	compCache            *shardedCompCache
	stagedNodeMap        atomic.Pointer[StagedNodeMap]
	inFlightNodes        map[uint64]*TreeNode // immutable dirty tree nodes of a Phase-3 committing tx (guarded by mu)
	inFlightCommitActive atomic.Bool          // true while a decoupled Phase-3 commit is persisting to disk under commitMu

	// Concurrent per-directory lowercase name index for O(1) case-insensitive lookups on Windows
	dirLowerMu sync.RWMutex
	dirLower   map[inodeKey]map[string]string

	// Concurrent per-inode xattr cache for zero-overhead WinFsp EA/DOSATTRIB lookups
	xattrCacheMu  sync.RWMutex
	xattrCache    map[inodeKey][]XattrPair
	xattrCacheGen uint64 // bumped on every mutation/invalidation to prevent stale concurrent readers from publishing old values

	// Double-buffered writeback state (guarded by wbMu, strictly below mu in lock order).
	wbMu            sync.Mutex
	dirtyFiles      map[inodeKey]*dirtyFile
	flushingFiles   map[inodeKey]*dirtyFile
	totalDirtyBytes uint64
	dirtyAtomic     atomic.Int64
	flushingAtomic  atomic.Int64
	hasDirtyAtomic  atomic.Bool

	// Persistent transaction / staged metadata state (guarded by mu.Lock).
	alloc                 *spaceAllocator
	activeTx              *tx
	flushingTimeOverrides map[inodeKey]inodeTimeOverride // preserves explicit SetTimes made while a file is in flushingFiles
	dirtyMetaOps          int
	syncMode            atomic.Bool
	dirtyByteLimit      uint64
	dirtyMetaLimit      int
	lastDirtyTime       time.Time
	needsDiskSync       atomic.Bool      // true when latest written superblock skipped post_sb_sync (on-flush mode)
	lastWrittenSbGen    uint64           // highest generation whose superblock mirrors finished writing to devices
	lastSyncedSbGen     uint64           // highest generation whose superblock mirrors are durably synced on disk
	lastUnsyncedGen     uint64           // highest generation awaiting a post-superblock SyncAll()
	savedPinnedAwaiting []pinnedGenEntry // preserved pinnedAwaiting entries across allocator rebuilds
	deferredDiscards    []deferredDiscardBatch

	stickyErrMu     sync.Mutex
	wbErr           error // sticky writeback/async flush failure returned by Sync/Close/writes
	hasStickyErr    atomic.Bool
	commitBroken    bool // latched when superblock publication outcome is ambiguous; permanently blocks writes
	commitBrokenErr error

	bgStop         chan struct{}
	bgDone         chan struct{}
	bgFlushTrigger chan WritebackTrigger
	closedAtomic   atomic.Bool
	closeOnce      sync.Once
}

type subvolLinkKey struct {
	parentSubvol uint64
	dirID        uint64
	name         string
}

type deferredDiscardBatch struct {
	freeGen   uint64
	intervals []interval
}

type inodeTimeOverride struct {
	hasMTime bool
	mtime    Timespec
	ctime    Timespec
}

type startupHealNode struct {
	logical uint64
	exp     TreeExpectation
}

// OpenOptions customizes filesystem open behavior.
type OpenOptions struct {
	// SuppressSelfHeal disables automatic read-time self-healing (used by scrub so all bad replicas are reported).
	SuppressSelfHeal bool
	// Degraded allows opening a multi-device volume with missing member devices (forces read-only unless DegradedRW is also set).
	Degraded bool
	// DegradedRW explicitly allows degraded read-write access when all chunks satisfy per-profile redundancy tolerance.
	DegradedRW bool
}

// Open mounts a single-device Btrfs filesystem from blockdev.Device.
func Open(dev blockdev.Device) (*FS, error) {
	return OpenMulti([]blockdev.Device{dev})
}

// OpenWithFSOptions mounts a single-device Btrfs filesystem with explicit Layer 2/3 FSOptions.
func OpenWithFSOptions(dev blockdev.Device, opts FSOptions) (*FS, error) {
	return OpenMultiWithFSOptions([]blockdev.Device{dev}, opts)
}

// OpenMulti mounts a single- or multi-device Btrfs volume from all member devices.
func OpenMulti(devs []blockdev.Device) (*FS, error) {
	return OpenMultiWithOptions(devs, OpenOptions{})
}

// OpenMultiWithOptions mounts a single- or multi-device Btrfs volume with custom open options.
func OpenMultiWithOptions(devs []blockdev.Device, opts OpenOptions) (*FS, error) {
	fsOpts := DefaultFSOptions()
	fsOpts.SuppressSelfHeal = opts.SuppressSelfHeal
	fsOpts.Degraded = opts.Degraded || opts.DegradedRW
	fsOpts.DegradedRW = opts.DegradedRW
	return OpenMultiWithFSOptions(devs, fsOpts)
}

// OpenMultiWithFSOptions mounts a single- or multi-device Btrfs volume with full FSOptions.
func OpenMultiWithFSOptions(devs []blockdev.Device, opts FSOptions) (*FS, error) {
	ds, sb, err := NewDeviceSet(devs)
	if err != nil {
		return nil, err
	}
	return OpenDeviceSetWithFSOptions(ds, sb, opts)
}

// OpenDeviceSetWithFSOptions mounts a Btrfs volume from a pre-opened DeviceSet + authoritative Superblock
// without re-reading superblocks from disk.
func OpenDeviceSetWithFSOptions(ds *DeviceSet, sb *Superblock, opts FSOptions) (*FS, error) {
	if ds == nil || sb == nil {
		return nil, fmt.Errorf("btrfs: nil DeviceSet or Superblock")
	}
	allowDegraded := opts.Degraded || opts.DegradedRW
	if uint64(ds.Count()) < sb.NumDevices && !allowDegraded {
		return nil, fmt.Errorf("btrfs: incomplete multi-device volume (provided %d of %d devices; pass -degraded for read-only degraded rescue)", ds.Count(), sb.NumDevices)
	}
	if unknownIncompat := sb.IncompatFlags &^ IncompatSupportedMask; unknownIncompat != 0 {
		return nil, fmt.Errorf("%w: unsupported incompat_flags 0x%x", ErrUnsupported, unknownIncompat)
	}
	if (sb.IncompatFlags&IncompatRAIDStripeTree) != 0 && (sb.IncompatFlags&IncompatRAID56) != 0 {
		return nil, fmt.Errorf("%w: RAID5/6 cannot be combined with RAID_STRIPE_TREE (incompat_flags=0x%x)", ErrUnsupported, sb.IncompatFlags)
	}

	// Validate Zoned Btrfs invariants (Linux 6.x btrfs_check_zoned_mode).
	incompatZoned := (sb.IncompatFlags & IncompatZoned) != 0
	var (
		zonedDevices int
		zoneSize     uint64
	)
	for _, m := range ds.Members() {
		zd, ok := blockdev.AsZoned(m.Dev)
		if !ok {
			if incompatZoned {
				return nil, fmt.Errorf("%w: volume has INCOMPAT_ZONED but member devid=%d is not a ZonedDevice (attach <path>.zoned.json sidecar or open via virtual HM-SMR / Windows SCSI ZBC device)",
					ErrUnsupported, m.DevItem.DevID)
			}
			continue
		}
		zinfo := zd.ZonedInfo()
		if zinfo.Model == blockdev.ZonedModelHostManaged && !incompatZoned {
			return nil, fmt.Errorf("%w: host-managed zoned device devid=%d requires INCOMPAT_ZONED", ErrUnsupported, m.DevItem.DevID)
		}
		if incompatZoned {
			if err := validateZonedZoneSize(zinfo.ZoneSize); err != nil {
				return nil, err
			}
			if zoneSize == 0 {
				zoneSize = zinfo.ZoneSize
			} else if zinfo.ZoneSize != zoneSize {
				return nil, fmt.Errorf("%w: unequal zoned device zone sizes (%d vs %d)", ErrUnsupported, zinfo.ZoneSize, zoneSize)
			}
			zonedDevices++
		}
	}
	if incompatZoned {
		if zonedDevices != ds.Count() {
			return nil, fmt.Errorf("%w: cannot mix zoned and non-zoned devices", ErrUnsupported)
		}
		if sb.IncompatFlags&IncompatMixedGroups != 0 {
			return nil, fmt.Errorf("%w: zoned mode does not support mixed-bg (INCOMPAT_MIXED_GROUPS)", ErrUnsupported)
		}
		if sb.IncompatFlags&IncompatRAID56 != 0 {
			return nil, fmt.Errorf("%w: zoned mode does not support RAID5/6", ErrUnsupported)
		}
	}

	def := DefaultFSOptions()
	if opts.DirtyFlushThresholdBytes <= 0 {
		opts.DirtyFlushThresholdBytes = def.DirtyFlushThresholdBytes
	}
	if opts.DirtyBackpressureBytes <= 0 {
		opts.DirtyBackpressureBytes = opts.EffectiveBackpressureBytes()
	}
	if opts.BackgroundFlushInterval == 0 {
		opts.BackgroundFlushInterval = def.BackgroundFlushInterval
	}
	if opts.StagedMetaMaxOps <= 0 {
		opts.StagedMetaMaxOps = def.StagedMetaMaxOps
	}
	if opts.StagedMetaMaxDirtyNodes <= 0 {
		opts.StagedMetaMaxDirtyNodes = def.StagedMetaMaxDirtyNodes
	}
	if opts.StagedMetaMaxDelayedRefs <= 0 {
		opts.StagedMetaMaxDelayedRefs = def.StagedMetaMaxDelayedRefs
	}
	if opts.MaxDataExtentBytes == 0 {
		opts.MaxDataExtentBytes = def.MaxDataExtentBytes
	}
	if secSz := uint64(sb.SectorSize); secSz > 0 {
		aligned := (opts.MaxDataExtentBytes / secSz) * secSz
		if aligned < secSz {
			aligned = secSz
		}
		opts.MaxDataExtentBytes = aligned
	}
	if opts.NodeCacheCapacity <= 0 {
		opts.NodeCacheCapacity = def.NodeCacheCapacity
	}
	if opts.CompressedExtentCache <= 0 {
		opts.CompressedExtentCache = def.CompressedExtentCache
	}

	readOnlyForced := false
	readOnlyReason := ""
	if unknownCompatRO := sb.CompatROFlags &^ CompatROSupportedMask; unknownCompatRO != 0 {
		readOnlyForced = true
		readOnlyReason = fmt.Sprintf("unknown compat_ro_flags 0x%x", unknownCompatRO)
	}
	// Safety default: degraded mode is strictly read-only unless DegradedRW is explicitly requested.
	degradedRO := allowDegraded && !opts.DegradedRW
	effectiveRO := ds.AnyReadOnly() || readOnlyForced || degradedRO
	effectiveDegradedRW := allowDegraded && opts.DegradedRW && !effectiveRO

	metrics := newMetrics()
	metrics.VhdxOpenNs.Store(ds.OpenDurationNs())

	fs := &FS{
		devices:          ds,
		opts:             opts,
		metrics:          metrics,
		readOnly:         effectiveRO,
		readOnlyForced:   readOnlyForced,
		readOnlyReason:   readOnlyReason,
		sb:               sb,
		chunks:           NewChunkMap(0),
		allDevItems:      make(map[uint64]DevItem),
		degraded:         allowDegraded,
		degradedRW:       effectiveDegradedRW,
		zoned:            incompatZoned,
		zoneSize:         zoneSize,
		subvols:          make(map[uint64]RootItem),
		defaultCompress:  opts.Compression,
		discardOnCommit:  !effectiveRO && opts.DiscardOnFree,
		// Always suppress read-time self-healing during startup tree loading until the
		// writable open SyncAll() crash barrier and stale-mirror healing have completed.
		suppressSelfHeal: true,
		deferStartupHeal: !effectiveRO && !opts.SuppressSelfHeal,
		nodeCache:        newShardedNodeCache(opts.NodeCacheCapacity),
		compCache:        newShardedCompCache(int(opts.CompressedExtentCache)),
		dirLower:         make(map[inodeKey]map[string]string),
		xattrCache:       make(map[inodeKey][]XattrPair),
		dirtyFiles:       make(map[inodeKey]*dirtyFile),
		dirtyByteLimit:   uint64(opts.DirtyFlushThresholdBytes),
		dirtyMetaLimit:   opts.StagedMetaMaxOps,
	}
	fs.syncMode.Store(opts.SyncMode)
	fs.stagedNodeMap.Store(EmptyStagedNodeMap)
	fs.maint = newOnlineMaintenanceManager(fs)

	// Bootstrap system chunks from superblock, then read full CHUNK_TREE in a single pass.
	if err := fs.chunks.LoadSysChunkArray(sb.SysChunkArray[:sb.SysChunkArraySize]); err != nil {
		return nil, err
	}
	// Validate bootstrap SYSTEM chunks against missing devices before touching CHUNK_TREE.
	if err := fs.validateChunksDegradedLocked(allowDegraded); err != nil {
		return nil, err
	}
	chunkT0 := time.Now()
	if err := fs.loadChunkTree(); err != nil {
		return nil, err
	}
	fs.metrics.ChunkTreeLoadNs.Store(time.Since(chunkT0).Nanoseconds())

	// Enforce per-profile RAID missing-device tolerance across ALL loaded chunks (SYSTEM/METADATA/DATA/MIXED).
	if err := fs.validateChunksDegradedLocked(allowDegraded); err != nil {
		return nil, err
	}
	if (sb.IncompatFlags & IncompatRAIDStripeTree) != 0 {
		for _, ch := range fs.chunks.Chunks() {
			if IsRaid56Profile(ch.Type) {
				return nil, fmt.Errorf("%w: RAID5/6 chunk 0x%x cannot be combined with RAID_STRIPE_TREE", ErrUnsupported, ch.Logical)
			}
		}
	}
	if len(fs.missingDevIDs) > 0 {
		fs.degraded = true
	}
	if fs.degradedRW {
		ds.AllowDegradedWrite = true
	}
	if fs.degraded && opts.EventLog != nil {
		opts.EventLog.LogDegradedMount(fs.readOnly, fs.degradedRW, sb.NumDevices, ds.Count(), fs.missingDevIDs)
	}

	rootT0 := time.Now()
	if err := fs.loadRootTree(); err != nil {
		return nil, err
	}
	fs.metrics.RootTreeLoadNs.Store(time.Since(rootT0).Nanoseconds())

	if err := fs.loadQuotaTreeLocked(); err != nil {
		return nil, err
	}

	if fs.zoned {
		for _, c := range fs.chunks.Chunks() {
			if !ZonedProfileSupported(c.Type, fs.hasRaidStripe) {
				return nil, fmt.Errorf("%w: zoned chunk 0x%x uses unsupported profile %s (data non-SINGLE requires RAID_STRIPE_TREE)",
					ErrUnsupported, c.Logical, BlockGroupFlagsString(c.Type))
			}
			if c.Length%fs.zoneSize != 0 {
				return nil, fmt.Errorf("btrfs zoned: chunk 0x%x length 0x%x is not aligned to zone_size 0x%x", c.Logical, c.Length, fs.zoneSize)
			}
			for _, s := range c.Stripes {
				if s.Offset%fs.zoneSize != 0 {
					return nil, fmt.Errorf("btrfs zoned: chunk 0x%x stripe devid=%d offset 0x%x is not aligned to zone_size 0x%x",
						c.Logical, s.DevID, s.Offset, fs.zoneSize)
				}
			}
		}
		fs.refreshZonedActiveCount()
	}

	if fs.sb.LogRoot != 0 {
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

	if fs.readOnlyForced && fs.readOnlyReason != "" {
		opts.EventLog.LogForcedReadOnly(fs.readOnlyReason)
	}

	fs.lastWrittenSbGen = sb.Generation
	fs.lastSyncedSbGen = sb.Generation
	fs.openReadOnly = fs.readOnly

	if !fs.readOnly {
		// Crash-safety startup barrier:
		// 1. Flush all writable member devices so any page-cache writes (data/tree/SB G from a
		//    prior process crashed under -post-sb-sync on-flush) become durable BEFORE any writes,
		//    self-healing, mirror healing, or block reuse.
		if err := ds.SyncAll(); err != nil {
			return nil, fmt.Errorf("btrfs: writable open startup SyncAll barrier: %w", err)
		}
		// 2. Detect and repair any lagging or corrupt superblock mirrors (without touching an
		//    already-valid mirror at sb.Generation) and issue a second SyncAll barrier so all
		//    mirrors form a redundant durable baseline before any block reuse.
		healed, err := fs.healStaleSuperblockMirrorsOnWritableOpenLocked()
		if err != nil {
			return nil, err
		}
		if healed {
			if err := ds.SyncAll(); err != nil {
				return nil, fmt.Errorf("btrfs: writable open healed-mirror SyncAll barrier: %w", err)
			}
		}
		fs.deferStartupHeal = false
		fs.suppressSelfHeal = opts.SuppressSelfHeal
		if !fs.suppressSelfHeal && len(fs.startupHealQueue) > 0 {
			queue := fs.startupHealQueue
			fs.startupHealQueue = nil
			for _, item := range queue {
				fs.nodeCache.Delete(item.logical)
				_, _ = fs.readNodeExpected(item.logical, item.exp)
			}
		} else {
			fs.startupHealQueue = nil
		}
		fs.bgStop = make(chan struct{})
		fs.bgDone = make(chan struct{})
		fs.bgFlushTrigger = make(chan WritebackTrigger, 1)
		go fs.bgFlusher()
	} else {
		fs.deferStartupHeal = false
		fs.startupHealQueue = nil
		fs.suppressSelfHeal = opts.SuppressSelfHeal
	}
	return fs, nil
}

// healStaleSuperblockMirrorsOnWritableOpenLocked repairs any lagging or corrupt superblock mirror
// on writable member devices to fs.sb.Generation without modifying mirrors already valid at
// fs.sb.Generation (preserving the authoritative mirror untouched until replicas catch up).
func (fs *FS) healStaleSuperblockMirrorsOnWritableOpenLocked() (bool, error) {
	if fs.zoned {
		// Zoned superblocks live in append-only circular log zones; never overwrite legacy fixed offsets.
		return false, nil
	}
	healedAny := false
	buf := make([]byte, SuperblockSize)
	for _, m := range fs.devices.Members() {
		devSB := *fs.sb
		devSB.DevItem = m.DevItem
		devSize := m.Dev.Size()
		if m.DevItem.TotalBytes > 0 && int64(m.DevItem.TotalBytes) < devSize {
			devSize = int64(m.DevItem.TotalBytes)
		}
		for _, sbOff := range SuperblockOffsets {
			if sbOff+SuperblockSize > devSize {
				continue
			}
			needsHeal := false
			if _, err := m.Dev.ReadAt(buf, sbOff); err != nil {
				needsHeal = true
			} else if existing, perr := ParseSuperblock(buf, uint64(sbOff)); perr != nil || existing.Generation != fs.sb.Generation {
				needsHeal = true
			}
			if !needsHeal {
				continue
			}
			raw, err := devSB.Marshal(uint64(sbOff))
			if err != nil {
				return healedAny, fmt.Errorf("btrfs: marshal superblock mirror at 0x%x during writable open heal: %w", sbOff, err)
			}
			if _, err := m.Dev.WriteAt(raw, sbOff); err != nil {
				return healedAny, fmt.Errorf("btrfs: heal stale superblock mirror devid=%d at 0x%x: %w", m.DevItem.DevID, sbOff, err)
			}
			healedAny = true
		}
	}
	return healedAny, nil
}

// Options returns the effective FSOptions for this filesystem instance.
func (fs *FS) Options() FSOptions {
	fs.mu.RLock()
	o := fs.opts
	o.Compression = fs.defaultCompress
	o.DiscardOnFree = fs.discardOnCommit
	fs.mu.RUnlock()
	o.SyncMode = fs.syncMode.Load()
	return o
}

// Metrics returns the zero-allocation atomic metrics struct for this filesystem.
func (fs *FS) Metrics() *Metrics { return fs.metrics }

// IsZoned reports whether this filesystem operates in Linux 6.x INCOMPAT_ZONED mode.
func (fs *FS) IsZoned() bool { return fs.zoned }

// ZoneSize returns the uniform device zone size in bytes (0 for non-zoned filesystems).
func (fs *FS) ZoneSize() uint64 { return fs.zoneSize }

// DeviceSet returns the underlying DeviceSet.
func (fs *FS) DeviceSet() *DeviceSet { return fs.devices }

// CurrentDirtyBytes returns the current buffered dirty writeback bytes.
func (fs *FS) CurrentDirtyBytes() int64 { return fs.dirtyAtomic.Load() }

// CurrentFlushingBytes returns the current in-flight flushing writeback bytes.
func (fs *FS) CurrentFlushingBytes() int64 { return fs.flushingAtomic.Load() }

// SbSyncStats returns (lastWrittenSbGen, lastSyncedSbGen, pendingPinBytes) for metrics observability.
func (fs *FS) SbSyncStats() (lastWrittenGen, lastSyncedGen, pendingPinBytes uint64) {
	fs.mu.RLock()
	lastWrittenGen = fs.lastWrittenSbGen
	lastSyncedGen = fs.lastSyncedSbGen
	if fs.alloc != nil {
		pendingPinBytes = fs.alloc.totalPinnedAwaitingBytes()
	}
	for _, e := range fs.savedPinnedAwaiting {
		if e.iv.end > e.iv.start {
			pendingPinBytes += e.iv.end - e.iv.start
		}
	}
	fs.mu.RUnlock()
	return lastWrittenGen, lastSyncedGen, pendingPinBytes
}

// NodeCacheStats returns (hits, misses, evictions) from the sharded B-tree node LRU cache.
func (fs *FS) NodeCacheStats() (hits, misses, evictions int64) {
	if fs.nodeCache == nil {
		return 0, 0, 0
	}
	return fs.nodeCache.Stats()
}

func (fs *FS) effectiveAsyncWriteback() bool {
	if fs.readOnly || fs.syncMode.Load() {
		return false
	}
	if fs.opts.AsyncWriteback != nil {
		return *fs.opts.AsyncWriteback
	}
	return fs.opts.BackgroundFlushInterval > 0
}

func (fs *FS) recordStickyWriteError(err error) {
	if err == nil {
		return
	}
	fs.stickyErrMu.Lock()
	first := fs.wbErr == nil
	if first {
		fs.wbErr = err
		fs.hasStickyErr.Store(true)
	}
	fs.stickyErrMu.Unlock()
	if first {
		fs.opts.EventLog.LogStickyWriteError(err)
		fmt.Fprintf(os.Stderr, "[%s] btrfs: fatal writeback error recorded: %v\n", time.Now().Format("2006-01-02 15:04:05"), err)
	}
}

func (fs *FS) getStickyWriteError() error {
	if !fs.hasStickyErr.Load() {
		return nil
	}
	fs.stickyErrMu.Lock()
	err := fs.wbErr
	fs.stickyErrMu.Unlock()
	return err
}

func (fs *FS) triggerBackgroundFlush(trigger WritebackTrigger) {
	if fs.closedAtomic.Load() || fs.readOnly || fs.hasStickyErr.Load() || fs.bgFlushTrigger == nil {
		return
	}
	select {
	case fs.bgFlushTrigger <- trigger:
	default:
	}
}

// ReadOnly reports whether the filesystem is mounted read-only (including forced read-only fallback).
func (fs *FS) ReadOnly() bool { return fs.readOnly }

// ReadOnlyForced reports whether the engine degraded the volume to read-only due to unknown
// CompatROFlags or an unreplayable log_root.
func (fs *FS) ReadOnlyForced() bool { return fs.readOnlyForced }

// ReadOnlyReason returns the human-readable reason when ReadOnlyForced() is true.
func (fs *FS) ReadOnlyReason() string { return fs.readOnlyReason }

// Degraded reports whether this volume was opened in degraded mode or has missing member devices.
func (fs *FS) Degraded() bool {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	return fs.degraded || len(fs.missingDevIDs) > 0
}

// DegradedRW reports whether degraded read-write mode is active.
func (fs *FS) DegradedRW() bool {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	return fs.degradedRW && !fs.readOnly
}

// MissingDevIDs returns a sorted copy of member dev_ids declared in CHUNK_TREE but absent from DeviceSet.
func (fs *FS) MissingDevIDs() []uint64 {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	out := make([]uint64, len(fs.missingDevIDs))
	copy(out, fs.missingDevIDs)
	return out
}

// AllDevices returns all DEV_ITEMs known from CHUNK_TREE (including missing devices in degraded mode), sorted by DevID.
func (fs *FS) AllDevices() []DevItem {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	out := make([]DevItem, 0, len(fs.allDevItems))
	for _, di := range fs.allDevItems {
		out = append(out, di)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].DevID < out[j].DevID })
	return out
}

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
	var ticker *time.Ticker
	var tickCh <-chan time.Time
	if fs.opts.BackgroundFlushInterval > 0 {
		ticker = time.NewTicker(fs.opts.BackgroundFlushInterval)
		tickCh = ticker.C
		defer ticker.Stop()
	}
	for {
		select {
		case <-fs.bgStop:
			return
		case <-tickCh:
			if fs.closedAtomic.Load() || fs.readOnly || fs.hasStickyErr.Load() || fs.syncMode.Load() {
				continue
			}
			if !fs.hasDirtyFast() {
				continue
			}
			if err := fs.FlushInternal(TriggerTimer); err != nil {
				fs.recordStickyWriteError(err)
			}
		case trig := <-fs.bgFlushTrigger:
			if fs.closedAtomic.Load() || fs.readOnly || fs.hasStickyErr.Load() {
				continue
			}
			for !fs.closedAtomic.Load() && !fs.readOnly && !fs.hasStickyErr.Load() {
				if !fs.hasDirtyFast() {
					break
				}
				if err := fs.FlushInternal(trig); err != nil {
					fs.recordStickyWriteError(err)
					break
				}
				if uint64(fs.dirtyAtomic.Load()) < fs.dirtyByteLimit {
					break
				}
				trig = TriggerThreshold
			}
		}
	}
}

func (fs *FS) hasDirtyFast() bool {
	if fs.hasDirtyAtomic.Load() {
		return true
	}
	fs.mu.RLock()
	hasTx := fs.activeTx != nil
	fs.mu.RUnlock()
	return hasTx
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
	fs.syncMode.Store(syncMode)
	if syncMode {
		return fs.FlushInternal(TriggerExplicitFlush)
	}
	return nil
}

// Sync atomically commits all buffered writeback data and dirty metadata to disk.
func (fs *FS) Sync() error {
	return fs.FlushInternal(TriggerExplicitFlush)
}

// shouldSyncPostSb decides whether a commit for trigger must run a post-superblock SyncAll barrier.
// Mandatory pre-superblock SyncAll always runs regardless of this setting.
func (fs *FS) shouldSyncPostSb(trigger WritebackTrigger) bool {
	if fs.syncMode.Load() || fs.opts.PostSbSync == PostSbSyncAlways {
		return true
	}
	switch trigger {
	case TriggerThreshold, TriggerBackpressure, TriggerTimer, TriggerStagedMeta:
		return false
	default:
		return true
	}
}

// FlushInternal atomically commits all buffered dirty files and staged metadata under commitMu.
func (fs *FS) FlushInternal(trigger WritebackTrigger) error {
	if err := fs.getStickyWriteError(); err != nil {
		return err
	}
	if fs.openReadOnly {
		return nil
	}
	fs.metrics.RecordTrigger(trigger)

	waitT0 := time.Now()
	fs.commitMu.Lock()
	if wait := time.Since(waitT0).Nanoseconds(); wait > 0 {
		fs.metrics.FlushingWaitNs.Add(wait)
	}
	defer fs.commitMu.Unlock()

	if err := fs.getStickyWriteError(); err != nil {
		return err
	}
	syncToDisk := fs.shouldSyncPostSb(trigger)
	return fs.commitStagedAndDirtyUnderCommitMu(trigger, syncToDisk)
}

// syncPendingSuperblockUnderCommitMu flushes any previously deferred post_sb_sync barrier
// when no new dirty data/metadata exists, releasing pinnedAwaitingSync and eligible discards.
// Caller must hold fs.commitMu.
func (fs *FS) syncPendingSuperblockUnderCommitMu() error {
	if !fs.needsDiskSync.Load() {
		return nil
	}
	fs.mu.RLock()
	targetGen := fs.lastWrittenSbGen
	fs.mu.RUnlock()

	postT0 := time.Now()
	if err := fs.devices.SyncAll(); err != nil {
		fs.recordStickyWriteError(err)
		return fmt.Errorf("btrfs: sync pending superblock: %w", err)
	}
	postNs := time.Since(postT0).Nanoseconds()
	if fs.metrics != nil {
		fs.metrics.PostSbSyncNs.Add(postNs)
	}

	fs.mu.Lock()
	fs.onSuperblocksSyncedUpToLocked(targetGen)
	fs.mu.Unlock()
	return nil
}

// onSuperblocksSyncedUpToLocked releases all pinnedAwaitingSync and deferredDiscards with freeGen <= maxGen.
// Caller must hold fs.mu.Lock().
func (fs *FS) onSuperblocksSyncedUpToLocked(maxGen uint64) {
	if maxGen > fs.lastSyncedSbGen {
		fs.lastSyncedSbGen = maxGen
	}
	if fs.alloc != nil {
		fs.alloc.releaseSyncedPinsUpTo(maxGen)
	}
	if len(fs.savedPinnedAwaiting) > 0 {
		kept := fs.savedPinnedAwaiting[:0]
		for _, e := range fs.savedPinnedAwaiting {
			if e.freeGen > maxGen {
				kept = append(kept, e)
			}
		}
		if len(kept) == 0 {
			fs.savedPinnedAwaiting = nil
		} else {
			fs.savedPinnedAwaiting = kept
		}
	}
	fs.flushDeferredDiscardsUpToLocked(maxGen)
	if fs.lastUnsyncedGen <= maxGen {
		fs.needsDiskSync.Store(false)
	}
}

func (fs *FS) flushDeferredDiscardsUpToLocked(maxGen uint64) {
	if len(fs.deferredDiscards) == 0 {
		return
	}
	var ready []interval
	kept := fs.deferredDiscards[:0]
	for _, b := range fs.deferredDiscards {
		if b.freeGen <= maxGen {
			ready = append(ready, b.intervals...)
		} else {
			kept = append(kept, b)
		}
	}
	if len(kept) == 0 {
		fs.deferredDiscards = nil
	} else {
		fs.deferredDiscards = kept
	}
	if fs.discardOnCommit && len(ready) > 0 {
		fs.discardLogicalIntervalsLocked(ready)
	}
}

// invalidateAllocatorPreservingPinsLocked saves any unsynced pinnedAwaiting entries from fs.alloc
// before discarding fs.alloc so pre-publish rollbacks never drop crash-consistency pin protection.
func (fs *FS) invalidateAllocatorPreservingPinsLocked() {
	if fs.alloc != nil {
		if saved := fs.alloc.extractPinnedAwaitingSync(); len(saved) > 0 {
			fs.savedPinnedAwaiting = append(fs.savedPinnedAwaiting, saved...)
		}
		fs.alloc = nil
	}
}

func (fs *FS) hasDirtyLocked() bool {
	if fs.activeTx != nil || fs.inFlightCommitActive.Load() {
		return true
	}
	fs.wbMu.Lock()
	n := len(fs.dirtyFiles) + len(fs.flushingFiles)
	fs.wbMu.Unlock()
	return n > 0
}

func (fs *FS) ensureAllocatorLocked() (*spaceAllocator, error) {
	if fs.alloc != nil {
		return fs.alloc, nil
	}
	a, err := newSpaceAllocator(fs)
	if err != nil {
		return nil, err
	}
	if len(fs.savedPinnedAwaiting) > 0 {
		a.restorePinnedAwaitingSync(fs.savedPinnedAwaiting)
		fs.savedPinnedAwaiting = nil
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
	if zd, ok := blockdev.AsZoned(dev); ok {
		sb, err := readZonedSuperblock(dev, zd)
		if err == nil {
			return sb, nil
		}
		if zd.ZonedInfo().Model == blockdev.ZonedModelHostManaged {
			return nil, err
		}
	}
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
	fs.allDevItems = make(map[uint64]DevItem)
	var missing []uint64

	// Single-pass CHUNK_TREE scan for both DEV_ITEMs (objid=1) and CHUNK_ITEMs (objid=256).
	minKey := DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: FirstChunkTreeObjectID, Type: ChunkItemKey, Offset: math.MaxUint64}
	err = fs.ScanRange(fs.sb.ChunkRoot, minKey, maxKey, func(item LeafItem) error {
		if item.Key.ObjectID == DevItemsObjectID && item.Key.Type == DevItemKey {
			di, err := ParseDevItem(item.Data)
			if err != nil {
				return err
			}
			fs.allDevItems[di.DevID] = di
			if m, ok := fs.devices.Member(di.DevID); ok {
				m.DevItem = di
			} else {
				missing = append(missing, di.DevID)
			}
		} else if item.Key.ObjectID == FirstChunkTreeObjectID && item.Key.Type == ChunkItemKey {
			chunk, _, err := ParseChunkItem(item.Key.Offset, item.Data)
			if err != nil {
				return err
			}
			fs.chunks.Add(chunk)
		}
		return nil
	})
	if err != nil {
		return err
	}
	sort.Slice(missing, func(i, j int) bool { return missing[i] < missing[j] })
	fs.missingDevIDs = missing
	if len(missing) > 0 && !fs.degraded {
		return fmt.Errorf("btrfs: missing member device(s) dev_id=%v (pass -degraded for read-only degraded rescue)", missing)
	}
	return nil
}

// validateChunksDegradedLocked verifies every loaded chunk against RAID profile missing-device tolerance.
func (fs *FS) validateChunksDegradedLocked(allowDegraded bool) error {
	missingSet := make(map[uint64]struct{}, len(fs.missingDevIDs))
	for _, id := range fs.missingDevIDs {
		missingSet[id] = struct{}{}
	}
	for _, c := range fs.chunks.Chunks() {
		miss, err := ValidateChunkDegraded(c, fs.devices.Has)
		for _, id := range miss {
			missingSet[id] = struct{}{}
		}
		if err != nil {
			return fmt.Errorf("btrfs: degraded redundancy check failed: %w", err)
		}
		if !allowDegraded && len(miss) > 0 {
			return fmt.Errorf("btrfs: chunk 0x%x (%s) references missing member dev_id=%v (pass -degraded)",
				c.Logical, BlockGroupFlagsString(c.Type), miss)
		}
	}
	if len(missingSet) > len(fs.missingDevIDs) {
		out := make([]uint64, 0, len(missingSet))
		for id := range missingSet {
			out = append(out, id)
		}
		sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
		fs.missingDevIDs = out
	}
	return nil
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
		// Stop and join any active online maintenance task cleanly before marking FS closed
		// so an in-flight COW transaction finishes durably and never races with unmount flush.
		if fs.maint != nil {
			fs.maint.Shutdown()
		}
		fs.closedAtomic.Store(true)
		// Synchronize against any concurrent writer currently inside wbMu before flushing
		// so no new write can slip into dirtyFiles after FlushInternal(TriggerUnmount) starts.
		fs.wbMu.Lock()
		fs.wbMu.Unlock()
		if fs.bgStop != nil {
			close(fs.bgStop)
			<-fs.bgDone
		}
		if !fs.readOnly {
			commitErr = fs.FlushInternal(TriggerUnmount)
		}
		fs.mu.Lock()
		defer fs.mu.Unlock()
		if fs.commitBroken && commitErr == nil {
			commitErr = fs.commitBrokenErr
		} else if sticky := fs.getStickyWriteError(); sticky != nil && commitErr == nil {
			commitErr = sticky
		}
		fs.wbMu.Lock()
		remDirty := fs.dirtyFiles
		fs.dirtyFiles = nil
		fs.flushingFiles = nil
		fs.totalDirtyBytes = 0
		fs.dirtyAtomic.Store(0)
		fs.flushingAtomic.Store(0)
		fs.hasDirtyAtomic.Store(false)
		fs.wbMu.Unlock()
		releaseDirtyBatch(remDirty)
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
	k := inodeKey{subvolID: subvolID, ino: ino}
	fs.wbMu.Lock()
	dirty := fs.dirtyFiles[k]
	var flushing *dirtyFile
	if fs.flushingFiles != nil {
		flushing = fs.flushingFiles[k]
	}
	if dirty != nil && dirty.hasBase {
		in := dirty.liveInode()
		if !dirty.hasATime && flushing != nil && flushing.hasATime {
			in.ATime = flushing.atime
		}
		if !dirty.hasTimes && flushing != nil && flushing.hasTimes {
			in.MTime = flushing.mtime
			in.CTime = flushing.ctime
		}
		fs.wbMu.Unlock()
		return in, nil
	}
	if dirty == nil && flushing != nil && flushing.hasBase {
		in := flushing.liveInode()
		fs.wbMu.Unlock()
		return in, nil
	}
	fs.wbMu.Unlock()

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
	fs.wbMu.Lock()
	dirty = fs.dirtyFiles[k]
	flushing = nil
	if fs.flushingFiles != nil {
		flushing = fs.flushingFiles[k]
	}
	if primary := dirty; primary != nil {
		in.Size = primary.size
		if dirty.hasATime {
			in.ATime = dirty.atime
		} else if flushing != nil && flushing.hasATime {
			in.ATime = flushing.atime
		}
		if dirty.hasTimes {
			in.MTime = dirty.mtime
			in.CTime = dirty.ctime
		} else if flushing != nil && flushing.hasTimes {
			in.MTime = flushing.mtime
			in.CTime = flushing.ctime
		}
	} else if flushing != nil {
		in.Size = flushing.size
		if flushing.hasATime {
			in.ATime = flushing.atime
		}
		if flushing.hasTimes {
			in.MTime = flushing.mtime
			in.CTime = flushing.ctime
		}
	}
	fs.wbMu.Unlock()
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

// ResolveCaseInsensitiveWithCache resolves p with optional external bounded LRU case cache and DirStamp validation.
// Returns (canonicalBtrfsPath, FileInfo, parentMissing, err).
func (fs *FS) ResolveCaseInsensitiveWithCache(p string, caseSensitive bool, caseLookup CaseInsensitiveDirLookup) (string, FileInfo, bool, error) {
	var perDir PerDirCaseLookup
	if caseLookup != nil {
		perDir = func(sv, ino uint64, stamp DirStamp, req string, loadCS func() (bool, error), scan func() ([]string, error)) (string, bool, bool, error) {
			if loadCS != nil {
				cs, err := loadCS()
				if err != nil {
					return "", false, false, err
				}
				if cs {
					return "", false, true, nil
				}
			}
			m, ok, err := caseLookup(sv, ino, stamp, req, scan)
			return m, ok, false, err
		}
	}
	return fs.ResolvePathWithPerDirCaseCache(p, caseSensitive, perDir)
}

// ResolvePathWithPerDirCaseCache resolves p enforcing either volume-wide caseSensitive or each
// directory's persisted user.casesensitive flag (cached by perDirLookup via DirStamp).
// Returns (canonicalBtrfsPath, FileInfo, parentMissing, err).
func (fs *FS) ResolvePathWithPerDirCaseCache(p string, caseSensitive bool, perDirLookup PerDirCaseLookup) (string, FileInfo, bool, error) {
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
		di, found, err := fs.lookupInDir(curSubvol, curIno, comp)
		if err != nil {
			return "", FileInfo{}, false, err
		}
		if !found {
			if caseSensitive {
				return "", FileInfo{}, i < len(parts)-1, fmt.Errorf("%w: %s", ErrNotFound, p)
			}
			if perDirLookup != nil {
				stamp := DirStampFromInode(in)
				scanSv, scanIno := curSubvol, curIno
				matched, ok, dirCS, cerr := perDirLookup(
					scanSv, scanIno, stamp, comp,
					func() (bool, error) { return fs.isDirCaseSensitiveByInoLocked(scanSv, scanIno) },
					func() ([]string, error) { return fs.readDirNamesByInoLocked(scanSv, scanIno) },
				)
				if cerr != nil {
					return "", FileInfo{}, false, cerr
				}
				if !dirCS && ok && matched != "" {
					di, found, err = fs.lookupInDir(curSubvol, curIno, matched)
					if err != nil {
						return "", FileInfo{}, false, err
					}
				}
			} else {
				dirCS, cserr := fs.isDirCaseSensitiveByInoLocked(curSubvol, curIno)
				if cserr != nil {
					return "", FileInfo{}, false, cserr
				}
				if !dirCS {
					di, found, err = fs.lookupInDirCaseInsensitiveLocked(curSubvol, curIno, comp)
					if err != nil {
						return "", FileInfo{}, false, err
					}
				}
			}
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

// LookupChildByInoWithCaseCache performs a fast child lookup inside a directory inode with optional
// bounded LRU case cache (used by WinFsp GetDirInfoByName).
func (fs *FS) LookupChildByInoWithCaseCache(
	subvolID, dirIno uint64,
	childName string,
	caseSensitive bool,
	caseLookup CaseInsensitiveDirLookup,
) (string, FileInfo, bool, error) {
	var perDir PerDirCaseLookup
	if caseLookup != nil {
		perDir = func(sv, ino uint64, stamp DirStamp, req string, loadCS func() (bool, error), scan func() ([]string, error)) (string, bool, bool, error) {
			if loadCS != nil {
				cs, err := loadCS()
				if err != nil {
					return "", false, false, err
				}
				if cs {
					return "", false, true, nil
				}
			}
			m, ok, err := caseLookup(sv, ino, stamp, req, scan)
			return m, ok, false, err
		}
	}
	matched, fi, found, _, err := fs.LookupChildByInoWithPerDirCaseCache(subvolID, dirIno, childName, caseSensitive, perDir)
	return matched, fi, found, err
}

// LookupChildByInoWithPerDirCaseCache performs a child lookup inside (subvolID, dirIno) honoring
// volume-wide caseSensitive or the directory's persisted user.casesensitive flag via perDirLookup.
// Returns (matchedName, FileInfo, found, dirCaseSensitive, err).
func (fs *FS) LookupChildByInoWithPerDirCaseCache(
	subvolID, dirIno uint64,
	childName string,
	caseSensitive bool,
	perDirLookup PerDirCaseLookup,
) (string, FileInfo, bool, bool, error) {
	if dirIno == emptySubvolDirObjectID || childName == "" {
		return "", FileInfo{}, false, caseSensitive, nil
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()

	di, found, err := fs.lookupInDir(subvolID, dirIno, childName)
	if err != nil {
		return "", FileInfo{}, false, caseSensitive, err
	}
	dirCS := caseSensitive
	if !found && !caseSensitive {
		if perDirLookup != nil {
			dirInode, ierr := fs.getInode(subvolID, dirIno)
			if ierr != nil {
				return "", FileInfo{}, false, false, nil
			}
			stamp := DirStampFromInode(dirInode)
			matched, ok, isCS, cerr := perDirLookup(
				subvolID, dirIno, stamp, childName,
				func() (bool, error) { return fs.isDirCaseSensitiveByInoLocked(subvolID, dirIno) },
				func() ([]string, error) { return fs.readDirNamesByInoLocked(subvolID, dirIno) },
			)
			if cerr != nil {
				return "", FileInfo{}, false, false, cerr
			}
			dirCS = isCS
			if !isCS && ok && matched != "" {
				di, found, err = fs.lookupInDir(subvolID, dirIno, matched)
				if err != nil {
					return "", FileInfo{}, false, false, err
				}
			}
		} else {
			isCS, cserr := fs.isDirCaseSensitiveByInoLocked(subvolID, dirIno)
			if cserr != nil {
				return "", FileInfo{}, false, false, cserr
			}
			dirCS = isCS
			if !isCS {
				di, found, err = fs.lookupInDirCaseInsensitiveLocked(subvolID, dirIno, childName)
				if err != nil {
					return "", FileInfo{}, false, false, err
				}
			}
		}
	}
	if !found {
		return "", FileInfo{}, false, dirCS, nil
	}

	targetSubvol := subvolID
	targetIno := di.Location.ObjectID
	isStub := false
	if di.Location.Type == RootItemKey {
		linkID, linked := fs.subvolLinks[subvolLinkKey{
			parentSubvol: subvolID,
			dirID:        dirIno,
			name:         di.Name,
		}]
		if linked && linkID == di.Location.ObjectID {
			if childSV, ok := fs.subvols[di.Location.ObjectID]; ok {
				targetSubvol = di.Location.ObjectID
				targetIno = childSV.RootDirID
			} else {
				return "", FileInfo{}, false, dirCS, nil
			}
		} else {
			targetIno = emptySubvolDirObjectID
			isStub = true
		}
	} else if di.Location.ObjectID == emptySubvolDirObjectID {
		isStub = true
	}

	in, err := fs.getInode(targetSubvol, targetIno)
	if err != nil {
		return "", FileInfo{}, false, dirCS, err
	}
	return di.Name, fileInfoFromResolved(resolvedInode{
		subvolID:          targetSubvol,
		ino:               targetIno,
		name:              di.Name,
		item:              in,
		isEmptySubvolStub: isStub,
	}), true, dirCS, nil
}

func (fs *FS) readDirNamesByInoLocked(subvolID, dirIno uint64) ([]string, error) {
	rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
	if !ok {
		return nil, nil
	}
	var names []string
	minKey := DiskKey{ObjectID: dirIno, Type: DirIndexKey, Offset: 0}
	maxKey := DiskKey{ObjectID: dirIno, Type: DirIndexKey, Offset: math.MaxUint64}
	err := fs.ScanRange(rootBytenr, minKey, maxKey, func(item LeafItem) error {
		dis, err := ParseDirItems(item.Data)
		if err != nil {
			return err
		}
		for _, di := range dis {
			names = append(names, di.Name)
		}
		return nil
	})
	return names, err
}

// ResolveCaseInsensitive resolves p case-insensitively under a single RLock using O(1) directory caches.
// Returns (canonicalBtrfsPath, FileInfo, parentMissing, err).
func (fs *FS) ResolveCaseInsensitive(p string) (string, FileInfo, bool, error) {
	return fs.ResolveCaseInsensitiveWithCache(p, false, nil)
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

// DirStampByIno returns the current DirStamp of a directory inode for WinFspDirCaseCache sync.
func (fs *FS) DirStampByIno(subvolID, dirIno uint64) (DirStamp, bool) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	in, err := fs.getInode(subvolID, dirIno)
	if err != nil {
		return DirStamp{}, false
	}
	return DirStampFromInode(in), true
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

	// Fast path: check double-buffered in-memory writeback buffers (dirty > flushing > committed)
	// before touching B-tree or disk.
	k := inodeKey{subvolID: subvolID, ino: ino}
	type overlayPiece struct {
		dstOff uint64
		data   []byte
	}
	var overlays []overlayPiece
	endOff := off + toRead
	diskEnd := endOff

	fs.wbMu.Lock()
	dirty := fs.dirtyFiles[k]
	var flushing *dirtyFile
	if fs.flushingFiles != nil {
		flushing = fs.flushingFiles[k]
	}
	if dirty != nil {
		if covered, ok := dirty.fullyCovered(off, toRead); ok {
			copy(out, covered)
			fs.wbMu.Unlock()
			if eof {
				return int(toRead), io.EOF
			}
			return int(toRead), nil
		}
		if dirty.hasTruncate && dirty.truncatedTo < diskEnd {
			diskEnd = dirty.truncatedTo
		}
	}
	if flushing != nil {
		if dirty == nil {
			if covered, ok := flushing.fullyCovered(off, toRead); ok {
				copy(out, covered)
				fs.wbMu.Unlock()
				if eof {
					return int(toRead), io.EOF
				}
				return int(toRead), nil
			}
		}
		if flushing.hasTruncate && flushing.truncatedTo < diskEnd {
			diskEnd = flushing.truncatedTo
		}
		// Snapshot intersecting slices from flushing (older, clamped by newer dirty.truncatedTo)
		// so we can release wbMu before disk I/O.
		flushLimit := endOff
		if dirty != nil && dirty.hasTruncate && dirty.truncatedTo < flushLimit {
			flushLimit = dirty.truncatedTo
		}
		if flushLimit > off {
			idx := sort.Search(len(flushing.segs), func(i int) bool { return flushing.segs[i].end() > off })
			for i := idx; i < len(flushing.segs); i++ {
				seg := flushing.segs[i]
				if seg.off >= flushLimit {
					break
				}
				ovStart := max(seg.off, off)
				ovEnd := min(seg.end(), flushLimit)
				cp := make([]byte, ovEnd-ovStart)
				copy(cp, seg.data[ovStart-seg.off:ovEnd-seg.off])
				overlays = append(overlays, overlayPiece{dstOff: ovStart - off, data: cp})
			}
		}
	}
	if dirty != nil {
		idx := sort.Search(len(dirty.segs), func(i int) bool { return dirty.segs[i].end() > off })
		for i := idx; i < len(dirty.segs); i++ {
			seg := dirty.segs[i]
			if seg.off >= endOff {
				break
			}
			ovStart := max(seg.off, off)
			ovEnd := min(seg.end(), endOff)
			cp := make([]byte, ovEnd-ovStart)
			copy(cp, seg.data[ovStart-seg.off:ovEnd-seg.off])
			overlays = append(overlays, overlayPiece{dstOff: ovStart - off, data: cp})
		}
	}
	fs.wbMu.Unlock()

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

		// Skip full-buffer pre-zeroing when regular real uncompressed extents contiguously cover [off, endOff).
		fullyCoveredByRealReg := diskEnd == endOff
		if fullyCoveredByRealReg {
			covered := off
			for _, fe := range extents {
				extStart := fe.FileOffset
				extEnd := fe.FileOffset + fe.NumBytes
				if extEnd <= covered || extStart >= diskEnd {
					continue
				}
				if extStart > covered || fe.Type != FileExtentReg || fe.DiskBytenr == 0 || fe.Compression != CompressNone {
					fullyCoveredByRealReg = false
					break
				}
				covered = extEnd
				if covered >= diskEnd {
					break
				}
			}
			if covered < diskEnd {
				fullyCoveredByRealReg = false
			}
		}
		if !fullyCoveredByRealReg {
			clear(out)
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
	} else {
		clear(out)
	}

	for _, ov := range overlays {
		copy(out[ov.dstOff:], ov.data)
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
	sectorSize := uint64(fs.sb.SectorSize)
	csumRoot := fs.liveCsumRootLocked()

	if c, cerr := fs.chunks.FindChunk(logical, uint64(len(buf))); cerr == nil && IsRaid56Profile(c.Type) {
		if !verifyCsum || csumRoot == 0 {
			ioT0 := time.Now()
			err := ReadRaid56Block(fs.devices, c, logical, buf, nil, false, fs.metrics)
			if fs.metrics != nil {
				fs.metrics.ReadDevIoNs.Add(time.Since(ioT0).Nanoseconds())
			}
			return err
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
		csumT0 := time.Now()
		err = fs.lookupDataCsumsInto(csumRoot, logical, numSectors, csumSz, expectedCsums)
		if fs.metrics != nil {
			fs.metrics.ReadCsumLookupNs.Add(time.Since(csumT0).Nanoseconds())
		}
		if err != nil {
			return err
		}
		heal := !fs.readOnly && !fs.suppressSelfHeal
		extraVerify := func(otherLogical uint64, cand []byte) (bool, bool) {
			expOther, hasOther, lerr := fs.lookupDataCsumsPartial(csumRoot, otherLogical, 1, csumSz)
			if lerr != nil || len(hasOther) == 0 || !hasOther[0] {
				return false, false
			}
			return true, VerifyCsum(fs.sb.CsumType, cand, expOther[:csumSz]) == nil
		}
		ioT0 := time.Now()
		err = ReadRaid56DataVerified(fs.devices, c, logical, buf, fs.sb.CsumType, expectedCsums, csumSz, sectorSize, heal, fs.metrics, extraVerify)
		if fs.metrics != nil {
			fs.metrics.ReadDevIoNs.Add(time.Since(ioT0).Nanoseconds())
		}
		return err
	}

	segs, err := fs.mapLogicalForRead(logical, uint64(len(buf)))
	if err != nil {
		return err
	}
	if !verifyCsum || csumRoot == 0 {
		ioT0 := time.Now()
		err := ReadSegmentsWhole(fs.devices, segs, buf, nil, false)
		if fs.metrics != nil {
			fs.metrics.ReadDevIoNs.Add(time.Since(ioT0).Nanoseconds())
		}
		return err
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
	csumT0 := time.Now()
	err = fs.lookupDataCsumsInto(csumRoot, logical, numSectors, csumSz, expectedCsums)
	if fs.metrics != nil {
		fs.metrics.ReadCsumLookupNs.Add(time.Since(csumT0).Nanoseconds())
	}
	if err != nil {
		return err
	}
	heal := !fs.readOnly && !fs.suppressSelfHeal
	return fs.readSegmentsVerified(segs, buf, expectedCsums, csumSz, sectorSize, heal)
}

func (fs *FS) readSegmentsVerified(segs []MappedSegment, buf, expectedCsums []byte, csumSz int, sectorSize uint64, heal bool) error {
	verifySlice := func(bufOff uint64, cand []byte) error {
		return verifySectorCsums(fs.sb.CsumType, cand, bufOff, expectedCsums, csumSz, sectorSize)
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
			ioT0 := time.Now()
			_, err = dev.ReadAt(dst, tgt.Offset)
			if fs.metrics != nil {
				fs.metrics.ReadDevIoNs.Add(time.Since(ioT0).Nanoseconds())
			}
			if err != nil {
				lastErr = err
				badTargets = append(badTargets, tgt)
				continue
			}
			verT0 := time.Now()
			err = verifySlice(seg.BufOff, dst)
			if fs.metrics != nil {
				fs.metrics.ReadVerifyNs.Add(time.Since(verT0).Nanoseconds())
			}
			if err != nil {
				lastErr = err
				badTargets = append(badTargets, tgt)
				continue
			}
			segOK = true
			if heal && len(badTargets) > 0 {
				for _, bt := range badTargets {
					if bdev, err := fs.devices.Get(bt.DevID); err == nil && !bdev.ReadOnly() && !isPhysicalOffsetSequential(bdev, uint64(bt.Offset)) {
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
					ioT0 := time.Now()
					_, err = dev.ReadAt(secBuf[:sLen], tgt.Offset+int64(off))
					if fs.metrics != nil {
						fs.metrics.ReadDevIoNs.Add(time.Since(ioT0).Nanoseconds())
					}
					if err != nil {
						badSecTargets = append(badSecTargets, PhysTarget{DevID: tgt.DevID, Offset: tgt.Offset + int64(off)})
						continue
					}
					verT0 := time.Now()
					err = VerifyCsum(fs.sb.CsumType, secBuf[:sLen], exp)
					if fs.metrics != nil {
						fs.metrics.ReadVerifyNs.Add(time.Since(verT0).Nanoseconds())
					}
					if err != nil {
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
						if bdev, err := fs.devices.Get(bt.DevID); err == nil && !bdev.ReadOnly() && !isPhysicalOffsetSequential(bdev, uint64(bt.Offset)) {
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
		used = fs.alloc.totalUsedBytes() + uint64(fs.dirtyAtomic.Load()) + uint64(fs.flushingAtomic.Load())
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
				if fe.Type == FileExtentInline {
					if fe.FileOffset != 0 || fe.RamBytes == 0 || fe.RamBytes > sectorSize {
						return fmt.Errorf("btrfs: verify inline extent (ino=%d): invalid offset=%d ram_bytes=%d (sectorsize=%d)",
							item.Key.ObjectID, fe.FileOffset, fe.RamBytes, sectorSize)
					}
					if fe.Compression != CompressNone {
						plain, derr := DecompressExtent(fe.Compression, fe.InlineData, int(fe.RamBytes), int(sectorSize))
						if derr != nil {
							return fmt.Errorf("btrfs: verify compressed inline extent (ino=%d): %w", item.Key.ObjectID, derr)
						}
						if uint64(len(plain)) != fe.RamBytes {
							return fmt.Errorf("btrfs: verify compressed inline extent (ino=%d): decoded %d != ram_bytes %d", item.Key.ObjectID, len(plain), fe.RamBytes)
						}
					} else if uint64(len(fe.InlineData)) != fe.RamBytes {
						return fmt.Errorf("btrfs: verify inline extent (ino=%d): len=%d != ram_bytes=%d", item.Key.ObjectID, len(fe.InlineData), fe.RamBytes)
					}
					return nil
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
