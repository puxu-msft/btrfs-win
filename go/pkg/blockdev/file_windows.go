//go:build windows

package blockdev

import (
	"encoding/binary"
	"fmt"
	"io"
	"sync"
	"sync/atomic"

	"golang.org/x/sys/windows"
)

const (
	winReadPoolSize  = 8
	fsctlSetSparse   = 0x000900c4 // CTL_CODE(FILE_DEVICE_FILE_SYSTEM, 49, METHOD_BUFFERED, FILE_SPECIAL_ACCESS)
	fsctlSetZeroData = 0x000980c8 // CTL_CODE(FILE_DEVICE_FILE_SYSTEM, 50, METHOD_BUFFERED, FILE_WRITE_DATA)
)

type winReadSlot struct {
	mu     sync.Mutex
	handle windows.Handle
}

// FileDevice wraps a Windows regular file with a pool of independent read handles
// so concurrent goroutines execute single-syscall ReadFile(OVERLAPPED) in parallel
// without hitting Go's single-FD readWriteLock or extra Seek syscalls.
type FileDevice struct {
	writeMu     sync.Mutex
	writeHandle windows.Handle
	readSlots   [winReadPoolSize]winReadSlot
	rr          atomic.Uint32
	size        int64
	sectorSize  int
	readOnly    bool
	sparseTried atomic.Bool
	sparseOK    atomic.Bool
	closed      atomic.Bool
}

// OpenFile opens a regular disk image file on Windows with parallel read handle pooling.
func OpenFile(path string, readOnly bool) (*FileDevice, error) {
	p16, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, fmt.Errorf("blockdev: invalid path %q: %w", path, err)
	}
	share := uint32(windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE)
	access := uint32(windows.GENERIC_READ)
	if !readOnly {
		access |= windows.GENERIC_WRITE
	}
	flags := uint32(windows.FILE_ATTRIBUTE_NORMAL)

	mainH, err := windows.CreateFile(p16, access, share, nil, windows.OPEN_EXISTING, flags, 0)
	if err != nil {
		return nil, fmt.Errorf("blockdev: CreateFile %q: %w", path, err)
	}

	var fi windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(mainH, &fi); err != nil {
		_ = windows.CloseHandle(mainH)
		return nil, fmt.Errorf("blockdev: GetFileInformationByHandle %q: %w", path, err)
	}
	size := (int64(fi.FileSizeHigh) << 32) | int64(fi.FileSizeLow)

	d := &FileDevice{
		writeHandle: mainH,
		size:        size,
		sectorSize:  DefaultSectorSize,
		readOnly:    readOnly,
	}

	// Open independent read-only handles sharing the OS Cache Manager section.
	for i := 0; i < winReadPoolSize; i++ {
		rh, err := windows.CreateFile(p16, windows.GENERIC_READ, share, nil, windows.OPEN_EXISTING, flags, 0)
		if err != nil {
			for j := 0; j < i; j++ {
				_ = windows.CloseHandle(d.readSlots[j].handle)
			}
			_ = windows.CloseHandle(mainH)
			return nil, fmt.Errorf("blockdev: open read pool handle %d for %q: %w", i, path, err)
		}
		d.readSlots[i].handle = rh
	}

	return d, nil
}

func (d *FileDevice) acquireReadSlot() *winReadSlot {
	start := int(d.rr.Add(1)-1) & (winReadPoolSize - 1)
	for i := 0; i < winReadPoolSize; i++ {
		slot := &d.readSlots[(start+i)&(winReadPoolSize-1)]
		if slot.mu.TryLock() {
			return slot
		}
	}
	slot := &d.readSlots[start]
	slot.mu.Lock()
	return slot
}

func (d *FileDevice) ReadAt(p []byte, off int64) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if off < 0 || off+int64(len(p)) > d.size {
		return 0, fmt.Errorf("%w: read off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), d.size)
	}

	slot := d.acquireReadSlot()
	defer slot.mu.Unlock()
	if slot.handle == windows.InvalidHandle {
		return 0, fmt.Errorf("blockdev: device closed")
	}

	total := 0
	for total < len(p) {
		curOff := uint64(off + int64(total))
		var ov windows.Overlapped
		ov.Offset = uint32(curOff)
		ov.OffsetHigh = uint32(curOff >> 32)
		var done uint32
		err := windows.ReadFile(slot.handle, p[total:], &done, &ov)
		total += int(done)
		if err != nil {
			if err == windows.ERROR_HANDLE_EOF {
				return total, io.EOF
			}
			return total, err
		}
		if done == 0 {
			return total, io.ErrUnexpectedEOF
		}
	}
	return total, nil
}

func (d *FileDevice) WriteAt(p []byte, off int64) (int, error) {
	if d.readOnly {
		return 0, ErrReadOnly
	}
	if len(p) == 0 {
		return 0, nil
	}
	if off < 0 || off+int64(len(p)) > d.size {
		return 0, fmt.Errorf("%w: write off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), d.size)
	}

	d.writeMu.Lock()
	defer d.writeMu.Unlock()
	if d.writeHandle == windows.InvalidHandle {
		return 0, fmt.Errorf("blockdev: device closed")
	}

	total := 0
	for total < len(p) {
		curOff := uint64(off + int64(total))
		var ov windows.Overlapped
		ov.Offset = uint32(curOff)
		ov.OffsetHigh = uint32(curOff >> 32)
		var done uint32
		err := windows.WriteFile(d.writeHandle, p[total:], &done, &ov)
		total += int(done)
		if err != nil {
			return total, err
		}
		if done == 0 {
			return total, io.ErrShortWrite
		}
	}
	return total, nil
}

func (d *FileDevice) Size() int64     { return d.size }
func (d *FileDevice) SectorSize() int { return d.sectorSize }
func (d *FileDevice) ReadOnly() bool  { return d.readOnly }

func (d *FileDevice) Sync() error {
	if d.readOnly {
		return nil
	}
	d.writeMu.Lock()
	defer d.writeMu.Unlock()
	if d.writeHandle == windows.InvalidHandle {
		return nil
	}
	return windows.FlushFileBuffers(d.writeHandle)
}

func (d *FileDevice) Discard(off, length int64) error {
	if d.readOnly {
		return ErrReadOnly
	}
	if length <= 0 {
		return nil
	}
	if off < 0 || off+length > d.size {
		return fmt.Errorf("%w: discard off=%d len=%d size=%d", ErrOutOfBounds, off, length, d.size)
	}
	d.writeMu.Lock()
	defer d.writeMu.Unlock()
	if d.writeHandle == windows.InvalidHandle {
		return fmt.Errorf("blockdev: device closed")
	}
	if d.sparseTried.CompareAndSwap(false, true) {
		var returned uint32
		if err := windows.DeviceIoControl(d.writeHandle, fsctlSetSparse, nil, 0, nil, 0, &returned, nil); err == nil {
			d.sparseOK.Store(true)
		}
	}
	if !d.sparseOK.Load() {
		// Filesystem does not support sparse punching (e.g. FAT32/exFAT); safely no-op.
		return nil
	}
	var inBuf [16]byte
	binary.LittleEndian.PutUint64(inBuf[0:8], uint64(off))
	binary.LittleEndian.PutUint64(inBuf[8:16], uint64(off+length))
	var returned uint32
	if err := windows.DeviceIoControl(d.writeHandle, fsctlSetZeroData, &inBuf[0], uint32(len(inBuf)), nil, 0, &returned, nil); err != nil {
		// Ignore unsupported sparse/zeroing errors on non-NTFS volumes.
		return nil
	}
	return nil
}

func (d *FileDevice) Close() error {
	if !d.closed.CompareAndSwap(false, true) {
		return nil
	}
	var firstErr error
	for i := 0; i < winReadPoolSize; i++ {
		d.readSlots[i].mu.Lock()
		if d.readSlots[i].handle != windows.InvalidHandle {
			if err := windows.CloseHandle(d.readSlots[i].handle); err != nil && firstErr == nil {
				firstErr = err
			}
			d.readSlots[i].handle = windows.InvalidHandle
		}
		d.readSlots[i].mu.Unlock()
	}
	d.writeMu.Lock()
	if d.writeHandle != windows.InvalidHandle {
		if err := windows.CloseHandle(d.writeHandle); err != nil && firstErr == nil {
			firstErr = err
		}
		d.writeHandle = windows.InvalidHandle
	}
	d.writeMu.Unlock()
	return firstErr
}
