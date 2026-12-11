package blockdev

import (
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"
)

// DefaultSectorSize is the fallback logical sector size for regular image files.
const DefaultSectorSize = 512

// Device abstracts a block storage backend (raw image file, memory buffer, or Windows raw disk/volume).
type Device interface {
	io.ReaderAt
	io.WriterAt
	Size() int64
	SectorSize() int
	ReadOnly() bool
	Sync() error
	Discard(off, length int64) error
	Close() error
}

// ErrReadOnly is returned when attempting to write to a read-only device.
var ErrReadOnly = errors.New("blockdev: device is read-only")

// ErrOutOfBounds is returned when an I/O request exceeds device boundaries.
var ErrOutOfBounds = errors.New("blockdev: I/O offset out of bounds")

// Open opens a virtual HM-SMR device (zoned-emu: prefix or <path>.zoned.json sidecar),
// a Windows SCSI ZBC device (\\.\ScsiN:path:target:lun), a Windows raw disk/volume (\\.\... or \\?\...),
// or a regular image file.
func Open(path string, readOnly bool) (Device, error) {
	if clean, ok := StripZonedEmuPrefix(path); ok {
		return OpenEmulatedZoned(clean, readOnly)
	}
	if IsScsiAddressPath(path) {
		return OpenWindowsZbc(path, readOnly)
	}
	if isRawDevicePath(path) {
		return OpenRaw(path, readOnly)
	}
	if HasZonedSidecar(path) {
		return OpenEmulatedZoned(path, readOnly)
	}
	return OpenFile(path, readOnly)
}

// OpenZoned opens a virtual HM-SMR image or probes a Windows raw disk / SCSI LUN via ZBC passthrough.
func OpenZoned(path string, readOnly bool) (ZonedDevice, error) {
	if clean, ok := StripZonedEmuPrefix(path); ok {
		return OpenEmulatedZoned(clean, readOnly)
	}
	if IsScsiAddressPath(path) || isRawDevicePath(path) {
		return OpenWindowsZbc(path, readOnly)
	}
	if HasZonedSidecar(path) {
		return OpenEmulatedZoned(path, readOnly)
	}
	return nil, fmt.Errorf("%w: %q has no %s sidecar and is not a Windows SCSI/raw device", ErrNotZoned, path, ZonedSidecarSuffix)
}

func isRawDevicePath(path string) bool {
	return strings.HasPrefix(path, `\\.\`) || strings.HasPrefix(path, `\\?\`)
}

// MemoryDevice is an in-memory block device for unit testing.
type MemoryDevice struct {
	mu         sync.RWMutex
	data       []byte
	sectorSize int
	readOnly   bool
}

// NewMemoryDevice creates a MemoryDevice backed by buf.
func NewMemoryDevice(buf []byte, sectorSize int, readOnly bool) *MemoryDevice {
	if sectorSize <= 0 {
		sectorSize = DefaultSectorSize
	}
	return &MemoryDevice{
		data:       buf,
		sectorSize: sectorSize,
		readOnly:   readOnly,
	}
}

func (m *MemoryDevice) ReadAt(p []byte, off int64) (int, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if off < 0 || off+int64(len(p)) > int64(len(m.data)) {
		return 0, fmt.Errorf("%w: read off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), len(m.data))
	}
	return copy(p, m.data[off:off+int64(len(p))]), nil
}

func (m *MemoryDevice) WriteAt(p []byte, off int64) (int, error) {
	if m.readOnly {
		return 0, ErrReadOnly
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if off < 0 || off+int64(len(p)) > int64(len(m.data)) {
		return 0, fmt.Errorf("%w: write off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), len(m.data))
	}
	return copy(m.data[off:off+int64(len(p))], p), nil
}

func (m *MemoryDevice) Size() int64     { return int64(len(m.data)) }
func (m *MemoryDevice) SectorSize() int { return m.sectorSize }
func (m *MemoryDevice) ReadOnly() bool  { return m.readOnly }
func (m *MemoryDevice) Sync() error     { return nil }
func (m *MemoryDevice) Discard(off, length int64) error {
	if m.readOnly {
		return ErrReadOnly
	}
	if length <= 0 {
		return nil
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if off < 0 || off+length > int64(len(m.data)) {
		return fmt.Errorf("%w: discard off=%d len=%d size=%d", ErrOutOfBounds, off, length, len(m.data))
	}
	clear(m.data[off : off+length])
	return nil
}
func (m *MemoryDevice) Close() error { return nil }
