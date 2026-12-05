package btrfs

import (
	"errors"
	"fmt"
	"sort"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

var (
	// ErrUnsupportedProfile indicates a RAID or multi-device chunk profile outside v1 scope.
	ErrUnsupportedProfile = errors.New("btrfs: unsupported chunk RAID/multi-device profile")
	// ErrUnmappedLogical indicates a logical address does not fall within any known chunk.
	ErrUnmappedLogical = errors.New("btrfs: logical address not mapped by any chunk")
)

// ChunkMap translates Btrfs logical byte addresses to physical byte offsets on a single device.
type ChunkMap struct {
	chunks []ChunkItem
	devID  uint64
}

func NewChunkMap(devID uint64) *ChunkMap {
	return &ChunkMap{devID: devID}
}

// Add inserts or replaces a chunk entry while maintaining sorted order by Logical address.
func (m *ChunkMap) Add(c ChunkItem) {
	idx := sort.Search(len(m.chunks), func(i int) bool {
		return m.chunks[i].Logical >= c.Logical
	})
	if idx < len(m.chunks) && m.chunks[idx].Logical == c.Logical {
		m.chunks[idx] = c
		return
	}
	m.chunks = append(m.chunks, ChunkItem{})
	copy(m.chunks[idx+1:], m.chunks[idx:])
	m.chunks[idx] = c
}

// Chunks returns a copy of all known chunks in ascending logical address order.
func (m *ChunkMap) Chunks() []ChunkItem {
	out := make([]ChunkItem, len(m.chunks))
	copy(out, m.chunks)
	return out
}

// LoadSysChunkArray parses the bootstrap system chunk array from the superblock.
func (m *ChunkMap) LoadSysChunkArray(raw []byte) error {
	pos := 0
	for pos < len(raw) {
		if pos+DiskKeySize > len(raw) {
			return fmt.Errorf("btrfs: truncated key in sys_chunk_array at %d/%d", pos, len(raw))
		}
		key := ParseDiskKey(raw[pos : pos+DiskKeySize])
		pos += DiskKeySize
		if key.Type != ChunkItemKey {
			return fmt.Errorf("btrfs: unexpected key type %d in sys_chunk_array", key.Type)
		}
		chunk, consumed, err := ParseChunkItem(key.Offset, raw[pos:])
		if err != nil {
			return fmt.Errorf("btrfs: parse sys_chunk_array chunk at %d: %w", pos, err)
		}
		pos += consumed
		m.Add(chunk)
	}
	return nil
}

// FindChunk returns the chunk covering [logical, logical+length).
func (m *ChunkMap) FindChunk(logical, length uint64) (ChunkItem, error) {
	if len(m.chunks) == 0 {
		return ChunkItem{}, fmt.Errorf("%w: 0x%x", ErrUnmappedLogical, logical)
	}
	idx := sort.Search(len(m.chunks), func(i int) bool {
		return m.chunks[i].Logical > logical
	}) - 1
	if idx < 0 {
		return ChunkItem{}, fmt.Errorf("%w: 0x%x", ErrUnmappedLogical, logical)
	}
	c := m.chunks[idx]
	if logical < c.Logical || logical+length > c.Logical+c.Length {
		return ChunkItem{}, fmt.Errorf("%w: [0x%x, 0x%x) outside chunk [0x%x, 0x%x)",
			ErrUnmappedLogical, logical, logical+length, c.Logical, c.Logical+c.Length)
	}
	return c, nil
}

// MapPhysical maps [logical, logical+length) to one or more physical byte offsets (1 for SINGLE, 2 for DUP).
func (m *ChunkMap) MapPhysical(logical, length uint64) ([]int64, error) {
	c, err := m.FindChunk(logical, length)
	if err != nil {
		return nil, err
	}
	profile := c.Type & BlockGroupProfileMask
	if profile != 0 && profile != BlockGroupDUP {
		return nil, fmt.Errorf("%w: chunk at 0x%x has profile %s",
			ErrUnsupportedProfile, c.Logical, BlockGroupFlagsString(c.Type))
	}
	if len(c.Stripes) == 0 {
		return nil, fmt.Errorf("btrfs: chunk at 0x%x has no stripes", c.Logical)
	}
	rel := logical - c.Logical
	offsets := make([]int64, 0, len(c.Stripes))
	for _, s := range c.Stripes {
		if m.devID != 0 && s.DevID != m.devID {
			return nil, fmt.Errorf("%w: stripe references devid=%d (expected single device %d)",
				ErrUnsupportedProfile, s.DevID, m.devID)
		}
		offsets = append(offsets, int64(s.Offset+rel))
	}
	return offsets, nil
}

// ReadLogical reads len(buf) bytes from logical address, trying redundant DUP mirrors if validate fails.
func (m *ChunkMap) ReadLogical(dev blockdev.Device, logical uint64, buf []byte, validate func([]byte) error) error {
	offsets, err := m.MapPhysical(logical, uint64(len(buf)))
	if err != nil {
		return err
	}
	var lastErr error
	for _, phys := range offsets {
		if _, err := dev.ReadAt(buf, phys); err != nil {
			lastErr = err
			continue
		}
		if validate != nil {
			if err := validate(buf); err != nil {
				lastErr = err
				continue
			}
		}
		return nil
	}
	return lastErr
}

// WriteLogical writes data to every physical mirror of logical (both stripes for DUP).
func (m *ChunkMap) WriteLogical(dev blockdev.Device, logical uint64, data []byte) error {
	offsets, err := m.MapPhysical(logical, uint64(len(data)))
	if err != nil {
		return err
	}
	for _, phys := range offsets {
		if _, err := dev.WriteAt(data, phys); err != nil {
			return fmt.Errorf("btrfs: write physical 0x%x (logical 0x%x): %w", phys, logical, err)
		}
	}
	return nil
}
