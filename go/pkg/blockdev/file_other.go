//go:build !windows

package blockdev

import (
	"fmt"
	"os"
)

// FileDevice wraps an OS file as a block device (pread/pwrite are lock-free on Unix).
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
	return nil
}
func (d *FileDevice) Close() error { return d.file.Close() }
