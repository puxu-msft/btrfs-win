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

func loadWinFsp() (*winfspDLL, error) {
	dllOnce.Do(func() {
		d, loadedPath, err := loadWinFspDLL()
		if err != nil {
			dllErr = fmt.Errorf("winfsp: failed to load winfsp-x64.dll (is WinFsp installed?): %w", err)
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

// loadWinFspDLL searches in official WinFsp order:
// 1. LoadLibraryW("winfsp-x64.dll") via standard DLL search path;
// 2. HKLM\SOFTWARE\WOW6432Node\WinFsp\InstallDir + \bin\winfsp-x64.dll;
// 3. Fallback standard installation paths.
func loadWinFspDLL() (*windows.DLL, string, error) {
	if d, err := windows.LoadDLL("winfsp-x64.dll"); err == nil {
		return d, "winfsp-x64.dll", nil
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
				candidates = append(candidates, filepath.Join(installDir, "bin", "winfsp-x64.dll"))
			}
		}
	}
	candidates = append(candidates,
		`C:\Program Files (x86)\WinFsp\bin\winfsp-x64.dll`,
		`C:\Program Files\WinFsp\bin\winfsp-x64.dll`,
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

type openHandle struct {
	path  string
	isDir bool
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
	readOnly := opts.ReadOnly || dev.ReadOnly()
	volLabel := opts.VolumeName
	if volLabel == "" {
		volLabel = sb.LabelString()
	}
	if volLabel == "" {
		volLabel = "Btrfs"
	}

	flags := VolFlagCasePreservedNames |
		VolFlagUnicodeOnDisk |
		VolFlagPostCleanupWhenModifiedOnly |
		VolFlagFlushAndPurgeOnCleanup |
		VolFlagUmFileContextIsUserContext2
	if readOnly {
		flags |= VolFlagReadOnlyVolume
	}

	params := &VolumeParams{
		Version:                  0,
		SectorSize:               uint16(sb.SectorSize),
		SectorsPerAllocationUnit: 1,
		MaxComponentLength:       255,
		VolumeCreationTime:       TimeToFileTime(time.Now().UTC()),
		VolumeSerialNumber:       binary.LittleEndian.Uint32(sb.FSID[:4]),
		FileInfoTimeout:          1000,
		Flags:                    flags,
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
		opts:       MountOptions{MountPoint: opts.MountPoint, VolumeName: volLabel, ReadOnly: readOnly, DebugLog: opts.DebugLog},
		sectorSize: uint64(sb.SectorSize),
		volLabel:   volLabel,
		defaultSD:  sdBytes,
		fsPtr:      fsPtr,
		iface:      iface,
		params:     params,
		handles:    make(map[uintptr]*openHandle),
		stoppedCh:  make(chan struct{}),
	}
	activeHosts.Store(fsPtr, h)

	// Use coarse guard strategy so WinFsp serializes all FSD callbacks cleanly.
	if api.fsSetGuardStrategyF != nil {
		_, _, _ = api.fsSetGuardStrategyF.Call(fsPtr, uintptr(OpGuardStrategyCoarse))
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

// Stop cleanly unmounts the filesystem and stops the WinFsp dispatcher.
func (h *Host) Stop() {
	h.stopOnce.Do(func() {
		if h.fsPtr != 0 {
			_, _, _ = h.api.fsStopDispatcher.Call(h.fsPtr)
			_, _, _ = h.api.fsRemoveMountPoint.Call(h.fsPtr)
			_, _, _ = h.api.fsDelete.Call(h.fsPtr)
			activeHosts.Delete(h.fsPtr)
			h.fsPtr = 0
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

func (h *Host) allocHandle(p string, isDir bool) uintptr {
	id := uintptr(atomic.AddUint64(&h.nextHandle, 1))
	h.mu.Lock()
	h.handles[id] = &openHandle{path: p, isDir: isDir}
	h.mu.Unlock()
	return id
}

func (h *Host) getHandle(id uintptr) (*openHandle, bool) {
	h.mu.RLock()
	oh, ok := h.handles[id]
	h.mu.RUnlock()
	return oh, ok
}

func (h *Host) freeHandle(id uintptr) {
	h.mu.Lock()
	delete(h.handles, id)
	h.mu.Unlock()
}

func (h *Host) updateHandlesOnRename(oldPath, newPath string) {
	prefix := oldPath + "/"
	h.mu.Lock()
	for _, oh := range h.handles {
		if oh.path == oldPath {
			oh.path = newPath
		} else if strings.HasPrefix(oh.path, prefix) {
			oh.path = newPath + strings.TrimPrefix(oh.path, oldPath)
		}
	}
	h.mu.Unlock()
}

var errPathNotFound = errors.New("winfsp: parent path not found")

func mapWinFspErr(err error) uint32 {
	if errors.Is(err, errPathNotFound) {
		return StatusObjectPathNotFound
	}
	return MapErrorToNTSTATUS(err)
}

// resolveCaseInsensitive resolves a Btrfs path with exact lookup first, falling back to case-insensitive match.
// Distinguishes missing intermediate parent directories (errPathNotFound -> STATUS_OBJECT_PATH_NOT_FOUND)
// from a missing final component (btrfs.ErrNotFound -> STATUS_OBJECT_NAME_NOT_FOUND).
func (h *Host) resolveCaseInsensitive(rawPath string) (string, btrfs.FileInfo, error) {
	p := WinPathToBtrfs(rawPath)
	fi, err := h.fs.Stat(p)
	if err == nil {
		return p, fi, nil
	}
	if !errors.Is(err, btrfs.ErrNotFound) || p == "/" {
		return p, btrfs.FileInfo{}, err
	}

	parts := strings.Split(strings.TrimPrefix(p, "/"), "/")
	cur := "/"
	for i, part := range parts {
		candidate := path.Join(cur, part)
		if _, err := h.fs.Stat(candidate); err == nil {
			cur = candidate
			continue
		}
		entries, derr := h.fs.ReadDir(cur)
		if derr != nil {
			if i < len(parts)-1 {
				return p, btrfs.FileInfo{}, errPathNotFound
			}
			return p, btrfs.FileInfo{}, err
		}
		matched := ""
		for _, e := range entries {
			if strings.EqualFold(e.Name, part) {
				matched = e.Name
				break
			}
		}
		if matched == "" {
			if i < len(parts)-1 {
				return p, btrfs.FileInfo{}, errPathNotFound
			}
			return p, btrfs.FileInfo{}, btrfs.ErrNotFound
		}
		cur = path.Join(cur, matched)
	}
	fi, err = h.fs.Stat(cur)
	return cur, fi, err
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
	handle := h.allocHandle(resolved, fi.IsDir())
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

	if isDir {
		err = h.fs.Mkdir(targetPath, 0o755)
	} else {
		var mode uint32 = 0o644
		if attrs&FileAttributeReadOnly != 0 {
			mode = 0o444
		}
		err = h.fs.CreateFile(targetPath, mode)
	}
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}

	fi, err := h.fs.Stat(targetPath)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	handle := h.allocHandle(targetPath, fi.IsDir())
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
	if err := h.fs.Truncate(oh.path, 0); err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	fi, err := h.fs.Stat(oh.path)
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
			_ = h.fs.Remove(oh.path)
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
	n, err := h.fs.ReadAt(oh.path, dst, int64(offset))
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

	fi, err := h.fs.Stat(oh.path)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}

	writeOff := uint64(offset)
	reqLen := uint64(uint32(length))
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

	src := unsafe.Slice(cPtr[byte](bufPtr), reqLen)
	n, err := h.fs.WriteAt(oh.path, src, int64(writeOff))
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	*pTrans = uint32(n)

	fi, err = h.fs.Stat(oh.path)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	FillFileInfo(cPtr[FileInfo](fileInfoPtr), fi, h.sectorSize)
	return uintptr(StatusSuccess)
}

func cbFlush(fsPtr, fileCtx, fileInfoPtr uintptr) uintptr {
	h := lookupHost(fsPtr)
	if h == nil {
		return uintptr(StatusInvalidParameter)
	}
	if !h.opts.ReadOnly {
		if err := h.dev.Sync(); err != nil {
			return uintptr(StatusInternalError)
		}
	}
	if fileCtx != 0 && fileInfoPtr != 0 {
		if oh, ok := h.getHandle(fileCtx); ok {
			if fi, err := h.fs.Stat(oh.path); err == nil {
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
	fi, err := h.fs.Stat(oh.path)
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

	atime := FileTimeToTime(uint64(lastAccessTime))
	mtime := FileTimeToTime(uint64(lastWriteTime))
	ctime := FileTimeToTime(uint64(changeTime))
	if !atime.IsZero() || !mtime.IsZero() || !ctime.IsZero() {
		if err := h.fs.SetTimes(oh.path, atime, mtime, ctime); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
	}

	attrs := uint32(fileAttrs)
	if attrs != InvalidFileAttributes && attrs != 0 && !oh.isDir {
		if fi, err := h.fs.Stat(oh.path); err == nil {
			perm := fi.Mode & 0o7777
			if attrs&FileAttributeReadOnly != 0 {
				perm &^= 0o222
			} else {
				perm |= 0o200
			}
			if perm != (fi.Mode & 0o7777) {
				if err := h.fs.Chmod(oh.path, perm); err != nil {
					return uintptr(MapErrorToNTSTATUS(err))
				}
			}
		}
	}

	fi, err := h.fs.Stat(oh.path)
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

	fi, err := h.fs.Stat(oh.path)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}

	target := uint64(newSize)
	if byte(setAllocSize) != 0 {
		// Setting allocation size below current EOF truncates the file; above EOF is a no-op.
		if target < fi.Size {
			if err := h.fs.Truncate(oh.path, target); err != nil {
				return uintptr(MapErrorToNTSTATUS(err))
			}
		}
	} else {
		if err := h.fs.Truncate(oh.path, target); err != nil {
			return uintptr(MapErrorToNTSTATUS(err))
		}
	}

	fi, err = h.fs.Stat(oh.path)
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
	if oh.path == "/" {
		return uintptr(StatusAccessDenied)
	}
	fi, err := h.fs.Stat(oh.path)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	if fi.IsDir() {
		entries, err := h.fs.ReadDir(oh.path)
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
	oldPath := oh.path
	newRaw := readWideString(newFileNamePtr)
	newPath, err := h.resolveParentCaseInsensitive(newRaw)
	if err != nil {
		return uintptr(mapWinFspErr(err))
	}

	// Check destination existence respecting ReplaceIfExists.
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
	entries, err := h.fs.ReadDir(oh.path)
	if err != nil {
		return uintptr(MapErrorToNTSTATUS(err))
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name < entries[j].Name })

	type dirItemRow struct {
		name string
		fi   btrfs.FileInfo
	}
	rows := make([]dirItemRow, 0, len(entries)+2)
	if oh.path != "/" {
		if dotFI, err := h.fs.Stat(oh.path); err == nil {
			rows = append(rows, dirItemRow{name: ".", fi: dotFI})
		}
		if dotdotFI, err := h.fs.Stat(path.Dir(oh.path)); err == nil {
			rows = append(rows, dirItemRow{name: "..", fi: dotdotFI})
		}
	}
	for _, e := range entries {
		childPath := path.Join(oh.path, e.Name)
		if fi, err := h.fs.Stat(childPath); err == nil {
			rows = append(rows, dirItemRow{name: e.Name, fi: fi})
		}
	}

	// Skip entries up to and including Marker (tolerating a deleted marker via lexicographic order).
	dirOrder := func(name string) (int, string) {
		switch name {
		case ".":
			return 0, ""
		case "..":
			return 1, ""
		default:
			return 2, name
		}
	}
	startIdx := 0
	if marker != "" {
		mRank, mName := dirOrder(marker)
		startIdx = len(rows)
		for i, r := range rows {
			rRank, rName := dirOrder(r.name)
			if rRank > mRank || (rRank == mRank && rName > mName) {
				startIdx = i
				break
			}
		}
	}

	// Buffer reused for marshaling each FSP_FSCTL_DIR_INFO.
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
			// Buffer full; FSD will call ReadDirectory again with Marker set to last returned name.
			return uintptr(StatusSuccess)
		}
	}

	// Signal end of directory listing with NULL DirInfo.
	_, _, _ = h.api.fsAddDirInfo.Call(0, bufPtr, uintptr(uint32(length)), pBytesTransferredPtr)
	return uintptr(StatusSuccess)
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
