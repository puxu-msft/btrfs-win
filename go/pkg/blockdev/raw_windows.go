//go:build windows

package blockdev

import (
	"encoding/binary"
	"fmt"
	"sync"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	ioctlDiskGetDriveGeometryEx           = 0x000700a0
	ioctlDiskGetLengthInfo                = 0x0007405c
	ioctlStorageManageDataSetAttributes   = 0x002d9404 // CTL_CODE(IOCTL_STORAGE_BASE=0x2d, 0x0501, METHOD_BUFFERED, FILE_WRITE_ACCESS)
	deviceDsmActionTrim                   = 1
	fileFlagNoBuffering                   = 0x20000000
	fileFlagWriteThrough                  = 0x80000000
)

// WindowsRawDevice provides sector-aligned I/O on Windows raw disks or volumes (\\.\PhysicalDriveN, \\.\X:).
type WindowsRawDevice struct {
	mu         sync.Mutex
	handle     windows.Handle
	size       int64
	sectorSize int
	readOnly   bool
}

// OpenRaw opens a Windows raw disk or partition path with sector-aligned I/O support.
func OpenRaw(path string, readOnly bool) (Device, error) {
	pathPtr, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, fmt.Errorf("blockdev: invalid device path %q: %w", path, err)
	}

	var access uint32 = windows.GENERIC_READ
	var flags uint32 = fileFlagNoBuffering
	if !readOnly {
		access |= windows.GENERIC_WRITE
		flags |= fileFlagWriteThrough
	}

	share := uint32(windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE)
	h, err := windows.CreateFile(pathPtr, access, share, nil, windows.OPEN_EXISTING, flags, 0)
	if err != nil {
		return nil, fmt.Errorf("blockdev: CreateFile %q: %w", path, err)
	}

	size, err := queryDiskLength(h)
	if err != nil {
		_ = windows.CloseHandle(h)
		return nil, fmt.Errorf("blockdev: query disk length %q: %w", path, err)
	}

	sectorSize := querySectorSize(h)
	if sectorSize <= 0 {
		sectorSize = DefaultSectorSize
	}

	return &WindowsRawDevice{
		handle:     h,
		size:       size,
		sectorSize: sectorSize,
		readOnly:   readOnly,
	}, nil
}

func queryDiskLength(h windows.Handle) (int64, error) {
	var buf [8]byte
	var returned uint32
	err := windows.DeviceIoControl(h, ioctlDiskGetLengthInfo, nil, 0, &buf[0], uint32(len(buf)), &returned, nil)
	if err != nil {
		return 0, err
	}
	if returned < 8 {
		return 0, fmt.Errorf("short IOCTL_DISK_GET_LENGTH_INFO response: %d bytes", returned)
	}
	return int64(binary.LittleEndian.Uint64(buf[:])), nil
}

func querySectorSize(h windows.Handle) int {
	// DISK_GEOMETRY_EX starts with DISK_GEOMETRY (24 bytes):
	// Cylinders (8), MediaType (4), TracksPerCylinder (4), SectorsPerTrack (4), BytesPerSector (4).
	var buf [64]byte
	var returned uint32
	err := windows.DeviceIoControl(h, ioctlDiskGetDriveGeometryEx, nil, 0, &buf[0], uint32(len(buf)), &returned, nil)
	if err != nil || returned < 24 {
		return DefaultSectorSize
	}
	bps := int(binary.LittleEndian.Uint32(buf[20:24]))
	if bps < 512 || (bps&(bps-1)) != 0 {
		return DefaultSectorSize
	}
	return bps
}

func (d *WindowsRawDevice) seekAndReadAligned(buf []byte, off int64) error {
	if _, err := windows.Seek(d.handle, off, 0); err != nil {
		return err
	}
	var done uint32
	total := 0
	for total < len(buf) {
		if err := windows.ReadFile(d.handle, buf[total:], &done, nil); err != nil {
			return err
		}
		if done == 0 {
			return fmt.Errorf("blockdev: unexpected EOF on raw device at off=%d", off+int64(total))
		}
		total += int(done)
	}
	return nil
}

func (d *WindowsRawDevice) seekAndWriteAligned(buf []byte, off int64) error {
	if _, err := windows.Seek(d.handle, off, 0); err != nil {
		return err
	}
	var done uint32
	total := 0
	for total < len(buf) {
		if err := windows.WriteFile(d.handle, buf[total:], &done, nil); err != nil {
			return err
		}
		if done == 0 {
			return fmt.Errorf("blockdev: short write on raw device at off=%d", off+int64(total))
		}
		total += int(done)
	}
	return nil
}

func allocAligned(size, align int) []byte {
	raw := make([]byte, size+align)
	addr := uintptr(unsafe.Pointer(&raw[0]))
	rem := int(addr % uintptr(align))
	skip := 0
	if rem != 0 {
		skip = align - rem
	}
	return raw[skip : skip+size]
}

func (d *WindowsRawDevice) ReadAt(p []byte, off int64) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if off < 0 || off+int64(len(p)) > d.size {
		return 0, fmt.Errorf("%w: read off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), d.size)
	}

	d.mu.Lock()
	defer d.mu.Unlock()

	ss := int64(d.sectorSize)
	alignedOff := (off / ss) * ss
	end := off + int64(len(p))
	alignedEnd := ((end + ss - 1) / ss) * ss
	alignedLen := int(alignedEnd - alignedOff)

	bounce := allocAligned(alignedLen, d.sectorSize)
	if err := d.seekAndReadAligned(bounce, alignedOff); err != nil {
		return 0, err
	}
	lead := int(off - alignedOff)
	return copy(p, bounce[lead:lead+len(p)]), nil
}

func (d *WindowsRawDevice) WriteAt(p []byte, off int64) (int, error) {
	if d.readOnly {
		return 0, ErrReadOnly
	}
	if len(p) == 0 {
		return 0, nil
	}
	if off < 0 || off+int64(len(p)) > d.size {
		return 0, fmt.Errorf("%w: write off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), d.size)
	}

	d.mu.Lock()
	defer d.mu.Unlock()

	ss := int64(d.sectorSize)
	alignedOff := (off / ss) * ss
	end := off + int64(len(p))
	alignedEnd := ((end + ss - 1) / ss) * ss
	alignedLen := int(alignedEnd - alignedOff)

	bounce := allocAligned(alignedLen, d.sectorSize)
	if alignedOff != off || alignedEnd != end {
		if err := d.seekAndReadAligned(bounce, alignedOff); err != nil {
			return 0, err
		}
	}
	lead := int(off - alignedOff)
	copy(bounce[lead:lead+len(p)], p)
	if err := d.seekAndWriteAligned(bounce, alignedOff); err != nil {
		return 0, err
	}
	return len(p), nil
}

func (d *WindowsRawDevice) Size() int64     { return d.size }
func (d *WindowsRawDevice) SectorSize() int { return d.sectorSize }
func (d *WindowsRawDevice) ReadOnly() bool  { return d.readOnly }
func (d *WindowsRawDevice) Sync() error {
	if d.readOnly {
		return nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	return windows.FlushFileBuffers(d.handle)
}

func (d *WindowsRawDevice) Discard(off, length int64) error {
	if d.readOnly {
		return ErrReadOnly
	}
	if length <= 0 {
		return nil
	}
	if off < 0 || off+length > d.size {
		return fmt.Errorf("%w: discard off=%d len=%d size=%d", ErrOutOfBounds, off, length, d.size)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.handle == windows.InvalidHandle {
		return fmt.Errorf("blockdev: device closed")
	}
	// DEVICE_MANAGE_DATA_SET_ATTRIBUTES (28B + 4B pad = 32B) followed by DEVICE_DATA_SET_RANGE (16B).
	var buf [48]byte
	binary.LittleEndian.PutUint32(buf[0:4], 28) // Size = sizeof(DEVICE_MANAGE_DATA_SET_ATTRIBUTES)
	binary.LittleEndian.PutUint32(buf[4:8], deviceDsmActionTrim)
	binary.LittleEndian.PutUint32(buf[8:12], 0)   // Flags
	binary.LittleEndian.PutUint32(buf[12:16], 0)  // ParameterBlockOffset
	binary.LittleEndian.PutUint32(buf[16:20], 0)  // ParameterBlockLength
	binary.LittleEndian.PutUint32(buf[20:24], 32) // DataSetRangesOffset (8-byte aligned)
	binary.LittleEndian.PutUint32(buf[24:28], 16) // DataSetRangesLength
	binary.LittleEndian.PutUint64(buf[32:40], uint64(off))
	binary.LittleEndian.PutUint64(buf[40:48], uint64(length))
	var returned uint32
	// Ignore unsupported TRIM errors on devices without UNMAP/TRIM capability.
	_ = windows.DeviceIoControl(d.handle, ioctlStorageManageDataSetAttributes, &buf[0], uint32(len(buf)), nil, 0, &returned, nil)
	return nil
}
func (d *WindowsRawDevice) Close() error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.handle == windows.InvalidHandle {
		return nil
	}
	err := windows.CloseHandle(d.handle)
	d.handle = windows.InvalidHandle
	return err
}
