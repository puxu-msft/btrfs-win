package btrfs

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"strings"
	"time"
)

// DiskKey represents btrfs_disk_key (17 bytes).
type DiskKey struct {
	ObjectID uint64
	Type     uint8
	Offset   uint64
}

func (k DiskKey) Compare(other DiskKey) int {
	if k.ObjectID < other.ObjectID {
		return -1
	}
	if k.ObjectID > other.ObjectID {
		return 1
	}
	if k.Type < other.Type {
		return -1
	}
	if k.Type > other.Type {
		return 1
	}
	if k.Offset < other.Offset {
		return -1
	}
	if k.Offset > other.Offset {
		return 1
	}
	return 0
}

func (k DiskKey) String() string {
	return fmt.Sprintf("(%d, %d, %d)", k.ObjectID, k.Type, k.Offset)
}

func ParseDiskKey(b []byte) DiskKey {
	return DiskKey{
		ObjectID: binary.LittleEndian.Uint64(b[0:8]),
		Type:     b[8],
		Offset:   binary.LittleEndian.Uint64(b[9:17]),
	}
}

func PutDiskKey(b []byte, k DiskKey) {
	binary.LittleEndian.PutUint64(b[0:8], k.ObjectID)
	b[8] = k.Type
	binary.LittleEndian.PutUint64(b[9:17], k.Offset)
}

// Timespec represents btrfs_timespec (12 bytes).
type Timespec struct {
	Sec  int64
	Nsec uint32
}

func (t Timespec) Time() time.Time {
	return time.Unix(t.Sec, int64(t.Nsec)).UTC()
}

func TimespecFromTime(tm time.Time) Timespec {
	return Timespec{
		Sec:  tm.Unix(),
		Nsec: uint32(tm.Nanosecond()),
	}
}

func ParseTimespec(b []byte) Timespec {
	return Timespec{
		Sec:  int64(binary.LittleEndian.Uint64(b[0:8])),
		Nsec: binary.LittleEndian.Uint32(b[8:12]),
	}
}

func PutTimespec(b []byte, t Timespec) {
	binary.LittleEndian.PutUint64(b[0:8], uint64(t.Sec))
	binary.LittleEndian.PutUint32(b[8:12], t.Nsec)
}

// DevItem represents btrfs_dev_item (98 bytes).
type DevItem struct {
	DevID       uint64
	TotalBytes  uint64
	BytesUsed   uint64
	IOAlign     uint32
	IOWidth     uint32
	SectorSize  uint32
	Type        uint64
	Generation  uint64
	StartOffset uint64
	DevGroup    uint32
	SeekSpeed   uint8
	Bandwidth   uint8
	UUID        [16]byte
	FSID        [16]byte
}

func ParseDevItem(b []byte) (DevItem, error) {
	if len(b) < DevItemSize {
		return DevItem{}, fmt.Errorf("btrfs: dev item too short (%d)", len(b))
	}
	var d DevItem
	d.DevID = binary.LittleEndian.Uint64(b[0x00:0x08])
	d.TotalBytes = binary.LittleEndian.Uint64(b[0x08:0x10])
	d.BytesUsed = binary.LittleEndian.Uint64(b[0x10:0x18])
	d.IOAlign = binary.LittleEndian.Uint32(b[0x18:0x1c])
	d.IOWidth = binary.LittleEndian.Uint32(b[0x1c:0x20])
	d.SectorSize = binary.LittleEndian.Uint32(b[0x20:0x24])
	d.Type = binary.LittleEndian.Uint64(b[0x24:0x2c])
	d.Generation = binary.LittleEndian.Uint64(b[0x2c:0x34])
	d.StartOffset = binary.LittleEndian.Uint64(b[0x34:0x3c])
	d.DevGroup = binary.LittleEndian.Uint32(b[0x3c:0x40])
	d.SeekSpeed = b[0x40]
	d.Bandwidth = b[0x41]
	copy(d.UUID[:], b[0x42:0x52])
	copy(d.FSID[:], b[0x52:0x62])
	return d, nil
}

func PutDevItem(b []byte, d DevItem) {
	binary.LittleEndian.PutUint64(b[0x00:0x08], d.DevID)
	binary.LittleEndian.PutUint64(b[0x08:0x10], d.TotalBytes)
	binary.LittleEndian.PutUint64(b[0x10:0x18], d.BytesUsed)
	binary.LittleEndian.PutUint32(b[0x18:0x1c], d.IOAlign)
	binary.LittleEndian.PutUint32(b[0x1c:0x20], d.IOWidth)
	binary.LittleEndian.PutUint32(b[0x20:0x24], d.SectorSize)
	binary.LittleEndian.PutUint64(b[0x24:0x2c], d.Type)
	binary.LittleEndian.PutUint64(b[0x2c:0x34], d.Generation)
	binary.LittleEndian.PutUint64(b[0x34:0x3c], d.StartOffset)
	binary.LittleEndian.PutUint32(b[0x3c:0x40], d.DevGroup)
	b[0x40] = d.SeekSpeed
	b[0x41] = d.Bandwidth
	copy(b[0x42:0x52], d.UUID[:])
	copy(b[0x52:0x62], d.FSID[:])
}

// RootBackup represents btrfs_root_backup (168 bytes).
type RootBackup struct {
	TreeRoot       uint64
	TreeRootGen    uint64
	ChunkRoot      uint64
	ChunkRootGen   uint64
	ExtentRoot     uint64
	ExtentRootGen  uint64
	FSRoot         uint64
	FSRootGen      uint64
	DevRoot        uint64
	DevRootGen     uint64
	CsumRoot       uint64
	CsumRootGen    uint64
	TotalBytes     uint64
	BytesUsed      uint64
	NumDevices     uint64
	Unused64       [4]uint64
	TreeRootLevel  uint8
	ChunkRootLevel uint8
	ExtentRootLevel uint8
	FSRootLevel    uint8
	DevRootLevel   uint8
	CsumRootLevel  uint8
	Unused8        [10]uint8
}

func ParseRootBackup(b []byte) RootBackup {
	var r RootBackup
	r.TreeRoot = binary.LittleEndian.Uint64(b[0x00:0x08])
	r.TreeRootGen = binary.LittleEndian.Uint64(b[0x08:0x10])
	r.ChunkRoot = binary.LittleEndian.Uint64(b[0x10:0x18])
	r.ChunkRootGen = binary.LittleEndian.Uint64(b[0x18:0x20])
	r.ExtentRoot = binary.LittleEndian.Uint64(b[0x20:0x28])
	r.ExtentRootGen = binary.LittleEndian.Uint64(b[0x28:0x30])
	r.FSRoot = binary.LittleEndian.Uint64(b[0x30:0x38])
	r.FSRootGen = binary.LittleEndian.Uint64(b[0x38:0x40])
	r.DevRoot = binary.LittleEndian.Uint64(b[0x40:0x48])
	r.DevRootGen = binary.LittleEndian.Uint64(b[0x48:0x50])
	r.CsumRoot = binary.LittleEndian.Uint64(b[0x50:0x58])
	r.CsumRootGen = binary.LittleEndian.Uint64(b[0x58:0x60])
	r.TotalBytes = binary.LittleEndian.Uint64(b[0x60:0x68])
	r.BytesUsed = binary.LittleEndian.Uint64(b[0x68:0x70])
	r.NumDevices = binary.LittleEndian.Uint64(b[0x70:0x78])
	for i := 0; i < 4; i++ {
		r.Unused64[i] = binary.LittleEndian.Uint64(b[0x78+i*8 : 0x80+i*8])
	}
	r.TreeRootLevel = b[0x98]
	r.ChunkRootLevel = b[0x99]
	r.ExtentRootLevel = b[0x9a]
	r.FSRootLevel = b[0x9b]
	r.DevRootLevel = b[0x9c]
	r.CsumRootLevel = b[0x9d]
	copy(r.Unused8[:], b[0x9e:0xa8])
	return r
}

func PutRootBackup(b []byte, r RootBackup) {
	binary.LittleEndian.PutUint64(b[0x00:0x08], r.TreeRoot)
	binary.LittleEndian.PutUint64(b[0x08:0x10], r.TreeRootGen)
	binary.LittleEndian.PutUint64(b[0x10:0x18], r.ChunkRoot)
	binary.LittleEndian.PutUint64(b[0x18:0x20], r.ChunkRootGen)
	binary.LittleEndian.PutUint64(b[0x20:0x28], r.ExtentRoot)
	binary.LittleEndian.PutUint64(b[0x28:0x30], r.ExtentRootGen)
	binary.LittleEndian.PutUint64(b[0x30:0x38], r.FSRoot)
	binary.LittleEndian.PutUint64(b[0x38:0x40], r.FSRootGen)
	binary.LittleEndian.PutUint64(b[0x40:0x48], r.DevRoot)
	binary.LittleEndian.PutUint64(b[0x48:0x50], r.DevRootGen)
	binary.LittleEndian.PutUint64(b[0x50:0x58], r.CsumRoot)
	binary.LittleEndian.PutUint64(b[0x58:0x60], r.CsumRootGen)
	binary.LittleEndian.PutUint64(b[0x60:0x68], r.TotalBytes)
	binary.LittleEndian.PutUint64(b[0x68:0x70], r.BytesUsed)
	binary.LittleEndian.PutUint64(b[0x70:0x78], r.NumDevices)
	for i := 0; i < 4; i++ {
		binary.LittleEndian.PutUint64(b[0x78+i*8:0x80+i*8], r.Unused64[i])
	}
	b[0x98] = r.TreeRootLevel
	b[0x99] = r.ChunkRootLevel
	b[0x9a] = r.ExtentRootLevel
	b[0x9b] = r.FSRootLevel
	b[0x9c] = r.DevRootLevel
	b[0x9d] = r.CsumRootLevel
	copy(b[0x9e:0xa8], r.Unused8[:])
}

// Superblock represents btrfs_super_block (4096 bytes).
type Superblock struct {
	Csum                [32]byte
	FSID                [16]byte
	Bytenr              uint64
	Flags               uint64
	Magic               [8]byte
	Generation          uint64
	Root                uint64
	ChunkRoot           uint64
	LogRoot             uint64
	LogRootTransID      uint64
	TotalBytes          uint64
	BytesUsed           uint64
	RootDirObjectID     uint64
	NumDevices          uint64
	SectorSize          uint32
	NodeSize            uint32
	UnusedLeafSize      uint32
	StripeSize          uint32
	SysChunkArraySize   uint32
	ChunkRootGeneration uint64
	CompatFlags         uint64
	CompatROFlags       uint64
	IncompatFlags       uint64
	CsumType            uint16
	RootLevel           uint8
	ChunkRootLevel      uint8
	LogRootLevel        uint8
	DevItem             DevItem
	Label               [256]byte
	CacheGeneration     uint64
	UUIDTreeGeneration  uint64
	MetadataUUID        [16]byte
	Reserved            [224]byte
	SysChunkArray       [2048]byte
	SuperRoots          [4]RootBackup
	RawTail             [565]byte // preserves bytes 0xdcb..0x1000 verbatim across rewrites
}

// EffectiveMetadataUUID returns MetadataUUID when INCOMPAT_METADATA_UUID is set, otherwise FSID.
func (sb *Superblock) EffectiveMetadataUUID() [16]byte {
	if sb.IncompatFlags&IncompatMetadataUUID != 0 {
		return sb.MetadataUUID
	}
	return sb.FSID
}

// LabelString returns the NUL-trimmed volume label.
func (sb *Superblock) LabelString() string {
	idx := bytes.IndexByte(sb.Label[:], 0)
	if idx < 0 {
		return string(sb.Label[:])
	}
	return string(sb.Label[:idx])
}

// FormatUUID formats a 16-byte UUID in canonical dashed lowercase form.
func FormatUUID(u [16]byte) string {
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", u[0:4], u[4:6], u[6:8], u[8:10], u[10:16])
}

// NewRandomUUID generates a random RFC 4122 version 4 UUID.
func NewRandomUUID() ([16]byte, error) {
	var u [16]byte
	if _, err := rand.Read(u[:]); err != nil {
		return u, err
	}
	u[6] = (u[6] & 0x0f) | 0x40
	u[8] = (u[8] & 0x3f) | 0x80
	return u, nil
}

// UUIDKey converts a 16-byte subvolume UUID to its UUID_TREE DiskKey.
func UUIDKey(u [16]byte) DiskKey {
	return DiskKey{
		ObjectID: binary.LittleEndian.Uint64(u[0:8]),
		Type:     UUIDKeySubvol,
		Offset:   binary.LittleEndian.Uint64(u[8:16]),
	}
}

// ParseSuperblock decodes and validates a 4096-byte superblock at physical offset expectedBytenr.
func ParseSuperblock(raw []byte, expectedBytenr uint64) (*Superblock, error) {
	if len(raw) != SuperblockSize {
		return nil, fmt.Errorf("btrfs: invalid superblock length %d", len(raw))
	}
	var sb Superblock
	copy(sb.Csum[:], raw[0x000:0x020])
	copy(sb.FSID[:], raw[0x020:0x030])
	sb.Bytenr = binary.LittleEndian.Uint64(raw[0x030:0x038])
	sb.Flags = binary.LittleEndian.Uint64(raw[0x038:0x040])
	copy(sb.Magic[:], raw[0x040:0x048])
	if sb.Magic != SuperblockMagic {
		return nil, fmt.Errorf("btrfs: invalid superblock magic %q", sb.Magic)
	}
	if sb.Bytenr != expectedBytenr {
		return nil, fmt.Errorf("btrfs: superblock bytenr mismatch: got %d want %d", sb.Bytenr, expectedBytenr)
	}

	sb.CsumType = binary.LittleEndian.Uint16(raw[0x0c4:0x0c6])
	if err := VerifyCsum(sb.CsumType, raw[0x020:SuperblockSize], sb.Csum[:]); err != nil {
		return nil, fmt.Errorf("btrfs: superblock at 0x%x: %w", expectedBytenr, err)
	}

	sb.Generation = binary.LittleEndian.Uint64(raw[0x048:0x050])
	sb.Root = binary.LittleEndian.Uint64(raw[0x050:0x058])
	sb.ChunkRoot = binary.LittleEndian.Uint64(raw[0x058:0x060])
	sb.LogRoot = binary.LittleEndian.Uint64(raw[0x060:0x068])
	sb.LogRootTransID = binary.LittleEndian.Uint64(raw[0x068:0x070])
	sb.TotalBytes = binary.LittleEndian.Uint64(raw[0x070:0x078])
	sb.BytesUsed = binary.LittleEndian.Uint64(raw[0x078:0x080])
	sb.RootDirObjectID = binary.LittleEndian.Uint64(raw[0x080:0x088])
	sb.NumDevices = binary.LittleEndian.Uint64(raw[0x088:0x090])
	sb.SectorSize = binary.LittleEndian.Uint32(raw[0x090:0x094])
	sb.NodeSize = binary.LittleEndian.Uint32(raw[0x094:0x098])
	sb.UnusedLeafSize = binary.LittleEndian.Uint32(raw[0x098:0x09c])
	sb.StripeSize = binary.LittleEndian.Uint32(raw[0x09c:0x0a0])
	sb.SysChunkArraySize = binary.LittleEndian.Uint32(raw[0x0a0:0x0a4])
	sb.ChunkRootGeneration = binary.LittleEndian.Uint64(raw[0x0a4:0x0ac])
	sb.CompatFlags = binary.LittleEndian.Uint64(raw[0x0ac:0x0b4])
	sb.CompatROFlags = binary.LittleEndian.Uint64(raw[0x0b4:0x0bc])
	sb.IncompatFlags = binary.LittleEndian.Uint64(raw[0x0bc:0x0c4])
	sb.RootLevel = raw[0x0c6]
	sb.ChunkRootLevel = raw[0x0c7]
	sb.LogRootLevel = raw[0x0c8]

	devItem, err := ParseDevItem(raw[0x0c9:0x12b])
	if err != nil {
		return nil, err
	}
	sb.DevItem = devItem
	copy(sb.Label[:], raw[0x12b:0x22b])
	sb.CacheGeneration = binary.LittleEndian.Uint64(raw[0x22b:0x233])
	sb.UUIDTreeGeneration = binary.LittleEndian.Uint64(raw[0x233:0x23b])
	copy(sb.MetadataUUID[:], raw[0x23b:0x24b])
	copy(sb.Reserved[:], raw[0x24b:0x32b])
	if sb.SysChunkArraySize > uint32(len(sb.SysChunkArray)) {
		return nil, fmt.Errorf("btrfs: sys_chunk_array_size too large: %d", sb.SysChunkArraySize)
	}
	copy(sb.SysChunkArray[:], raw[0x32b:0xb2b])
	for i := 0; i < 4; i++ {
		off := 0xb2b + i*RootBackupSize
		sb.SuperRoots[i] = ParseRootBackup(raw[off : off+RootBackupSize])
	}
	copy(sb.RawTail[:], raw[0xdcb:0x1000])

	if sb.SectorSize == 0 || (sb.SectorSize&(sb.SectorSize-1)) != 0 {
		return nil, fmt.Errorf("btrfs: invalid sectorsize %d", sb.SectorSize)
	}
	if sb.NodeSize < HeaderSize || (sb.NodeSize&(sb.NodeSize-1)) != 0 {
		return nil, fmt.Errorf("btrfs: invalid nodesize %d", sb.NodeSize)
	}
	return &sb, nil
}

// Marshal serializes the superblock for target physical offset bytenr and computes its checksum.
func (sb *Superblock) Marshal(bytenr uint64) ([]byte, error) {
	raw := make([]byte, SuperblockSize)
	copy(raw[0x020:0x030], sb.FSID[:])
	binary.LittleEndian.PutUint64(raw[0x030:0x038], bytenr)
	binary.LittleEndian.PutUint64(raw[0x038:0x040], sb.Flags)
	copy(raw[0x040:0x048], SuperblockMagic[:])
	binary.LittleEndian.PutUint64(raw[0x048:0x050], sb.Generation)
	binary.LittleEndian.PutUint64(raw[0x050:0x058], sb.Root)
	binary.LittleEndian.PutUint64(raw[0x058:0x060], sb.ChunkRoot)
	binary.LittleEndian.PutUint64(raw[0x060:0x068], sb.LogRoot)
	binary.LittleEndian.PutUint64(raw[0x068:0x070], sb.LogRootTransID)
	binary.LittleEndian.PutUint64(raw[0x070:0x078], sb.TotalBytes)
	binary.LittleEndian.PutUint64(raw[0x078:0x080], sb.BytesUsed)
	binary.LittleEndian.PutUint64(raw[0x080:0x088], sb.RootDirObjectID)
	binary.LittleEndian.PutUint64(raw[0x088:0x090], sb.NumDevices)
	binary.LittleEndian.PutUint32(raw[0x090:0x094], sb.SectorSize)
	binary.LittleEndian.PutUint32(raw[0x094:0x098], sb.NodeSize)
	binary.LittleEndian.PutUint32(raw[0x098:0x09c], sb.UnusedLeafSize)
	binary.LittleEndian.PutUint32(raw[0x09c:0x0a0], sb.StripeSize)
	binary.LittleEndian.PutUint32(raw[0x0a0:0x0a4], sb.SysChunkArraySize)
	binary.LittleEndian.PutUint64(raw[0x0a4:0x0ac], sb.ChunkRootGeneration)
	binary.LittleEndian.PutUint64(raw[0x0ac:0x0b4], sb.CompatFlags)
	binary.LittleEndian.PutUint64(raw[0x0b4:0x0bc], sb.CompatROFlags)
	binary.LittleEndian.PutUint64(raw[0x0bc:0x0c4], sb.IncompatFlags)
	binary.LittleEndian.PutUint16(raw[0x0c4:0x0c6], sb.CsumType)
	raw[0x0c6] = sb.RootLevel
	raw[0x0c7] = sb.ChunkRootLevel
	raw[0x0c8] = sb.LogRootLevel
	PutDevItem(raw[0x0c9:0x12b], sb.DevItem)
	copy(raw[0x12b:0x22b], sb.Label[:])
	binary.LittleEndian.PutUint64(raw[0x22b:0x233], sb.CacheGeneration)
	binary.LittleEndian.PutUint64(raw[0x233:0x23b], sb.UUIDTreeGeneration)
	copy(raw[0x23b:0x24b], sb.MetadataUUID[:])
	copy(raw[0x24b:0x32b], sb.Reserved[:])
	copy(raw[0x32b:0xb2b], sb.SysChunkArray[:])
	for i := 0; i < 4; i++ {
		off := 0xb2b + i*RootBackupSize
		PutRootBackup(raw[off:off+RootBackupSize], sb.SuperRoots[i])
	}
	copy(raw[0xdcb:0x1000], sb.RawTail[:])

	csum, _, err := ComputeCsum(sb.CsumType, raw[0x020:SuperblockSize])
	if err != nil {
		return nil, err
	}
	copy(raw[0x000:0x020], csum[:])
	return raw, nil
}

// Header represents btrfs_header (101 bytes).
type Header struct {
	Csum          [32]byte
	FSID          [16]byte
	Bytenr        uint64
	Flags         uint64
	ChunkTreeUUID [16]byte
	Generation    uint64
	Owner         uint64
	NrItems       uint32
	Level         uint8
}

func ParseHeader(b []byte) (Header, error) {
	if len(b) < HeaderSize {
		return Header{}, fmt.Errorf("btrfs: header too short (%d)", len(b))
	}
	var h Header
	copy(h.Csum[:], b[0x00:0x20])
	copy(h.FSID[:], b[0x20:0x30])
	h.Bytenr = binary.LittleEndian.Uint64(b[0x30:0x38])
	h.Flags = binary.LittleEndian.Uint64(b[0x38:0x40])
	copy(h.ChunkTreeUUID[:], b[0x40:0x50])
	h.Generation = binary.LittleEndian.Uint64(b[0x50:0x58])
	h.Owner = binary.LittleEndian.Uint64(b[0x58:0x60])
	h.NrItems = binary.LittleEndian.Uint32(b[0x60:0x64])
	h.Level = b[0x64]
	return h, nil
}

func PutHeader(b []byte, h Header) {
	copy(b[0x00:0x20], h.Csum[:])
	copy(b[0x20:0x30], h.FSID[:])
	binary.LittleEndian.PutUint64(b[0x30:0x38], h.Bytenr)
	binary.LittleEndian.PutUint64(b[0x38:0x40], h.Flags)
	copy(b[0x40:0x50], h.ChunkTreeUUID[:])
	binary.LittleEndian.PutUint64(b[0x50:0x58], h.Generation)
	binary.LittleEndian.PutUint64(b[0x58:0x60], h.Owner)
	binary.LittleEndian.PutUint32(b[0x60:0x64], h.NrItems)
	b[0x64] = h.Level
}

// ItemHeader represents btrfs_item (25 bytes) inside a leaf node.
type ItemHeader struct {
	Key    DiskKey
	Offset uint32
	Size   uint32
}

func ParseItemHeader(b []byte) ItemHeader {
	return ItemHeader{
		Key:    ParseDiskKey(b[0:17]),
		Offset: binary.LittleEndian.Uint32(b[17:21]),
		Size:   binary.LittleEndian.Uint32(b[21:25]),
	}
}

func PutItemHeader(b []byte, ih ItemHeader) {
	PutDiskKey(b[0:17], ih.Key)
	binary.LittleEndian.PutUint32(b[17:21], ih.Offset)
	binary.LittleEndian.PutUint32(b[21:25], ih.Size)
}

// KeyPtr represents btrfs_key_ptr (33 bytes) inside an internal node.
type KeyPtr struct {
	Key        DiskKey
	BlockPtr   uint64
	Generation uint64
}

func ParseKeyPtr(b []byte) KeyPtr {
	return KeyPtr{
		Key:        ParseDiskKey(b[0:17]),
		BlockPtr:   binary.LittleEndian.Uint64(b[17:25]),
		Generation: binary.LittleEndian.Uint64(b[25:33]),
	}
}

func PutKeyPtr(b []byte, kp KeyPtr) {
	PutDiskKey(b[0:17], kp.Key)
	binary.LittleEndian.PutUint64(b[17:25], kp.BlockPtr)
	binary.LittleEndian.PutUint64(b[25:33], kp.Generation)
}

// Stripe represents btrfs_stripe (32 bytes).
type Stripe struct {
	DevID   uint64
	Offset  uint64
	DevUUID [16]byte
}

// ChunkItem represents btrfs_chunk (48 + 32*NumStripes bytes).
type ChunkItem struct {
	Logical    uint64 // from key.offset
	Length     uint64
	Owner      uint64
	StripeLen  uint64
	Type       uint64
	IOAlign    uint32
	IOWidth    uint32
	SectorSize uint32
	NumStripes uint16
	SubStripes uint16
	Stripes    []Stripe
}

func ParseChunkItem(logical uint64, b []byte) (ChunkItem, int, error) {
	if len(b) < ChunkFixedSize {
		return ChunkItem{}, 0, fmt.Errorf("btrfs: chunk item too short (%d)", len(b))
	}
	c := ChunkItem{
		Logical:    logical,
		Length:     binary.LittleEndian.Uint64(b[0x00:0x08]),
		Owner:      binary.LittleEndian.Uint64(b[0x08:0x10]),
		StripeLen:  binary.LittleEndian.Uint64(b[0x10:0x18]),
		Type:       binary.LittleEndian.Uint64(b[0x18:0x20]),
		IOAlign:    binary.LittleEndian.Uint32(b[0x20:0x24]),
		IOWidth:    binary.LittleEndian.Uint32(b[0x24:0x28]),
		SectorSize: binary.LittleEndian.Uint32(b[0x28:0x2c]),
		NumStripes: binary.LittleEndian.Uint16(b[0x2c:0x2e]),
		SubStripes: binary.LittleEndian.Uint16(b[0x2e:0x30]),
	}
	totalLen := ChunkFixedSize + int(c.NumStripes)*StripeSize
	if len(b) < totalLen {
		return ChunkItem{}, 0, fmt.Errorf("btrfs: chunk item truncated for %d stripes (%d < %d)", c.NumStripes, len(b), totalLen)
	}
	c.Stripes = make([]Stripe, c.NumStripes)
	for i := 0; i < int(c.NumStripes); i++ {
		off := ChunkFixedSize + i*StripeSize
		c.Stripes[i].DevID = binary.LittleEndian.Uint64(b[off : off+8])
		c.Stripes[i].Offset = binary.LittleEndian.Uint64(b[off+8 : off+16])
		copy(c.Stripes[i].DevUUID[:], b[off+16:off+32])
	}
	return c, totalLen, nil
}

// InodeItem represents btrfs_inode_item (160 bytes).
type InodeItem struct {
	Generation uint64
	TransID    uint64
	Size       uint64
	NBytes     uint64
	BlockGroup uint64
	NLink      uint32
	UID        uint32
	GID        uint32
	Mode       uint32
	RDev       uint64
	Flags      uint64
	Sequence   uint64
	Reserved   [4]uint64
	ATime      Timespec
	CTime      Timespec
	MTime      Timespec
	OTime      Timespec
}

func ParseInodeItem(b []byte) (InodeItem, error) {
	if len(b) < InodeItemSize {
		return InodeItem{}, fmt.Errorf("btrfs: inode item too short (%d)", len(b))
	}
	var in InodeItem
	in.Generation = binary.LittleEndian.Uint64(b[0x00:0x08])
	in.TransID = binary.LittleEndian.Uint64(b[0x08:0x10])
	in.Size = binary.LittleEndian.Uint64(b[0x10:0x18])
	in.NBytes = binary.LittleEndian.Uint64(b[0x18:0x20])
	in.BlockGroup = binary.LittleEndian.Uint64(b[0x20:0x28])
	in.NLink = binary.LittleEndian.Uint32(b[0x28:0x2c])
	in.UID = binary.LittleEndian.Uint32(b[0x2c:0x30])
	in.GID = binary.LittleEndian.Uint32(b[0x30:0x34])
	in.Mode = binary.LittleEndian.Uint32(b[0x34:0x38])
	in.RDev = binary.LittleEndian.Uint64(b[0x38:0x40])
	in.Flags = binary.LittleEndian.Uint64(b[0x40:0x48])
	in.Sequence = binary.LittleEndian.Uint64(b[0x48:0x50])
	for i := 0; i < 4; i++ {
		in.Reserved[i] = binary.LittleEndian.Uint64(b[0x50+i*8 : 0x58+i*8])
	}
	in.ATime = ParseTimespec(b[0x70:0x7c])
	in.CTime = ParseTimespec(b[0x7c:0x88])
	in.MTime = ParseTimespec(b[0x88:0x94])
	in.OTime = ParseTimespec(b[0x94:0xa0])
	return in, nil
}

func MarshalInodeItem(in InodeItem) []byte {
	b := make([]byte, InodeItemSize)
	PutInodeItem(b, in)
	return b
}

func PutInodeItem(b []byte, in InodeItem) {
	binary.LittleEndian.PutUint64(b[0x00:0x08], in.Generation)
	binary.LittleEndian.PutUint64(b[0x08:0x10], in.TransID)
	binary.LittleEndian.PutUint64(b[0x10:0x18], in.Size)
	binary.LittleEndian.PutUint64(b[0x18:0x20], in.NBytes)
	binary.LittleEndian.PutUint64(b[0x20:0x28], in.BlockGroup)
	binary.LittleEndian.PutUint32(b[0x28:0x2c], in.NLink)
	binary.LittleEndian.PutUint32(b[0x2c:0x30], in.UID)
	binary.LittleEndian.PutUint32(b[0x30:0x34], in.GID)
	binary.LittleEndian.PutUint32(b[0x34:0x38], in.Mode)
	binary.LittleEndian.PutUint64(b[0x38:0x40], in.RDev)
	binary.LittleEndian.PutUint64(b[0x40:0x48], in.Flags)
	binary.LittleEndian.PutUint64(b[0x48:0x50], in.Sequence)
	for i := 0; i < 4; i++ {
		binary.LittleEndian.PutUint64(b[0x50+i*8:0x58+i*8], in.Reserved[i])
	}
	PutTimespec(b[0x70:0x7c], in.ATime)
	PutTimespec(b[0x7c:0x88], in.CTime)
	PutTimespec(b[0x88:0x94], in.MTime)
	PutTimespec(b[0x94:0xa0], in.OTime)
}

func (in InodeItem) IsDir() bool     { return (in.Mode & ModeTypeMask) == ModeDir }
func (in InodeItem) IsRegular() bool { return (in.Mode & ModeTypeMask) == ModeReg }
func (in InodeItem) IsSymlink() bool { return (in.Mode & ModeTypeMask) == ModeSymlink }

// RootItem represents btrfs_root_item (239 bytes v1, 439 bytes v2).
type RootItem struct {
	Inode        InodeItem
	Generation   uint64
	RootDirID    uint64
	Bytenr       uint64
	ByteLimit    uint64
	BytesUsed    uint64
	LastSnapshot uint64
	Flags        uint64
	Refs         uint32
	DropProgress DiskKey
	DropLevel    uint8
	Level        uint8

	// v2 fields
	IsV2         bool
	GenerationV2 uint64
	UUID         [16]byte
	ParentUUID   [16]byte
	ReceivedUUID [16]byte
	CTransID     uint64
	OTransID     uint64
	STransID     uint64
	RTransID     uint64
	CTime        Timespec
	OTime        Timespec
	STime        Timespec
	RTime        Timespec
	Reserved     [8]uint64
}

func ParseRootItem(b []byte) (RootItem, error) {
	if len(b) < RootItemSizeV1 {
		return RootItem{}, fmt.Errorf("btrfs: root item too short (%d)", len(b))
	}
	var r RootItem
	in, err := ParseInodeItem(b[0x000:0x0a0])
	if err != nil {
		return RootItem{}, err
	}
	r.Inode = in
	r.Generation = binary.LittleEndian.Uint64(b[0x0a0:0x0a8])
	r.RootDirID = binary.LittleEndian.Uint64(b[0x0a8:0x0b0])
	r.Bytenr = binary.LittleEndian.Uint64(b[0x0b0:0x0b8])
	r.ByteLimit = binary.LittleEndian.Uint64(b[0x0b8:0x0c0])
	r.BytesUsed = binary.LittleEndian.Uint64(b[0x0c0:0x0c8])
	r.LastSnapshot = binary.LittleEndian.Uint64(b[0x0c8:0x0d0])
	r.Flags = binary.LittleEndian.Uint64(b[0x0d0:0x0d8])
	r.Refs = binary.LittleEndian.Uint32(b[0x0d8:0x0dc])
	r.DropProgress = ParseDiskKey(b[0x0dc:0x0ed])
	r.DropLevel = b[0x0ed]
	r.Level = b[0x0ee]
	if len(b) >= RootItemSizeV2 {
		r.IsV2 = true
		r.GenerationV2 = binary.LittleEndian.Uint64(b[0x0ef:0x0f7])
		copy(r.UUID[:], b[0x0f7:0x107])
		copy(r.ParentUUID[:], b[0x107:0x117])
		copy(r.ReceivedUUID[:], b[0x117:0x127])
		r.CTransID = binary.LittleEndian.Uint64(b[0x127:0x12f])
		r.OTransID = binary.LittleEndian.Uint64(b[0x12f:0x137])
		r.STransID = binary.LittleEndian.Uint64(b[0x137:0x13f])
		r.RTransID = binary.LittleEndian.Uint64(b[0x13f:0x147])
		r.CTime = ParseTimespec(b[0x147:0x153])
		r.OTime = ParseTimespec(b[0x153:0x15f])
		r.STime = ParseTimespec(b[0x15f:0x16b])
		r.RTime = ParseTimespec(b[0x16b:0x177])
		for i := 0; i < 8; i++ {
			r.Reserved[i] = binary.LittleEndian.Uint64(b[0x177+i*8 : 0x17f+i*8])
		}
	}
	return r, nil
}

func MarshalRootItem(r RootItem) []byte {
	sz := RootItemSizeV1
	if r.IsV2 {
		sz = RootItemSizeV2
	}
	b := make([]byte, sz)
	PutInodeItem(b[0x000:0x0a0], r.Inode)
	binary.LittleEndian.PutUint64(b[0x0a0:0x0a8], r.Generation)
	binary.LittleEndian.PutUint64(b[0x0a8:0x0b0], r.RootDirID)
	binary.LittleEndian.PutUint64(b[0x0b0:0x0b8], r.Bytenr)
	binary.LittleEndian.PutUint64(b[0x0b8:0x0c0], r.ByteLimit)
	binary.LittleEndian.PutUint64(b[0x0c0:0x0c8], r.BytesUsed)
	binary.LittleEndian.PutUint64(b[0x0c8:0x0d0], r.LastSnapshot)
	binary.LittleEndian.PutUint64(b[0x0d0:0x0d8], r.Flags)
	binary.LittleEndian.PutUint32(b[0x0d8:0x0dc], r.Refs)
	PutDiskKey(b[0x0dc:0x0ed], r.DropProgress)
	b[0x0ed] = r.DropLevel
	b[0x0ee] = r.Level
	if r.IsV2 {
		binary.LittleEndian.PutUint64(b[0x0ef:0x0f7], r.GenerationV2)
		copy(b[0x0f7:0x107], r.UUID[:])
		copy(b[0x107:0x117], r.ParentUUID[:])
		copy(b[0x117:0x127], r.ReceivedUUID[:])
		binary.LittleEndian.PutUint64(b[0x127:0x12f], r.CTransID)
		binary.LittleEndian.PutUint64(b[0x12f:0x137], r.OTransID)
		binary.LittleEndian.PutUint64(b[0x137:0x13f], r.STransID)
		binary.LittleEndian.PutUint64(b[0x13f:0x147], r.RTransID)
		PutTimespec(b[0x147:0x153], r.CTime)
		PutTimespec(b[0x153:0x15f], r.OTime)
		PutTimespec(b[0x15f:0x16b], r.STime)
		PutTimespec(b[0x16b:0x177], r.RTime)
		for i := 0; i < 8; i++ {
			binary.LittleEndian.PutUint64(b[0x177+i*8:0x17f+i*8], r.Reserved[i])
		}
	}
	return b
}

// DirItem represents one btrfs_dir_item entry.
type DirItem struct {
	Location DiskKey
	TransID  uint64
	DataLen  uint16
	NameLen  uint16
	Type     uint8
	Name     string
	Data     []byte
}

// ParseDirItems parses one or more concatenated btrfs_dir_item entries from an item payload.
func ParseDirItems(b []byte) ([]DirItem, error) {
	var items []DirItem
	pos := 0
	for pos < len(b) {
		if pos+DirItemHdrSize > len(b) {
			return nil, fmt.Errorf("btrfs: truncated dir item at %d/%d", pos, len(b))
		}
		var di DirItem
		di.Location = ParseDiskKey(b[pos : pos+17])
		di.TransID = binary.LittleEndian.Uint64(b[pos+17 : pos+25])
		di.DataLen = binary.LittleEndian.Uint16(b[pos+25 : pos+27])
		di.NameLen = binary.LittleEndian.Uint16(b[pos+27 : pos+29])
		di.Type = b[pos+29]
		pos += DirItemHdrSize
		end := pos + int(di.NameLen) + int(di.DataLen)
		if end > len(b) {
			return nil, fmt.Errorf("btrfs: dir item name/data exceeds item size (%d > %d)", end, len(b))
		}
		di.Name = string(b[pos : pos+int(di.NameLen)])
		if di.DataLen > 0 {
			di.Data = append([]byte(nil), b[pos+int(di.NameLen):end]...)
		}
		pos = end
		items = append(items, di)
	}
	return items, nil
}

// MarshalDirItems encodes one or more DirItem records into a single B-tree item payload.
func MarshalDirItems(items []DirItem) []byte {
	total := 0
	for _, di := range items {
		total += DirItemHdrSize + len(di.Name) + len(di.Data)
	}
	out := make([]byte, total)
	pos := 0
	for _, di := range items {
		PutDiskKey(out[pos:pos+17], di.Location)
		binary.LittleEndian.PutUint64(out[pos+17:pos+25], di.TransID)
		binary.LittleEndian.PutUint16(out[pos+25:pos+27], uint16(len(di.Data)))
		binary.LittleEndian.PutUint16(out[pos+27:pos+29], uint16(len(di.Name)))
		out[pos+29] = di.Type
		pos += DirItemHdrSize
		copy(out[pos:], di.Name)
		pos += len(di.Name)
		copy(out[pos:], di.Data)
		pos += len(di.Data)
	}
	return out
}

// InodeRef represents one entry in an INODE_REF_KEY item.
type InodeRef struct {
	Index uint64
	Name  string
}

func ParseInodeRefs(b []byte) ([]InodeRef, error) {
	var refs []InodeRef
	pos := 0
	for pos < len(b) {
		if pos+InodeRefHdrSize > len(b) {
			return nil, fmt.Errorf("btrfs: truncated inode_ref at %d/%d", pos, len(b))
		}
		idx := binary.LittleEndian.Uint64(b[pos : pos+8])
		nameLen := int(binary.LittleEndian.Uint16(b[pos+8 : pos+10]))
		pos += InodeRefHdrSize
		if pos+nameLen > len(b) {
			return nil, fmt.Errorf("btrfs: inode_ref name exceeds item size")
		}
		refs = append(refs, InodeRef{Index: idx, Name: string(b[pos : pos+nameLen])})
		pos += nameLen
	}
	return refs, nil
}

func MarshalInodeRefs(refs []InodeRef) []byte {
	total := 0
	for _, r := range refs {
		total += InodeRefHdrSize + len(r.Name)
	}
	out := make([]byte, total)
	pos := 0
	for _, r := range refs {
		binary.LittleEndian.PutUint64(out[pos:pos+8], r.Index)
		binary.LittleEndian.PutUint16(out[pos+8:pos+10], uint16(len(r.Name)))
		pos += InodeRefHdrSize
		copy(out[pos:], r.Name)
		pos += len(r.Name)
	}
	return out
}

// InodeExtRef represents one entry in an INODE_EXTREF_KEY (13) item.
type InodeExtRef struct {
	ParentObjectID uint64
	Index          uint64
	Name           string
}

func ParseInodeExtRefs(b []byte) ([]InodeExtRef, error) {
	var refs []InodeExtRef
	pos := 0
	for pos < len(b) {
		if pos+InodeExtRefHdrSize > len(b) {
			return nil, fmt.Errorf("btrfs: truncated inode_extref at %d/%d", pos, len(b))
		}
		parent := binary.LittleEndian.Uint64(b[pos : pos+8])
		idx := binary.LittleEndian.Uint64(b[pos+8 : pos+16])
		nameLen := int(binary.LittleEndian.Uint16(b[pos+16 : pos+18]))
		pos += InodeExtRefHdrSize
		if pos+nameLen > len(b) {
			return nil, fmt.Errorf("btrfs: inode_extref name exceeds item size")
		}
		refs = append(refs, InodeExtRef{
			ParentObjectID: parent,
			Index:          idx,
			Name:           string(b[pos : pos+nameLen]),
		})
		pos += nameLen
	}
	return refs, nil
}

func MarshalInodeExtRefs(refs []InodeExtRef) []byte {
	total := 0
	for _, r := range refs {
		total += InodeExtRefHdrSize + len(r.Name)
	}
	out := make([]byte, total)
	pos := 0
	for _, r := range refs {
		binary.LittleEndian.PutUint64(out[pos:pos+8], r.ParentObjectID)
		binary.LittleEndian.PutUint64(out[pos+8:pos+16], r.Index)
		binary.LittleEndian.PutUint16(out[pos+16:pos+18], uint16(len(r.Name)))
		pos += InodeExtRefHdrSize
		copy(out[pos:], r.Name)
		pos += len(r.Name)
	}
	return out
}

// FileExtent represents btrfs_file_extent_item.
type FileExtent struct {
	FileOffset    uint64 // from key.offset
	Generation    uint64
	RamBytes      uint64
	Compression   uint8
	Encryption    uint8
	OtherEncoding uint16
	Type          uint8

	// Inline data (when Type == FileExtentInline)
	InlineData []byte

	// Regular / Prealloc fields (when Type == FileExtentReg || Type == FileExtentPrealloc)
	DiskBytenr   uint64
	DiskNumBytes uint64
	Offset       uint64
	NumBytes     uint64
}

func ParseFileExtent(fileOffset uint64, b []byte) (FileExtent, error) {
	if len(b) < FileExtentInlineOffset {
		return FileExtent{}, fmt.Errorf("btrfs: file extent item too short (%d)", len(b))
	}
	fe := FileExtent{
		FileOffset:    fileOffset,
		Generation:    binary.LittleEndian.Uint64(b[0x00:0x08]),
		RamBytes:      binary.LittleEndian.Uint64(b[0x08:0x10]),
		Compression:   b[0x10],
		Encryption:    b[0x11],
		OtherEncoding: binary.LittleEndian.Uint16(b[0x12:0x14]),
		Type:          b[0x14],
	}
	switch fe.Type {
	case FileExtentInline:
		fe.InlineData = append([]byte(nil), b[FileExtentInlineOffset:]...)
		fe.NumBytes = fe.RamBytes
	case FileExtentReg, FileExtentPrealloc:
		if len(b) < FileExtentRegSize {
			return FileExtent{}, fmt.Errorf("btrfs: regular file extent too short (%d)", len(b))
		}
		fe.DiskBytenr = binary.LittleEndian.Uint64(b[0x15:0x1d])
		fe.DiskNumBytes = binary.LittleEndian.Uint64(b[0x1d:0x25])
		fe.Offset = binary.LittleEndian.Uint64(b[0x25:0x2d])
		fe.NumBytes = binary.LittleEndian.Uint64(b[0x2d:0x35])
	default:
		return FileExtent{}, fmt.Errorf("btrfs: unknown file extent type %d", fe.Type)
	}
	return fe, nil
}

func MarshalFileExtent(fe FileExtent) []byte {
	if fe.Type == FileExtentInline {
		b := make([]byte, FileExtentInlineOffset+len(fe.InlineData))
		binary.LittleEndian.PutUint64(b[0x00:0x08], fe.Generation)
		binary.LittleEndian.PutUint64(b[0x08:0x10], fe.RamBytes)
		b[0x10] = fe.Compression
		b[0x11] = fe.Encryption
		binary.LittleEndian.PutUint16(b[0x12:0x14], fe.OtherEncoding)
		b[0x14] = fe.Type
		copy(b[FileExtentInlineOffset:], fe.InlineData)
		return b
	}
	b := make([]byte, FileExtentRegSize)
	binary.LittleEndian.PutUint64(b[0x00:0x08], fe.Generation)
	binary.LittleEndian.PutUint64(b[0x08:0x10], fe.RamBytes)
	b[0x10] = fe.Compression
	b[0x11] = fe.Encryption
	binary.LittleEndian.PutUint16(b[0x12:0x14], fe.OtherEncoding)
	b[0x14] = fe.Type
	binary.LittleEndian.PutUint64(b[0x15:0x1d], fe.DiskBytenr)
	binary.LittleEndian.PutUint64(b[0x1d:0x25], fe.DiskNumBytes)
	binary.LittleEndian.PutUint64(b[0x25:0x2d], fe.Offset)
	binary.LittleEndian.PutUint64(b[0x2d:0x35], fe.NumBytes)
	return b
}

// BlockGroupItem represents btrfs_block_group_item (24 bytes).
type BlockGroupItem struct {
	Start         uint64 // from key.objectid
	Length        uint64 // from key.offset
	Used          uint64
	ChunkObjectID uint64
	Flags         uint64
}

func ParseBlockGroupItem(key DiskKey, b []byte) (BlockGroupItem, error) {
	if len(b) < BlockGroupItemSize {
		return BlockGroupItem{}, fmt.Errorf("btrfs: block group item too short (%d)", len(b))
	}
	return BlockGroupItem{
		Start:         key.ObjectID,
		Length:        key.Offset,
		Used:          binary.LittleEndian.Uint64(b[0:8]),
		ChunkObjectID: binary.LittleEndian.Uint64(b[8:16]),
		Flags:         binary.LittleEndian.Uint64(b[16:24]),
	}, nil
}

func MarshalBlockGroupItem(bg BlockGroupItem) []byte {
	b := make([]byte, BlockGroupItemSize)
	binary.LittleEndian.PutUint64(b[0:8], bg.Used)
	binary.LittleEndian.PutUint64(b[8:16], bg.ChunkObjectID)
	binary.LittleEndian.PutUint64(b[16:24], bg.Flags)
	return b
}

// RootRef represents btrfs_root_ref / btrfs_root_backref (18 bytes + name).
type RootRef struct {
	DirID    uint64
	Sequence uint64
	Name     string
}

func ParseRootRef(b []byte) (RootRef, error) {
	if len(b) < 18 {
		return RootRef{}, fmt.Errorf("btrfs: root_ref too short (%d)", len(b))
	}
	nameLen := int(binary.LittleEndian.Uint16(b[16:18]))
	if 18+nameLen > len(b) {
		return RootRef{}, fmt.Errorf("btrfs: root_ref name exceeds item size")
	}
	return RootRef{
		DirID:    binary.LittleEndian.Uint64(b[0:8]),
		Sequence: binary.LittleEndian.Uint64(b[8:16]),
		Name:     string(b[18 : 18+nameLen]),
	}, nil
}

func MarshalRootRef(rr RootRef) []byte {
	b := make([]byte, 18+len(rr.Name))
	binary.LittleEndian.PutUint64(b[0:8], rr.DirID)
	binary.LittleEndian.PutUint64(b[8:16], rr.Sequence)
	binary.LittleEndian.PutUint16(b[16:18], uint16(len(rr.Name)))
	copy(b[18:], rr.Name)
	return b
}

// BlockGroupFlagsString formats block group type and profile flags cleanly.
func BlockGroupFlagsString(flags uint64) string {
	var parts []string
	if flags&BlockGroupData != 0 {
		parts = append(parts, "DATA")
	}
	if flags&BlockGroupMetadata != 0 {
		parts = append(parts, "METADATA")
	}
	if flags&BlockGroupSystem != 0 {
		parts = append(parts, "SYSTEM")
	}
	switch flags & BlockGroupProfileMask {
	case 0:
		parts = append(parts, "SINGLE")
	case BlockGroupDUP:
		parts = append(parts, "DUP")
	case BlockGroupRAID0:
		parts = append(parts, "RAID0")
	case BlockGroupRAID1:
		parts = append(parts, "RAID1")
	case BlockGroupRAID10:
		parts = append(parts, "RAID10")
	case BlockGroupRAID5:
		parts = append(parts, "RAID5")
	case BlockGroupRAID6:
		parts = append(parts, "RAID6")
	case BlockGroupRAID1C3:
		parts = append(parts, "RAID1C3")
	case BlockGroupRAID1C4:
		parts = append(parts, "RAID1C4")
	default:
		parts = append(parts, fmt.Sprintf("PROFILE(0x%x)", flags&BlockGroupProfileMask))
	}
	return strings.Join(parts, "|")
}
