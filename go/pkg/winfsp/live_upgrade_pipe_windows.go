//go:build windows

package winfsp

import (
	"context"
	"fmt"
	"io"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	procCreateNamedPipeW     = kernel32DLL.NewProc("CreateNamedPipeW")
	procConnectNamedPipe     = kernel32DLL.NewProc("ConnectNamedPipe")
	procDisconnectNamedPipe  = kernel32DLL.NewProc("DisconnectNamedPipe")
	procWaitNamedPipeW       = kernel32DLL.NewProc("WaitNamedPipeW")
	procGetOverlappedResult  = kernel32DLL.NewProc("GetOverlappedResult")
	procCancelIoEx           = kernel32DLL.NewProc("CancelIoEx")
	procCreateProcessW       = kernel32DLL.NewProc("CreateProcessW")
	procGetFileAttributesW   = kernel32DLL.NewProc("GetFileAttributesW")
	procVirtualAlloc         = kernel32DLL.NewProc("VirtualAlloc")
	procVirtualFree          = kernel32DLL.NewProc("VirtualFree")
)

const (
	pipeAccessDuplex       = 0x00000003
	fileFlagOverlapped     = 0x40000000
	pipeTypeByte           = 0x00000000
	pipeReadModeByte       = 0x00000000
	pipeWait               = 0x00000000
	pipeRejectRemoteClient = 0x00000008
	pipeBufBytes           = 262144
	errPipeConnected       = windows.Errno(535)
	errNoData              = windows.Errno(232)
	errBrokenPipe          = windows.Errno(109)
	errPipeBusy            = windows.Errno(231)
	errFileNotFound        = windows.Errno(2)
	errIOPending           = windows.Errno(997)
	errOperationAborted    = windows.Errno(995)
)

func fullPipePath(pipeName string) string {
	p := strings.TrimSpace(pipeName)
	if strings.HasPrefix(strings.ToLower(p), `\\.\pipe\`) {
		return p
	}
	return `\\.\pipe\` + p
}

// ControlPipeConn wraps a Windows local NamedPipe handle with pinned OVERLAPPED Read/Write
// and context/deadline cancellation so stalled peers can never hang shutdown or corrupt memory.
type ControlPipeConn struct {
	h        windows.Handle
	server   bool
	mu       sync.Mutex
	ctx      context.Context
	deadline time.Time
}

// SetContext binds a cancellation context to subsequent Read/Write operations on this pipe.
func (c *ControlPipeConn) SetContext(ctx context.Context) {
	c.mu.Lock()
	c.ctx = ctx
	c.mu.Unlock()
}

// SetDeadline sets an absolute deadline for subsequent Read/Write operations (zero clears deadline).
func (c *ControlPipeConn) SetDeadline(t time.Time) {
	c.mu.Lock()
	c.deadline = t
	c.mu.Unlock()
}

func (c *ControlPipeConn) effectiveContext() (context.Context, context.CancelFunc) {
	c.mu.Lock()
	base := c.ctx
	dl := c.deadline
	c.mu.Unlock()
	if base == nil {
		base = context.Background()
	}
	if !dl.IsZero() {
		return context.WithDeadline(base, dl)
	}
	return base, func() {}
}

// CreateControlPipeServer creates a local-only NamedPipe server instance (rejecting remote clients).
func CreateControlPipeServer(pipeName string) (*ControlPipeConn, error) {
	p16, err := windows.UTF16PtrFromString(fullPipePath(pipeName))
	if err != nil {
		return nil, err
	}
	r1, _, e1 := procCreateNamedPipeW.Call(
		uintptr(unsafe.Pointer(p16)),
		uintptr(pipeAccessDuplex|fileFlagOverlapped),
		uintptr(pipeTypeByte|pipeReadModeByte|pipeWait|pipeRejectRemoteClient),
		1,
		pipeBufBytes,
		pipeBufBytes,
		0,
		0,
	)
	h := windows.Handle(r1)
	if h == windows.InvalidHandle || h == 0 {
		return nil, fmt.Errorf("winfsp: CreateNamedPipeW(%q) failed: %w", pipeName, e1)
	}
	return &ControlPipeConn{h: h, server: true}, nil
}

// waitOverlappedLocked waits for a pending OVERLAPPED I/O to complete or cancels it via CancelIoEx
// on ctx cancellation/timeout, ALWAYS waiting for GetOverlappedResult(..., wait=1) before returning
// so pinned buffers and the OVERLAPPED struct are never freed while kernel I/O is still in flight.
func waitOverlappedComplete(ctx context.Context, h windows.Handle, ov *windows.Overlapped) (uint32, error) {
	type res struct {
		n   uint32
		err error
	}
	done := make(chan res, 1)
	go func() {
		var transferred uint32
		r1, _, e1 := procGetOverlappedResult.Call(
			uintptr(h),
			uintptr(unsafe.Pointer(ov)),
			uintptr(unsafe.Pointer(&transferred)),
			1,
		)
		if r1 != 0 {
			done <- res{n: transferred, err: nil}
		} else {
			done <- res{n: transferred, err: e1}
		}
	}()

	select {
	case r := <-done:
		return r.n, r.err
	case <-ctx.Done():
		_, _, _ = procCancelIoEx.Call(uintptr(h), uintptr(unsafe.Pointer(ov)))
		// Must wait for kernel I/O cancellation to finalize BEFORE caller unpins buffers!
		r := <-done
		if r.err == nil {
			return r.n, nil
		}
		if r.err == errOperationAborted {
			return r.n, ctx.Err()
		}
		return r.n, r.err
	}
}

// WaitForConnection blocks until a client connects or ctx is cancelled.
func (c *ControlPipeConn) WaitForConnection(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	ev, err := windows.CreateEvent(nil, 1, 0, nil)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(ev)

	ov := &windows.Overlapped{HEvent: ev}
	var pinner runtime.Pinner
	pinner.Pin(ov)
	defer pinner.Unpin()

	r1, _, e1 := procConnectNamedPipe.Call(uintptr(c.h), uintptr(unsafe.Pointer(ov)))
	if r1 != 0 || e1 == errPipeConnected {
		return nil
	}
	if e1 != errIOPending {
		return fmt.Errorf("winfsp: ConnectNamedPipe failed: %w", e1)
	}
	_, err = waitOverlappedComplete(ctx, c.h, ov)
	return err
}

// ConnectControlPipeClient connects to a local NamedPipe server, retrying until timeout expires.
func ConnectControlPipeClient(pipeName string, timeout time.Duration) (*ControlPipeConn, error) {
	full := fullPipePath(pipeName)
	p16, err := windows.UTF16PtrFromString(full)
	if err != nil {
		return nil, err
	}
	if timeout <= 0 {
		timeout = 10 * time.Second
	}
	deadline := time.Now().Add(timeout)
	for {
		h, err := windows.CreateFile(
			p16,
			windows.GENERIC_READ|windows.GENERIC_WRITE,
			0,
			nil,
			windows.OPEN_EXISTING,
			fileFlagOverlapped,
			0,
		)
		if err == nil {
			return &ControlPipeConn{h: h, server: false}, nil
		}
		if time.Now().After(deadline) {
			return nil, fmt.Errorf("winfsp: connect control pipe %q timed out: %w", pipeName, err)
		}
		if err == errPipeBusy {
			rem := time.Until(deadline)
			waitMs := uint32(rem.Milliseconds())
			if waitMs > 200 {
				waitMs = 200
			}
			if waitMs < 10 {
				waitMs = 10
			}
			_, _, _ = procWaitNamedPipeW.Call(uintptr(unsafe.Pointer(p16)), uintptr(waitMs))
		} else if err == errFileNotFound {
			time.Sleep(15 * time.Millisecond)
		} else {
			time.Sleep(25 * time.Millisecond)
		}
	}
}

func (c *ControlPipeConn) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	ctx, cancel := c.effectiveContext()
	defer cancel()
	if err := ctx.Err(); err != nil {
		return 0, err
	}

	ev, err := windows.CreateEvent(nil, 1, 0, nil)
	if err != nil {
		return 0, err
	}
	defer windows.CloseHandle(ev)

	ov := &windows.Overlapped{HEvent: ev}
	got := new(uint32)
	var pinner runtime.Pinner
	pinner.Pin(ov)
	pinner.Pin(got)
	pinner.Pin(&p[0])
	defer pinner.Unpin()

	err = windows.ReadFile(c.h, p, got, ov)
	if err == nil {
		if *got == 0 {
			return 0, io.EOF
		}
		return int(*got), nil
	}
	if err == errIOPending {
		n, werr := waitOverlappedComplete(ctx, c.h, ov)
		if werr == nil {
			if n == 0 {
				return 0, io.EOF
			}
			return int(n), nil
		}
		if werr == errBrokenPipe || werr == errNoData || werr == windows.ERROR_HANDLE_EOF {
			return int(n), io.EOF
		}
		return int(n), werr
	}
	if err == errBrokenPipe || err == errNoData || err == windows.ERROR_HANDLE_EOF {
		return int(*got), io.EOF
	}
	return int(*got), err
}

func (c *ControlPipeConn) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	ctx, cancel := c.effectiveContext()
	defer cancel()
	if err := ctx.Err(); err != nil {
		return 0, err
	}

	ev, err := windows.CreateEvent(nil, 1, 0, nil)
	if err != nil {
		return 0, err
	}
	defer windows.CloseHandle(ev)

	ov := &windows.Overlapped{HEvent: ev}
	wrote := new(uint32)
	var pinner runtime.Pinner
	pinner.Pin(ov)
	pinner.Pin(wrote)
	pinner.Pin(&p[0])
	defer pinner.Unpin()

	err = windows.WriteFile(c.h, p, wrote, ov)
	if err == nil {
		return int(*wrote), nil
	}
	if err == errIOPending {
		n, werr := waitOverlappedComplete(ctx, c.h, ov)
		return int(n), werr
	}
	return int(*wrote), err
}

func (c *ControlPipeConn) Close() error {
	if c.h == 0 || c.h == windows.InvalidHandle {
		return nil
	}
	if c.server {
		_ = windows.FlushFileBuffers(c.h)
		_, _, _ = procDisconnectNamedPipe.Call(uintptr(c.h))
	}
	err := windows.CloseHandle(c.h)
	c.h = windows.InvalidHandle
	return err
}

// SpawnDetachedStandby spawns a detached, windowless child process with bInheritHandles=false
// so caller stdout/stderr pipes never hang waiting for the long-lived daemon to exit.
func SpawnDetachedStandby(exePath string, args string) (uint32, error) {
	const (
		detachedProcess       = 0x00000008
		createNewProcessGroup = 0x00000200
		createNoWindow        = 0x08000000
	)
	appPtr, err := windows.UTF16PtrFromString(exePath)
	if err != nil {
		return 0, err
	}
	cmdLine := fmt.Sprintf(`"%s" %s`, exePath, args)
	cmdUTF16, err := syscall.UTF16FromString(cmdLine)
	if err != nil {
		return 0, err
	}

	var si windows.StartupInfo
	si.Cb = uint32(unsafe.Sizeof(si))
	var pi windows.ProcessInformation

	r1, _, e1 := procCreateProcessW.Call(
		uintptr(unsafe.Pointer(appPtr)),
		uintptr(unsafe.Pointer(&cmdUTF16[0])),
		0,
		0,
		0, // bInheritHandles = false
		uintptr(detachedProcess|createNewProcessGroup|createNoWindow),
		0,
		0,
		uintptr(unsafe.Pointer(&si)),
		uintptr(unsafe.Pointer(&pi)),
	)
	if r1 == 0 {
		return 0, fmt.Errorf("winfsp: CreateProcessW(%q) failed: %w", exePath, e1)
	}
	if pi.Thread != 0 {
		_ = windows.CloseHandle(pi.Thread)
	}
	if pi.Process != 0 {
		_ = windows.CloseHandle(pi.Process)
	}
	return pi.ProcessId, nil
}

// CloseDuplicatedTakeoverHandles closes duplicated VolumeHandle and MountHandle (stripping bit 0)
// if a standby takeover fails before ownership is assumed.
func CloseDuplicatedTakeoverHandles(volumeHandle, mountHandle int64) {
	if volumeHandle != 0 && volumeHandle != -1 {
		_ = windows.CloseHandle(windows.Handle(volumeHandle))
	}
	rawMount := uintptr(mountHandle) &^ uintptr(1)
	if rawMount != 0 && rawMount != uintptr(windows.InvalidHandle) {
		_ = windows.CloseHandle(windows.Handle(rawMount))
	}
}
