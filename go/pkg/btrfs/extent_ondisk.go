package btrfs

import (
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"sort"
)

// ExtentInlineRef represents one inline backref entry inside EXTENT_ITEM or METADATA_ITEM.
type ExtentInlineRef struct {
	Type   uint8
	Offset uint64 // For TREE_BLOCK_REF / SHARED_BLOCK_REF / SHARED_DATA_REF
	// For EXTENT_DATA_REF (Type == ExtentDataRefKey):
	DataRoot     uint64
	DataObjectID uint64
	DataOffset   uint64
	DataCount    uint32
	// For SHARED_DATA_REF (Type == SharedDataRefKey):
	SharedCount uint32
}

// ExtentItem represents a parsed EXTENT_ITEM_KEY (168) or METADATA_ITEM_KEY (169).
type ExtentItem struct {
	Bytenr     uint64 // key.objectid
	Length     uint64 // key.offset (for EXTENT_ITEM) or nodeSize (for METADATA_ITEM)
	IsSkinny   bool   // true if key.type == METADATA_ITEM_KEY
	Refs       uint64
	Generation uint64
	Flags      uint64

	// Tree block info (present when Flags&ExtentFlagTreeBlock != 0)
	HasTreeBlockInfo bool // true for non-skinny EXTENT_ITEM tree blocks
	FirstKey         DiskKey
	TreeLevel        uint8

	InlineRefs []ExtentInlineRef
}

// ExtentDataRefHash computes the exact Linux 64-bit Btrfs hash_extent_data_ref(root, objectid, offset):
//   high = raw_crc32c(~0, LE64(root))
//   low  = raw_crc32c(raw_crc32c(~0, LE64(objectid)), LE64(offset))
//   hash = (uint64(high) << 31) ^ uint64(low)
func ExtentDataRefHash(root, objectid, offset uint64) uint64 {
	var b [8]byte
	binary.LittleEndian.PutUint64(b[:], root)
	high := ^crc32.Update(0, crc32cTable, b[:])
	binary.LittleEndian.PutUint64(b[:], objectid)
	low := ^crc32.Update(0, crc32cTable, b[:])
	binary.LittleEndian.PutUint64(b[:], offset)
	low = ^crc32.Update(^low, crc32cTable, b[:])
	return (uint64(high) << 31) ^ uint64(low)
}

func inlineRefSortOffset(r ExtentInlineRef) uint64 {
	if r.Type == ExtentDataRefKey {
		return ExtentDataRefHash(r.DataRoot, r.DataObjectID, r.DataOffset)
	}
	return r.Offset
}

func sortInlineRefs(refs []ExtentInlineRef) {
	sort.Slice(refs, func(i, j int) bool {
		if refs[i].Type != refs[j].Type {
			return refs[i].Type < refs[j].Type
		}
		// Btrfs on-disk convention: ascending by ref type, descending by ref offset/hash within same type.
		return inlineRefSortOffset(refs[i]) > inlineRefSortOffset(refs[j])
	})
}

// ParseExtentItem parses either an EXTENT_ITEM_KEY or METADATA_ITEM_KEY payload.
func ParseExtentItem(key DiskKey, b []byte, nodeSize uint64) (ExtentItem, error) {
	if len(b) < ExtentItemSize {
		return ExtentItem{}, fmt.Errorf("btrfs: extent item too short (%d)", len(b))
	}
	ei := ExtentItem{
		Bytenr:     key.ObjectID,
		IsSkinny:   key.Type == MetadataItemKey,
		Refs:       binary.LittleEndian.Uint64(b[0:8]),
		Generation: binary.LittleEndian.Uint64(b[8:16]),
		Flags:      binary.LittleEndian.Uint64(b[16:24]),
	}
	pos := ExtentItemSize
	if ei.IsSkinny {
		ei.Length = nodeSize
		ei.TreeLevel = uint8(key.Offset)
	} else {
		ei.Length = key.Offset
		if ei.Flags&ExtentFlagTreeBlock != 0 {
			if pos+TreeBlockInfoSize > len(b) {
				return ExtentItem{}, fmt.Errorf("btrfs: non-skinny tree extent item missing tree_block_info")
			}
			ei.HasTreeBlockInfo = true
			ei.FirstKey = ParseDiskKey(b[pos : pos+17])
			ei.TreeLevel = b[pos+17]
			pos += TreeBlockInfoSize
		}
	}

	for pos < len(b) {
		refType := b[pos]
		pos++
		var ref ExtentInlineRef
		ref.Type = refType
		switch refType {
		case ExtentOwnerRefKey, TreeBlockRefKey, SharedBlockRefKey:
			if pos+8 > len(b) {
				return ExtentItem{}, fmt.Errorf("btrfs: truncated owner/tree/shared block inline ref")
			}
			ref.Offset = binary.LittleEndian.Uint64(b[pos : pos+8])
			pos += 8
		case ExtentDataRefKey:
			if pos+ExtentDataRefSize > len(b) {
				return ExtentItem{}, fmt.Errorf("btrfs: truncated extent data inline ref")
			}
			ref.DataRoot = binary.LittleEndian.Uint64(b[pos : pos+8])
			ref.DataObjectID = binary.LittleEndian.Uint64(b[pos+8 : pos+16])
			ref.DataOffset = binary.LittleEndian.Uint64(b[pos+16 : pos+24])
			ref.DataCount = binary.LittleEndian.Uint32(b[pos+24 : pos+28])
			pos += ExtentDataRefSize
		case SharedDataRefKey:
			if pos+12 > len(b) {
				return ExtentItem{}, fmt.Errorf("btrfs: truncated shared data inline ref")
			}
			ref.Offset = binary.LittleEndian.Uint64(b[pos : pos+8])
			ref.SharedCount = binary.LittleEndian.Uint32(b[pos+8 : pos+12])
			pos += 12
		default:
			return ExtentItem{}, fmt.Errorf("btrfs: unknown extent inline ref type %d", refType)
		}
		ei.InlineRefs = append(ei.InlineRefs, ref)
	}
	return ei, nil
}

// MarshalExtentItem serializes an ExtentItem and returns its B-tree key and payload.
func MarshalExtentItem(ei ExtentItem) (DiskKey, []byte) {
	sortInlineRefs(ei.InlineRefs)

	size := ExtentItemSize
	if !ei.IsSkinny && ei.HasTreeBlockInfo {
		size += TreeBlockInfoSize
	}
	for _, r := range ei.InlineRefs {
		size++ // type byte
		switch r.Type {
		case ExtentOwnerRefKey, TreeBlockRefKey, SharedBlockRefKey:
			size += 8
		case ExtentDataRefKey:
			size += ExtentDataRefSize
		case SharedDataRefKey:
			size += 12
		}
	}

	b := make([]byte, size)
	binary.LittleEndian.PutUint64(b[0:8], ei.Refs)
	binary.LittleEndian.PutUint64(b[8:16], ei.Generation)
	binary.LittleEndian.PutUint64(b[16:24], ei.Flags)
	pos := ExtentItemSize
	if !ei.IsSkinny && ei.HasTreeBlockInfo {
		PutDiskKey(b[pos:pos+17], ei.FirstKey)
		b[pos+17] = ei.TreeLevel
		pos += TreeBlockInfoSize
	}
	for _, r := range ei.InlineRefs {
		b[pos] = r.Type
		pos++
		switch r.Type {
		case ExtentOwnerRefKey, TreeBlockRefKey, SharedBlockRefKey:
			binary.LittleEndian.PutUint64(b[pos:pos+8], r.Offset)
			pos += 8
		case ExtentDataRefKey:
			binary.LittleEndian.PutUint64(b[pos:pos+8], r.DataRoot)
			binary.LittleEndian.PutUint64(b[pos+8:pos+16], r.DataObjectID)
			binary.LittleEndian.PutUint64(b[pos+16:pos+24], r.DataOffset)
			binary.LittleEndian.PutUint32(b[pos+24:pos+28], r.DataCount)
			pos += ExtentDataRefSize
		case SharedDataRefKey:
			binary.LittleEndian.PutUint64(b[pos:pos+8], r.Offset)
			binary.LittleEndian.PutUint32(b[pos+8:pos+12], r.SharedCount)
			pos += 12
		}
	}

	var key DiskKey
	if ei.IsSkinny {
		key = DiskKey{ObjectID: ei.Bytenr, Type: MetadataItemKey, Offset: uint64(ei.TreeLevel)}
	} else {
		key = DiskKey{ObjectID: ei.Bytenr, Type: ExtentItemKey, Offset: ei.Length}
	}
	return key, b
}

// FreeSpaceInfo represents btrfs_free_space_info (8 bytes).
type FreeSpaceInfo struct {
	ExtentCount uint32
	Flags       uint32
}

func MarshalFreeSpaceInfo(info FreeSpaceInfo) []byte {
	b := make([]byte, FreeSpaceInfoSize)
	binary.LittleEndian.PutUint32(b[0:4], info.ExtentCount)
	binary.LittleEndian.PutUint32(b[4:8], info.Flags)
	return b
}

// DevExtent represents btrfs_dev_extent (48 bytes).
type DevExtent struct {
	ChunkTree      uint64
	ChunkObjectID  uint64
	ChunkOffset    uint64
	Length         uint64
	ChunkTreeUUID  [16]byte
}

func ParseDevExtent(b []byte) (DevExtent, error) {
	if len(b) < 48 {
		return DevExtent{}, fmt.Errorf("btrfs: dev_extent too short (%d)", len(b))
	}
	var de DevExtent
	de.ChunkTree = binary.LittleEndian.Uint64(b[0:8])
	de.ChunkObjectID = binary.LittleEndian.Uint64(b[8:16])
	de.ChunkOffset = binary.LittleEndian.Uint64(b[16:24])
	de.Length = binary.LittleEndian.Uint64(b[24:32])
	copy(de.ChunkTreeUUID[:], b[32:48])
	return de, nil
}

func MarshalDevExtent(de DevExtent) []byte {
	b := make([]byte, 48)
	binary.LittleEndian.PutUint64(b[0:8], de.ChunkTree)
	binary.LittleEndian.PutUint64(b[8:16], de.ChunkObjectID)
	binary.LittleEndian.PutUint64(b[16:24], de.ChunkOffset)
	binary.LittleEndian.PutUint64(b[24:32], de.Length)
	copy(b[32:48], de.ChunkTreeUUID[:])
	return b
}

// MarshalChunkItem serializes a ChunkItem into btrfs_chunk bytes.
func MarshalChunkItem(c ChunkItem) []byte {
	b := make([]byte, ChunkFixedSize+len(c.Stripes)*StripeSize)
	binary.LittleEndian.PutUint64(b[0x00:0x08], c.Length)
	binary.LittleEndian.PutUint64(b[0x08:0x10], c.Owner)
	binary.LittleEndian.PutUint64(b[0x10:0x18], c.StripeLen)
	binary.LittleEndian.PutUint64(b[0x18:0x20], c.Type)
	binary.LittleEndian.PutUint32(b[0x20:0x24], c.IOAlign)
	binary.LittleEndian.PutUint32(b[0x24:0x28], c.IOWidth)
	binary.LittleEndian.PutUint32(b[0x28:0x2c], c.SectorSize)
	binary.LittleEndian.PutUint16(b[0x2c:0x2e], uint16(len(c.Stripes)))
	binary.LittleEndian.PutUint16(b[0x2e:0x30], c.SubStripes)
	for i, s := range c.Stripes {
		off := ChunkFixedSize + i*StripeSize
		binary.LittleEndian.PutUint64(b[off:off+8], s.DevID)
		binary.LittleEndian.PutUint64(b[off+8:off+16], s.Offset)
		copy(b[off+16:off+32], s.DevUUID[:])
	}
	return b
}

// ParseKeyedExtentDataRef parses a standalone EXTENT_DATA_REF_KEY (178) item payload (28 bytes).
func ParseKeyedExtentDataRef(b []byte) (ExtentInlineRef, error) {
	if len(b) < ExtentDataRefSize {
		return ExtentInlineRef{}, fmt.Errorf("btrfs: keyed extent_data_ref too short (%d)", len(b))
	}
	return ExtentInlineRef{
		Type:         ExtentDataRefKey,
		DataRoot:     binary.LittleEndian.Uint64(b[0:8]),
		DataObjectID: binary.LittleEndian.Uint64(b[8:16]),
		DataOffset:   binary.LittleEndian.Uint64(b[16:24]),
		DataCount:    binary.LittleEndian.Uint32(b[24:28]),
	}, nil
}

func MarshalKeyedExtentDataRef(r ExtentInlineRef) []byte {
	b := make([]byte, ExtentDataRefSize)
	binary.LittleEndian.PutUint64(b[0:8], r.DataRoot)
	binary.LittleEndian.PutUint64(b[8:16], r.DataObjectID)
	binary.LittleEndian.PutUint64(b[16:24], r.DataOffset)
	binary.LittleEndian.PutUint32(b[24:28], r.DataCount)
	return b
}

func ParseKeyedSharedDataRef(b []byte) (uint32, error) {
	if len(b) < 4 {
		return 0, fmt.Errorf("btrfs: keyed shared_data_ref too short (%d)", len(b))
	}
	return binary.LittleEndian.Uint32(b[0:4]), nil
}

func MarshalKeyedSharedDataRef(count uint32) []byte {
	b := make([]byte, 4)
	binary.LittleEndian.PutUint32(b[0:4], count)
	return b
}
