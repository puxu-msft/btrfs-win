package btrfs

// Superblock physical byte offsets on a Btrfs device.
const (
	SuperblockOffset0 = 0x10000      // 64 KiB
	SuperblockOffset1 = 0x4000000    // 64 MiB
	SuperblockOffset2 = 0x4000000000 // 256 GiB
	SuperblockSize    = 4096
)

var SuperblockOffsets = [...]int64{
	SuperblockOffset0,
	SuperblockOffset1,
	SuperblockOffset2,
}

var SuperblockMagic = [8]byte{'_', 'B', 'H', 'R', 'f', 'S', '_', 'M'}

// Well-known tree and special object IDs.
const (
	RootTreeObjectID       uint64 = 1
	ExtentTreeObjectID     uint64 = 2
	ChunkTreeObjectID      uint64 = 3
	DevTreeObjectID        uint64 = 4
	FSTreeObjectID         uint64 = 5
	RootTreeDirObjectID    uint64 = 6
	CsumTreeObjectID       uint64 = 7
	QuotaTreeObjectID      uint64 = 8
	UUIDTreeObjectID       uint64 = 9
	FreeSpaceTreeObjectID  uint64 = 10
	BlockGroupTreeObjectID uint64 = 11
	RaidStripeTreeObjectID uint64 = 12

	DevItemsObjectID       uint64 = 1
	DevStatsObjectID       uint64 = 0
	FirstChunkTreeObjectID uint64 = 256
	FirstFreeObjectID      uint64 = 256
	LastFreeObjectID       uint64 = ^uint64(255) // 0xffffffffffffff00

	ExtentCsumObjectID uint64 = ^uint64(9)  // -10
	FreeSpaceObjectID  uint64 = ^uint64(10) // -11
)

// Item key types.
const (
	InodeItemKey      uint8 = 1
	InodeRefKey       uint8 = 12
	InodeExtRefKey    uint8 = 13
	XattrItemKey      uint8 = 24
	VerityDescItemKey uint8 = 36
	VerityMerkleItemKey uint8 = 37
	OrphanItemKey     uint8 = 48
	DirLogItemKey     uint8 = 60
	DirLogIndexKey    uint8 = 72
	DirItemKey        uint8 = 84
	DirIndexKey       uint8 = 96
	ExtentDataKey     uint8 = 108
	ExtentCsumKey     uint8 = 128
	RootItemKey       uint8 = 132
	RootBackrefKey    uint8 = 144
	RootRefKey        uint8 = 156
	ExtentItemKey     uint8 = 168
	MetadataItemKey   uint8 = 169
	ExtentOwnerRefKey uint8 = 172
	TreeBlockRefKey   uint8 = 176
	ExtentDataRefKey  uint8 = 178
	SharedBlockRefKey uint8 = 182
	SharedDataRefKey  uint8 = 184
	BlockGroupItemKey uint8 = 192
	FreeSpaceInfoKey  uint8 = 198
	FreeSpaceExtentKey uint8 = 199
	FreeSpaceBitmapKey uint8 = 200
	DevExtentKey      uint8 = 204
	DevItemKey        uint8 = 216
	ChunkItemKey      uint8 = 228
	RaidStripeKey     uint8 = 230
	QgroupStatusKey   uint8 = 240
	QgroupInfoKey     uint8 = 242
	QgroupLimitKey        uint8 = 244
	QgroupRelationKey     uint8 = 246
	PersistentItemKey     uint8 = 249
	DevStatsKey           uint8 = 249
	UUIDKeySubvol         uint8 = 251
	UUIDKeyReceivedSubvol uint8 = 252
	StringItemKey     uint8 = 253
)

// RAID_STRIPE_TREE encoding values (only used when reading legacy experimental 8-byte header items).
const (
	RaidStripeEncodingUnknown uint8 = 0
	RaidStripeEncodingRAID0   uint8 = 1
	RaidStripeEncodingRAID1   uint8 = 2
	RaidStripeEncodingDUP     uint8 = 3
	RaidStripeEncodingRAID10  uint8 = 4
	RaidStripeEncodingRAID5   uint8 = 5
	RaidStripeEncodingRAID6   uint8 = 6
	RaidStripeEncodingRAID1C3 uint8 = 7
	RaidStripeEncodingRAID1C4 uint8 = 8
)

const (
	// Linux 6.18 UAPI struct btrfs_stripe_extent is a bare flex array of 16-byte btrfs_raid_stride
	// entries starting at offset 0 (zero header bytes).
	RaidStripeHeaderSize       = 0
	RaidStripeLegacyHeaderSize = 8
	RaidStrideSize             = 16
)

// MaxCompressedExtentSize is the Btrfs maximum uncompressed size of one compressed extent (128 KiB).
const MaxCompressedExtentSize uint64 = 128 * 1024

// Checksum algorithms.
const (
	CsumTypeCRC32C uint16 = 0
	CsumTypeXXHash uint16 = 1
	CsumTypeSHA256 uint16 = 2
	CsumTypeBlake2 uint16 = 3
)

// Compression types.
const (
	CompressNone uint8 = 0
	CompressZlib uint8 = 1
	CompressLZO  uint8 = 2
	CompressZstd uint8 = 3
)

// File extent types.
const (
	FileExtentInline   uint8 = 0
	FileExtentReg      uint8 = 1
	FileExtentPrealloc uint8 = 2
)

// Directory entry file types (btrfs_dir_item.type).
const (
	FTUnknown uint8 = 0
	FTRegFile uint8 = 1
	FTDir     uint8 = 2
	FTChrDev  uint8 = 3
	FTBlkDev  uint8 = 4
	FTFifo    uint8 = 5
	FTSock    uint8 = 6
	FTSymlink uint8 = 7
	FTXattr   uint8 = 8
)

// POSIX mode bits (for inode.mode).
const (
	ModeTypeMask uint32 = 0o170000
	ModeFifo     uint32 = 0o010000
	ModeChrDev   uint32 = 0o020000
	ModeDir      uint32 = 0o040000
	ModeBlkDev   uint32 = 0o060000
	ModeReg      uint32 = 0o100000
	ModeSymlink  uint32 = 0o120000
	ModeSock     uint32 = 0o140000
)

// Block group / chunk flags.
const (
	BlockGroupData     uint64 = 1 << 0
	BlockGroupSystem   uint64 = 1 << 1
	BlockGroupMetadata uint64 = 1 << 2
	BlockGroupRAID0    uint64 = 1 << 3
	BlockGroupRAID1    uint64 = 1 << 4
	BlockGroupDUP      uint64 = 1 << 5
	BlockGroupRAID10   uint64 = 1 << 6
	BlockGroupRAID5    uint64 = 1 << 7
	BlockGroupRAID6    uint64 = 1 << 8
	BlockGroupRAID1C3  uint64 = 1 << 9
	BlockGroupRAID1C4  uint64 = 1 << 10

	BlockGroupTypeMask    uint64 = BlockGroupData | BlockGroupSystem | BlockGroupMetadata
	BlockGroupProfileMask uint64 = BlockGroupRAID0 | BlockGroupRAID1 | BlockGroupDUP |
		BlockGroupRAID10 | BlockGroupRAID5 | BlockGroupRAID6 | BlockGroupRAID1C3 | BlockGroupRAID1C4
)

// Superblock compat_ro_flags.
const (
	CompatROFreeSpaceTree      uint64 = 1 << 0
	CompatROFreeSpaceTreeValid uint64 = 1 << 1
	CompatROVerity             uint64 = 1 << 2
	CompatROBlockGroupTree     uint64 = 1 << 3

	CompatROSupportedMask uint64 = CompatROFreeSpaceTree | CompatROFreeSpaceTreeValid |
		CompatROVerity | CompatROBlockGroupTree
)

// Superblock incompat_flags.
const (
	IncompatMixedBackref   uint64 = 1 << 0
	IncompatDefaultSubvol  uint64 = 1 << 1
	IncompatMixedGroups    uint64 = 1 << 2
	IncompatCompressLZO    uint64 = 1 << 3
	IncompatCompressZstd   uint64 = 1 << 4
	IncompatBigMetadata    uint64 = 1 << 5
	IncompatExtendedIref   uint64 = 1 << 6
	IncompatRAID56         uint64 = 1 << 7
	IncompatSkinnyMetadata uint64 = 1 << 8
	IncompatNoHoles        uint64 = 1 << 9
	IncompatMetadataUUID   uint64 = 1 << 10
	IncompatRAID1C34       uint64 = 1 << 11
	IncompatZoned          uint64 = 1 << 12
	IncompatExtentTreeV2   uint64 = 1 << 13
	IncompatRAIDStripeTree uint64 = 1 << 14
	IncompatSimpleQuota    uint64 = 1 << 16

	IncompatSupportedMask uint64 = IncompatMixedBackref | IncompatDefaultSubvol |
		IncompatMixedGroups | IncompatCompressLZO | IncompatCompressZstd |
		IncompatBigMetadata | IncompatExtendedIref | IncompatRAID56 | IncompatSkinnyMetadata |
		IncompatNoHoles | IncompatMetadataUUID | IncompatRAID1C34 |
		IncompatZoned | IncompatRAIDStripeTree | IncompatSimpleQuota
)

// Header / superblock flags.
const (
	HeaderFlagWritten       uint64 = 1 << 0
	HeaderFlagReloc         uint64 = 1 << 1
	HeaderBackrefRev1       uint64 = 1 << 56
	SuperFlagSeeded         uint64 = 1 << 32
	SuperFlagMetadump       uint64 = 1 << 33
	SuperFlagMetadumpV2     uint64 = 1 << 34
	SuperFlagChangingFSID   uint64 = 1 << 35
	SuperFlagChangingFSIDV2 uint64 = 1 << 36
)

// Inode flags (low 32 bits = RW flags, high 32 bits = RO flags).
const (
	InodeNoDataSum  uint64 = 1 << 0
	InodeNoDataCow  uint64 = 1 << 1
	InodeReadOnly   uint64 = 1 << 2
	InodeNoCompress uint64 = 1 << 3
	InodePrealloc   uint64 = 1 << 4
	InodeROVerity   uint64 = 1 << 32
)

// Qgroup status flags (btrfs_qgroup_status_item.flags).
const (
	QgroupStatusFlagOn           uint64 = 1 << 0
	QgroupStatusFlagRescan       uint64 = 1 << 1
	QgroupStatusFlagInconsistent uint64 = 1 << 2
	QgroupStatusFlagSimpleMode   uint64 = 1 << 3
)

// Qgroup limit flags (btrfs_qgroup_limit_item.flags).
const (
	QgroupLimitMaxRfer uint64 = 1 << 0
	QgroupLimitMaxExcl uint64 = 1 << 1
	QgroupLimitRsvRfer uint64 = 1 << 2
	QgroupLimitRsvExcl uint64 = 1 << 3
)

const (
	QgroupStatusItemSize = 40
	QgroupInfoItemSize   = 40
	QgroupLimitItemSize  = 40
)

// Root flags.
const (
	RootSubvolReadOnly uint64 = 1 << 0
)

// Extent item flags.
const (
	ExtentFlagData      uint64 = 1 << 0
	ExtentFlagTreeBlock uint64 = 1 << 1
	BlockFlagFullBackref uint64 = 1 << 8
)

// Free space info flags.
const (
	FreeSpaceUsingBitmaps uint32 = 1 << 0
)

// On-disk structure sizes.
const (
	HeaderSize       = 101
	DiskKeySize      = 17
	ItemSize         = 25
	KeyPtrSize       = 33
	DevItemSize      = 98
	RootBackupSize   = 168
	InodeItemSize    = 160
	RootItemSizeV1   = 239
	RootItemSizeV2   = 439
	DirItemHdrSize   = 30
	InodeRefHdrSize  = 10
	InodeExtRefHdrSize = 18
	FileExtentInlineOffset = 21
	FileExtentRegSize      = 53
	ChunkFixedSize   = 48
	StripeSize       = 32
	BlockGroupItemSize = 24
	ExtentItemSize   = 24
	TreeBlockInfoSize = 18
	ExtentDataRefSize = 28
	FreeSpaceInfoSize = 8
)
