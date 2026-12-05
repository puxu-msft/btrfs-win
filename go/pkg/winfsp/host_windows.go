//go:build windows

package winfsp

import (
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
	MountPoint string // e.g. "Z:" or `C:\mnt\btrfs` (empty lets WinFsp pick next free drive letter)
	VolumeName string // Optional label override (defaults to Btrfs superblock label or "Btrfs")
	ReadOnly   bool
	SyncMode   bool // When true, disables Windows Cache Manager writeback and commits every write synchronously
	DebugLog   bool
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
	fsSetGuardStrategyF *windows.Proc
	fsSetDebugLogF      *windows.Proc
}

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
		w.fsMountPointF, _ = d.FindProc("FspFileSystemMountPointF")
		w.fsSetGuardStrategyF, _ = d.FindProc("FspFileSystemSetOperationGuardStrategyF")
		w.fsSetDebugLogF, _ = d.FindProc("FspFileSystemSetDebugLogF")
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
	subvolID uint64
	ino      uint64
}

// openHandle is a refcounted WinFsp FileNode uniquely representing one open (subvolID, ino).
// Returning the same FileNode ID for concurrent or repeated opens of the same file allows
// WinFsp FSD and Windows Cache Manager to share FCB state and keep pages cached across opens.
type openHandle struct {
	mu       sync.Mutex
	id       uintptr
	refCount int32
	deleted  bool
	path     string
	name     string
	subvolID uint64
	ino      uint64
	isDir    bool
	dirSnap  []dirSnapRow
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
	sectorSize uint64
	volLabel   string
	defaultSD  []byte

	fsPtr  uintptr
	iface  *FileSystemInterface
	params *VolumeParams

	mu         sync.RWMutex
	nextHandle uint64
	handles    map[uintptr]*openHandle
	nodesByIno map[nodeKey]*openHandle

	stopOnce  sync.Once
	stoppedCh chan struct{}
}

// Global active host registry indexed by FSP_FILE_SYSTEM* pointer (avoids passing Go pointers to C).
var activeHosts sync.Map

// Shared singleton callbacks table (created once so syscall.NewCallback slots are never leaked).
var (
	callbacksOnce sync.Once
	callbacksTbl  FileSystemInterface
)

func initCallbacks() *FileSystemInterface {
	callbacksOnce.Do(func() {
		callbacksTbl = FileSystemInterface{
			GetVolumeInfo:     syscall.NewCallback(cbGetVolumeInfo),
			GetSecurityByName: syscall.NewCallback(cbGetSecurityByName),
			Create:            syscall.NewCallback(cbCreate),
			Open:              syscall.NewCallback(cbOpen),
			Overwrite:         syscall.NewCallback(cbOverwrite),
			Cleanup:           syscall.NewCallback(cbCleanup),
			Close:             syscall.NewCallback(cbClose),
			Read:              syscall.NewCallback(cbRead),
			Write:             syscall.NewCallback(cbWrite),
			Flush:             syscall.NewCallback(cbFlush),
			GetFileInfo:       syscall.NewCallback(cbGetFileInfo),
			SetBasicInfo:      syscall.NewCallback(cbSetBasicInfo),
			SetFileSize:       syscall.NewCallback(cbSetFileSize),
			CanDelete:         syscall.NewCallback(cbCanDelete),
			Rename:            syscall.NewCallback(cbRename),
			GetSecurity:       syscall.NewCallback(cbGetSecurity),
			SetSecurity:       syscall.NewCallback(cbSetSecurity),
			ReadDirectory:     syscall.NewCallback(cbReadDirectory),
			Control:           syscall.NewCallback(cbControl),
			DispatcherStopped: syscall.NewCallback(cbDispatcherStopped),
		}
	})
	return &callbacksTbl
}

func buildDefaultSD() ([]byte, error) {
	// Self-relative security descriptor granting Full Access to SYSTEM, Administrators, and Everyone.
	sd, err := windows.SecurityDescriptorFromString("O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD)")
	if err != nil {
		return nil, fmt.Errorf("winfsp: build default security descriptor: %w", err)
	}
	sdLen := sd.Length()
	raw := unsafe.Slice((*byte)(unsafe.Pointer(sd)), sdLen)
	out := make([]byte, sdLen)
	copy(out, raw)
	return out, nil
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
	flags := VolFlagCasePreservedNames |
		VolFlagUnicodeOnDisk |
		VolFlagPostCleanupWhenModifiedOnly |
		VolFlagPostDispositionWhenNecessaryOnly |
		VolFlagAllowOpenInKernelMode |
		VolFlagDeviceControl
	if readOnly {
		flags |= VolFlagReadOnlyVolume
	}

	// FileInfoTimeout = 0xFFFFFFFF (INFINITE) enables WinFsp's full Windows Cache Manager
	// (FO_CACHE_SUPPORTED + FspFastIoRead/Write) because our Btrfs engine exclusively owns
	// the backing image/device (just like NTFS and WinFsp memfs).
	// In -sync mode, use 1000ms so writes bypass Windows Cache Manager lazy writer and commit synchronously.
	// Keep VolumeInfoTimeout at 1000ms via V1 flags so free-space queries stay fresh.
	fileInfoTimeout := uint32(0xFFFFFFFF)
	if !readOnly && opts.SyncMode {
		fileInfoTimeout = 1000
	}
	params := &VolumeParams{
		Version:                  uint16(unsafe.Sizeof(VolumeParams{})),
		SectorSize:               uint16(sb.SectorSize),
		SectorsPerAllocationUnit: 1,
		MaxComponentLength:       255,
		VolumeCreationTime:       TimeToFileTime(time.Now().UTC()),
		VolumeSerialNumber:       binary.LittleEndian.Uint32(sb.FSID[:4]),
		FileInfoTimeout:          fileInfoTimeout,
		Flags:                    flags,
		FlagsV1:                  VolV1VolumeInfoTimeoutValid,
		VolumeInfoTimeout:        1000,
	}
	CopyUTF16Fixed(params.FileSystemName[:], "Btrfs")

	iface := initCallbacks()

	devNamePtr, err := windows.UTF16PtrFromString(DiskDeviceName)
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
		return nil, fmt.Errorf("winfsp: FspFileSystemCreate failed with NTSTATUS 0x%08x", uint32(r1))
	}

	h := &Host{
		api:        api,
		fs:         fs,
		dev:        dev,
		opts:       MountOptions{MountPoint: opts.MountPoint, VolumeName: volLabel, ReadOnly: readOnly, SyncMode: opts.SyncMode, DebugLog: opts.DebugLog},
		sectorSize: uint64(sb.SectorSize),
		volLabel:   volLabel,
		defaultSD:  sdBytes,
		fsPtr:      fsPtr,
		iface:      iface,
		params:     params,
		handles:    make(map[uintptr]*openHandle),
		nodesByIno: make(map[nodeKey]*openHandle),
		stoppedCh:  make(chan struct{}),
	}
	activeHosts.Store(fsPtr, h)

	// Use fine-grained locking so WinFsp dispatches concurrent reads in parallel across threads.
	if api.fsSetGuardStrategyF != nil {
		_, _, _ = api.fsSetGuardStrategyF.Call(fsPtr, uintptr(OpGuardStrategyFine))
	}
	if opts.DebugLog && api.fsSetDebugLogF != nil {
		_, _, _ = api.fsSetDebugLogF.Call(fsPtr, uintptr(0xFFFFFFFF))
	}

	var mpPtr uintptr
	mp := opts.MountPoint
	if len(mp) == 3 && mp[1] == ':' && (mp[2] == '\\' || mp[2] == '/') {
		mp = mp[:2]
	}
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

	r1, _, _ = api.fsStartDispatcher.Call(fsPtr, 0)
	if uint32(r1) != StatusSuccess {
		_, _, _ = api.fsRemoveMountPoint.Call(fsPtr)
		h.cleanupOnCreateFail()
		return nil, fmt.Errorf("winfsp: FspFileSystemStartDispatcher failed with NTSTATUS 0x%08x", uint32(r1))
	}

	return h, nil
}

func (h *Host) cleanupOnCreateFail() {
	activeHosts.Delete(h.fsPtr)
	_, _, _ = h.api.fsDelete.Call(h.fsPtr)
	h.fsPtr = 0
}

// MountPoint returns the effective mount point assigned by WinFsp.
func (h *Host) MountPoint() string {
	if h.fsPtr != 0 && h.api != nil && h.api.fsMountPointF != nil {
		r1, _, _ := h.api.fsMountPointF.Call(h.fsPtr)
		if s := readWideString(r1); s != "" {
			return s
		}
	}
	return h.opts.MountPoint
}

// Wait blocks until the WinFsp dispatcher stops (either via Stop() or external unmount).
func (h *Host) Wait() {
	<-h.stoppedCh
}

// flushVolumeCache sends IRP_MJ_FLUSH_BUFFERS to the mounted volume/root directory while the
// WinFsp dispatcher is still active, forcing Windows Cache Manager to flush every dirty page
// through cbWrite and cbFlush before unmount tears down the dispatcher.
func (h *Host) flushVolumeCache() {
	if h.opts.ReadOnly {
		return
	}
	mp := h.MountPoint()
	if mp == "" {
		return
	}
	var candidates []struct {
		target string
		flags  uint32
	}
	if len(mp) >= 2 && mp[1] == ':' {
		candidates = append(candidates,
			struct {
				target string
				flags  uint32
			}{`\\.\` + mp[:2], windows.FILE_ATTRIBUTE_NORMAL},
			struct {
				target string
				flags  uint32
			}{mp[:2] + `\`, windows.FILE_FLAG_BACKUP_SEMANTICS},
		)
	} else {
		root := strings.TrimRight(mp, `\`) + `\`
		candidates = append(candidates, struct {
			target string
			flags  uint32
		}{root, windows.FILE_FLAG_BACKUP_SEMANTICS})
	}

	share := uint32(windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE)
	for _, c := range candidates {
		p16, err := windows.UTF16PtrFromString(c.target)
		if err != nil {
			continue
		}
		vh, err := windows.CreateFile(p16, windows.GENERIC_READ|windows.GENERIC_WRITE, share, nil, windows.OPEN_EXISTING, c.flags, 0)
		if err != nil {
			continue
		}
		err = windows.FlushFileBuffers(vh)
		_ = windows.CloseHandle(vh)
		if err == nil {
			return
		}
	}
}

// Stop cleanly flushes OS Cache Manager pages, stops the WinFsp dispatcher, unmounts, and commits Btrfs.
func (h *Host) Stop() {
	h.stopOnce.Do(func() {
		if h.fsPtr != 0 {
			h.flushVolumeCache()
			_, _, _ = h.api.fsStopDispatcher.Call(h.fsPtr)
			_, _, _ = h.api.fsRemoveMountPoint.Call(h.fsPtr)
			_, _, _ = h.api.fsDelete.Call(h.fsPtr)
			activeHosts.Delete(h.fsPtr)
			h.fsPtr = 0
		}
		if !h.opts.ReadOnly && h.fs != nil {
			_ = h.fs.Sync()
		}
		select {
		case <-h.stoppedCh:
		default:
			close(h.stoppedCh)
		}
	})
}

func lookupHost(fsPtr uintptr) *Host {
	v, ok := activeHosts.Load(fsPtr)
	if !ok {
		return nil
	}
	return v.(*Host)
}

func (h *Host) allocHandle(p string, fi btrfs.FileInfo) uintptr {
	name := fi.Name
	if name == "" {
		if p == "/" {
			name = "/"
		} else {
			name = path.Base(p)
		}
	}
	k := nodeKey{subvolID: fi.SubvolID, ino: fi.Ino}

	h.mu.Lock()
	if existing, ok := h.nodesByIno[k]; ok && !existing.deleted {
		existing.refCount++
		id := existing.id
		h.mu.Unlock()
		existing.setPath(p)
		return id
	}
	id := uintptr(atomic.AddUint64(&h.nextHandle, 1))
	oh := &openHandle{
		id:       id,
		refCount: 1,
		path:     p,
		name:     name,
		subvolID: fi.SubvolID,
		ino:      fi.Ino,
		isDir:    fi.IsDir(),
	}
	h.handles[id] = oh
	h.nodesByIno[k] = oh
	h.mu.Unlock()
	return id
}

func (h *Host) getHandle(id uintptr) (*openHandle, bool) {
	h.mu.RLock()
	oh, ok := h.handles[id]
	h.mu.RUnlock()
	return oh, ok
}

func (h *Host) markHandleDeleted(oh *openHandle) {
	k := nodeKey{subvolID: oh.subvolID, ino: oh.ino}
	h.mu.Lock()
	oh.deleted = true
	if cur, ok := h.nodesByIno[k]; ok && cur == oh {
		delete(h.nodesByIno, k)
	}
	h.mu.Unlock()
}

func (h *Host) freeHandle(id uintptr) {
	h.mu.Lock()
	oh, ok := h.handles[id]
	if ok {
		oh.refCount--
		if oh.refCount <= 0 {
			delete(h.handles, id)
			k := nodeKey{subvolID: oh.subvolID, ino: oh.ino}
			if cur, exists := h.nodesByIno[k]; exists && cur == oh {
				delete(h.nodesByIno, k)
			}
		}
	}
	h.mu.Unlock()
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

// resolveCaseInsensitive resolves a Windows path using btrfs.FS's O(1) cached lowercase directory lookup.
func (h *Host) resolveCaseInsensitive(rawPath string) (string, btrfs.FileInfo, error) {
	p := WinPathToBtrfs(rawPath)
	canonical, fi, parentMissing, err := h.fs.ResolveCaseInsensitive(p)
	if err != nil {
		if parentMissing && errors.Is(err, btrfs.ErrNotFound) {
			return p, btrfs.FileInfo{}, errPathNotFound
		}
		return p, btrfs.FileInfo{}, err
	}
	return canonical, fi, nil
}

// resolveParentCaseInsensitive resolves the parent directory of rawPath (case-insensitively) and preserves the final component name.
func (h *Host) resolveParentCaseInsensitive(rawPath string) (string, error) {
	p := WinPathToBtrfs(rawPath)
	if p == "/" {
		return "/", nil
	}
	dir := path.Dir(p)
	base := path.Base(p)
	resolvedDir, _, err := h.resolveCaseInsensitive(dir)
	if err != nil {
		if errors.Is(err, btrfs.ErrNotFound) {
			return "", errPathNotFound
		}
		return "", err
	}
	return path.Join(resolvedDir, base), nil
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

func (h *Host) copySD(sdBufPtr, sdSizePtr uintptr) uint32 {
	if sdSizePtr == 0 {
		return StatusSuccess
	}
	pSize := cPtr[uintptr](sdSizePtr)
	need := uintptr(len(h.defaultSD))
	if sdBufPtr == 0 {
		*pSize = need
		return StatusSuccess
	}
	if *pSize < need {
		*pSize = need
		return StatusBufferOverflow
	}
	dst := unsafe.Slice(cPtr[byte](sdBufPtr), len(h.defaultSD))
	copy(dst, h.defaultSD)
	*pSize = need
	return StatusSuccess
}

func fillOpenFileInfo(fileInfoPtr uintptr, resolvedBtrfsPath string, fi btrfs.FileInfo, sectorSize uint64) {
	if fileInfoPtr == 0 {
		return
	}
	ofi := cPtr[OpenFileInfo](fileInfoPtr)
	FillFileInfo(&ofi.FileInfo, fi, sectorSize)
	if ofi.NormalizedName != 0 && ofi.NormalizedNameSize > 0 {
		winPath := BtrfsPathToWin(resolvedBtrfsPath)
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
	vi := cPtr[VolumeInfo](volInfoPtr)
	*vi = VolumeInfo{
		TotalSize: st.TotalBytes,
		FreeSize:  st.FreeBytes,
	}
	vi.VolumeLabelLength = CopyUTF16Fixed(vi.VolumeLabel[:], h.volLabel)
	return uintptr(StatusSuccess)
}

func cbGetSecurityByName(fsPtr, fileNamePtr, pFileAttrsPtr, secDescPtr, pSecDescSizePtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	_, fi, err := h.resolveCaseInsensitive(readWideString(fileNamePtr))
	if err != nil {
		return uintptr(mapWinFspErr(err))
	}
	if pFileAttrsPtr != 0 {
		var fspFI FileInfo
		FillFileInfo(&fspFI, fi, h.sectorSize)
		*cPtr[uint32](pFileAttrsPtr) = fspFI.FileAttributes
	}
	return uintptr(h.copySD(secDescPtr, pSecDescSizePtr))
}

func cbOpen(fsPtr, fileNamePtr, createOptions, grantedAccess, pFileContextPtr, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	resolved, fi, err := h.resolveCaseInsensitive(readWideString(fileNamePtr))
	if err != nil {
		return uintptr(mapWinFspErr(err))
	}
	opts := uint32(createOptions)
	if opts&FileDirectoryFile != 0 && !fi.IsDir() {
		return uintptr(StatusNotADirectory)
	}
	if opts&FileNonDirectoryFile != 0 && fi.IsDir() {
		return uintptr(StatusFileIsADirectory)
	}
	handle := h.allocHandle(resolved, fi)
	*cPtr[uintptr](pFileContextPtr) = handle
	fillOpenFileInfo(fileInfoPtr, resolved, fi, h.sectorSize)
	return uintptr(StatusSuccess)
}

func cbCreate(fsPtr, fileNamePtr, createOptions, grantedAccess, fileAttrs, secDesc, allocSize, pFileContextPtr, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
	}
	targetPath, err := h.resolveParentCaseInsensitive(readWideString(fileNamePtr))
	if err != nil {
		return uintptr(mapWinFspErr(err))
	}

	opts := uint32(createOptions)
	attrs := uint32(fileAttrs)
	isDir := (opts & FileDirectoryFile) != 0

	var fi btrfs.FileInfo
	if isDir {
		fi, err = h.fs.MkdirReturnInfo(targetPath, 0o755)
	} else {
		var mode uint32 = 0o644
		if attrs&FileAttributeReadOnly != 0 {
			mode = 0o444
		}
		fi, err = h.fs.CreateFileReturnInfo(targetPath, mode)
	}
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}

	handle := h.allocHandle(targetPath, fi)
	*cPtr[uintptr](pFileContextPtr) = handle
	fillOpenFileInfo(fileInfoPtr, targetPath, fi, h.sectorSize)
	return uintptr(StatusSuccess)
}

func cbOverwrite(fsPtr, fileCtx, fileAttrs, replaceAttrs, allocSize, fileInfoPtr uintptr) uintptr {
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
	if oh.isDir {
		return uintptr(StatusFileIsADirectory)
	}
	if err := h.fs.TruncateByIno(oh.subvolID, oh.ino, 0); err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	_, name := oh.getPathName()
	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
	return uintptr(StatusSuccess)
}

func cbCleanup(fsPtr, fileCtx, fileNamePtr, flags uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return 0
	}
	f := uint32(flags)
	if f&FspCleanupDelete != 0 && !h.opts.ReadOnly {
		if oh, ok := h.getHandle(fileCtx); ok {
			p, _ := oh.getPathName()
			if err := h.fs.Remove(p); err == nil {
				h.markHandleDeleted(oh)
			}
		}
	}
	return 0
}

func cbClose(fsPtr, fileCtx uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h != nil {
		h.freeHandle(fileCtx)
	}
	return 0
}

func cbRead(fsPtr, fileCtx, bufPtr, offset, length, pBytesTransferredPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	if oh.isDir {
		return uintptr(StatusFileIsADirectory)
	}
	pTrans := cPtr[uint32](pBytesTransferredPtr)
	*pTrans = 0

	reqLen := uint32(length)
	if reqLen == 0 {
		return uintptr(StatusSuccess)
	}
	dst := unsafe.Slice(cPtr[byte](bufPtr), reqLen)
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
	pTrans := cPtr[uint32](pBytesTransferredPtr)
	*pTrans = 0

	_, name := oh.getPathName()
	writeOff := uint64(offset)
	reqLen := uint64(uint32(length))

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
				FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
				return uintptr(StatusSuccess)
			}
			if writeOff+reqLen > fi.Size {
				reqLen = fi.Size - writeOff
			}
		}
		if reqLen == 0 {
			FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
			return uintptr(StatusSuccess)
		}
	} else if reqLen == 0 {
		fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
		return uintptr(StatusSuccess)
	}

	src := unsafe.Slice(cPtr[byte](bufPtr), reqLen)
	n, fi, err := h.fs.WriteAtByInoReturnInfo(oh.subvolID, oh.ino, name, src, int64(writeOff))
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	*pTrans = uint32(n)
	FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
	return uintptr(StatusSuccess)
}

func cbFlush(fsPtr, fileCtx, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if !h.opts.ReadOnly {
		if err := h.fs.Sync(); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
	}
	if fileCtx != 0 && fileInfoPtr != 0 {
		if oh, ok := h.getHandle(fileCtx); ok {
			_, name := oh.getPathName()
			if fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name); err == nil {
				FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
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
	oh, ok := h.getHandle(fileCtx)
	if !ok {
		return uintptr(StatusInvalidParameter)
	}
	_, name := oh.getPathName()
	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
	return uintptr(StatusSuccess)
}

func cbSetBasicInfo(fsPtr, fileCtx, fileAttrs, creationTime, lastAccessTime, lastWriteTime, changeTime, fileInfoPtr uintptr) uintptr {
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
	_, name := oh.getPathName()

	atime := FileTimeToTime(uint64(lastAccessTime))
	mtime := FileTimeToTime(uint64(lastWriteTime))
	ctime := FileTimeToTime(uint64(changeTime))
	if !atime.IsZero() || !mtime.IsZero() || !ctime.IsZero() {
		if err := h.fs.SetTimesByIno(oh.subvolID, oh.ino, atime, mtime, ctime); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
	}

	attrs := uint32(fileAttrs)
	if attrs != InvalidFileAttributes && attrs != 0 && !oh.isDir {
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

	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
	return uintptr(StatusSuccess)
}

func cbSetFileSize(fsPtr, fileCtx, newSize, setAllocSize, fileInfoPtr uintptr) uintptr {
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
	if oh.isDir {
		return uintptr(StatusFileIsADirectory)
	}
	_, name := oh.getPathName()

	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}

	target := uint64(newSize)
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
	FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
	return uintptr(StatusSuccess)
}

func cbCanDelete(fsPtr, fileCtx, fileNamePtr uintptr) uintptr {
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
	p, name := oh.getPathName()
	if p == "/" {
		return uintptr(StatusAccessDenied)
	}
	fi, err := h.fs.StatByIno(oh.subvolID, oh.ino, name)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	if fi.IsDir() {
		entries, err := h.fs.ReadDirByIno(oh.subvolID, oh.ino)
		if err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
		if len(entries) > 0 {
			return uintptr(StatusDirectoryNotEmpty)
		}
	}
	return uintptr(StatusSuccess)
}

func cbRename(fsPtr, fileCtx, fileNamePtr, newFileNamePtr, replaceIfExists uintptr) uintptr {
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
	oldPath, _ := oh.getPathName()
	newRaw := readWideString(newFileNamePtr)
	newPath, err := h.resolveParentCaseInsensitive(newRaw)
	if err != nil {
		return uintptr(mapWinFspErr(err))
	}

	if existingPath, _, err := h.resolveCaseInsensitive(newRaw); err == nil {
		if existingPath != oldPath {
			if byte(replaceIfExists) == 0 {
				return uintptr(StatusObjectNameCollision)
			}
			newPath = existingPath
		}
	}

	if err := h.fs.Rename(oldPath, newPath); err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	h.updateHandlesOnRename(oldPath, newPath)
	return uintptr(StatusSuccess)
}

func cbGetSecurity(fsPtr, fileCtx, secDescPtr, pSecDescSizePtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	return uintptr(h.copySD(secDescPtr, pSecDescSizePtr))
}

func cbSetSecurity(fsPtr, fileCtx, secInfo, modDesc uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if h.opts.ReadOnly {
		return uintptr(StatusMediaWriteProtected)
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
		FillFileInfo(&hdr.FileInfo, r.fi, h.sectorSize)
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

	switch code {
	case IoctlBtrfsCloneRange:
		if h.opts.ReadOnly {
			return uintptr(StatusMediaWriteProtected)
		}
		if oh.isDir {
			return uintptr(StatusFileIsADirectory)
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
		_, srcFI, err := h.resolveCaseInsensitive(srcWinPath)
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

		// Resolve source file either via optional appended CallerPID (at bytes [32:36]) + DuplicateHandle,
		// or via local handle / WinFsp FileContext lookup.
		var srcSubvol, srcIno uint64
		resolved := false
		if inLen >= 36 {
			callerPID := binary.LittleEndian.Uint32(inBytes[32:36])
			if callerPID != 0 {
				if relPath, err := resolveRemoteFileHandlePath(callerPID, windows.Handle(fileHandle), h.MountPoint()); err == nil {
					if _, srcFI, serr := h.resolveCaseInsensitive(relPath); serr == nil && !srcFI.IsDir() {
						srcSubvol, srcIno, resolved = srcFI.SubvolID, srcFI.Ino, true
					}
				}
			}
		}
		if !resolved {
			if srcOH, ok := h.getHandle(uintptr(fileHandle)); ok && !srcOH.isDir {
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

	default:
		return uintptr(StatusInvalidDeviceRequest)
	}
}

func resolveRemoteFileHandlePath(callerPID uint32, remoteHandle windows.Handle, mountPoint string) (string, error) {
	procH, err := windows.OpenProcess(windows.PROCESS_DUP_HANDLE, false, callerPID)
	if err != nil {
		return "", err
	}
	defer windows.CloseHandle(procH)

	var localH windows.Handle
	curProc := windows.CurrentProcess()
	if err := windows.DuplicateHandle(procH, remoteHandle, curProc, &localH, 0, false, windows.DUPLICATE_SAME_ACCESS); err != nil {
		return "", err
	}
	defer windows.CloseHandle(localH)

	// VOLUME_NAME_NONE (0x4) returns the volume-relative path directly (e.g. "\win_zstd.bin"),
	// avoiding drive-letter or WinFsp device-name prefix ambiguity.
	const volumeNameNone uint32 = 0x4
	var buf [1024]uint16
	n, err := windows.GetFinalPathNameByHandle(localH, &buf[0], uint32(len(buf)), volumeNameNone)
	if err != nil || n == 0 || int(n) >= len(buf) {
		return "", fmt.Errorf("GetFinalPathNameByHandle failed: %v", err)
	}
	rel := windows.UTF16ToString(buf[:n])
	if rel == "" {
		return `\`, nil
	}
	return rel, nil
}

func cbDispatcherStopped(fsPtr, normally uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h != nil {
		select {
		case <-h.stoppedCh:
		default:
			close(h.stoppedCh)
		}
	}
	return 0
}
