package blockdev

import (
	"errors"
	"fmt"
	"io"
	"os"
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
	Close() error
}

// ErrReadOnly is returned when attempting to write to a read-only device.
var ErrReadOnly = errors.New("blockdev: device is read-only")

// ErrOutOfBounds is returned when an I/O request exceeds device boundaries.
var ErrOutOfBounds = errors.New("blockdev: I/O offset out of bounds")

// Open opens either a Windows raw device path (\\.\... or \\?\...) or a regular image file.
func Open(path string, readOnly bool) (Device, error) {
	if isRawDevicePath(path) {
		return OpenRaw(path, readOnly)
	}
	return OpenFile(path, readOnly)
}

func isRawDevicePath(path string) bool {
	return strings.HasPrefix(path, `\\.\`) || strings.HasPrefix(path, `\\?\`)
}

// FileDevice wraps an OS file as a block device.
type FileDevice struct {
	file       *os.File
	size       int64
	sectorSize int
	readOnly   bool
}

// OpenFile opens a regular disk image file.
func OpenFile(path string, readOnly bool) (*FileDevice, error) {
	flags := os.O_RDWR
	if readOnly {
		flags = os.O_RDONLY
	}
	f, err := os.OpenFile(path, flags, 0)
	if err != nil {
		return nil, fmt.Errorf("blockdev: open file %q: %w", path, err)
	}
	st, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("blockdev: stat file %q: %w", path, err)
	}
	return &FileDevice{
		file:       f,
		size:       st.Size(),
		sectorSize: DefaultSectorSize,
		readOnly:   readOnly,
	}, nil
}

func (d *FileDevice) ReadAt(p []byte, off int64) (int, error) {
	if off < 0 || off+int64(len(p)) > d.size {
		return 0, fmt.Errorf("%w: read off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), d.size)
	}
	return d.file.ReadAt(p, off)
}

func (d *FileDevice) WriteAt(p []byte, off int64) (int, error) {
	if d.readOnly {
		return 0, ErrReadOnly
	}
	if off < 0 || off+int64(len(p)) > d.size {
		return 0, fmt.Errorf("%w: write off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), d.size)
	}
	return d.file.WriteAt(p, off)
}

func (d *FileDevice) Size() int64     { return d.size }
func (d *FileDevice) SectorSize() int { return d.sectorSize }
func (d *FileDevice) ReadOnly() bool  { return d.readOnly }
func (d *FileDevice) Sync() error {
	if d.readOnly {
		return nil
	}
	return d.file.Sync()
}
func (d *FileDevice) Close() error { return d.file.Close() }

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
func (m *MemoryDevice) Close() error    { return nil }
