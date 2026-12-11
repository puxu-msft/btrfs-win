//go:build windows

package winfsp

import (
	"fmt"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

const (
	fspFsctlTransactCode uint32 = 0x00092150
	fspIoctlTransactCode uint32 = 0xC6572150

	transactReqSizeMax      = 16*1024 - 64
	transactRspSizeMax      = 16 * 1024
	transactRspHeaderSize   = 128 // sizeof(FSP_FSCTL_TRANSACT_RSP) on x64
	transactKindCount       = 22
	transactKindRead        = uint32(5)
	transactKindWrite       = uint32(6)
	transactKindFlushBuffers = uint32(11)
	transactFlushReqMinSize = uint32(32) // 16B header + UserContext(8B) + UserContext2(8B)
	statusPending           = uint32(0x00000103)

	memCommit  = 0x00001000
	memReserve = 0x00002000
	memRelease = 0x00008000
	pageRW     = 0x04
)

// FspFileSystem matches WinFsp 2.x FSP_FILE_SYSTEM (exactly 792 bytes on 64-bit Windows).
type FspFileSystem struct {
	Version                     uint16
	_pad0                       [3]uint16
	UserContext                 uintptr
	VolumeName                  [256]uint16
	VolumeHandle                uintptr
	EnterOperation              uintptr
	LeaveOperation              uintptr
	Operations                  [22]uintptr
	Interface                   uintptr
	DispatcherThread            uintptr
	DispatcherThreadCount       uint32
	DispatcherResult            int32
	MountPoint                  uintptr
	MountHandle                 uintptr
	DebugLog                    uint32
	OpGuardStrategy             uint32
	OpGuardLock                 uintptr
	UmFileContextIsUserContext2 uint8
	UmFileContextIsFullContext  uint8
	BitFlags                    uint16
	_pad1                       uint32
}

type fspMountDesc struct {
	VolumeHandle uintptr
	VolumeName   uintptr
	Security     uintptr
	Reserved     uint64
	MountPoint   uintptr
	MountHandle  uintptr
}

type fspTransactReqHeader struct {
	Version uint16
	Size    uint16
	Kind    uint32
	Hint    uint64
}

// fspTransactFlushReq matches the leading 32 bytes of FSP_FSCTL_TRANSACT_REQ for
// FspFsctlTransactFlushBuffersKind (header + Req.FlushBuffers.{UserContext, UserContext2}).
type fspTransactFlushReq struct {
	Header       fspTransactReqHeader
	UserContext  uint64
	UserContext2 uint64
}

// shouldBypassOpGuard reports whether kind can execute fs.Operations[kind] directly without
// acquiring WinFsp's OpGuardLock via FspFileSystemOpEnter/OpLeave:
//   - Read (5) and Write (6) operate on immutable handle identities with internal btrfs.FS locking.
//   - Handle-based FlushBuffers (11) with (UserContext != 0 || UserContext2 != 0) bypasses
//     OpGuardLock so concurrent exclusive Rename (File.Move) calls never stall behind disk flushes.
//   - Volume-level FlushBuffers (UserContext == 0 && UserContext2 == 0) retains OpEnter/OpLeave.
func shouldBypassOpGuard(kind uint32, reqBytes uint32, userCtx, userCtx2 uint64) bool {
	switch kind {
	case transactKindRead, transactKindWrite:
		return true
	case transactKindFlushBuffers:
		return reqBytes >= transactFlushReqMinSize && (userCtx != 0 || userCtx2 != 0)
	default:
		return false
	}
}

type fspTransactRspHeader struct {
	Version             uint16
	Size                uint16
	Kind                uint32
	Hint                uint64
	IoStatusInformation uint32
	IoStatusStatus      uint32
}

func allocNativeZeroed(size uintptr) (uintptr, error) {
	if size == 0 {
		return 0, nil
	}
	r1, _, e1 := procVirtualAlloc.Call(0, size, memCommit|memReserve, pageRW)
	if r1 == 0 {
		return 0, fmt.Errorf("winfsp: VirtualAlloc(%d) failed: %w", size, e1)
	}
	return r1, nil
}

func freeNative(ptr uintptr) {
	if ptr != 0 {
		_, _, _ = procVirtualFree.Call(ptr, 0, memRelease)
	}
}

func defaultDispatcherThreadCount() int {
	n := runtime.GOMAXPROCS(0)
	if n < 4 {
		n = 4
	}
	if n > 16 {
		n = 16
	}
	return n
}

func evaluateLiveUpgradeABISupport(w *winfspDLL) (bool, string) {
	if sz := unsafe.Sizeof(FspFileSystem{}); sz != 792 {
		return false, fmt.Sprintf("unexpected sizeof(FspFileSystem)=%d (expected 792)", sz)
	}
	// Require verified WinFsp 2.x kernel/DLL ABI (0x00020000 <= ver < 0x00030000).
	if w.serviceVersion < 0x00020000 || w.serviceVersion >= 0x00030000 {
		maj := w.serviceVersion >> 16
		min := w.serviceVersion & 0xFFFF
		return false, fmt.Sprintf("WinFsp service version %d.%d (0x%08x) is outside verified 2.x ABI range", maj, min, w.serviceVersion)
	}
	if w.fsctlStop0 == nil || w.fsctlStop == nil || w.mountRemove == nil || w.opEnter == 0 || w.opLeave == 0 {
		return false, "winfsp DLL missing required FspFsctlStop*/FspMountRemove/FspFileSystemOpEnter/Leave exports"
	}
	requiredOps := []int{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 19, 20, 21}
	for _, opIdx := range requiredOps {
		if w.operations[opIdx] == 0 {
			return false, fmt.Sprintf("winfsp DLL missing FspFileSystemOp* export for kind %d", opIdx)
		}
	}
	return true, ""
}

// PrewarmLiveUpgrade loads winfsp DLL, ABI checks, default SD, callback table, and JSON encoders
// BEFORE waiting on the takeover pipe so none of this runs inside the live handoff freeze window.
func PrewarmLiveUpgrade() {
	_, _ = loadWinFsp()
	_, _ = buildDefaultSD()
	_ = initCallbacks()
	_, _ = UnmarshalHandoffPayload([]byte("{}"))
	_, _ = MarshalStandbyTimings(&StandbyTakeoverTimings{})
}

// LiveUpgradeActive reports whether Option D custom OVERLAPPED dispatcher is active on this host.
func (h *Host) LiveUpgradeActive() bool { return h.useCustomDispatcher }

// LiveUpgradeFallbackReason returns why Option D fell back to standard WinFsp dispatcher (empty when active).
func (h *Host) LiveUpgradeFallbackReason() string { return h.liveUpgradeFallback }

// WasHandedOff reports whether this host detached after handing off kernel handles to a new process.
func (h *Host) WasHandedOff() bool { return h.handedOff.Load() }

// OpenHandleCount returns the current number of active WinFsp open FileNodes.
func (h *Host) OpenHandleCount() int {
	h.mu.RLock()
	n := len(h.handles)
	h.mu.RUnlock()
	return n
}

// WinFspServiceVersion returns the loaded WinFsp kernel/service version (0xMMMMmmmm).
func (h *Host) WinFspServiceVersion() uint32 {
	if h.api == nil {
		return 0
	}
	return h.api.serviceVersion
}

// CurrentVolumeLabel returns the current volume label.
func (h *Host) CurrentVolumeLabel() string {
	h.mu.RLock()
	s := h.volLabel
	h.mu.RUnlock()
	return s
}

// KernelVolumeName reads the kernel NT device name from FSP_FILE_SYSTEM.VolumeName.
func (h *Host) KernelVolumeName() string {
	if h.fsPtr == 0 {
		return ""
	}
	fs := cPtr[FspFileSystem](h.fsPtr)
	return windows.UTF16ToString(fs.VolumeName[:])
}

func (h *Host) startLiveUpgradeDispatcher(threadCount int) error {
	h.useCustomDispatcher = true
	if threadCount <= 0 {
		threadCount = defaultDispatcherThreadCount()
	}
	return h.startCustomOverlappedThreads(threadCount)
}

func (h *Host) startCustomOverlappedThreads(threadCount int) error {
	if threadCount < 2 {
		threadCount = 2
	}
	h.customDraining.Store(false)
	h.customAlive.Store(int32(threadCount))
	var readyWG sync.WaitGroup
	readyWG.Add(threadCount)
	h.customWG.Add(threadCount)
	for i := 0; i < threadCount; i++ {
		go h.customOverlappedDispatcherLoop(&readyWG)
	}
	readyWG.Wait()
	return nil
}

func (h *Host) customOverlappedDispatcherLoop(readyWG *sync.WaitGroup) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	defer func() {
		h.customAlive.Add(-1)
		h.customWG.Done()
	}()

	fsPtr := h.fsPtr
	api := h.api
	if fsPtr == 0 || api == nil {
		readyWG.Done()
		return
	}

	reqBuf, err1 := allocNativeZeroed(transactReqSizeMax)
	rspBuf, err2 := allocNativeZeroed(transactRspSizeMax)
	ovPtr, err3 := allocNativeZeroed(unsafe.Sizeof(windows.Overlapped{}))
	ioEvent, err4 := windows.CreateEvent(nil, 1, 0, nil)
	readyWG.Done()

	if err1 != nil || err2 != nil || err3 != nil || err4 != nil {
		if ioEvent != 0 {
			_ = windows.CloseHandle(ioEvent)
		}
		freeNative(ovPtr)
		freeNative(rspBuf)
		freeNative(reqBuf)
		return
	}
	defer func() {
		_ = windows.CloseHandle(ioEvent)
		freeNative(ovPtr)
		freeNative(rspBuf)
		freeNative(reqBuf)
	}()

	fs := cPtr[FspFileSystem](fsPtr)
	volHandle := windows.Handle(fs.VolumeHandle)
	ioctlCode := api.transactControlCode
	opEnter := fs.EnterOperation
	opLeave := fs.LeaveOperation
	canBypassBuiltInFineGuard := fs.OpGuardStrategy == OpGuardStrategyFine &&
		opEnter == api.opEnter && opLeave == api.opLeave

	reqHdr := cPtr[fspTransactReqHeader](reqBuf)
	rspHdr := cPtr[fspTransactRspHeader](rspBuf)
	rspSlice := unsafe.Slice(cPtr[byte](rspBuf), transactRspSizeMax)
	ov := cPtr[windows.Overlapped](ovPtr)

	hasPendingRsp := false
	unexpectedExit := false

	for {
		if h.customDraining.Load() {
			if hasPendingRsp {
				sendResponseOnly(volHandle, ioctlCode, rspBuf, uint32(rspHdr.Size), ov, ioEvent)
				hasPendingRsp = false
			}
			break
		}

		var inPtr uintptr
		var inLen uint32
		if hasPendingRsp {
			inPtr = rspBuf
			inLen = uint32(rspHdr.Size)
		}
		reqBytes, cancelledByDrain, ok := h.transactOnce(volHandle, ioctlCode, inPtr, inLen, reqBuf, transactReqSizeMax, ov, ioEvent)
		if !ok {
			if !cancelledByDrain && !h.customDraining.Load() {
				unexpectedExit = true
			}
			break
		}

		hasPendingRsp = false
		clear(rspSlice[:transactRspHeaderSize])
		if reqBytes == 0 {
			continue
		}

		kind := reqHdr.Kind
		rspHdr.Size = transactRspHeaderSize
		rspHdr.Kind = kind
		rspHdr.Hint = reqHdr.Hint

		if kind < transactKindCount && fs.Operations[kind] != 0 {
			var userCtx, userCtx2 uint64
			if kind == transactKindFlushBuffers && reqBytes >= transactFlushReqMinSize {
				flushReq := cPtr[fspTransactFlushReq](reqBuf)
				userCtx = flushReq.UserContext
				userCtx2 = flushReq.UserContext2
			}
			if canBypassBuiltInFineGuard && shouldBypassOpGuard(kind, reqBytes, userCtx, userCtx2) {
				opR1, _, _ := syscall.SyscallN(fs.Operations[kind], fsPtr, reqBuf, rspBuf)
				rspHdr.IoStatusStatus = uint32(opR1)
			} else {
				enterR1, _, _ := syscall.SyscallN(opEnter, fsPtr, reqBuf, rspBuf)
				enterSt := uint32(enterR1)
				rspHdr.IoStatusStatus = enterSt
				if int32(enterSt) >= 0 {
					opR1, _, _ := syscall.SyscallN(fs.Operations[kind], fsPtr, reqBuf, rspBuf)
					rspHdr.IoStatusStatus = uint32(opR1)
					_, _, _ = syscall.SyscallN(opLeave, fsPtr, reqBuf, rspBuf)
				}
			}
		} else {
			rspHdr.IoStatusStatus = StatusInvalidDeviceRequest
		}

		alignedSize := (uint32(rspHdr.Size) + 7) &^ 7
		if alignedSize > transactRspSizeMax {
			clear(rspSlice[:transactRspHeaderSize])
			rspHdr.Size = transactRspHeaderSize
			rspHdr.Kind = kind
			rspHdr.Hint = reqHdr.Hint
			rspHdr.IoStatusStatus = StatusInvalidDeviceRequest
			hasPendingRsp = true
		} else if rspHdr.IoStatusStatus == statusPending {
			clear(rspSlice[:transactRspHeaderSize])
			hasPendingRsp = false
		} else {
			if alignedSize > uint32(rspHdr.Size) {
				clear(rspSlice[rspHdr.Size:alignedSize])
			}
			rspHdr.Size = uint16(alignedSize)
			hasPendingRsp = true
		}
	}

	if unexpectedExit && !h.customDraining.Load() && !h.handedOff.Load() {
		h.signalStopped()
	}
}

func (h *Host) transactOnce(
	volHandle windows.Handle,
	ioctlCode uint32,
	rspPtr uintptr,
	rspSize uint32,
	reqPtr uintptr,
	reqCap uint32,
	ov *windows.Overlapped,
	ioEvent windows.Handle,
) (uint32, bool, bool) {
	_ = windows.ResetEvent(ioEvent)
	*ov = windows.Overlapped{HEvent: ioEvent}
	var transferred uint32
	var inBuf *byte
	if rspPtr != 0 && rspSize > 0 {
		inBuf = cPtr[byte](rspPtr)
	}
	var outBuf *byte
	if reqPtr != 0 && reqCap > 0 {
		outBuf = cPtr[byte](reqPtr)
	}
	err := windows.DeviceIoControl(volHandle, ioctlCode, inBuf, rspSize, outBuf, reqCap, &transferred, ov)
	if err == nil {
		return transferred, false, true
	}
	if err == errIOPending {
		r1, _, e1 := procGetOverlappedResult.Call(
			uintptr(volHandle),
			uintptr(unsafe.Pointer(ov)),
			uintptr(unsafe.Pointer(&transferred)),
			1,
		)
		if r1 != 0 {
			return transferred, false, true
		}
		err = e1
	}
	cancelled := h.customDraining.Load() && err == errOperationAborted
	return 0, cancelled, false
}

func sendResponseOnly(volHandle windows.Handle, ioctlCode uint32, rspPtr uintptr, rspSize uint32, ov *windows.Overlapped, ioEvent windows.Handle) {
	_ = windows.ResetEvent(ioEvent)
	*ov = windows.Overlapped{HEvent: ioEvent}
	var transferred uint32
	inBuf := cPtr[byte](rspPtr)
	err := windows.DeviceIoControl(volHandle, ioctlCode, inBuf, rspSize, nil, 0, &transferred, ov)
	if err == errIOPending {
		_, _, _ = procGetOverlappedResult.Call(
			uintptr(volHandle),
			uintptr(unsafe.Pointer(ov)),
			uintptr(unsafe.Pointer(&transferred)),
			1,
		)
	}
}

var drainProbeSeq atomic.Int64

func (h *Host) fireDrainWakeupProbes(count int) {
	if count <= 0 {
		return
	}
	volName := h.KernelVolumeName()
	var basePrefix string
	if volName != "" {
		basePrefix = `\\?\GLOBALROOT` + volName
	} else {
		mp := h.MountPoint()
		if len(mp) >= 2 && mp[1] == ':' {
			basePrefix = `\\?\` + mp[:2]
		} else {
			basePrefix = mp
		}
	}
	if basePrefix == "" {
		return
	}
	for i := 0; i < count; i++ {
		seq := drainProbeSeq.Add(1)
		probePath := fmt.Sprintf(`%s\__btrfs_win_drain_%d`, basePrefix, seq)
		go func(p string) {
			if p16, err := windows.UTF16PtrFromString(p); err == nil {
				_, _, _ = procGetFileAttributesW.Call(uintptr(unsafe.Pointer(p16)))
			}
		}(probePath)
	}
}

func (h *Host) drainAndJoinCustomThreads(forUnmount bool) {
	if !h.useCustomDispatcher {
		return
	}
	h.customDraining.Store(true)
	var volHandle uintptr
	if h.fsPtr != 0 {
		volHandle = cPtr[FspFileSystem](h.fsPtr).VolumeHandle
	}

	if forUnmount && h.api != nil && h.api.fsctlStop0 != nil && volHandle != 0 {
		// Standard WinFsp unmount sequence: STOP0 wakes sleeping threads without cancelling in-flight IRPs.
		_, _, _ = h.api.fsctlStop0.Call(volHandle)
	} else {
		// Live handoff drain WITHOUT STOP0/STOP: wake idle threads blocked inside FspVolumeFastTransact
		// via lightweight non-cached lookup probes so real client IRPs remain safely queued in FspIoq.
		t0 := time.Now()
		for {
			alive := int(h.customAlive.Load())
			if alive <= 0 {
				break
			}
			h.fireDrainWakeupProbes(alive)
			if time.Since(t0) < 50*time.Millisecond {
				time.Sleep(2 * time.Millisecond)
			} else {
				time.Sleep(10 * time.Millisecond)
			}
		}
	}
	h.customWG.Wait()
}

func (h *Host) stopCustomDispatcherForUnmount(fsPtr uintptr) {
	h.drainAndJoinCustomThreads(true)
	fs := cPtr[FspFileSystem](fsPtr)
	if h.api != nil && h.api.fsctlStop != nil && fs.VolumeHandle != 0 {
		_, _, _ = h.api.fsctlStop.Call(fs.VolumeHandle)
	}
}

func (h *Host) cleanupOwnedCustomFsStruct(fsPtr uintptr) {
	fs := cPtr[FspFileSystem](fsPtr)
	if h.api != nil && h.api.mountRemove != nil && fs.MountPoint != 0 {
		desc := fspMountDesc{
			VolumeHandle: fs.VolumeHandle,
			VolumeName:   uintptr(unsafe.Pointer(&fs.VolumeName[0])),
			MountPoint:   fs.MountPoint,
			MountHandle:  fs.MountHandle,
		}
		_, _, _ = h.api.mountRemove.Call(uintptr(unsafe.Pointer(&desc)))
	}
	if fs.VolumeHandle != 0 && fs.VolumeHandle != uintptr(windows.InvalidHandle) {
		_ = windows.CloseHandle(windows.Handle(fs.VolumeHandle))
	}
	activeHosts.Delete(fsPtr)
	freeNative(fsPtr)
	if h.customMountPointBuf != 0 {
		freeNative(h.customMountPointBuf)
		h.customMountPointBuf = 0
	}
}

// ExportOpenHandles captures a point-in-time snapshot of all open WinFsp handles (all 12 fields).
func (h *Host) ExportOpenHandles() ([]OpenHandleState, int64) {
	h.mu.RLock()
	defer h.mu.RUnlock()
	list := make([]OpenHandleState, 0, len(h.handles))
	for _, oh := range h.handles {
		p, nm := oh.getPathName()
		var sName *string
		var sKey *string
		if oh.streamName != "" {
			sn := oh.streamName
			sk := AdsXattrNameForLayout(sn, h.opts.EffectiveAdsLayout())
			sName = &sn
			sKey = &sk
		}
		list = append(list, OpenHandleState{
			ID:                int64(oh.id),
			Path:              p,
			Name:              nm,
			SubvolID:          oh.subvolID,
			Ino:               oh.ino,
			IsDir:             oh.isDir,
			IsSymlink:         oh.isSymlink,
			IsEmptySubvolStub: oh.isEmptySubvolStub,
			StreamName:        sName,
			StreamXattrKey:    sKey,
			IsOrphaned:        oh.orphanIno,
			RefCount:          int(oh.refCount),
			GrantedAccess:     oh.grantedAccess,
		})
	}
	return list, int64(atomic.LoadUint64(&h.nextHandle))
}

// ImportOpenHandles restores serialized OpenHandleState entries into h's handle table.
func (h *Host) ImportOpenHandles(records []OpenHandleState, nextHandleID int64) {
	h.mu.Lock()
	clear(h.handles)
	clear(h.nodesByIno)
	maxID := nextHandleID
	for _, r := range records {
		streamName := ""
		if r.StreamName != nil {
			streamName = *r.StreamName
		}
		refCnt := r.RefCount
		if refCnt < 1 {
			refCnt = 1
		}
		oh := &openHandle{
			id:                uintptr(r.ID),
			refCount:          int32(refCnt),
			orphanIno:         r.IsOrphaned,
			grantedAccess:     r.GrantedAccess,
			path:              r.Path,
			name:              r.Name,
			streamName:        streamName,
			subvolID:          r.SubvolID,
			ino:               r.Ino,
			isDir:             r.IsDir,
			isSymlink:         r.IsSymlink,
			isEmptySubvolStub: r.IsEmptySubvolStub,
		}
		h.handles[oh.id] = oh
		if !oh.isEmptySubvolStub && !oh.orphanIno {
			k := nodeKey{subvolID: oh.subvolID, ino: oh.ino, streamName: strings.ToLower(oh.streamName)}
			h.nodesByIno[k] = oh
		}
		if r.ID > maxID {
			maxID = r.ID
		}
	}
	atomic.StoreUint64(&h.nextHandle, uint64(maxID))
	count := int64(len(h.handles))
	h.mu.Unlock()
	h.metrics.SetOpenHandleCount(count)
}

// DuplicateKernelHandlesToProcess duplicates VolumeHandle and MountHandle (preserving low bit 0)
// into targetPid for zero-disconnect cross-process handoff.
func (h *Host) DuplicateKernelHandlesToProcess(targetPid uint32) (int64, int64, error) {
	if !h.useCustomDispatcher || h.fsPtr == 0 {
		return 0, 0, fmt.Errorf("winfsp: live upgrade is not active on this mount")
	}
	hTarget, err := windows.OpenProcess(windows.PROCESS_DUP_HANDLE, false, targetPid)
	if err != nil {
		return 0, 0, fmt.Errorf("winfsp: OpenProcess(pid=%d) failed: %w", targetPid, err)
	}
	defer windows.CloseHandle(hTarget)

	fs := cPtr[FspFileSystem](h.fsPtr)
	self := windows.CurrentProcess()

	var dupVol windows.Handle
	if err := windows.DuplicateHandle(self, windows.Handle(fs.VolumeHandle), hTarget, &dupVol, 0, false, windows.DUPLICATE_SAME_ACCESS); err != nil {
		return 0, 0, fmt.Errorf("winfsp: DuplicateHandle(VolumeHandle) failed: %w", err)
	}

	var dupMount uintptr
	rawMount := fs.MountHandle &^ uintptr(1)
	mountTag := fs.MountHandle & uintptr(1)
	if rawMount != 0 && rawMount != uintptr(windows.InvalidHandle) {
		var dupRaw windows.Handle
		if err := windows.DuplicateHandle(self, windows.Handle(rawMount), hTarget, &dupRaw, 0, false, windows.DUPLICATE_SAME_ACCESS); err != nil {
			return 0, 0, fmt.Errorf("winfsp: DuplicateHandle(MountHandle) failed: %w", err)
		}
		dupMount = uintptr(dupRaw) | mountTag
	}
	return int64(dupVol), int64(dupMount), nil
}

// DrainForLiveHandoff drains all custom OVERLAPPED transact threads WITHOUT calling FspFsctlStop0/Stop.
func (h *Host) DrainForLiveHandoff() error {
	if !h.useCustomDispatcher {
		return fmt.Errorf("winfsp: DrainForLiveHandoff requires active live-upgrade dispatcher")
	}
	h.drainAndJoinCustomThreads(false)
	return nil
}

// ResumeAfterHandoffRollback reattaches reopenedFS and restarts the OVERLAPPED dispatcher after a failed takeover.
func (h *Host) ResumeAfterHandoffRollback(reopenedFS *btrfs.FS) error {
	if !h.useCustomDispatcher {
		return fmt.Errorf("winfsp: ResumeAfterHandoffRollback requires active live-upgrade dispatcher")
	}
	h.fs = reopenedFS
	if h.caseCache != nil {
		h.caseCache.Clear()
	}
	h.mu.RLock()
	for _, oh := range h.handles {
		oh.mu.Lock()
		oh.dirSnap = nil
		oh.mu.Unlock()
	}
	h.mu.RUnlock()
	return h.startCustomOverlappedThreads(defaultDispatcherThreadCount())
}

// CompleteHandoffAndDetach closes ONLY this process's local copies of VolumeHandle & MountHandle
// without calling FspFsctlStop0 / FspFsctlStop / FspMountRemove so the new process keeps the mount alive.
func (h *Host) CompleteHandoffAndDetach() {
	if !h.handedOff.CompareAndSwap(false, true) {
		return
	}
	if h.caseCache != nil {
		h.caseCache.Clear()
	}
	if h.fsPtr != 0 {
		fs := cPtr[FspFileSystem](h.fsPtr)
		vh := fs.VolumeHandle
		mh := fs.MountHandle
		fs.VolumeHandle = 0
		fs.MountHandle = 0
		activeHosts.Delete(h.fsPtr)

		if vh != 0 && vh != uintptr(windows.InvalidHandle) {
			_ = windows.CloseHandle(windows.Handle(vh))
		}
		rawMh := mh &^ uintptr(1)
		if rawMh != 0 && rawMh != uintptr(windows.InvalidHandle) {
			_ = windows.CloseHandle(windows.Handle(rawMh))
		}
		if h.ownsCustomFsStruct {
			freeNative(h.fsPtr)
			if h.customMountPointBuf != 0 {
				freeNative(h.customMountPointBuf)
				h.customMountPointBuf = 0
			}
		}
		h.fsPtr = 0
	}
	h.signalStopped()
}

// AttachForLiveTakeover attaches a standby process to an already-mounted WinFsp kernel volume
// using duplicated VolumeHandle + MountHandle and serialized OpenHandles, returning import/start timings.
func AttachForLiveTakeover(
	fs *btrfs.FS,
	dev blockdev.Device,
	payload *LiveUpgradeHandoffPayload,
) (*Host, float64, float64, error) {
	if payload == nil {
		return nil, 0, 0, fmt.Errorf("winfsp: nil live-upgrade handoff payload")
	}
	if payload.ProtocolVersion != LiveUpgradeProtocolVersion {
		return nil, 0, 0, fmt.Errorf("winfsp: unsupported live-upgrade protocol version %d", payload.ProtocolVersion)
	}
	api, err := loadWinFsp()
	if err != nil {
		return nil, 0, 0, err
	}
	if !api.liveUpgradeSupported {
		return nil, 0, 0, fmt.Errorf("winfsp: live-upgrade takeover not supported: %s", api.liveUpgradeFallbackReason)
	}
	sdBytes, err := buildDefaultSD()
	if err != nil {
		return nil, 0, 0, err
	}

	cfg := payload.Config
	uncPrefix, err := NormalizeUncPrefix(cfg.UncPrefix)
	if err != nil {
		return nil, 0, 0, err
	}
	sb := fs.Superblock()
	readOnly := cfg.ReadOnly || fs.ReadOnly() || (dev != nil && dev.ReadOnly())
	syncMode := cfg.SyncMode || fs.Options().SyncMode
	volLabel := payload.VolumeLabel
	if volLabel == "" {
		volLabel = cfg.VolumeName
	}
	if volLabel == "" {
		volLabel = sb.LabelString()
	}
	if volLabel == "" {
		volLabel = "Btrfs"
	}
	resolvedTimeout, maxDirs, maxEntries := cfg.ResolveWinFspTuning()
	effTimeout := btrfs.FileInfoTimeoutInfinite
	if resolvedTimeout != nil {
		effTimeout = *resolvedTimeout
	} else if !readOnly && syncMode {
		effTimeout = 1000
	}

	fsMem, err := allocNativeZeroed(unsafe.Sizeof(FspFileSystem{}))
	if err != nil {
		return nil, 0, 0, err
	}
	var mpMem uintptr
	cleanup := func() {
		activeHosts.Delete(fsMem)
		freeNative(fsMem)
		freeNative(mpMem)
	}

	fsStruct := cPtr[FspFileSystem](fsMem)
	fsStruct.VolumeHandle = uintptr(payload.VolumeHandle)
	CopyUTF16Fixed(fsStruct.VolumeName[:255], payload.VolumeName)
	for i := 0; i < transactKindCount; i++ {
		fsStruct.Operations[i] = api.operations[i]
	}
	iface := initCallbacks()
	fsStruct.Interface = uintptr(unsafe.Pointer(iface))
	fsStruct.OpGuardStrategy = OpGuardStrategyFine
	fsStruct.OpGuardLock = 0
	fsStruct.EnterOperation = api.opEnter
	fsStruct.LeaveOperation = api.opLeave
	if cfg.DebugLog {
		fsStruct.DebugLog = 0xFFFFFFFF
	}
	fsStruct.BitFlags = 1 // UmNoReparsePointsDirCheck = 1

	if payload.MountPoint != "" {
		mpU16 := utf16.Encode([]rune(payload.MountPoint))
		mpMem, err = allocNativeZeroed(uintptr((len(mpU16) + 1) * 2))
		if err != nil {
			cleanup()
			return nil, 0, 0, err
		}
		dst := unsafe.Slice(cPtr[uint16](mpMem), len(mpU16)+1)
		copy(dst, mpU16)
		dst[len(mpU16)] = 0
		fsStruct.MountPoint = mpMem
	}
	fsStruct.MountHandle = uintptr(payload.MountHandle)

	params := &VolumeParams{
		VolumeSerialNumber: uint32(sb.FSID[0]) | uint32(sb.FSID[1])<<8 | uint32(sb.FSID[2])<<16 | uint32(sb.FSID[3])<<24,
		FileInfoTimeout:    effTimeout,
	}

	uidMap, err := LoadUidMap(cfg.UidMapPath, cfg.DefaultUid, cfg.DefaultGid)
	if err != nil {
		cleanup()
		return nil, 0, 0, err
	}

	h := &Host{
		api: api,
		fs:  fs,
		dev: dev,
		opts: MountOptions{
			MountPoint:             payload.MountPoint,
			UncPrefix:              uncPrefix,
			VolumeName:             volLabel,
			ReadOnly:               readOnly,
			SyncMode:               syncMode,
			HideDotFiles:           cfg.HideDotFiles,
			CaseSensitive:          cfg.CaseSensitive,
			DisableStreams:         !cfg.EnableStreams,
			AdsLayout:              cfg.EffectiveAdsLayout(),
			EnableACL:              cfg.EnableACL,
			DefaultUid:             cfg.DefaultUid,
			DefaultGid:             cfg.DefaultGid,
			UidMapPath:             cfg.UidMapPath,
			UidMap:                 uidMap,
			DebugLog:               cfg.DebugLog,
			FileInfoTimeoutMs:      &effTimeout,
			DirCaseCacheMaxDirs:    maxDirs,
			DirCaseCacheMaxEntries: maxEntries,
			EnableLiveUpgrade:      true,
		},
		uidMap:              uidMap,
		sectorSize:          uint64(sb.SectorSize),
		volLabel:            volLabel,
		defaultSD:           sdBytes,
		fsPtr:               fsMem,
		iface:               iface,
		params:              params,
		effectiveTimeoutMs:  effTimeout,
		handles:             make(map[uintptr]*openHandle, len(payload.Handles)),
		nodesByIno:          make(map[nodeKey]*openHandle, len(payload.Handles)),
		stoppedCh:           make(chan struct{}),
		useCustomDispatcher: true,
		ownsCustomFsStruct:  true,
		customMountPointBuf: mpMem,
	}
	h.caseCache = NewDirCaseCache(&h.metrics, maxDirs, maxEntries)

	impT0 := time.Now()
	h.ImportOpenHandles(payload.Handles, payload.NextHandleID)
	importMs := float64(time.Since(impT0).Nanoseconds()) / 1e6

	activeHosts.Store(fsMem, h)

	thrT0 := time.Now()
	if err := h.startCustomOverlappedThreads(defaultDispatcherThreadCount()); err != nil {
		cleanup()
		return nil, importMs, 0, err
	}
	startMs := float64(time.Since(thrT0).Nanoseconds()) / 1e6
	return h, importMs, startMs, nil
}
