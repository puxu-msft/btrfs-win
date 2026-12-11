//go:build windows

package winfsp

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

// MountOptions configures a WinFsp mount of a Btrfs filesystem.
type MountOptions struct {
	MountPoint             string  // e.g. "Z:" or `C:\mnt\btrfs` (empty lets WinFsp pick free drive letter unless UncPrefix is set)
	UncPrefix              string  // Optional UNC share prefix e.g. `\btrfs\share` (mounts via WinFsp.Net)
	VolumeName             string  // Optional label override (defaults to Btrfs superblock label or "Btrfs")
	ReadOnly               bool
	SyncMode               bool    // When true, disables Windows Cache Manager writeback and commits every write synchronously
	HideDotFiles           bool    // When true, sets FILE_ATTRIBUTE_HIDDEN on dot-prefixed entries (excluding . and ..)
	CaseSensitive          bool            // When true, forces volume-wide strict case-sensitive lookup
	DisableStreams         bool            // When true (-no-streams), disables NTFS Alternate Data Streams
	AdsLayout              btrfs.AdsLayout // ADS xattr layout: "default" (user.ads.<stream>) or "winbtrfs" (user.<stream>)
	EnableACL              bool            // Opt-in (default false): enables persistent NT ACLs backed by security.NTACL xattr
	DefaultUid             *uint32         // Optional default Linux inode UID (CLI -uid; overrides uid-map default_uid)
	DefaultGid             *uint32         // Optional default Linux inode GID (CLI -gid; overrides uid-map default_gid)
	UidMapPath             string          // Optional JSON/TOML SID <-> UID/GID mapping config path (-uid-map)
	UidMap                 *UidMap         // Optional preloaded UidMap (takes precedence over UidMapPath/DefaultUid/DefaultGid)
	DebugLog               bool
	FileInfoTimeoutMs      *uint32 // Optional override (nil = infinite for writeback, 1000ms for sync)
	DirCaseCacheMaxDirs    int     // Bounded LRU dir cache max directories (0 = default 1024)
	DirCaseCacheMaxEntries int     // Bounded LRU dir cache max total entries (0 = default 262144)
	EnableLiveUpgrade      bool    // When true, enables Option D custom OVERLAPPED transact dispatcher (auto-fallback if ABI mismatch)
}

func (o MountOptions) streamsEnabled() bool {
	return !o.DisableStreams
}

func (o MountOptions) EffectiveAdsLayout() btrfs.AdsLayout {
	if o.AdsLayout == btrfs.AdsLayoutWinBtrfs {
		return btrfs.AdsLayoutWinBtrfs
	}
	return btrfs.AdsLayoutDefault
}

type winfspDLL struct {
	dll                 *windows.DLL
	fsCreate            *windows.Proc
	fsDelete            *windows.Proc
	fsSetMountPoint     *windows.Proc
	fsRemoveMountPoint  *windows.Proc
	fsMountPointF       *windows.Proc
	fsStartDispatcher   *windows.Proc
	fsStopDispatcher    *windows.Proc
	fsAddDirInfo        *windows.Proc
	fsAddEa             *windows.Proc
	fsAddStreamInfo     *windows.Proc
	fsResolveReparse    *windows.Proc
	fsFindReparse       *windows.Proc
	fsSetSecDesc        *windows.Proc
	fsDeleteSecDesc     *windows.Proc
	fsSetGuardStrategyF *windows.Proc
	fsSetDebugLogF      *windows.Proc

	// Option D live cross-process upgrade exports (WinFsp 2.x ABI)
	fsctlStop0                *windows.Proc
	fsctlStop                 *windows.Proc
	fsctlServiceVersion       *windows.Proc
	mountRemove               *windows.Proc
	opEnter                   uintptr
	opLeave                   uintptr
	operations                [transactKindCount]uintptr
	serviceVersion            uint32
	transactControlCode       uint32
	liveUpgradeSupported      bool
	liveUpgradeFallbackReason string
}

var (
	advapi32DLL                 = windows.NewLazySystemDLL("advapi32.dll")
	procGetSecDescLength        = advapi32DLL.NewProc("GetSecurityDescriptorLength")
	procIsValidSecDesc          = advapi32DLL.NewProc("IsValidSecurityDescriptor")
	procMakeSelfRelativeSD      = advapi32DLL.NewProc("MakeSelfRelativeSD")
	kernel32DLL                 = windows.NewLazySystemDLL("kernel32.dll")
	procGetVolInfoByHandleW     = kernel32DLL.NewProc("GetVolumeInformationByHandleW")
	ntdllDLL                    = windows.NewLazySystemDLL("ntdll.dll")
	procNtQueryObject           = ntdllDLL.NewProc("NtQueryObject")
)

const (
	winFileReadData    uint32 = 0x00000001
	winFileWriteData   uint32 = 0x00000002
	winFileAppendData  uint32 = 0x00000004
	winGenericRead     uint32 = 0x80000000
	winGenericWrite    uint32 = 0x40000000
	winGenericAll      uint32 = 0x10000000
	winAccessReadMask  uint32 = winFileReadData | winGenericRead | winGenericAll
	winAccessWriteMask uint32 = winFileWriteData | winFileAppendData | winGenericWrite | winGenericAll
)

var (
	dllOnce sync.Once
	dllInst *winfspDLL
	dllErr  error
)

func winfspDLLName() string {
	if runtime.GOARCH == "arm64" {
		return "winfsp-a64.dll"
	}
	return "winfsp-x64.dll"
}

func loadWinFsp() (*winfspDLL, error) {
	dllOnce.Do(func() {
		d, loadedPath, err := loadWinFspDLL()
		if err != nil {
			dllErr = fmt.Errorf("winfsp: failed to load %s (is WinFsp installed?): %w", winfspDLLName(), err)
			return
		}
		mustProc := func(name string) (*windows.Proc, error) {
			p, err := d.FindProc(name)
			if err != nil {
				return nil, fmt.Errorf("winfsp: %s missing export %s: %w", loadedPath, name, err)
			}
			return p, nil
		}
		w := &winfspDLL{dll: d}
		var e error
		if w.fsCreate, e = mustProc("FspFileSystemCreate"); e != nil {
			dllErr = e
			return
		}
		if w.fsDelete, e = mustProc("FspFileSystemDelete"); e != nil {
			dllErr = e
			return
		}
		if w.fsSetMountPoint, e = mustProc("FspFileSystemSetMountPoint"); e != nil {
			dllErr = e
			return
		}
		if w.fsRemoveMountPoint, e = mustProc("FspFileSystemRemoveMountPoint"); e != nil {
			dllErr = e
			return
		}
		if w.fsStartDispatcher, e = mustProc("FspFileSystemStartDispatcher"); e != nil {
			dllErr = e
			return
		}
		if w.fsStopDispatcher, e = mustProc("FspFileSystemStopDispatcher"); e != nil {
			dllErr = e
			return
		}
		if w.fsAddDirInfo, e = mustProc("FspFileSystemAddDirInfo"); e != nil {
			dllErr = e
			return
		}
		w.fsAddEa, _ = d.FindProc("FspFileSystemAddEa")
		w.fsAddStreamInfo, _ = d.FindProc("FspFileSystemAddStreamInfo")
		w.fsResolveReparse, _ = d.FindProc("FspFileSystemResolveReparsePoints")
		w.fsFindReparse, _ = d.FindProc("FspFileSystemFindReparsePoint")
		w.fsSetSecDesc, _ = d.FindProc("FspSetSecurityDescriptor")
		w.fsDeleteSecDesc, _ = d.FindProc("FspDeleteSecurityDescriptor")
		w.fsMountPointF, _ = d.FindProc("FspFileSystemMountPointF")
		w.fsSetGuardStrategyF, _ = d.FindProc("FspFileSystemSetOperationGuardStrategyF")
		w.fsSetDebugLogF, _ = d.FindProc("FspFileSystemSetDebugLogF")

		// Option D live upgrade exports + WinFsp 2.x ABI gate
		w.fsctlStop0, _ = d.FindProc("FspFsctlStop0")
		w.fsctlStop, _ = d.FindProc("FspFsctlStop")
		w.fsctlServiceVersion, _ = d.FindProc("FspFsctlServiceVersion")
		w.mountRemove, _ = d.FindProc("FspMountRemove")
		tryAddr := func(name string) uintptr {
			if p, err := d.FindProc(name); err == nil && p != nil {
				return p.Addr()
			}
			return 0
		}
		w.opEnter = tryAddr("FspFileSystemOpEnter")
		w.opLeave = tryAddr("FspFileSystemOpLeave")
		w.operations[1] = tryAddr("FspFileSystemOpCreate")
		w.operations[2] = tryAddr("FspFileSystemOpOverwrite")
		w.operations[3] = tryAddr("FspFileSystemOpCleanup")
		w.operations[4] = tryAddr("FspFileSystemOpClose")
		w.operations[5] = tryAddr("FspFileSystemOpRead")
		w.operations[6] = tryAddr("FspFileSystemOpWrite")
		w.operations[7] = tryAddr("FspFileSystemOpQueryInformation")
		w.operations[8] = tryAddr("FspFileSystemOpSetInformation")
		w.operations[9] = tryAddr("FspFileSystemOpQueryEa")
		w.operations[10] = tryAddr("FspFileSystemOpSetEa")
		w.operations[11] = tryAddr("FspFileSystemOpFlushBuffers")
		w.operations[12] = tryAddr("FspFileSystemOpQueryVolumeInformation")
		w.operations[13] = tryAddr("FspFileSystemOpSetVolumeInformation")
		w.operations[14] = tryAddr("FspFileSystemOpQueryDirectory")
		w.operations[15] = tryAddr("FspFileSystemOpFileSystemControl")
		w.operations[16] = tryAddr("FspFileSystemOpDeviceControl")
		w.operations[19] = tryAddr("FspFileSystemOpQuerySecurity")
		w.operations[20] = tryAddr("FspFileSystemOpSetSecurity")
		w.operations[21] = tryAddr("FspFileSystemOpQueryStreamInformation")

		var svcVer uint32
		if w.fsctlServiceVersion != nil {
			_, _, _ = w.fsctlServiceVersion.Call(uintptr(unsafe.Pointer(&svcVer)))
		}
		w.serviceVersion = svcVer
		if svcVer >= 0x0001000B {
			w.transactControlCode = fspIoctlTransactCode
		} else {
			w.transactControlCode = fspFsctlTransactCode
		}
		w.liveUpgradeSupported, w.liveUpgradeFallbackReason = evaluateLiveUpgradeABISupport(w)
		dllInst = w
	})
	return dllInst, dllErr
}

// loadWinFspDLL searches in official WinFsp order (winfsp-x64.dll on amd64, winfsp-a64.dll on arm64):
// 1. LoadLibraryW("<dll>") via standard DLL search path;
// 2. HKLM\SOFTWARE\WOW6432Node\WinFsp\InstallDir + \bin\<dll>;
// 3. Fallback standard installation paths.
func loadWinFspDLL() (*windows.DLL, string, error) {
	dllName := winfspDLLName()
	if d, err := windows.LoadDLL(dllName); err == nil {
		return d, dllName, nil
	}
	var candidates []string
	for _, spec := range []struct {
		subkey string
		access uint32
	}{
		{`SOFTWARE\WOW6432Node\WinFsp`, registry.QUERY_VALUE},
		{`SOFTWARE\WinFsp`, registry.QUERY_VALUE | registry.WOW64_32KEY},
		{`SOFTWARE\WinFsp`, registry.QUERY_VALUE},
	} {
		k, err := registry.OpenKey(registry.LOCAL_MACHINE, spec.subkey, spec.access)
		if err == nil {
			installDir, _, err := k.GetStringValue("InstallDir")
			_ = k.Close()
			if err == nil && installDir != "" {
				candidates = append(candidates, filepath.Join(installDir, "bin", dllName))
			}
		}
	}
	candidates = append(candidates,
		filepath.Join(`C:\Program Files (x86)\WinFsp\bin`, dllName),
		filepath.Join(`C:\Program Files\WinFsp\bin`, dllName),
	)
	var lastErr error
	for _, c := range candidates {
		if _, err := os.Stat(c); err != nil {
			continue
		}
		d, err := windows.LoadDLL(c)
		if err == nil {
			return d, c, nil
		}
		lastErr = err
	}
	if lastErr == nil {
		lastErr = os.ErrNotExist
	}
	return nil, "", lastErr
}

type dirSnapRow struct {
	name string
	fi   btrfs.FileInfo
}

type nodeKey struct {
	subvolID   uint64
	ino        uint64
	streamName string // empty for main file; lowercase ADS stream name for named streams
}

// openHandle is a refcounted WinFsp FileNode uniquely representing one open (subvolID, ino, stream).
// Returning the same FileNode ID for concurrent or repeated opens of the same file allows
// WinFsp FSD and Windows Cache Manager to share FCB state and keep pages cached across opens.
type openHandle struct {
	mu                sync.Mutex
	id                uintptr
	refCount          int32
	deleted           bool
	orphanIno         bool // true when unlinked/replaced while still open (NLink==0 in Btrfs until last Close)
	deletePending     bool
	grantedAccess     uint32 // union of granted access masks across open handles referencing this FileNode
	hadWriter         bool   // true if any open/create on this FileNode requested write access
	lastWinPath       string // exact WinFsp case path of most recent open/create (for case-alias cache sync)
	path              string
	name              string
	streamName        string // original case ADS name (empty for main file)
	subvolID          uint64
	ino               uint64
	isDir             bool
	isSymlink         bool
	isEmptySubvolStub bool
	dirSnap           []dirSnapRow
}

func (oh *openHandle) getPathName() (string, string) {
	oh.mu.Lock()
	p, n := oh.path, oh.name
	oh.mu.Unlock()
	return p, n
}

func (oh *openHandle) setPath(newPath string) {
	oh.mu.Lock()
	oh.path = newPath
	if newPath == "/" {
		oh.name = "/"
	} else {
		oh.name = path.Base(newPath)
	}
	oh.dirSnap = nil
	oh.mu.Unlock()
}

// Host manages a mounted WinFsp user-mode filesystem backed by *btrfs.FS.
type Host struct {
	api        *winfspDLL
	fs         *btrfs.FS
	dev        blockdev.Device
	opts       MountOptions
	uidMap     *UidMap
	sectorSize uint64
	volLabel   string
	defaultSD  []byte

	fsPtr              uintptr
	iface              *FileSystemInterface
	params             *VolumeParams
	effectiveTimeoutMs uint32

	metrics   btrfs.WinFspMetrics
	caseCache *DirCaseCache

	// Option D custom OVERLAPPED transact dispatcher & handoff state
	useCustomDispatcher bool
	ownsCustomFsStruct  bool
	customMountPointBuf uintptr
	liveUpgradeFallback string
	customDraining      atomic.Bool
	customAlive         atomic.Int32
	customWG            sync.WaitGroup
	handedOff           atomic.Bool

	mu             sync.RWMutex
	nextHandle     uint64
	handles        map[uintptr]*openHandle
	nodesByIno     map[nodeKey]*openHandle
	aliasFlushBusy atomic.Bool

	stopOnce    sync.Once
	stopErr     error
	stoppedOnce sync.Once
	stoppedCh   chan struct{}
}

func (h *Host) signalStopped() {
	h.stoppedOnce.Do(func() {
		if h.stoppedCh != nil {
			close(h.stoppedCh)
		}
	})
}

// Metrics returns the zero-allocation WinFsp callback metrics struct.
func (h *Host) Metrics() *btrfs.WinFspMetrics { return &h.metrics }

// UidMap returns the active SID <-> UID/GID mapping table (or nil when disabled).
func (h *Host) UidMap() *UidMap { return h.uidMap }

// VolumeCaseSensitive reports whether -case-sensitive forces volume-wide strict case sensitivity.
func (h *Host) VolumeCaseSensitive() bool { return h.opts.CaseSensitive }

// GetDirCaseSensitiveByPath resolves rawPath (Windows or POSIX) and returns its persisted
// per-directory case-sensitivity state (or error if not a directory / not found).
func (h *Host) GetDirCaseSensitiveByPath(rawPath string) (bool, error) {
	if h == nil || h.fs == nil {
		return false, fmt.Errorf("winfsp: host not initialized")
	}
	_, fi, err := h.resolvePath(rawPath)
	if err != nil {
		return false, err
	}
	if !fi.IsDir() {
		return false, fmt.Errorf("%w: %s is not a directory", btrfs.ErrNotDir, rawPath)
	}
	return h.fs.GetDirCaseSensitiveByIno(fi.SubvolID, fi.Ino)
}

// SetDirCaseSensitiveByPath resolves rawPath (Windows or POSIX), atomically sets/clears
// user.casesensitive="1" with NTFS/WinBtrfs non-empty & collision guards, and invalidates DirCaseCache.
func (h *Host) SetDirCaseSensitiveByPath(rawPath string, enable bool) error {
	if h == nil || h.fs == nil {
		return fmt.Errorf("winfsp: host not initialized")
	}
	if h.opts.ReadOnly {
		return btrfs.ErrReadOnlyFS
	}
	_, fi, err := h.resolvePath(rawPath)
	if err != nil {
		return err
	}
	if !fi.IsDir() {
		return fmt.Errorf("%w: %s is not a directory", btrfs.ErrNotDir, rawPath)
	}
	if err := h.fs.SetDirCaseSensitiveByIno(fi.SubvolID, fi.Ino, enable); err != nil {
		return err
	}
	if h.caseCache != nil {
		h.caseCache.InvalidateDir(fi.SubvolID, fi.Ino)
	}
	return nil
}

// EffectiveFileInfoTimeoutMs returns the effective WinFsp FileInfoTimeout in ms (or FileInfoTimeoutInfinite).
func (h *Host) EffectiveFileInfoTimeoutMs() uint32 { return h.effectiveTimeoutMs }

// BuildMetricsConfigSnapshot returns the WinFsp configuration metadata for metrics.json.
func (h *Host) BuildMetricsConfigSnapshot() *btrfs.MetricsConfigSnapshot {
	t := h.effectiveTimeoutMs
	maxDirs := h.opts.DirCaseCacheMaxDirs
	if maxDirs <= 0 {
		maxDirs = DefaultDirCaseCacheMaxDirs
	}
	maxEntries := h.opts.DirCaseCacheMaxEntries
	if maxEntries <= 0 {
		maxEntries = DefaultDirCaseCacheMaxEntries
	}
	return &btrfs.MetricsConfigSnapshot{
		FileInfoTimeoutMs:      &t,
		DirCaseCacheMaxDirs:    maxDirs,
		DirCaseCacheMaxEntries: maxEntries,
		LiveUpgradeActive:      h.useCustomDispatcher,
		EnableStreams:          h.opts.streamsEnabled(),
	}
}

// Global active host registry indexed by FSP_FILE_SYSTEM* pointer (avoids passing Go pointers to C).
var activeHosts sync.Map

// Shared singleton callbacks table (created once so syscall.NewCallback slots are never leaked).
var (
	callbacksOnce       sync.Once
	callbacksTbl        FileSystemInterface
	getReparseByNameCb  uintptr
)

func initCallbacks() *FileSystemInterface {
	callbacksOnce.Do(func() {
		getReparseByNameCb = syscall.NewCallback(cbGetReparsePointByName)
		callbacksTbl = FileSystemInterface{
			GetVolumeInfo:        syscall.NewCallback(cbGetVolumeInfo),
			SetVolumeLabel:       syscall.NewCallback(cbSetVolumeLabel),
			GetSecurityByName:    syscall.NewCallback(cbGetSecurityByName),
			Create:               syscall.NewCallback(cbCreate),
			Open:                 syscall.NewCallback(cbOpen),
			Overwrite:            syscall.NewCallback(cbOverwrite),
			Cleanup:              syscall.NewCallback(cbCleanup),
			Close:                syscall.NewCallback(cbClose),
			Read:                 syscall.NewCallback(cbRead),
			Write:                syscall.NewCallback(cbWrite),
			Flush:                syscall.NewCallback(cbFlush),
			GetFileInfo:          syscall.NewCallback(cbGetFileInfo),
			SetBasicInfo:         syscall.NewCallback(cbSetBasicInfo),
			SetFileSize:          syscall.NewCallback(cbSetFileSize),
			CanDelete:            syscall.NewCallback(cbCanDelete),
			Rename:               syscall.NewCallback(cbRename),
			GetSecurity:          syscall.NewCallback(cbGetSecurity),
			SetSecurity:          syscall.NewCallback(cbSetSecurity),
			ReadDirectory:        syscall.NewCallback(cbReadDirectory),
			ResolveReparsePoints: syscall.NewCallback(cbResolveReparsePoints),
			GetReparsePoint:      syscall.NewCallback(cbGetReparsePoint),
			SetReparsePoint:      syscall.NewCallback(cbSetReparsePoint),
			DeleteReparsePoint:   syscall.NewCallback(cbDeleteReparsePoint),
			GetStreamInfo:        syscall.NewCallback(cbGetStreamInfo),
			GetDirInfoByName:     syscall.NewCallback(cbGetDirInfoByName),
			Control:              syscall.NewCallback(cbControl),
			SetDelete:            syscall.NewCallback(cbSetDelete),
			CreateEx:             syscall.NewCallback(cbCreateEx),
			OverwriteEx:          syscall.NewCallback(cbOverwriteEx),
			GetEa:                syscall.NewCallback(cbGetEa),
			SetEa:                syscall.NewCallback(cbSetEa),
			DispatcherStopped:    syscall.NewCallback(cbDispatcherStopped),
		}
	})
	return &callbacksTbl
}

var (
	defaultSDOnce sync.Once
	defaultSDData []byte
	defaultSDErr  error
)

func buildDefaultSD() ([]byte, error) {
	defaultSDOnce.Do(func() {
		// Self-relative security descriptor granting Full Access to SYSTEM, Administrators, and Everyone.
		sd, err := windows.SecurityDescriptorFromString("O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD)")
		if err != nil {
			defaultSDErr = fmt.Errorf("winfsp: build default security descriptor: %w", err)
			return
		}
		sdLen := sd.Length()
		raw := unsafe.Slice((*byte)(unsafe.Pointer(sd)), sdLen)
		out := make([]byte, sdLen)
		copy(out, raw)
		defaultSDData = out
	})
	return defaultSDData, defaultSDErr
}

// Mount creates and starts a WinFsp user-mode filesystem backed by fs.
func Mount(fs *btrfs.FS, dev blockdev.Device, opts MountOptions) (*Host, error) {
	api, err := loadWinFsp()
	if err != nil {
		return nil, err
	}
	sdBytes, err := buildDefaultSD()
	if err != nil {
		return nil, err
	}

	uncPrefix, err := NormalizeUncPrefix(opts.UncPrefix)
	if err != nil {
		return nil, err
	}

	uidMap := opts.UidMap
	if uidMap == nil {
		uidMap, err = LoadUidMap(opts.UidMapPath, opts.DefaultUid, opts.DefaultGid)
		if err != nil {
			return nil, err
		}
	}

	sb := fs.Superblock()
	readOnly := opts.ReadOnly || fs.ReadOnly() || (dev != nil && dev.ReadOnly())
	volLabel := opts.VolumeName
	if volLabel == "" {
		volLabel = sb.LabelString()
	}
	if volLabel == "" {
		volLabel = "Btrfs"
	}

	// Use standard WinFsp FileNode model (UmFileContextIsUserContext2=0) + AllowOpenInKernelMode
	// without FlushAndPurgeOnCleanup so Windows Cache Manager keeps clean pages cached across opens.
	// Always set VolFlagCaseSensitiveSearch so WinFsp's kernel ContextByNameTable keeps sibling
	// case-differing files (e.g. Alpha.txt vs alpha.txt inside a case-sensitive directory) as
	// distinct FileNodes/Cache Manager sections, while user-mode DirCaseCache enforces per-directory
	// case sensitivity vs case insensitivity.
	flags := VolFlagCaseSensitiveSearch |
		VolFlagCasePreservedNames |
		VolFlagUnicodeOnDisk |
		VolFlagReparsePoints |
		VolFlagExtendedAttributes |
		VolFlagPassQueryDirectoryFileName |
		VolFlagPostCleanupWhenModifiedOnly |
		VolFlagPostDispositionWhenNecessaryOnly |
		VolFlagAllowOpenInKernelMode |
		VolFlagDeviceControl |
		VolFlagSupportsPosixUnlinkRename
	if opts.streamsEnabled() {
		flags |= VolFlagNamedStreams
	}
	if opts.EnableACL {
		flags |= VolFlagPersistentAcls
	}
	if readOnly {
		flags |= VolFlagReadOnlyVolume
	}

	fileInfoTimeout := uint32(0xFFFFFFFF)
	if opts.FileInfoTimeoutMs != nil {
		fileInfoTimeout = *opts.FileInfoTimeoutMs
	} else if !readOnly && opts.SyncMode {
		fileInfoTimeout = 1000
	}
	// Map large Btrfs sector sizes (16 KiB / 64 KiB) to Windows-safe 4 KiB sectors with
	// SectorsPerAllocationUnit = sb.SectorSize / 4096 so Windows reliably mounts 16K/64K volumes.
	fspSectorSize := uint16(sb.SectorSize)
	sectorsPerAU := uint16(1)
	if sb.SectorSize > 4096 {
		fspSectorSize = 4096
		sectorsPerAU = uint16(sb.SectorSize / 4096)
	}
	params := &VolumeParams{
		Version:                  uint16(unsafe.Sizeof(VolumeParams{})),
		SectorSize:               fspSectorSize,
		SectorsPerAllocationUnit: sectorsPerAU,
		MaxComponentLength:       255,
		VolumeCreationTime:       TimeToFileTime(time.Now().UTC()),
		VolumeSerialNumber:       binary.LittleEndian.Uint32(sb.FSID[:4]),
		FileInfoTimeout:          fileInfoTimeout,
		Flags:                    flags,
		FlagsV1:                  VolV1VolumeInfoTimeoutValid,
		VolumeInfoTimeout:        1000,
	}
	if uncPrefix != "" {
		CopyUTF16Fixed(params.Prefix[:], uncPrefix)
	}
	CopyUTF16Fixed(params.FileSystemName[:], "Btrfs")

	iface := initCallbacks()

	devName := DiskDeviceName
	if uncPrefix != "" {
		devName = NetDeviceName
	}
	devNamePtr, err := windows.UTF16PtrFromString(devName)
	if err != nil {
		return nil, err
	}

	var fsPtr uintptr
	r1, _, _ := api.fsCreate.Call(
		uintptr(unsafe.Pointer(devNamePtr)),
		uintptr(unsafe.Pointer(params)),
		uintptr(unsafe.Pointer(iface)),
		uintptr(unsafe.Pointer(&fsPtr)),
	)
	if uint32(r1) != StatusSuccess {
		return nil, fmt.Errorf("winfsp: FspFileSystemCreate(%s) failed with NTSTATUS 0x%08x", devName, uint32(r1))
	}

	maxDirs := opts.DirCaseCacheMaxDirs
	if maxDirs <= 0 {
		maxDirs = DefaultDirCaseCacheMaxDirs
	}
	maxEntries := opts.DirCaseCacheMaxEntries
	if maxEntries <= 0 {
		maxEntries = DefaultDirCaseCacheMaxEntries
	}

	h := &Host{
		api: api,
		fs:  fs,
		dev: dev,
		opts: MountOptions{
			MountPoint:             opts.MountPoint,
			UncPrefix:              uncPrefix,
			VolumeName:             volLabel,
			ReadOnly:               readOnly,
			SyncMode:               opts.SyncMode,
			HideDotFiles:           opts.HideDotFiles,
			CaseSensitive:          opts.CaseSensitive,
			DisableStreams:         opts.DisableStreams,
			AdsLayout:              opts.EffectiveAdsLayout(),
			EnableACL:              opts.EnableACL,
			DefaultUid:             opts.DefaultUid,
			DefaultGid:             opts.DefaultGid,
			UidMapPath:             opts.UidMapPath,
			UidMap:                 uidMap,
			DebugLog:               opts.DebugLog,
			FileInfoTimeoutMs:      &fileInfoTimeout,
			DirCaseCacheMaxDirs:    maxDirs,
			DirCaseCacheMaxEntries: maxEntries,
			EnableLiveUpgrade:      opts.EnableLiveUpgrade,
		},
		uidMap:             uidMap,
		sectorSize:         uint64(sb.SectorSize),
		volLabel:           volLabel,
		defaultSD:          sdBytes,
		fsPtr:              fsPtr,
		iface:              iface,
		params:             params,
		effectiveTimeoutMs: fileInfoTimeout,
		handles:            make(map[uintptr]*openHandle),
		nodesByIno:         make(map[nodeKey]*openHandle),
		stoppedCh:          make(chan struct{}),
	}
	h.caseCache = NewDirCaseCache(&h.metrics, maxDirs, maxEntries)
	activeHosts.Store(fsPtr, h)

	// Use fine-grained locking so WinFsp dispatches concurrent reads in parallel across threads.
	if api.fsSetGuardStrategyF != nil {
		_, _, _ = api.fsSetGuardStrategyF.Call(fsPtr, uintptr(OpGuardStrategyFine))
	}
	if opts.DebugLog && api.fsSetDebugLogF != nil {
		_, _, _ = api.fsSetDebugLogF.Call(fsPtr, uintptr(0xFFFFFFFF))
	}

	mp := opts.MountPoint
	if len(mp) == 3 && mp[1] == ':' && (mp[2] == '\\' || mp[2] == '/') {
		mp = mp[:2]
	}
	// For WinFsp.Net UNC-only mounts (uncPrefix != "" && mp == ""), skip SetMountPoint so
	// Windows exposes \\server\share without allocating a drive letter.
	if mp != "" || uncPrefix == "" {
		var mpPtr uintptr
		if mp != "" {
			mpUTF16, err := windows.UTF16PtrFromString(mp)
			if err != nil {
				h.cleanupOnCreateFail()
				return nil, err
			}
			mpPtr = uintptr(unsafe.Pointer(mpUTF16))
		}
		r1, _, _ = api.fsSetMountPoint.Call(fsPtr, mpPtr)
		if uint32(r1) != StatusSuccess {
			h.cleanupOnCreateFail()
			return nil, fmt.Errorf("winfsp: FspFileSystemSetMountPoint(%q) failed with NTSTATUS 0x%08x", mp, uint32(r1))
		}
	}

	// Start Option D custom OVERLAPPED dispatcher when requested and ABI gate passes;
	// otherwise fall back gracefully to standard FspFileSystemStartDispatcher.
	if opts.EnableLiveUpgrade && api.liveUpgradeSupported {
		if err := h.startLiveUpgradeDispatcher(0); err != nil {
			_, _, _ = api.fsRemoveMountPoint.Call(fsPtr)
			h.cleanupOnCreateFail()
			return nil, err
		}
	} else {
		if opts.EnableLiveUpgrade && !api.liveUpgradeSupported {
			h.liveUpgradeFallback = api.liveUpgradeFallbackReason
		} else {
			h.liveUpgradeFallback = "disabled via -no-live-upgrade"
		}
		r1, _, _ = api.fsStartDispatcher.Call(fsPtr, 0)
		if uint32(r1) != StatusSuccess {
			_, _, _ = api.fsRemoveMountPoint.Call(fsPtr)
			h.cleanupOnCreateFail()
			return nil, fmt.Errorf("winfsp: FspFileSystemStartDispatcher failed with NTSTATUS 0x%08x", uint32(r1))
		}
	}

	return h, nil
}

func (h *Host) cleanupOnCreateFail() {
	activeHosts.Delete(h.fsPtr)
	_, _, _ = h.api.fsDelete.Call(h.fsPtr)
	h.fsPtr = 0
}

// MountPoint returns the effective mount point assigned by WinFsp (or \\server\share for UNC-only mounts).
func (h *Host) MountPoint() string {
	if h.fsPtr != 0 && h.api != nil && h.api.fsMountPointF != nil {
		r1, _, _ := h.api.fsMountPointF.Call(h.fsPtr)
		if s := readWideString(r1); s != "" {
			return s
		}
	}
	if h.opts.MountPoint != "" {
		return h.opts.MountPoint
	}
	if h.opts.UncPrefix != "" {
		return `\` + h.opts.UncPrefix
	}
	return ""
}

// Wait blocks until the WinFsp dispatcher stops (either via Stop() or external unmount).
func (h *Host) Wait() {
	<-h.stoppedCh
}

// verifyMountedVolumeHandle checks via GetVolumeInformationByHandleW that handle h belongs
// to our mounted Btrfs WinFsp volume (matching "Btrfs" filesystem name and volume serial number)
// so directory mounts never flush the host C: drive by mistake (WFS-07).
func (h *Host) verifyMountedVolumeHandle(vh windows.Handle) bool {
	var serial uint32
	var fsNameBuf [32]uint16
	r1, _, _ := procGetVolInfoByHandleW.Call(
		uintptr(vh),
		0, 0,
		uintptr(unsafe.Pointer(&serial)),
		0, 0,
		uintptr(unsafe.Pointer(&fsNameBuf[0])),
		uintptr(len(fsNameBuf)),
	)
	if r1 == 0 {
		return false
	}
	fsName := windows.UTF16ToString(fsNameBuf[:])
	return strings.EqualFold(fsName, "Btrfs") && serial == h.params.VolumeSerialNumber
}

// flushVolumeCache sends IRP_MJ_FLUSH_BUFFERS to the mounted volume/root directory while the
// WinFsp dispatcher is still active, forcing Windows Cache Manager to flush every dirty page
// through cbWrite and cbFlush before unmount tears down the dispatcher.
func (h *Host) flushVolumeCache() error {
	if h.opts.ReadOnly {
		return nil
	}
	mp := h.MountPoint()
	if mp == "" {
		return nil
	}
	var candidates []struct {
		target string
		flags  uint32
	}
	// Drive-letter mount ONLY when mp is exactly "X:" or "X:\".
	// Directory mounts like "C:\mnt\btrfs" must open the directory mountpoint itself, NEVER C:\!
	isDriveLetter := (len(mp) == 2 && mp[1] == ':') ||
		(len(mp) == 3 && mp[1] == ':' && (mp[2] == '\\' || mp[2] == '/'))
	if isDriveLetter {
		drive := mp[:2]
		candidates = append(candidates,
			struct {
				target string
				flags  uint32
			}{`\\.\` + drive, windows.FILE_ATTRIBUTE_NORMAL},
			struct {
				target string
				flags  uint32
			}{drive + `\`, windows.FILE_FLAG_BACKUP_SEMANTICS},
		)
	} else {
		root := strings.TrimRight(mp, `\`) + `\`
		candidates = append(candidates, struct {
			target string
			flags  uint32
		}{root, windows.FILE_FLAG_BACKUP_SEMANTICS})
	}

	share := uint32(windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE)
	var lastErr error
	for _, c := range candidates {
		p16, err := windows.UTF16PtrFromString(c.target)
		if err != nil {
			lastErr = err
			continue
		}
		vh, err := windows.CreateFile(p16, windows.GENERIC_READ|windows.GENERIC_WRITE, share, nil, windows.OPEN_EXISTING, c.flags, 0)
		if err != nil {
			lastErr = err
			continue
		}
		if !h.verifyMountedVolumeHandle(vh) {
			_ = windows.CloseHandle(vh)
			lastErr = fmt.Errorf("winfsp: handle %q did not match mounted Btrfs volume serial 0x%08x", c.target, h.params.VolumeSerialNumber)
			continue
		}
		err = windows.FlushFileBuffers(vh)
		_ = windows.CloseHandle(vh)
		if err == nil {
			return nil
		}
		lastErr = fmt.Errorf("winfsp: FlushFileBuffers(%q): %w", c.target, err)
	}
	return lastErr
}

// Stop cleanly flushes OS Cache Manager pages, stops the WinFsp dispatcher, releases any remaining
// unlinked orphan inodes, unmounts, and commits Btrfs — returning any flush or commit error (WFS-07).
func (h *Host) Stop() error {
	h.stopOnce.Do(func() {
		if h.handedOff.Load() {
			return
		}
		var firstErr error
		if h.fsPtr != 0 {
			if ferr := h.flushVolumeCache(); ferr != nil {
				firstErr = ferr
			}
			if h.useCustomDispatcher {
				h.stopCustomDispatcherForUnmount(h.fsPtr)
				if h.ownsCustomFsStruct {
					h.cleanupOwnedCustomFsStruct(h.fsPtr)
				} else {
					_, _, _ = h.api.fsRemoveMountPoint.Call(h.fsPtr)
					_, _, _ = h.api.fsDelete.Call(h.fsPtr)
					activeHosts.Delete(h.fsPtr)
				}
			} else {
				_, _, _ = h.api.fsStopDispatcher.Call(h.fsPtr)
				_, _, _ = h.api.fsRemoveMountPoint.Call(h.fsPtr)
				_, _, _ = h.api.fsDelete.Call(h.fsPtr)
				activeHosts.Delete(h.fsPtr)
			}
			h.fsPtr = 0
		}
		if h.caseCache != nil {
			h.caseCache.Clear()
		}
		// Release any orphan inodes whose handles were still open when unmount began.
		if !h.opts.ReadOnly && h.fs != nil {
			h.mu.Lock()
			var orphans []*openHandle
			for _, oh := range h.handles {
				if oh.orphanIno && oh.streamName == "" {
					orphans = append(orphans, oh)
					oh.orphanIno = false
				}
			}
			h.mu.Unlock()
			for _, oh := range orphans {
				if rerr := h.fs.ReleaseOrphanInode(oh.subvolID, oh.ino); rerr != nil && firstErr == nil {
					firstErr = rerr
				}
			}
			if serr := h.fs.FlushInternal(btrfs.TriggerUnmount); serr != nil && firstErr == nil {
				firstErr = serr
			}
		}
		h.stopErr = firstErr
		h.signalStopped()
	})
	return h.stopErr
}

func lookupHost(fsPtr uintptr) *Host {
	v, ok := activeHosts.Load(fsPtr)
	if !ok {
		return nil
	}
	return v.(*Host)
}

func (h *Host) allocHandle(p string, fi btrfs.FileInfo, streamName string, grantedAccess uint32) uintptr {
	return h.allocHandleWithWinPath(p, "", fi, streamName, grantedAccess)
}

func (h *Host) allocHandleWithWinPath(p, winPath string, fi btrfs.FileInfo, streamName string, grantedAccess uint32) uintptr {
	name := fi.Name
	if name == "" {
		if p == "/" {
			name = "/"
		} else {
			name = path.Base(p)
		}
	}
	if winPath == "" {
		winPath = BtrfsPathToWin(p)
	}
	isWriter := (grantedAccess & winAccessWriteMask) != 0
	k := nodeKey{subvolID: fi.SubvolID, ino: fi.Ino, streamName: strings.ToLower(streamName)}

	h.mu.Lock()
	if existing, ok := h.nodesByIno[k]; ok && !existing.deleted {
		existing.refCount++
		// Fail-closed intersection across concurrent opens sharing one FileNode so a
		// read-only open on the same inode can NEVER escalate via a co-resident RW open.
		existing.grantedAccess &= grantedAccess
		if isWriter {
			existing.hadWriter = true
		}
		if streamName == "" {
			existing.lastWinPath = winPath
		}
		id := existing.id
		h.mu.Unlock()
		existing.setPath(p)
		return id
	}
	id := uintptr(atomic.AddUint64(&h.nextHandle, 1))
	oh := &openHandle{
		id:                id,
		refCount:          1,
		grantedAccess:     grantedAccess,
		hadWriter:         isWriter,
		lastWinPath:       winPath,
		path:              p,
		name:              name,
		streamName:        streamName,
		subvolID:          fi.SubvolID,
		ino:               fi.Ino,
		isDir:             fi.IsDir() && streamName == "",
		isSymlink:         fi.IsSymlink() && streamName == "",
		isEmptySubvolStub: fi.Ino == 2 && fi.IsDir(),
	}
	h.handles[id] = oh
	h.nodesByIno[k] = oh
	count := int64(len(h.handles))
	h.mu.Unlock()
	h.metrics.SetOpenHandleCount(count)
	return id
}

// syncKernelAliasOnOpen flushes pending Windows Cache Manager dirty pages when a regular file is
// opened via a different-case alias in a case-insensitive directory while its previous kernel
// FileNode (under prevWinPath) is still resident in WinFsp's case-sensitive ContextByNameTable.
// Zero overhead on the hot path (same-case opens or read-only files skip immediately).
func (h *Host) syncKernelAliasOnOpen(subvolID, ino uint64, requestedWinPath string, isDir bool) bool {
	if isDir || h.opts.ReadOnly || h.fsPtr == 0 || requestedWinPath == "" {
		return false
	}
	k := nodeKey{subvolID: subvolID, ino: ino}
	h.mu.RLock()
	existing, ok := h.nodesByIno[k]
	var prevWin string
	if ok && !existing.deleted && existing.hadWriter && existing.lastWinPath != "" && existing.lastWinPath != requestedWinPath {
		prevWin = existing.lastWinPath
	}
	h.mu.RUnlock()
	if prevWin == "" {
		return false
	}
	if !h.aliasFlushBusy.CompareAndSwap(false, true) {
		return false
	}
	defer h.aliasFlushBusy.Store(false)

	mp := strings.TrimRight(h.MountPoint(), `\`)
	if mp == "" {
		return false
	}
	fullPath := mp + prevWin
	p16, err := windows.UTF16PtrFromString(fullPath)
	if err != nil {
		return false
	}
	share := uint32(windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE)
	fh, err := windows.CreateFile(p16, windows.GENERIC_WRITE, share, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		return false
	}
	_ = windows.FlushFileBuffers(fh)
	_ = windows.CloseHandle(fh)
	return true
}

func (h *Host) getHandle(id uintptr) (*openHandle, bool) {
	h.mu.RLock()
	oh, ok := h.handles[id]
	h.mu.RUnlock()
	return oh, ok
}

func (h *Host) markHandleDeleted(oh *openHandle, keptOrphan bool) {
	k := nodeKey{subvolID: oh.subvolID, ino: oh.ino, streamName: strings.ToLower(oh.streamName)}
	h.mu.Lock()
	oh.deleted = true
	if keptOrphan {
		oh.orphanIno = true
	}
	if cur, ok := h.nodesByIno[k]; ok && cur == oh {
		delete(h.nodesByIno, k)
	}
	h.mu.Unlock()
}

func (h *Host) freeHandle(id uintptr) {
	var releaseOrphan bool
	var subvolID, ino uint64
	h.mu.Lock()
	oh, ok := h.handles[id]
	if ok {
		oh.refCount--
		if oh.refCount <= 0 {
			delete(h.handles, id)
			k := nodeKey{subvolID: oh.subvolID, ino: oh.ino, streamName: strings.ToLower(oh.streamName)}
			if cur, exists := h.nodesByIno[k]; exists && cur == oh {
				delete(h.nodesByIno, k)
			}
			if oh.orphanIno && oh.streamName == "" {
				oh.orphanIno = false
				releaseOrphan = true
				subvolID = oh.subvolID
				ino = oh.ino
			}
		}
	}
	count := int64(len(h.handles))
	h.mu.Unlock()
	h.metrics.SetOpenHandleCount(count)
	if releaseOrphan && !h.opts.ReadOnly && h.fs != nil {
		_ = h.fs.ReleaseOrphanInode(subvolID, ino)
	}
}

func (h *Host) updateHandlesOnRename(oldPath, newPath string) {
	prefix := oldPath + "/"
	h.mu.RLock()
	snapshot := make([]*openHandle, 0, len(h.handles))
	for _, oh := range h.handles {
		snapshot = append(snapshot, oh)
	}
	h.mu.RUnlock()

	for _, oh := range snapshot {
		curPath, _ := oh.getPathName()
		if curPath == oldPath {
			oh.setPath(newPath)
		} else if strings.HasPrefix(curPath, prefix) {
			oh.setPath(newPath + strings.TrimPrefix(curPath, oldPath))
		}
	}
}

var errPathNotFound = errors.New("winfsp: parent path not found")

func mapWinFspErr(err error) uint32 {
	if errors.Is(err, errPathNotFound) {
		return StatusObjectPathNotFound
	}
	return MapErrorToNTSTATUS(err)
}

// resolvePath resolves a Windows path (strict exact match when CaseSensitive, else per-directory
// case sensitivity via bounded LRU DirCaseCache).
func (h *Host) resolvePath(rawPath string) (string, btrfs.FileInfo, error) {
	p := WinPathToBtrfs(rawPath)
	var (
		canonical     string
		fi            btrfs.FileInfo
		parentMissing bool
		err           error
	)
	if h.opts.CaseSensitive {
		canonical, fi, parentMissing, err = h.fs.ResolveExact(p)
	} else if h.caseCache != nil {
		canonical, fi, parentMissing, err = h.fs.ResolvePathWithPerDirCaseCache(p, false, h.caseCache.LookupOrLoadWithCaseFlag)
	} else {
		canonical, fi, parentMissing, err = h.fs.ResolvePathWithPerDirCaseCache(p, false, nil)
	}
	if err != nil {
		if parentMissing && errors.Is(err, btrfs.ErrNotFound) {
			return p, btrfs.FileInfo{}, errPathNotFound
		}
		return p, btrfs.FileInfo{}, err
	}
	return canonical, fi, nil
}

// resolveParentPath resolves the parent directory of rawPath and preserves the final component name.
func (h *Host) resolveParentPath(rawPath string) (string, error) {
	p, _, err := h.resolveParentPathWithInfo(rawPath)
	return p, err
}

func (h *Host) resolveParentPathWithInfo(rawPath string) (string, btrfs.FileInfo, error) {
	p := WinPathToBtrfs(rawPath)
	if p == "/" {
		_, fi, err := h.resolvePath("/")
		return "/", fi, err
	}
	dir := path.Dir(p)
	base := path.Base(p)
	resolvedDir, parentFI, err := h.resolvePath(dir)
	if err != nil {
		if errors.Is(err, btrfs.ErrNotFound) {
			return "", btrfs.FileInfo{}, errPathNotFound
		}
		return "", btrfs.FileInfo{}, err
	}
	return path.Join(resolvedDir, base), parentFI, nil
}

// cPtr converts a C-owned address passed via syscall.NewCallback into a typed pointer.
// These addresses always point to native WinFsp/kernel buffers, never Go-managed memory.
func cPtr[T any](addr uintptr) *T {
	return *(**T)(unsafe.Pointer(&addr))
}

func readWideString(ptr uintptr) string {
	if ptr == 0 {
		return ""
	}
	return windows.UTF16PtrToString(cPtr[uint16](ptr))
}

// readSelfRelativeSDPtr extracts a validated self-relative Security Descriptor byte slice from
// a native Windows PSECURITY_DESCRIPTOR pointer (converting absolute SDs if encountered).
func readSelfRelativeSDPtr(sdPtr uintptr) ([]byte, bool) {
	if sdPtr == 0 {
		return nil, false
	}
	if ok, _, _ := procIsValidSecDesc.Call(sdPtr); ok == 0 {
		return nil, false
	}
	sdLen, _, _ := procGetSecDescLength.Call(sdPtr)
	if sdLen < 20 || sdLen > 65536 {
		return nil, false
	}
	raw := unsafe.Slice(cPtr[byte](sdPtr), sdLen)
	ctrl := binary.LittleEndian.Uint16(raw[2:4])
	if ctrl&seSelfRelative != 0 {
		out := make([]byte, len(raw))
		copy(out, raw)
		return out, true
	}
	var srLen uint32
	_, _, _ = procMakeSelfRelativeSD.Call(sdPtr, 0, uintptr(unsafe.Pointer(&srLen)))
	if srLen < 20 || srLen > 65536 {
		return nil, false
	}
	out := make([]byte, srLen)
	ok, _, _ := procMakeSelfRelativeSD.Call(sdPtr, uintptr(unsafe.Pointer(&out[0])), uintptr(unsafe.Pointer(&srLen)))
	if ok == 0 {
		return nil, false
	}
	return out[:srLen], true
}

// effectiveSDBytes returns the self-relative Security Descriptor for (subvolID, ino).
// Per WFS-05: when -acl is enabled, distinguishes genuinely absent security.NTACL
// from xattr read errors or corrupt/invalid security descriptors (fails closed with StatusAccessDenied,
// NEVER falling back to uid-map synthesis or Everyone Full Control!).
// When security.NTACL is absent and -uid-map is enabled, synthesizes a valid self-relative SD
// carrying the reverse-mapped Owner/Group Windows SIDs for INODE_ITEM.Uid/Gid.
func (h *Host) effectiveSDBytes(subvolID, ino uint64) ([]byte, uint32) {
	return h.effectiveSDBytesWithFI(subvolID, ino, nil)
}

func (h *Host) effectiveSDBytesWithFI(subvolID, ino uint64, cachedFI *btrfs.FileInfo) ([]byte, uint32) {
	if h.opts.EnableACL && h.fs != nil && ino != 0 {
		pairs, err := h.fs.ListXattrsWithValuesByIno(subvolID, ino)
		if err != nil {
			return nil, StatusAccessDenied
		}
		for _, p := range pairs {
			if p.Name == NtAclXattrName {
				if len(p.Value) < 20 {
					return nil, StatusAccessDenied
				}
				if ok, _, _ := procIsValidSecDesc.Call(uintptr(unsafe.Pointer(&p.Value[0]))); ok == 0 {
					return nil, StatusAccessDenied
				}
				return p.Value, StatusSuccess
			}
		}
	}
	if h.uidMap.Enabled() && h.fs != nil && ino != 0 {
		var uid, gid uint32
		if cachedFI != nil {
			uid, gid = cachedFI.UID, cachedFI.GID
		} else if fi, err := h.fs.StatByIno(subvolID, ino, ""); err == nil {
			uid, gid = fi.UID, fi.GID
		} else {
			return h.defaultSD, StatusSuccess
		}
		if synSD, ok := h.uidMap.SynthesizeSDForInode(uid, gid, h.defaultSD); ok {
			return synSD, StatusSuccess
		}
	}
	return h.defaultSD, StatusSuccess
}

func (h *Host) copySDBytes(sd []byte, sdBufPtr, sdSizePtr uintptr) uint32 {
	if sdSizePtr == 0 {
		return StatusSuccess
	}
	pSize := cPtr[uintptr](sdSizePtr)
	need := uintptr(len(sd))
	if sdBufPtr == 0 {
		*pSize = need
		return StatusSuccess
	}
	if *pSize < need {
		*pSize = need
		return StatusBufferOverflow
	}
	dst := unsafe.Slice(cPtr[byte](sdBufPtr), len(sd))
	copy(dst, sd)
	*pSize = need
	return StatusSuccess
}

func (h *Host) copySDForIno(subvolID, ino uint64, sdBufPtr, sdSizePtr uintptr) uint32 {
	sd, st := h.effectiveSDBytes(subvolID, ino)
	if st != StatusSuccess {
		return st
	}
	return h.copySDBytes(sd, sdBufPtr, sdSizePtr)
}

func (h *Host) copySDForFileInfo(fi btrfs.FileInfo, sdBufPtr, sdSizePtr uintptr) uint32 {
	sd, st := h.effectiveSDBytesWithFI(fi.SubvolID, fi.Ino, &fi)
	if st != StatusSuccess {
		return st
	}
	return h.copySDBytes(sd, sdBufPtr, sdSizePtr)
}

func (h *Host) isSymlinkTargetDir(btrfsPath string, fi btrfs.FileInfo, xattrs []btrfs.XattrPair) bool {
	if dosAttr, ok := ExtractDosAttribFromXattrs(xattrs); ok && (dosAttr&FileAttributeDirectory) != 0 {
		return true
	}
	target, err := h.fs.ReadLinkByIno(fi.SubvolID, fi.Ino)
	if err != nil || target == "" {
		return false
	}
	resolvedTarget := target
	if !strings.HasPrefix(target, "/") {
		baseDir := "/"
		if btrfsPath != "" && btrfsPath != "/" {
			baseDir = path.Dir(btrfsPath)
		}
		resolvedTarget = path.Clean(path.Join(baseDir, target))
	}
	if _, tfi, _, err := h.fs.ResolveCaseInsensitive(resolvedTarget); err == nil && tfi.IsDir() {
		return true
	}
	return false
}

// EffectiveAdsLayout returns the active ADS xattr layout for this mounted host.
func (h *Host) EffectiveAdsLayout() btrfs.AdsLayout {
	if h == nil {
		return btrfs.AdsLayoutDefault
	}
	return h.opts.EffectiveAdsLayout()
}

func (h *Host) fillFileInfoForPath(dst *FileInfo, btrfsPath string, fi btrfs.FileInfo) {
	if dst == nil {
		return
	}
	var xattrs []btrfs.XattrPair
	if h.fs != nil {
		xattrs, _ = h.fs.ListXattrsWithValuesByIno(fi.SubvolID, fi.Ino)
	}
	FillFileInfoWithXattrsForLayout(dst, fi, h.sectorSize, h.opts.HideDotFiles, xattrs, h.opts.EffectiveAdsLayout())
	if fi.IsSymlink() {
		dst.FileAttributes |= FileAttributeReparsePoint
		dst.ReparseTag = IoReparseTagSymlink
		if h.isSymlinkTargetDir(btrfsPath, fi, xattrs) {
			dst.FileAttributes |= FileAttributeDirectory
			dst.FileAttributes &^= FileAttributeArchive
		}
	}
}

func (h *Host) fillFileInfo(dst *FileInfo, fi btrfs.FileInfo) {
	h.fillFileInfoForPath(dst, "", fi)
}

func (h *Host) fillStreamFileInfo(dst *FileInfo, fi btrfs.FileInfo, streamSize uint64) {
	if dst == nil {
		return
	}
	h.fillFileInfo(dst, fi)
	dst.FileAttributes &^= FileAttributeDirectory
	if dst.FileAttributes == 0 {
		dst.FileAttributes = FileAttributeNormal
	}
	dst.FileSize = streamSize
	dst.AllocationSize = streamSize
	dst.EaSize = 0
}

func (h *Host) fillOpenFileInfo(fileInfoPtr uintptr, resolvedBtrfsPath string, fi btrfs.FileInfo, streamName string, streamSize uint64) {
	if fileInfoPtr == 0 {
		return
	}
	ofi := cPtr[OpenFileInfo](fileInfoPtr)
	if streamName != "" {
		h.fillStreamFileInfo(&ofi.FileInfo, fi, streamSize)
	} else {
		h.fillFileInfoForPath(&ofi.FileInfo, resolvedBtrfsPath, fi)
	}
	if ofi.NormalizedName != 0 && ofi.NormalizedNameSize > 0 {
		winPath := BtrfsPathToWin(resolvedBtrfsPath)
		if streamName != "" {
			winPath = winPath + ":" + streamName
		}
		u16 := utf16.Encode([]rune(winPath))
		byteLen := len(u16) * 2
		if byteLen <= int(ofi.NormalizedNameSize) {
			dst := unsafe.Slice(cPtr[uint16](ofi.NormalizedName), len(u16))
			copy(dst, u16)
			ofi.NormalizedNameSize = uint16(byteLen)
		}
	}
}

func cbGetVolumeInfo(fsPtr, volInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil || volInfoPtr == 0 {
		return uintptr(StatusInvalidParameter)
	}
	st, err := h.fs.StatFS()
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	h.mu.RLock()
	label := h.volLabel
	h.mu.RUnlock()
	vi := cPtr[VolumeInfo](volInfoPtr)
	*vi = VolumeInfo{
		TotalSize: st.TotalBytes,
		FreeSize:  st.FreeBytes,
	}
	vi.VolumeLabelLength = CopyUTF16Fixed(vi.VolumeLabel[:], label)
	return uintptr(StatusSuccess)
}

func cbSetVolumeLabel(fsPtr, volLabelPtr, volInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil || volInfoPtr == 0 {
		return uintptr(StatusInvalidParameter)
	}
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	newLabel := readWideString(volLabelPtr)
	if err := h.fs.SetVolumeLabel(newLabel); err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	h.mu.Lock()
	h.volLabel = newLabel
	h.mu.Unlock()
	return cbGetVolumeInfo(fsPtr, volInfoPtr)
}

func cbGetSecurityByName(fsPtr, fileNamePtr, pFileAttrsPtr, secDescPtr, pSecDescSizePtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.GetSecByNameCalls.Add(1)
		h.metrics.GetSecByNameNs.Add(time.Since(t0).Nanoseconds())
	}()
	rawWin := readWideString(fileNamePtr)
	baseWin, streamName, isStream := SplitStreamPath(rawWin)
	layout := h.opts.EffectiveAdsLayout()
	if isStream && (!h.opts.streamsEnabled() || !IsValidAdsStreamName(streamName, layout)) {
		return uintptr(StatusObjectNameInvalid)
	}

	resolved, fi, err := h.resolvePath(baseWin)
	if err != nil {
		// Only when an intermediate path component was not a directory (e.g. a symlink)
		// can a reparse point exist along the path; avoid extra FspFileSystemFindReparsePoint
		// callbacks on the hot file-creation (leaf not found) path.
		if !isStream && errors.Is(err, btrfs.ErrNotDir) && h.api != nil && h.api.fsFindReparse != nil && getReparseByNameCb != 0 {
			found, _, _ := h.api.fsFindReparse.Call(fsPtr, getReparseByNameCb, 0, fileNamePtr, pFileAttrsPtr)
			if byte(found) != 0 {
				return uintptr(StatusReparse)
			}
		}
		return uintptr(mapWinFspErr(err))
	}
	if isStream {
		pairs, _ := h.fs.ListXattrsWithValuesByIno(fi.SubvolID, fi.Ino)
		if _, _, ok := FindNamedStreamForLayout(pairs, streamName, layout); !ok {
			return uintptr(StatusObjectNameNotFound)
		}
	}
	if pFileAttrsPtr != 0 {
		var fspFI FileInfo
		h.fillFileInfoForPath(&fspFI, resolved, fi)
		attrs := fspFI.FileAttributes
		if isStream {
			attrs &^= FileAttributeDirectory
		}
		*cPtr[uint32](pFileAttrsPtr) = attrs
	}
	return uintptr(h.copySDForFileInfo(fi, secDescPtr, pSecDescSizePtr))
}

func cbOpen(fsPtr, fileNamePtr, createOptions, grantedAccess, pFileContextPtr, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.OpenCalls.Add(1)
		h.metrics.OpenNs.Add(time.Since(t0).Nanoseconds())
	}()
	rawWin := readWideString(fileNamePtr)
	baseWin, streamName, isStream := SplitStreamPath(rawWin)
	layout := h.opts.EffectiveAdsLayout()
	if isStream && (!h.opts.streamsEnabled() || !IsValidAdsStreamName(streamName, layout)) {
		return uintptr(StatusObjectNameInvalid)
	}
	resolved, fi, err := h.resolvePath(baseWin)
	if err != nil {
		return uintptr(mapWinFspErr(err))
	}
	opts := uint32(createOptions)
	if isStream {
		if opts&FileDirectoryFile != 0 {
			return uintptr(StatusNotADirectory)
		}
		pairs, _ := h.fs.ListXattrsWithValuesByIno(fi.SubvolID, fi.Ino)
		fullXattr, data, ok := FindNamedStreamForLayout(pairs, streamName, layout)
		if !ok {
			return uintptr(StatusObjectNameNotFound)
		}
		canonicalStream, okExtract := btrfs.ExtractAdsStreamName(fullXattr, layout)
		if !okExtract {
			return uintptr(StatusObjectNameInvalid)
		}
		handle := h.allocHandle(resolved, fi, canonicalStream, uint32(grantedAccess))
		*cPtr[uintptr](pFileContextPtr) = handle
		h.fillOpenFileInfo(fileInfoPtr, resolved, fi, canonicalStream, uint64(len(data)))
		return uintptr(StatusSuccess)
	}

	effectiveIsDir := fi.IsDir()
	if fi.IsSymlink() {
		pairs, _ := h.fs.ListXattrsWithValuesByIno(fi.SubvolID, fi.Ino)
		effectiveIsDir = h.isSymlinkTargetDir(resolved, fi, pairs)
	}
	if opts&FileDirectoryFile != 0 && !effectiveIsDir {
		return uintptr(StatusNotADirectory)
	}
	if opts&FileNonDirectoryFile != 0 && effectiveIsDir {
		return uintptr(StatusFileIsADirectory)
	}
	if h.syncKernelAliasOnOpen(fi.SubvolID, fi.Ino, baseWin, effectiveIsDir) {
		if freshFI, serr := h.fs.StatByIno(fi.SubvolID, fi.Ino, fi.Name); serr == nil {
			fi = freshFI
		}
	}
	handle := h.allocHandleWithWinPath(resolved, baseWin, fi, "", uint32(grantedAccess))
	*cPtr[uintptr](pFileContextPtr) = handle
	h.fillOpenFileInfo(fileInfoPtr, resolved, fi, "", 0)
	return uintptr(StatusSuccess)
}

func (h *Host) createImpl(fileNamePtr, createOptions, grantedAccess, fileAttrs, secDesc, extraBufPtr, extraLen, extraIsReparse, pFileContextPtr, fileInfoPtr uintptr) uintptr {
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	// Compute Linux inode owner (uid, gid) from optional -uid/-gid/-uid-map and Create secDesc.
	var createUID, createGID uint32
	if h.uidMap.Enabled() {
		var ownerSID, groupSID *WindowsSID
		if secDesc != 0 {
			if srSD, ok := readSelfRelativeSDPtr(secDesc); ok {
				ownerSID, groupSID, _ = ExtractSDParties(srSD)
			}
		}
		createUID, createGID = h.uidMap.ResolveForCreate(ownerSID, groupSID)
	}

	rawWin := readWideString(fileNamePtr)
	baseWin, streamName, isStream := SplitStreamPath(rawWin)
	layout := h.opts.EffectiveAdsLayout()
	if isStream {
		if !h.opts.streamsEnabled() || !IsValidAdsStreamName(streamName, layout) {
			return uintptr(StatusObjectNameInvalid)
		}
		if uint32(createOptions)&FileDirectoryFile != 0 {
			return uintptr(StatusNotADirectory)
		}
		// Ensure base file exists (create empty regular file if absent, matching NTFS semantics).
		resolved, fi, err := h.resolvePath(baseWin)
		if err != nil {
			if !errors.Is(err, btrfs.ErrNotFound) {
				return uintptr(mapWinFspErr(err))
			}
			targetPath, perr := h.resolveParentPath(baseWin)
			if perr != nil {
				return uintptr(mapWinFspErr(perr))
			}
			fi, err = h.fs.CreateFileWithOwnerReturnInfo(targetPath, 0o644, createUID, createGID)
			if err != nil {
				return uintptr(MapErrorToNTSTATUS(err))
			}
			resolved = targetPath
		}
		// Reject duplicate named stream creation with StatusObjectNameCollision.
		pairs, _ := h.fs.ListXattrsWithValuesByIno(fi.SubvolID, fi.Ino)
		if _, _, exists := FindNamedStreamForLayout(pairs, streamName, layout); exists {
			return uintptr(StatusObjectNameCollision)
		}
		if err := h.fs.SetXattrByIno(fi.SubvolID, fi.Ino, AdsXattrNameForLayout(streamName, layout), []byte{}); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		handle := h.allocHandle(resolved, fi, streamName, uint32(grantedAccess))
		*cPtr[uintptr](pFileContextPtr) = handle
		h.fillOpenFileInfo(fileInfoPtr, resolved, fi, streamName, 0)
		return uintptr(StatusSuccess)
	}

	// WFS-02: Pre-validate EA buffer (syntax, flags, reserved names, Btrfs leaf capacity) BEFORE creating!
	var initialEAs []EAEntry
	if extraBufPtr != 0 && uint32(extraLen) > 0 && byte(extraIsReparse) == 0 {
		rawEA := unsafe.Slice(cPtr[byte](extraBufPtr), uint32(extraLen))
		entries, perr := ParseFullEABuffer(rawEA)
		if perr != nil {
			return uintptr(StatusInvalidParameter)
		}
		if verr := ValidateEAsForFSWithLayout(h.fs, entries, layout); verr != nil {
			return uintptr(MapErrorToNTSTATUS(verr))
		}
		initialEAs = entries
	}

	// WFS-05: Pre-validate custom Security Descriptor when -acl is enabled BEFORE creating!
	var customSD []byte
	if h.opts.EnableACL && secDesc != 0 {
		sdLen, _, _ := procGetSecDescLength.Call(secDesc)
		if sdLen < 20 || sdLen > 65536 {
			return uintptr(StatusInvalidParameter)
		}
		if ok, _, _ := procIsValidSecDesc.Call(secDesc); ok == 0 {
			return uintptr(StatusInvalidParameter)
		}
		rawSD := unsafe.Slice(cPtr[byte](secDesc), sdLen)
		if !bytes.Equal(rawSD, h.defaultSD) {
			customSD = make([]byte, len(rawSD))
			copy(customSD, rawSD)
		}
	}

	targetPath, parentFI, err := h.resolveParentPathWithInfo(baseWin)
	if err != nil {
		return uintptr(mapWinFspErr(err))
	}
	var prevParentStamp btrfs.DirStamp
	var hasPrevParentStamp bool
	if h.caseCache != nil && !h.opts.CaseSensitive && parentFI.Ino != 0 {
		prevParentStamp, hasPrevParentStamp = h.fs.DirStampByIno(parentFI.SubvolID, parentFI.Ino)
	}

	opts := uint32(createOptions)
	attrs := uint32(fileAttrs)
	isDir := (opts & FileDirectoryFile) != 0

	var fi btrfs.FileInfo
	if extraBufPtr != 0 && uint32(extraLen) > 0 && byte(extraIsReparse) != 0 {
		rawReparse := unsafe.Slice(cPtr[byte](extraBufPtr), uint32(extraLen))
		target, derr := DecodeSymlinkReparseData(rawReparse)
		if derr != nil {
			if len(rawReparse) >= 4 && binary.LittleEndian.Uint32(rawReparse[0:4]) != IoReparseTagSymlink {
				return uintptr(StatusIoReparseTagMismatch)
			}
			return uintptr(StatusIoReparseDataInvalid)
		}
		if err = h.fs.SymlinkWithOwner(target, targetPath, createUID, createGID); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		fi, err = h.fs.Stat(targetPath)
		if err != nil {
			_ = h.fs.Remove(targetPath)
			return uintptr(MapErrorToNTSTATUS(err))
		}
		if isDir {
			if xerr := h.fs.SetXattrByIno(fi.SubvolID, fi.Ino, DosAttribXattrName, []byte("0x10")); xerr != nil {
				_ = h.fs.Remove(targetPath)
				return uintptr(MapErrorToNTSTATUS(xerr))
			}
		}
	} else if isDir {
		fi, err = h.fs.MkdirWithOwnerReturnInfo(targetPath, 0o755, createUID, createGID)
	} else {
		var mode uint32 = 0o644
		if attrs&FileAttributeReadOnly != 0 {
			mode = 0o444
		}
		fi, err = h.fs.CreateFileWithOwnerReturnInfo(targetPath, mode, createUID, createGID)
	}
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	if hasPrevParentStamp {
		if newStamp, ok := h.fs.DirStampByIno(parentFI.SubvolID, parentFI.Ino); ok {
			h.caseCache.OnEntryAdded(btrfs.DirMutationStamp{
				SubvolID: parentFI.SubvolID,
				DirIno:   parentFI.Ino,
				PrevSeq:  prevParentStamp.Sequence,
				NewStamp: newStamp,
			}, path.Base(targetPath))
		} else {
			h.caseCache.InvalidateDir(parentFI.SubvolID, parentFI.Ino)
		}
	}

	rollbackCreate := func(e error) uintptr {
		_ = h.fs.Remove(targetPath)
		return uintptr(MapErrorToNTSTATUS(e))
	}

	// Persist non-default DOS attributes at creation time without slowing default regular file creates.
	if attrs != 0 && attrs != InvalidFileAttributes && !fi.IsSymlink() {
		persist := attrs & DosAttribPersistMask
		needsDosXattr := false
		if isDir {
			needsDosXattr = persist != 0
		} else {
			needsDosXattr = (persist & (FileAttributeHidden | FileAttributeSystem | FileAttributeReadOnly)) != 0
		}
		if needsDosXattr {
			if xerr := h.fs.SetXattrByIno(fi.SubvolID, fi.Ino, DosAttribXattrName, FormatDosAttrib(persist)); xerr != nil {
				return rollbackCreate(xerr)
			}
		}
	}

	// WFS-05: Persist custom Security Descriptor when -acl is enabled; roll back creation on ANY failure!
	if len(customSD) > 0 {
		if aerr := h.fs.SetXattrByIno(fi.SubvolID, fi.Ino, NtAclXattrName, customSD); aerr != nil {
			return rollbackCreate(aerr)
		}
	}

	// Apply pre-validated initial Extended Attributes passed via CreateEx; roll back creation on failure.
	if len(initialEAs) > 0 {
		if aerr := ApplyEAsToFSWithLayout(h.fs, fi.SubvolID, fi.Ino, initialEAs, layout, false); aerr != nil {
			return rollbackCreate(aerr)
		}
	}

	handle := h.allocHandleWithWinPath(targetPath, baseWin, fi, "", uint32(grantedAccess))
	*cPtr[uintptr](pFileContextPtr) = handle
	h.fillOpenFileInfo(fileInfoPtr, targetPath, fi, "", 0)
	return uintptr(StatusSuccess)
}

func cbCreate(fsPtr, fileNamePtr, createOptions, grantedAccess, fileAttrs, secDesc, allocSize, pFileContextPtr, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.CreateCalls.Add(1)
		h.metrics.CreateNs.Add(time.Since(t0).Nanoseconds())
	}()
	return h.createImpl(fileNamePtr, createOptions, grantedAccess, fileAttrs, secDesc, 0, 0, 0, pFileContextPtr, fileInfoPtr)
}

func cbCreateEx(fsPtr, fileNamePtr, createOptions, grantedAccess, fileAttrs, secDesc, allocSize, extraBufPtr, extraLen, extraIsReparse, pFileContextPtr, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.CreateCalls.Add(1)
		h.metrics.CreateNs.Add(time.Since(t0).Nanoseconds())
	}()
	return h.createImpl(fileNamePtr, createOptions, grantedAccess, fileAttrs, secDesc, extraBufPtr, extraLen, extraIsReparse, pFileContextPtr, fileInfoPtr)
}

func (h *Host) overwriteImpl(fileCtx, fileAttrs, replaceAttrs, eaBufPtr, eaLen, fileInfoPtr uintptr) uintptr {
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if oh.isDir {
		return uintptr(StatusFileIsADirectory)
	}
	_, name := oh.getPathName()
	layout := h.opts.EffectiveAdsLayout()
	if oh.streamName != "" {
		if err := h.fs.SetXattrByIno(oh.subvolID, oh.ino, AdsXattrNameForLayout(oh.streamName, layout), []byte{}); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		h.fillStreamFileInfo(cPtr[FileInfo](fileInfoPtr), fi, 0)
		return uintptr(StatusSuccess)
	}

	// WFS-02: Pre-validate EA buffer BEFORE truncating existing file data!
	var newEAs []EAEntry
	if eaBufPtr != 0 && uint32(eaLen) > 0 {
		rawEA := unsafe.Slice(cPtr[byte](eaBufPtr), uint32(eaLen))
		entries, perr := ParseFullEABuffer(rawEA)
		if perr != nil {
			return uintptr(StatusInvalidParameter)
		}
		if verr := ValidateEAsForFSWithLayout(h.fs, entries, layout); verr != nil {
			return uintptr(MapErrorToNTSTATUS(verr))
		}
		newEAs = entries
	}

	if err := h.fs.TruncateByIno(oh.subvolID, oh.ino, 0); err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	// WFS-11: Persist DOS attribute replacement even when clearing bits to 0 (normal/archive-only)
	// and propagate SetXattrByIno errors.
	attrs := uint32(fileAttrs)
	if attrs != InvalidFileAttributes {
		newPersist := (attrs & DosAttribPersistMask) | FileAttributeArchive
		if byte(replaceAttrs) == 0 {
			if pairs, err := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino); err == nil {
				if cur, ok := ExtractDosAttribFromXattrs(pairs); ok {
					newPersist |= (cur & DosAttribPersistMask)
				}
			}
			if (newPersist & (FileAttributeHidden | FileAttributeSystem | FileAttributeReadOnly)) != 0 {
				if xerr := h.fs.SetXattrByIno(oh.subvolID, oh.ino, DosAttribXattrName, FormatDosAttrib(newPersist)); xerr != nil {
					return uintptr(MapErrorToNTSTATUS(xerr))
				}
			}
		} else {
			if xerr := h.fs.SetXattrByIno(oh.subvolID, oh.ino, DosAttribXattrName, FormatDosAttrib(newPersist)); xerr != nil {
				return uintptr(MapErrorToNTSTATUS(xerr))
			}
		}
	}
	if len(newEAs) > 0 {
		if aerr := ApplyEAsToFSWithLayout(h.fs, oh.subvolID, oh.ino, newEAs, layout, layout == btrfs.AdsLayoutWinBtrfs); aerr != nil {
			return uintptr(MapErrorToNTSTATUS(aerr))
		}
	}
	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	p, _ := oh.getPathName()
	h.fillFileInfoForPath(cPtr[FileInfo](fileInfoPtr), p, fi)
	return uintptr(StatusSuccess)
}

func cbOverwrite(fsPtr, fileCtx, fileAttrs, replaceAttrs, allocSize, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	return h.overwriteImpl(fileCtx, fileAttrs, replaceAttrs, 0, 0, fileInfoPtr)
}

func cbOverwriteEx(fsPtr, fileCtx, fileAttrs, replaceAttrs, allocSize, eaBufPtr, eaLen, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	return h.overwriteImpl(fileCtx, fileAttrs, replaceAttrs, eaBufPtr, eaLen, fileInfoPtr)
}

func cbCleanup(fsPtr, fileCtx, fileNamePtr, flags uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return 0
	}
	t0 := time.Now()
	defer func() {
		h.metrics.CleanupCalls.Add(1)
		h.metrics.CleanupNs.Add(time.Since(t0).Nanoseconds())
	}()
	f := uint32(flags)
	if h.opts.ReadOnly {
		return 0
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return 0
	}

	// WFS-11: Persist FILE_ATTRIBUTE_ARCHIVE when Windows sets FspCleanupSetArchiveBit on modified files.
	if f&FspCleanupSetArchiveBit != 0 && f&FspCleanupDelete == 0 && oh.streamName == "" && !oh.isDir {
		if pairs, err := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino); err == nil {
			if cur, has := ExtractDosAttribFromXattrs(pairs); has && (cur&FileAttributeArchive) == 0 {
				_ = h.fs.SetXattrByIno(oh.subvolID, oh.ino, DosAttribXattrName, FormatDosAttrib(cur|FileAttributeArchive))
			}
		}
	}

	if f&FspCleanupDelete != 0 {
		if oh.streamName != "" {
			_ = h.fs.RemoveXattrByIno(oh.subvolID, oh.ino, AdsXattrNameForLayout(oh.streamName, h.opts.EffectiveAdsLayout()))
			h.markHandleDeleted(oh, false)
			return 0
		}
		// WFS-08: Prefer the exact link path passed by WinFsp (fileNamePtr) over oh.path so hardlinks
		// always unlink the exact requested directory entry rather than a sibling link!
		targetPath, _ := oh.getPathName()
		if rawWin := readWideString(fileNamePtr); rawWin != "" {
			baseWin, _, _ := SplitStreamPath(rawWin)
			if resolved, _, rerr := h.resolvePath(baseWin); rerr == nil {
				targetPath = resolved
			}
		}
		h.mu.RLock()
		refs := oh.refCount
		alreadyDel := oh.deleted
		h.mu.RUnlock()
		if !alreadyDel {
			// WFS-01: Keep NLink=0 orphan inode alive in Btrfs when other open handles still reference
			// it, so reads/writes/ADS stay valid on files of any size and inode numbers are never reused!
			keepOrphan := refs > 1
			_, _, keptOrphan, err := h.fs.RemoveKeepOrphan(targetPath, keepOrphan)
			if err == nil {
				if keptOrphan || refs <= 1 {
					h.markHandleDeleted(oh, keptOrphan)
				}
			}
		}
	}
	return 0
}

func cbClose(fsPtr, fileCtx uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h != nil {
		t0 := time.Now()
		h.freeHandle(fileCtx)
		h.metrics.CloseCalls.Add(1)
		h.metrics.CloseNs.Add(time.Since(t0).Nanoseconds())
	}
	return 0
}

func cbRead(fsPtr, fileCtx, bufPtr, offset, length, pBytesTransferredPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	pTrans := cPtr[uint32](pBytesTransferredPtr)
	defer func() {
		h.metrics.ReadCalls.Add(1)
		h.metrics.ReadNs.Add(time.Since(t0).Nanoseconds())
		if pTrans != nil && *pTrans > 0 {
			h.metrics.ReadBytes.Add(int64(*pTrans))
		}
	}()
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if oh.isDir {
		return uintptr(StatusFileIsADirectory)
	}
	*pTrans = 0

	reqLen := uint32(length)
	if reqLen == 0 {
		return uintptr(StatusSuccess)
	}
	dst := unsafe.Slice(cPtr[byte](bufPtr), reqLen)

	if oh.streamName != "" {
		pairs, err := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		_, data, found := FindNamedStreamForLayout(pairs, oh.streamName, h.opts.EffectiveAdsLayout())
		if !found {
			return uintptr(StatusObjectNameNotFound)
		}
		off := uint64(offset)
		if off >= uint64(len(data)) {
			return uintptr(StatusEndOfFile)
		}
		n := copy(dst, data[off:])
		*pTrans = uint32(n)
		return uintptr(StatusSuccess)
	}

	n, err := h.fs.ReadAtByIno(oh.subvolID, oh.ino, dst, int64(offset))
	if err != nil && !errors.Is(err, io.EOF) {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	if n == 0 && errors.Is(err, io.EOF) {
		return uintptr(StatusEndOfFile)
	}
	*pTrans = uint32(n)
	return uintptr(StatusSuccess)
}

func cbWrite(fsPtr, fileCtx, bufPtr, offset, length, writeToEOF, constrainedIO, pBytesTransferredPtr, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	pTrans := cPtr[uint32](pBytesTransferredPtr)
	defer func() {
		dt := time.Since(t0).Nanoseconds()
		h.metrics.WriteCalls.Add(1)
		h.metrics.WriteNs.Add(dt)
		h.metrics.WriteLatency.RecordNs(dt)
		if pTrans != nil && *pTrans > 0 {
			n := int64(*pTrans)
			h.metrics.WriteBytes.Add(n)
			h.metrics.RecordWriteSizeBucket(n)
		}
	}()
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if oh.isDir {
		return uintptr(StatusFileIsADirectory)
	}
	*pTrans = 0

	_, name := oh.getPathName()
	writeOff := uint64(offset)
	reqLen := uint64(uint32(length))

	if oh.streamName != "" {
		layout := h.opts.EffectiveAdsLayout()
		pairs, err := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		_, curData, _ := FindNamedStreamForLayout(pairs, oh.streamName, layout)
		if byte(writeToEOF) != 0 {
			writeOff = uint64(len(curData))
		}
		if byte(constrainedIO) != 0 {
			if writeOff >= uint64(len(curData)) {
				fi, _ := h.fs.StatByIno(oh.subvolID, oh.ino, name)
				h.fillStreamFileInfo(cPtr[FileInfo](fileInfoPtr), fi, uint64(len(curData)))
				return uintptr(StatusSuccess)
			}
			if writeOff+reqLen > uint64(len(curData)) {
				reqLen = uint64(len(curData)) - writeOff
			}
		}
		endOff := writeOff + reqLen
		// Guard against exceeding Btrfs single-item xattr capacity.
		if endOff > uint64(h.fs.Superblock().NodeSize)-256 {
			return uintptr(StatusDiskFull)
		}
		newSize := uint64(len(curData))
		if endOff > newSize {
			newSize = endOff
		}
		updated := make([]byte, newSize)
		copy(updated, curData)
		if reqLen > 0 {
			src := unsafe.Slice(cPtr[byte](bufPtr), reqLen)
			copy(updated[writeOff:], src)
		}
		if err := h.fs.SetXattrByIno(oh.subvolID, oh.ino, AdsXattrNameForLayout(oh.streamName, layout), updated); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		*pTrans = uint32(reqLen)
		fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		h.fillStreamFileInfo(cPtr[FileInfo](fileInfoPtr), fi, uint64(len(updated)))
		return uintptr(StatusSuccess)
	}

	if byte(writeToEOF) != 0 || byte(constrainedIO) != 0 {
		fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		if byte(writeToEOF) != 0 {
			writeOff = fi.Size
		}
		if byte(constrainedIO) != 0 {
			if writeOff >= fi.Size {
				h.fillFileInfo(cPtr[FileInfo](fileInfoPtr), fi)
				return uintptr(StatusSuccess)
			}
			if writeOff+reqLen > fi.Size {
				reqLen = fi.Size - writeOff
			}
		}
		if reqLen == 0 {
			h.fillFileInfo(cPtr[FileInfo](fileInfoPtr), fi)
			return uintptr(StatusSuccess)
		}
	} else if reqLen == 0 {
		fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		h.fillFileInfo(cPtr[FileInfo](fileInfoPtr), fi)
		return uintptr(StatusSuccess)
	}

	src := unsafe.Slice(cPtr[byte](bufPtr), reqLen)
	n, fi, err := h.fs.WriteAtByInoReturnInfo(oh.subvolID, oh.ino, name, src, int64(writeOff))
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	*pTrans = uint32(n)
	h.fillFileInfo(cPtr[FileInfo](fileInfoPtr), fi)
	return uintptr(StatusSuccess)
}

func cbFlush(fsPtr, fileCtx, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.FlushCalls.Add(1)
		h.metrics.FlushNs.Add(time.Since(t0).Nanoseconds())
	}()
	if !h.opts.ReadOnly {
		if err := h.fs.FlushInternal(btrfs.TriggerWinFspFlush); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
	}
	if fileCtx != 0 && fileInfoPtr != 0 {
		if oh, ok := h.getHandle(fileCtx); ok {
			p, name := oh.getPathName()
			if fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name); err == nil {
				if oh.streamName != "" {
					pairs, _ := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino)
					_, data, _ := FindNamedStreamForLayout(pairs, oh.streamName, h.opts.EffectiveAdsLayout())
					h.fillStreamFileInfo(cPtr[FileInfo](fileInfoPtr), fi, uint64(len(data)))
				} else {
					h.fillFileInfoForPath(cPtr[FileInfo](fileInfoPtr), p, fi)
				}
			}
		}
	}
	return uintptr(StatusSuccess)
}

func cbGetFileInfo(fsPtr, fileCtx, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.GetFileInfoCalls.Add(1)
		h.metrics.GetFileInfoNs.Add(time.Since(t0).Nanoseconds())
	}()
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	p, name := oh.getPathName()
	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	if oh.streamName != "" {
		pairs, _ := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino)
		_, data, found := FindNamedStreamForLayout(pairs, oh.streamName, h.opts.EffectiveAdsLayout())
		if !found {
			return uintptr(StatusObjectNameNotFound)
		}
		h.fillStreamFileInfo(cPtr[FileInfo](fileInfoPtr), fi, uint64(len(data)))
		return uintptr(StatusSuccess)
	}
	h.fillFileInfoForPath(cPtr[FileInfo](fileInfoPtr), p, fi)
	return uintptr(StatusSuccess)
}

func cbSetBasicInfo(fsPtr, fileCtx, fileAttrs, creationTime, lastAccessTime, lastWriteTime, changeTime, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.SetBasicInfoCalls.Add(1)
		h.metrics.SetBasicInfoNs.Add(time.Since(t0).Nanoseconds())
	}()
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	_, name := oh.getPathName()

	atime := FileTimeToTime(uint64(lastAccessTime))
	mtime := FileTimeToTime(uint64(lastWriteTime))
	ctime := FileTimeToTime(uint64(changeTime))
	if !atime.IsZero() || !mtime.IsZero() || !ctime.IsZero() {
		if err := h.fs.SetTimesByIno(oh.subvolID, oh.ino, atime, mtime, ctime); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
	}

	if oh.streamName != "" {
		fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		if fileInfoPtr != 0 {
			pairs, _ := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino)
			_, data, _ := FindNamedStreamForLayout(pairs, oh.streamName, h.opts.EffectiveAdsLayout())
			h.fillStreamFileInfo(cPtr[FileInfo](fileInfoPtr), fi, uint64(len(data)))
		}
		return uintptr(StatusSuccess)
	}

	attrs := uint32(fileAttrs)
	if attrs != InvalidFileAttributes && attrs != 0 {
		dosVal := FormatDosAttrib(attrs)
		if err := h.fs.SetXattrByIno(oh.subvolID, oh.ino, DosAttribXattrName, dosVal); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		if !oh.isDir {
			if fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name); err == nil {
				perm := fi.Mode & 0o7777
				if attrs&FileAttributeReadOnly != 0 {
					perm &^= 0o222
				} else {
					perm |= 0o200
				}
				if perm != (fi.Mode & 0o7777) {
					if err := h.fs.ChmodByIno(oh.subvolID, oh.ino, perm); err != nil {
						return uintptr(MapErrorToNTSTATUS(err))
					}
				}
			}
		}
	}

	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	h.fillFileInfo(cPtr[FileInfo](fileInfoPtr), fi)
	return uintptr(StatusSuccess)
}

func cbSetFileSize(fsPtr, fileCtx, newSize, setAllocSize, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.SetFileSizeCalls.Add(1)
		h.metrics.SetFileSizeNs.Add(time.Since(t0).Nanoseconds())
	}()
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if oh.isDir {
		return uintptr(StatusFileIsADirectory)
	}
	_, name := oh.getPathName()

	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}

	target := uint64(newSize)
	if oh.streamName != "" {
		layout := h.opts.EffectiveAdsLayout()
		pairs, err := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		_, curData, _ := FindNamedStreamForLayout(pairs, oh.streamName, layout)
		if byte(setAllocSize) != 0 && target >= uint64(len(curData)) {
			h.fillStreamFileInfo(cPtr[FileInfo](fileInfoPtr), fi, uint64(len(curData)))
			return uintptr(StatusSuccess)
		}
		if target > uint64(h.fs.Superblock().NodeSize)-256 {
			return uintptr(StatusDiskFull)
		}
		updated := make([]byte, target)
		copy(updated, curData)
		if err := h.fs.SetXattrByIno(oh.subvolID, oh.ino, AdsXattrNameForLayout(oh.streamName, layout), updated); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		h.fillStreamFileInfo(cPtr[FileInfo](fileInfoPtr), fi, target)
		return uintptr(StatusSuccess)
	}

	if byte(setAllocSize) != 0 {
		if target < fi.Size {
			if err := h.fs.TruncateByIno(oh.subvolID, oh.ino, target); err != nil {
				return uintptr(MapErrorToNTSTATUS(err))
			}
		}
	} else {
		if err := h.fs.TruncateByIno(oh.subvolID, oh.ino, target); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
	}

	fi, err = h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	h.fillFileInfo(cPtr[FileInfo](fileInfoPtr), fi)
	return uintptr(StatusSuccess)
}

func (h *Host) canDeleteHandle(oh *openHandle) uint32 {
	if oh.streamName != "" {
		return StatusSuccess
	}
	p, name := oh.getPathName()
	if p == "/" {
		return StatusAccessDenied
	}
	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return MapErrorToNTSTATUS(err)
	}
	if fi.IsDir() {
		entries, err := h.fs.ReadDirByIno(oh.subvolID, oh.ino)
		if err != nil {
			return MapErrorToNTSTATUS(err)
		}
		if len(entries) > 0 {
			return StatusDirectoryNotEmpty
		}
	}
	return StatusSuccess
}

func cbCanDelete(fsPtr, fileCtx, fileNamePtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.CanDeleteOrSetDeleteCalls.Add(1)
		h.metrics.CanDeleteOrSetDeleteNs.Add(time.Since(t0).Nanoseconds())
	}()
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	return uintptr(h.canDeleteHandle(oh))
}

func cbSetDelete(fsPtr, fileCtx, fileNamePtr, deleteFile uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.CanDeleteOrSetDeleteCalls.Add(1)
		h.metrics.CanDeleteOrSetDeleteNs.Add(time.Since(t0).Nanoseconds())
	}()
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	wantDel := byte(deleteFile) != 0
	if wantDel {
		if st := h.canDeleteHandle(oh); st != StatusSuccess {
			return uintptr(st)
		}
	}
	oh.mu.Lock()
	oh.deletePending = wantDel
	oh.mu.Unlock()
	return uintptr(StatusSuccess)
}

func cbRename(fsPtr, fileCtx, fileNamePtr, newFileNamePtr, replaceIfExists uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.RenameCalls.Add(1)
		h.metrics.RenameNs.Add(time.Since(t0).Nanoseconds())
	}()
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	// WFS-08: Use the exact source link path passed by WinFsp (fileNamePtr) when available
	// so renaming one hardlink never moves a sibling link!
	oldPath, _ := oh.getPathName()
	if oldRaw := readWideString(fileNamePtr); oldRaw != "" {
		baseOld, _, _ := SplitStreamPath(oldRaw)
		if resolvedOld, _, rerr := h.resolvePath(baseOld); rerr == nil {
			oldPath = resolvedOld
		}
	}
	newRaw := readWideString(newFileNamePtr)
	newPath, err := h.resolveParentPath(newRaw)
	if err != nil {
		return uintptr(mapWinFspErr(err))
	}

	var replacedOH *openHandle
	if existingPath, existingFI, err := h.resolvePath(newRaw); err == nil {
		if existingPath != oldPath {
			if byte(replaceIfExists) == 0 {
				return uintptr(StatusObjectNameCollision)
			}
			newPath = existingPath
			h.mu.RLock()
			if openTarget, exists := h.nodesByIno[nodeKey{subvolID: existingFI.SubvolID, ino: existingFI.Ino}]; exists && !openTarget.deleted {
				replacedOH = openTarget
			}
			h.mu.RUnlock()
		}
	}

	// WFS-01: Perform RenameKeepOrphan FIRST and mark replacedOH deleted/orphan ONLY after success!
	_, _, keptOrphan, err := h.fs.RenameKeepOrphan(oldPath, newPath, replacedOH != nil)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	if replacedOH != nil {
		h.markHandleDeleted(replacedOH, keptOrphan)
	}
	h.updateHandlesOnRename(oldPath, newPath)
	return uintptr(StatusSuccess)
}

func cbGetSecurity(fsPtr, fileCtx, secDescPtr, pSecDescSizePtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.GetSecurityCalls.Add(1)
		h.metrics.GetSecurityNs.Add(time.Since(t0).Nanoseconds())
	}()
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	return uintptr(h.copySDForIno(oh.subvolID, oh.ino, secDescPtr, pSecDescSizePtr))
}

func cbSetSecurity(fsPtr, fileCtx, secInfo, modDesc uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	uidMapActive := h.uidMap.Enabled()
	if !h.opts.EnableACL && !uidMapActive {
		return uintptr(StatusSuccess)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}

	var modOwner, modGroup *WindowsSID
	secInfoMask := uint32(secInfo)
	if uidMapActive && (secInfoMask&(OwnerSecurityInformation|GroupSecurityInformation)) != 0 && modDesc != 0 {
		if srMod, ok := readSelfRelativeSDPtr(modDesc); ok {
			modOwner, modGroup, _ = ExtractSDParties(srMod)
		}
	}

	if h.opts.EnableACL {
		if h.api == nil || h.api.fsSetSecDesc == nil || h.api.fsDeleteSecDesc == nil {
			return uintptr(StatusNotSupported)
		}
		curSD, sdSt := h.effectiveSDBytes(oh.subvolID, oh.ino)
		if sdSt != StatusSuccess {
			return uintptr(sdSt)
		}
		if len(curSD) == 0 {
			return uintptr(StatusInvalidParameter)
		}
		var newSDPtr uintptr
		r1, _, _ := h.api.fsSetSecDesc.Call(
			uintptr(unsafe.Pointer(&curSD[0])),
			secInfo,
			modDesc,
			uintptr(unsafe.Pointer(&newSDPtr)),
		)
		if uint32(r1) != StatusSuccess {
			return r1
		}
		defer h.api.fsDeleteSecDesc.Call(newSDPtr, h.api.fsSetSecDesc.Addr())

		sdLen, _, _ := procGetSecDescLength.Call(newSDPtr)
		if sdLen < 20 || sdLen > 65536 {
			return uintptr(StatusInvalidParameter)
		}
		out := make([]byte, sdLen)
		copy(out, unsafe.Slice(cPtr[byte](newSDPtr), sdLen))
		if err := h.fs.SetXattrByIno(oh.subvolID, oh.ino, NtAclXattrName, out); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		if uidMapActive && (secInfoMask&(OwnerSecurityInformation|GroupSecurityInformation)) != 0 {
			if modOwner == nil && modGroup == nil {
				modOwner, modGroup, _ = ExtractSDParties(out)
			}
			newUID, newGID := h.uidMap.ResolveForSetSecurity(secInfoMask, modOwner, modGroup)
			if newUID != nil || newGID != nil {
				if err := h.fs.ChownByIno(oh.subvolID, oh.ino, newUID, newGID); err != nil {
					return uintptr(MapErrorToNTSTATUS(err))
				}
			}
		}
		return uintptr(StatusSuccess)
	}

	// Only -uid/-gid/-uid-map is enabled (without -acl): sync Owner/Group SID changes to INODE_ITEM uid/gid.
	if uidMapActive && (secInfoMask&(OwnerSecurityInformation|GroupSecurityInformation)) != 0 {
		newUID, newGID := h.uidMap.ResolveForSetSecurity(secInfoMask, modOwner, modGroup)
		if newUID != nil || newGID != nil {
			if err := h.fs.ChownByIno(oh.subvolID, oh.ino, newUID, newGID); err != nil {
				return uintptr(MapErrorToNTSTATUS(err))
			}
		}
	}
	return uintptr(StatusSuccess)
}

func dirSortKey(name string) (int, string) {
	switch name {
	case ".":
		return 0, ""
	case "..":
		return 1, ""
	default:
		return 2, name
	}
}

func cbReadDirectory(fsPtr, fileCtx, patternPtr, markerPtr, bufPtr, length, pBytesTransferredPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	t0 := time.Now()
	defer func() {
		h.metrics.ReadDirCalls.Add(1)
		h.metrics.ReadDirNs.Add(time.Since(t0).Nanoseconds())
	}()
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if !oh.isDir {
		return uintptr(StatusNotADirectory)
	}

	marker := readWideString(markerPtr)

	oh.mu.Lock()
	defer oh.mu.Unlock()

	if marker == "" || oh.dirSnap == nil {
		items, err := h.fs.ReadDirWithStatByIno(oh.subvolID, oh.ino)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		sort.Slice(items, func(i, j int) bool { return items[i].Entry.Name < items[j].Entry.Name })

		rows := make([]dirSnapRow, 0, len(items)+2)
		if oh.path != "/" {
			if dotFI, err := h.fs.StatByIno(oh.subvolID, oh.ino, oh.name); err == nil {
				rows = append(rows, dirSnapRow{name: ".", fi: dotFI})
			}
			if dotdotFI, err := h.fs.Stat(path.Dir(oh.path)); err == nil {
				rows = append(rows, dirSnapRow{name: "..", fi: dotdotFI})
			}
		}
		for _, it := range items {
			rows = append(rows, dirSnapRow{name: it.Entry.Name, fi: it.Info})
		}
		oh.dirSnap = rows
	}

	rows := oh.dirSnap
	startIdx := 0
	if marker != "" {
		mRank, mName := dirSortKey(marker)
		startIdx = sort.Search(len(rows), func(i int) bool {
			rRank, rName := dirSortKey(rows[i].name)
			return rRank > mRank || (rRank == mRank && rName > mName)
		})
	}

	const hdrSize = int(unsafe.Sizeof(DirInfoHeader{}))
	var scratch [hdrSize + 512*2]byte

	for i := startIdx; i < len(rows); i++ {
		r := rows[i]
		nameU16 := utf16.Encode([]rune(r.name))
		nameBytes := len(nameU16) * 2
		totalSize := hdrSize + nameBytes
		if totalSize > len(scratch) {
			continue
		}
		clear(scratch[:totalSize])
		hdr := (*DirInfoHeader)(unsafe.Pointer(&scratch[0]))
		hdr.Size = uint16(totalSize)
		entryPath := oh.path
		if r.name != "." && r.name != ".." {
			entryPath = path.Join(oh.path, r.name)
		}
		h.fillFileInfoForPath(&hdr.FileInfo, entryPath, r.fi)
		dstU16 := unsafe.Slice((*uint16)(unsafe.Pointer(&scratch[hdrSize])), len(nameU16))
		copy(dstU16, nameU16)

		okAdd, _, _ := h.api.fsAddDirInfo.Call(
			uintptr(unsafe.Pointer(&scratch[0])),
			bufPtr,
			uintptr(uint32(length)),
			pBytesTransferredPtr,
		)
		if byte(okAdd) == 0 {
			return uintptr(StatusSuccess)
		}
	}

	// All entries emitted: release snapshot and send NULL EOF marker.
	oh.dirSnap = nil
	_, _, _ = h.api.fsAddDirInfo.Call(0, bufPtr, uintptr(uint32(length)), pBytesTransferredPtr)
	return uintptr(StatusSuccess)
}

func cbGetDirInfoByName(fsPtr, parentCtx, fileNamePtr, dirInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil || dirInfoPtr == 0 {
		return uintptr(StatusInvalidParameter)
	}
	oh, ok := h.getHandle(parentCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if !oh.isDir {
		return uintptr(StatusNotADirectory)
	}
	name := readWideString(fileNamePtr)
	if name == "" {
		return uintptr(StatusObjectNameNotFound)
	}
	var lookupCb btrfs.PerDirCaseLookup
	if h.caseCache != nil && !h.opts.CaseSensitive {
		lookupCb = h.caseCache.LookupOrLoadWithCaseFlag
	}
	matchedName, fi, found, _, err := h.fs.LookupChildByInoWithPerDirCaseCache(oh.subvolID, oh.ino, name, h.opts.CaseSensitive, lookupCb)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	if !found {
		return uintptr(StatusObjectNameNotFound)
	}
	parentPath, _ := oh.getPathName()
	const hdrSize = int(unsafe.Sizeof(DirInfoHeader{}))
	nameU16 := utf16.Encode([]rune(matchedName))
	nameBytes := len(nameU16) * 2
	totalSize := hdrSize + nameBytes
	hdr := cPtr[DirInfoHeader](dirInfoPtr)
	*hdr = DirInfoHeader{Size: uint16(totalSize)}
	h.fillFileInfoForPath(&hdr.FileInfo, path.Join(parentPath, matchedName), fi)
	if len(nameU16) > 0 {
		dstU16 := unsafe.Slice(cPtr[uint16](dirInfoPtr+uintptr(hdrSize)), len(nameU16))
		copy(dstU16, nameU16)
	}
	return uintptr(StatusSuccess)
}

func cbGetReparsePointByName(fsPtr, ctx, fileNamePtr, isDir, bufPtr, pSizePtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	_, fi, err := h.resolvePath(readWideString(fileNamePtr))
	if err != nil {
		return uintptr(mapWinFspErr(err))
	}
	if !fi.IsSymlink() {
		return uintptr(StatusNotAReparsePoint)
	}
	if bufPtr == 0 {
		return uintptr(StatusSuccess)
	}
	target, err := h.fs.ReadLinkByIno(fi.SubvolID, fi.Ino)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	data := EncodeSymlinkReparseData(target)
	pSize := cPtr[uintptr](pSizePtr)
	if uintptr(len(data)) > *pSize {
		*pSize = uintptr(len(data))
		return uintptr(StatusBufferTooSmall)
	}
	copy(unsafe.Slice(cPtr[byte](bufPtr), len(data)), data)
	*pSize = uintptr(len(data))
	return uintptr(StatusSuccess)
}

func cbResolveReparsePoints(fsPtr, fileNamePtr, reparseIdx, resolveLast, pIoStatusPtr, bufPtr, pSizePtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil || h.api == nil || h.api.fsResolveReparse == nil {
		return uintptr(StatusNotAReparsePoint)
	}
	r1, _, _ := h.api.fsResolveReparse.Call(
		fsPtr,
		getReparseByNameCb,
		0,
		fileNamePtr,
		reparseIdx,
		resolveLast,
		pIoStatusPtr,
		bufPtr,
		pSizePtr,
	)
	return r1
}

func cbGetReparsePoint(fsPtr, fileCtx, fileNamePtr, bufPtr, pSizePtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	target, err := h.fs.ReadLinkByIno(oh.subvolID, oh.ino)
	if err != nil {
		if errors.Is(err, btrfs.ErrNotSymlink) || errors.Is(err, btrfs.ErrInvalidPath) {
			return uintptr(StatusNotAReparsePoint)
		}
		return uintptr(MapErrorToNTSTATUS(err))
	}
	data := EncodeSymlinkReparseData(target)
	pSize := cPtr[uintptr](pSizePtr)
	if bufPtr == 0 {
		*pSize = uintptr(len(data))
		return uintptr(StatusSuccess)
	}
	if uintptr(len(data)) > *pSize {
		*pSize = uintptr(len(data))
		return uintptr(StatusBufferTooSmall)
	}
	copy(unsafe.Slice(cPtr[byte](bufPtr), len(data)), data)
	*pSize = uintptr(len(data))
	return uintptr(StatusSuccess)
}

func cbSetReparsePoint(fsPtr, fileCtx, fileNamePtr, bufPtr, size uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if bufPtr == 0 || size < 20 {
		return uintptr(StatusIoReparseDataInvalid)
	}
	raw := unsafe.Slice(cPtr[byte](bufPtr), size)
	target, err := DecodeSymlinkReparseData(raw)
	if err != nil {
		if binary.LittleEndian.Uint32(raw[0:4]) != IoReparseTagSymlink {
			return uintptr(StatusIoReparseTagMismatch)
		}
		return uintptr(StatusIoReparseDataInvalid)
	}
	p, _ := oh.getPathName()
	wasDir := oh.isDir
	if err := h.fs.ConvertToSymlink(p, target); err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	oh.mu.Lock()
	oh.isDir = false
	oh.dirSnap = nil
	oh.mu.Unlock()
	if wasDir {
		_ = h.fs.SetXattrByIno(oh.subvolID, oh.ino, DosAttribXattrName, []byte("0x10"))
	}
	return uintptr(StatusSuccess)
}

func cbDeleteReparsePoint(fsPtr, fileCtx, fileNamePtr, bufPtr, size uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if bufPtr != 0 && size >= 4 {
		tag := binary.LittleEndian.Uint32(unsafe.Slice(cPtr[byte](bufPtr), 4))
		if tag != IoReparseTagSymlink {
			return uintptr(StatusIoReparseTagMismatch)
		}
	}
	p, _ := oh.getPathName()
	if rawWin := readWideString(fileNamePtr); rawWin != "" {
		if resolved, _, rerr := h.resolvePath(rawWin); rerr == nil {
			p = resolved
		}
	}
	wasDirSymlink := false
	if pairs, err := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino); err == nil {
		if dosAttr, ok := ExtractDosAttribFromXattrs(pairs); ok && (dosAttr&FileAttributeDirectory) != 0 {
			wasDirSymlink = true
		}
	}
	if err := h.fs.ConvertSymlinkToObject(p, wasDirSymlink); err != nil {
		if errors.Is(err, btrfs.ErrNotSymlink) || errors.Is(err, btrfs.ErrInvalidPath) {
			return uintptr(StatusNotAReparsePoint)
		}
		return uintptr(MapErrorToNTSTATUS(err))
	}
	oh.mu.Lock()
	oh.isDir = wasDirSymlink
	oh.dirSnap = nil
	oh.mu.Unlock()
	return uintptr(StatusSuccess)
}

func cbGetStreamInfo(fsPtr, fileCtx, bufPtr, length, pBytesTransferredPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if pBytesTransferredPtr != 0 {
		*cPtr[uint32](pBytesTransferredPtr) = 0
	}
	if !h.opts.streamsEnabled() || h.api == nil || h.api.fsAddStreamInfo == nil {
		return uintptr(StatusInvalidDeviceRequest)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	_, name := oh.getPathName()
	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}

	const hdrSize = int(unsafe.Sizeof(StreamInfoHeader{}))
	var scratch [hdrSize + 512*2]byte
	addOne := func(streamName string, size, alloc uint64) bool {
		u16 := utf16.Encode([]rune(streamName))
		totalSize := hdrSize + len(u16)*2
		if totalSize > len(scratch) {
			return true
		}
		clear(scratch[:totalSize])
		hdr := (*StreamInfoHeader)(unsafe.Pointer(&scratch[0]))
		hdr.Size = uint16(totalSize)
		hdr.StreamSize = size
		hdr.StreamAllocationSize = alloc
		if len(u16) > 0 {
			dst := unsafe.Slice((*uint16)(unsafe.Pointer(&scratch[hdrSize])), len(u16))
			copy(dst, u16)
		}
		okAdd, _, _ := h.api.fsAddStreamInfo.Call(
			uintptr(unsafe.Pointer(&scratch[0])),
			bufPtr,
			uintptr(uint32(length)),
			pBytesTransferredPtr,
		)
		return byte(okAdd) != 0
	}

	if !fi.IsDir() {
		alloc := uint64(0)
		if fi.Size > 0 {
			sec := h.sectorSize
			if sec == 0 {
				sec = 4096
			}
			alloc = ((fi.Size + sec - 1) / sec) * sec
		}
		if !addOne("", fi.Size, alloc) {
			return uintptr(StatusSuccess)
		}
	}
	pairs, err := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino)
	if err == nil {
		for _, s := range ExtractNamedStreamsForLayout(pairs, h.opts.EffectiveAdsLayout()) {
			sz := uint64(len(s.Data))
			if !addOne(s.Name, sz, sz) {
				return uintptr(StatusSuccess)
			}
		}
	}
	_, _, _ = h.api.fsAddStreamInfo.Call(0, bufPtr, uintptr(uint32(length)), pBytesTransferredPtr)
	return uintptr(StatusSuccess)
}

func cbGetEa(fsPtr, fileCtx, eaBufPtr, eaLen, pBytesTransferredPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if pBytesTransferredPtr != 0 {
		*cPtr[uint32](pBytesTransferredPtr) = 0
	}
	if h.api == nil || h.api.fsAddEa == nil {
		return uintptr(StatusNotSupported)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}

	pairs, err := h.fs.ListXattrsWithValuesByIno(oh.subvolID, oh.ino)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	eas := VisibleEAsFromXattrsForLayout(pairs, h.opts.EffectiveAdsLayout())
	for _, ea := range eas {
		raw := EncodeSingleEA(ea)
		okAdd, _, _ := h.api.fsAddEa.Call(
			uintptr(unsafe.Pointer(&raw[0])),
			eaBufPtr,
			uintptr(uint32(eaLen)),
			pBytesTransferredPtr,
		)
		if byte(okAdd) == 0 {
			return uintptr(StatusBufferOverflow)
		}
	}
	// Terminate with NULL SingleEa EOF marker per WinFsp GetEa contract.
	_, _, _ = h.api.fsAddEa.Call(0, eaBufPtr, uintptr(uint32(eaLen)), pBytesTransferredPtr)
	return uintptr(StatusSuccess)
}

func cbSetEa(fsPtr, fileCtx, eaBufPtr, eaLen, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if eaBufPtr != 0 && uint32(eaLen) > 0 {
		raw := unsafe.Slice(cPtr[byte](eaBufPtr), uint32(eaLen))
		entries, err := ParseFullEABuffer(raw)
		if err != nil {
			return uintptr(StatusInvalidParameter)
		}
		if err := ApplyEAsToFSWithLayout(h.fs, oh.subvolID, oh.ino, entries, h.opts.EffectiveAdsLayout(), false); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
	}
	_, name := oh.getPathName()
	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	h.fillFileInfo(cPtr[FileInfo](fileInfoPtr), fi)
	return uintptr(StatusSuccess)
}

func cbControl(fsPtr, fileCtx, controlCode, inBufPtr, inBufLen, outBufPtr, outBufLen, pBytesTransferredPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if pBytesTransferredPtr != 0 {
		*cPtr[uint32](pBytesTransferredPtr) = 0
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}

	code := uint32(controlCode)
	inLen := uint32(inBufLen)
	outLen := uint32(outBufLen)

	if IsMaintenanceIoctl(code) {
		return uintptr(h.handleMaintenanceIoctl(oh, code, inBufPtr, inLen, outBufPtr, outLen, pBytesTransferredPtr))
	}

	switch code {
	case IoctlBtrfsCloneRange:
		if h.opts.ReadOnly {
			return uintptr(StatusMediaWriteProtected)
		}
		if oh.isDir {
			return uintptr(StatusFileIsADirectory)
		}
		// WFS-06: Enforce target write access; also disable raw path-based clone when -acl is
		// active because path strings cannot prove the caller holds read access to the source ACL.
		h.mu.RLock()
		targetAccess := oh.grantedAccess
		h.mu.RUnlock()
		if (targetAccess & winAccessWriteMask) == 0 {
			return uintptr(StatusAccessDenied)
		}
		if h.opts.EnableACL {
			return uintptr(StatusAccessDenied)
		}
		const hdrLen = 28 // SourceFileOffset(8) + TargetFileOffset(8) + ByteCount(8) + SourcePathByteLen(4)
		if inBufPtr == 0 || inLen < hdrLen {
			return uintptr(StatusInvalidParameter)
		}
		inBytes := unsafe.Slice(cPtr[byte](inBufPtr), inLen)
		srcOff := binary.LittleEndian.Uint64(inBytes[0:8])
		dstOff := binary.LittleEndian.Uint64(inBytes[8:16])
		byteCount := binary.LittleEndian.Uint64(inBytes[16:24])
		pathByteLen := binary.LittleEndian.Uint32(inBytes[24:28])
		if pathByteLen == 0 || pathByteLen%2 != 0 || uint64(hdrLen)+uint64(pathByteLen) > uint64(inLen) {
			return uintptr(StatusInvalidParameter)
		}
		u16 := make([]uint16, pathByteLen/2)
		for i := range u16 {
			u16[i] = binary.LittleEndian.Uint16(inBytes[hdrLen+i*2 : hdrLen+i*2+2])
		}
		srcWinPath := strings.TrimRight(string(utf16.Decode(u16)), "\x00")
		_, srcFI, err := h.resolvePath(srcWinPath)
		if err != nil {
			return uintptr(mapWinFspErr(err))
		}
		if srcFI.IsDir() {
			return uintptr(StatusFileIsADirectory)
		}
		if err := h.fs.CloneRangeByIno(srcFI.SubvolID, srcFI.Ino, oh.subvolID, oh.ino, srcOff, dstOff, byteCount); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		return uintptr(StatusSuccess)

	case FsctlDuplicateExtentsToFile, IoctlBtrfsDuplicateExtents:
		if h.opts.ReadOnly {
			return uintptr(StatusMediaWriteProtected)
		}
		if oh.isDir {
			return uintptr(StatusFileIsADirectory)
		}
		// WFS-06: Enforce target handle write access before mutating destination extents.
		h.mu.RLock()
		targetAccess := oh.grantedAccess
		h.mu.RUnlock()
		if (targetAccess & winAccessWriteMask) == 0 {
			return uintptr(StatusAccessDenied)
		}
		if inBufPtr == 0 || inLen < uint32(unsafe.Sizeof(DuplicateExtentsData{})) {
			return uintptr(StatusInvalidParameter)
		}
		inBytes := unsafe.Slice(cPtr[byte](inBufPtr), inLen)
		fileHandle := binary.LittleEndian.Uint64(inBytes[0:8])
		srcOff := int64(binary.LittleEndian.Uint64(inBytes[8:16]))
		dstOff := int64(binary.LittleEndian.Uint64(inBytes[16:24]))
		byteCount := int64(binary.LittleEndian.Uint64(inBytes[24:32]))
		if srcOff < 0 || dstOff < 0 || byteCount < 0 {
			return uintptr(StatusInvalidParameter)
		}

		// Resolve source handle and verify BOTH same-volume identity AND caller read permission (WFS-06).
		var srcSubvol, srcIno uint64
		resolved := false
		if inLen >= 36 {
			callerPID := binary.LittleEndian.Uint32(inBytes[32:36])
			if callerPID != 0 {
				relPath, accessDenied, rerr := h.resolveRemoteFileHandlePathChecked(callerPID, windows.Handle(fileHandle))
				if accessDenied {
					return uintptr(StatusAccessDenied)
				}
				if rerr == nil {
					if _, srcFI, serr := h.resolvePath(relPath); serr == nil && !srcFI.IsDir() {
						srcSubvol, srcIno, resolved = srcFI.SubvolID, srcFI.Ino, true
					}
				}
			}
		}
		if !resolved {
			if srcOH, ok := h.getHandle(uintptr(fileHandle)); ok && !srcOH.isDir {
				h.mu.RLock()
				srcAccess := srcOH.grantedAccess
				h.mu.RUnlock()
				if (srcAccess & winAccessReadMask) == 0 {
					return uintptr(StatusAccessDenied)
				}
				srcSubvol, srcIno, resolved = srcOH.subvolID, srcOH.ino, true
			}
		}
		if !resolved {
			return uintptr(StatusInvalidParameter)
		}
		if err := h.fs.CloneRangeByIno(srcSubvol, srcIno, oh.subvolID, oh.ino, uint64(srcOff), uint64(dstOff), uint64(byteCount)); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		return uintptr(StatusSuccess)

	case IoctlBtrfsGetCaseSensitive:
		if !oh.isDir || oh.streamName != "" {
			return uintptr(StatusNotADirectory)
		}
		if outBufPtr == 0 || uint32(outBufLen) < 4 {
			return uintptr(StatusBufferTooSmall)
		}
		dirCS, err := h.fs.GetDirCaseSensitiveByIno(oh.subvolID, oh.ino)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		var flags uint32
		if h.opts.CaseSensitive || dirCS {
			flags = FileCsFlagCaseSensitiveDir
		}
		binary.LittleEndian.PutUint32(unsafe.Slice(cPtr[byte](outBufPtr), 4), flags)
		if pBytesTransferredPtr != 0 {
			*cPtr[uint32](pBytesTransferredPtr) = 4
		}
		return uintptr(StatusSuccess)

	case IoctlBtrfsSetCaseSensitive:
		if h.opts.ReadOnly {
			return uintptr(StatusMediaWriteProtected)
		}
		if !oh.isDir || oh.streamName != "" {
			return uintptr(StatusNotADirectory)
		}
		h.mu.RLock()
		targetAccess := oh.grantedAccess
		h.mu.RUnlock()
		if (targetAccess & (WinFileWriteAttributes | winAccessWriteMask)) == 0 {
			return uintptr(StatusAccessDenied)
		}
		if inBufPtr == 0 || inLen < 4 {
			return uintptr(StatusInvalidParameter)
		}
		flags := binary.LittleEndian.Uint32(unsafe.Slice(cPtr[byte](inBufPtr), 4))
		if flags&^FileCsFlagCaseSensitiveDir != 0 {
			return uintptr(StatusInvalidParameter)
		}
		enable := (flags & FileCsFlagCaseSensitiveDir) != 0
		if err := h.fs.SetDirCaseSensitiveByIno(oh.subvolID, oh.ino, enable); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		if h.caseCache != nil {
			h.caseCache.InvalidateDir(oh.subvolID, oh.ino)
		}
		return uintptr(StatusSuccess)

	default:
		return uintptr(StatusInvalidDeviceRequest)
	}
}

func (h *Host) handleMaintenanceIoctl(
	oh *openHandle,
	code uint32,
	inBufPtr uintptr,
	inLen uint32,
	outBufPtr uintptr,
	outLen uint32,
	pBytesTransferredPtr uintptr,
) uint32 {
	m := h.fs.Metrics()
	m.MaintIoctlCalls.Add(1)

	h.mu.RLock()
	access := oh.grantedAccess
	h.mu.RUnlock()
	hasWriteAccess := (access & winAccessWriteMask) != 0

	denyWrite := func(taskType string) uint32 {
		if h.opts.ReadOnly || h.fs.ReadOnly() {
			m.MaintIoctlDenied.Add(1)
			if ev := h.fs.Options().EventLog; ev != nil {
				ev.LogMaintenanceRejected(taskType, "ioctl", "read_only")
			}
			return StatusMediaWriteProtected
		}
		if !hasWriteAccess {
			m.MaintIoctlDenied.Add(1)
			if ev := h.fs.Options().EventLog; ev != nil {
				ev.LogMaintenanceRejected(taskType, "ioctl", "access_denied")
			}
			return StatusAccessDenied
		}
		return StatusSuccess
	}

	var inBytes []byte
	if inBufPtr != 0 && inLen > 0 {
		inBytes = unsafe.Slice(cPtr[byte](inBufPtr), inLen)
	}
	var outBytes []byte
	if outBufPtr != 0 && outLen > 0 {
		outBytes = unsafe.Slice(cPtr[byte](outBufPtr), outLen)
	}
	setTransferred := func(n uint32) {
		if pBytesTransferredPtr != 0 {
			*cPtr[uint32](pBytesTransferredPtr) = n
		}
	}

	maint := h.fs.Maintenance()

	switch code {
	case FsctlBtrfsPauseBalance, IoctlBtrfsPauseBalance,
		FsctlBtrfsResumeBalance, IoctlBtrfsResumeBalance,
		FsctlBtrfsPauseScrub, IoctlBtrfsPauseScrub,
		FsctlBtrfsResumeScrub, IoctlBtrfsResumeScrub:
		return StatusNotSupported

	case FsctlBtrfsStartBalance, IoctlBtrfsStartBalance:
		if st := denyWrite(btrfs.MaintTypeBalance); st != StatusSuccess {
			return st
		}
		req, noop, st := ParseWinBtrfsStartBalance(inBytes)
		if st != StatusSuccess {
			return st
		}
		if noop {
			return StatusSuccess
		}
		if _, err := maint.Start(req, "ioctl"); err != nil {
			return MapErrorToNTSTATUS(err)
		}
		return StatusSuccess

	case FsctlBtrfsQueryBalance, IoctlBtrfsQueryBalance:
		n, st := MarshalWinBtrfsQueryBalance(outBytes, maint.BalanceQuerySnapshot())
		if st != StatusSuccess {
			return st
		}
		setTransferred(n)
		return StatusSuccess

	case FsctlBtrfsStopBalance, IoctlBtrfsStopBalance:
		if st := denyWrite(btrfs.MaintTypeBalance); st != StatusSuccess {
			return st
		}
		if _, err := maint.Cancel(btrfs.MaintTypeBalance); err != nil {
			return MapErrorToNTSTATUS(err)
		}
		return StatusSuccess

	case FsctlBtrfsStartScrub, IoctlBtrfsStartScrub:
		// Matching WinBtrfs v1.10 start_scrub: empty input defaults to repair=true (requires RW mount + write handle).
		// Optional 4-byte flags input with BtrfsScrubFlagReadOnly (0x1) requests read-only checksum scan.
		repair := true
		if len(inBytes) > 0 {
			if len(inBytes) < 4 {
				return StatusInvalidParameter
			}
			flags := binary.LittleEndian.Uint32(inBytes[0:4])
			if (flags &^ BtrfsScrubFlagReadOnly) != 0 {
				return StatusInvalidParameter
			}
			if (flags & BtrfsScrubFlagReadOnly) != 0 {
				repair = false
			}
		}
		if repair {
			if st := denyWrite(btrfs.MaintTypeScrub); st != StatusSuccess {
				return st
			}
		}
		if _, err := maint.Start(btrfs.MaintenanceStartRequest{
			Type:   btrfs.MaintTypeScrub,
			Repair: repair,
		}, "ioctl"); err != nil {
			return MapErrorToNTSTATUS(err)
		}
		return StatusSuccess

	case FsctlBtrfsQueryScrub, IoctlBtrfsQueryScrub:
		n, st := MarshalWinBtrfsQueryScrub(outBytes, maint.ScrubQuerySnapshot())
		if st != StatusSuccess {
			return st
		}
		setTransferred(n)
		return StatusSuccess

	case FsctlBtrfsStopScrub, IoctlBtrfsStopScrub:
		if _, err := maint.CancelAuthorized(btrfs.MaintTypeScrub, hasWriteAccess, h.opts.ReadOnly); err != nil {
			if errors.Is(err, btrfs.ErrReadOnlyFS) || errors.Is(err, btrfs.ErrMaintenanceAccessDenied) {
				m.MaintIoctlDenied.Add(1)
				if ev := h.fs.Options().EventLog; ev != nil {
					reason := "access_denied"
					if errors.Is(err, btrfs.ErrReadOnlyFS) {
						reason = "read_only"
					}
					ev.LogMaintenanceRejected(btrfs.MaintTypeScrub, "ioctl", reason)
				}
			}
			return MapErrorToNTSTATUS(err)
		}
		return StatusSuccess

	case FsctlFileLevelTrim, IoctlBtrfsDiscard:
		if st := denyWrite(btrfs.MaintTypeDiscard); st != StatusSuccess {
			return st
		}
		numRanges, fullVol, st := ParseFileLevelTrim(inBytes)
		if st != StatusSuccess {
			return st
		}
		if outLen > 0 && outLen < SizeofFileLevelTrimOutput {
			return StatusBufferTooSmall
		}
		if !fullVol && numRanges == 0 {
			if len(outBytes) >= SizeofFileLevelTrimOutput {
				binary.LittleEndian.PutUint32(outBytes[0:4], 0)
				setTransferred(SizeofFileLevelTrimOutput)
			}
			return StatusSuccess
		}
		rep, err := maint.RunDiscardSync("ioctl")
		if err != nil {
			return MapErrorToNTSTATUS(err)
		}
		if len(outBytes) >= SizeofFileLevelTrimOutput {
			processed := numRanges
			if fullVol {
				processed = uint32(rep.RangesDiscarded)
			}
			binary.LittleEndian.PutUint32(outBytes[0:4], processed)
			setTransferred(SizeofFileLevelTrimOutput)
		}
		return StatusSuccess

	default:
		return StatusInvalidDeviceRequest
	}
}

type ntObjectBasicInfo struct {
	Attributes        uint32
	GrantedAccess     uint32
	HandleCount       uint32
	PointerCount      uint32
	PagedPoolCharge   uint32
	NonPagedPoolCharge uint32
	Reserved          [3]uint32
	NameInfoSize      uint32
	TypeInfoSize      uint32
	SecurityDescSize  uint32
	CreationTime      int64
}

func (h *Host) resolveRemoteFileHandlePathChecked(callerPID uint32, remoteHandle windows.Handle) (relPath string, accessDenied bool, err error) {
	procH, err := windows.OpenProcess(windows.PROCESS_DUP_HANDLE, false, callerPID)
	if err != nil {
		return "", false, err
	}
	defer windows.CloseHandle(procH)

	var localH windows.Handle
	curProc := windows.CurrentProcess()
	if err := windows.DuplicateHandle(procH, remoteHandle, curProc, &localH, 0, false, windows.DUPLICATE_SAME_ACCESS); err != nil {
		return "", false, err
	}
	defer windows.CloseHandle(localH)

	// Verify caller's source handle was actually granted FILE_READ_DATA!
	var basicInfo ntObjectBasicInfo
	var retLen uint32
	if st, _, _ := procNtQueryObject.Call(
		uintptr(localH),
		0, // ObjectBasicInformation
		uintptr(unsafe.Pointer(&basicInfo)),
		unsafe.Sizeof(basicInfo),
		uintptr(unsafe.Pointer(&retLen)),
	); uint32(st) == 0 {
		if (basicInfo.GrantedAccess & winFileReadData) == 0 {
			return "", true, fmt.Errorf("source handle lacks FILE_READ_DATA (granted=0x%x)", basicInfo.GrantedAccess)
		}
	}

	// Verify source handle resides on THIS exact mounted Btrfs volume!
	if h.params != nil && !h.verifyMountedVolumeHandle(localH) {
		return "", true, fmt.Errorf("source handle does not belong to target Btrfs volume")
	}

	const volumeNameNone uint32 = 0x4
	var buf [1024]uint16
	n, err := windows.GetFinalPathNameByHandle(localH, &buf[0], uint32(len(buf)), volumeNameNone)
	if err != nil || n == 0 || int(n) >= len(buf) {
		return "", false, fmt.Errorf("GetFinalPathNameByHandle failed: %v", err)
	}
	rel := windows.UTF16ToString(buf[:n])
	if rel == "" {
		return `\`, false, nil
	}
	return rel, false, nil
}

func cbDispatcherStopped(fsPtr, normally uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h != nil {
		h.signalStopped()
	}
	return 0
}
