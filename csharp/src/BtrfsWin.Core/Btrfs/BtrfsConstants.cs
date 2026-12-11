namespace BtrfsWin.Core.Btrfs;

public static class BtrfsConstants
{
    public const long SuperblockOffset0 = 0x10000;
    public const long SuperblockOffset1 = 0x4000000;
    public const long SuperblockOffset2 = 0x4000000000;
    public const int SuperblockSize = 4096;

    public static readonly long[] SuperblockOffsets = [SuperblockOffset0, SuperblockOffset1, SuperblockOffset2];
    public static ReadOnlySpan<byte> SuperblockMagic => "_BHRfS_M"u8;

    // Well-known tree and special object IDs
    public const ulong RootTreeObjectId = 1;
    public const ulong ExtentTreeObjectId = 2;
    public const ulong ChunkTreeObjectId = 3;
    public const ulong DevTreeObjectId = 4;
    public const ulong FsTreeObjectId = 5;
    public const ulong RootTreeDirObjectId = 6;
    public const ulong CsumTreeObjectId = 7;
    public const ulong QuotaTreeObjectId = 8;
    public const ulong UuidTreeObjectId = 9;
    public const ulong FreeSpaceTreeObjectId = 10;
    public const ulong BlockGroupTreeObjectId = 11;
    public const ulong RaidStripeTreeObjectId = 12;
    public const ulong DataRelocTreeObjectId = unchecked((ulong)-9L); // 0xfffffffffffffff7

    public const ulong DevItemsObjectId = 1;
    public const ulong DevStatsObjectId = 0;
    public const ulong EmptySubvolDirObjectId = 2;
    public const ulong FirstChunkTreeObjectId = 256;
    public const ulong FirstFreeObjectId = 256;
    public const ulong LastFreeObjectId = unchecked((ulong)-256L); // 0xffffffffffffff00

    public const ulong OrphanObjectId = unchecked((ulong)-5L); // 0xfffffffffffffffb
    public const ulong ExtentCsumObjectId = unchecked((ulong)-10L);
    public const ulong FreeSpaceObjectId = unchecked((ulong)-11L);

    // Item key types
    public const byte InodeItemKey = 1;
    public const byte InodeRefKey = 12;
    public const byte InodeExtRefKey = 13;
    public const byte XattrItemKey = 24;
    public const byte VerityDescItemKey = 36;
    public const byte VerityMerkleItemKey = 37;
    public const byte OrphanItemKey = 48;
    public const byte DirLogItemKey = 60;
    public const byte DirLogIndexKey = 72;
    public const byte DirItemKey = 84;
    public const byte DirIndexKey = 96;
    public const byte ExtentDataKey = 108;
    public const byte ExtentCsumKey = 128;
    public const byte RootItemKey = 132;
    public const byte RootBackrefKey = 144;
    public const byte RootRefKey = 156;
    public const byte ExtentItemKey = 168;
    public const byte MetadataItemKey = 169;
    public const byte ExtentOwnerRefKey = 172;
    public const byte TreeBlockRefKey = 176;
    public const byte ExtentDataRefKey = 178;
    public const byte SharedBlockRefKey = 182;
    public const byte SharedDataRefKey = 184;
    public const byte BlockGroupItemKey = 192;
    public const byte FreeSpaceInfoKey = 198;
    public const byte FreeSpaceExtentKey = 199;
    public const byte FreeSpaceBitmapKey = 200;
    public const byte DevExtentKey = 204;
    public const byte DevItemKey = 216;
    public const byte ChunkItemKey = 228;
    public const byte RaidStripeKey = 230;
    public const byte QgroupStatusKey = 240;
    public const byte QgroupInfoKey = 242;
    public const byte QgroupLimitKey = 244;
    public const byte QgroupRelationKey = 246;
    public const byte PersistentItemKey = 249;
    public const byte DevStatsKey = 249;
    public const byte UuidKeySubvol = 251;
    public const byte UuidKeyReceivedSubvol = 252;
    public const byte StringItemKey = 253;

    // RAID_STRIPE_TREE encoding values (linux/btrfs_tree.h)
    public const byte StripeRaid0 = 1;
    public const byte StripeRaid1 = 2;
    public const byte StripeDup = 3;
    public const byte StripeRaid10 = 4;
    public const byte StripeRaid5 = 5;
    public const byte StripeRaid6 = 6;
    public const byte StripeRaid1C3 = 7;
    public const byte StripeRaid1C4 = 8;

    // Checksum algorithms
    public const ushort CsumTypeCrc32c = 0;
    public const ushort CsumTypeXxHash = 1;
    public const ushort CsumTypeSha256 = 2;
    public const ushort CsumTypeBlake2 = 3;

    // Compression types
    public const byte CompressNone = 0;
    public const byte CompressZlib = 1;
    public const byte CompressLzo = 2;
    public const byte CompressZstd = 3;

    // File extent types
    public const byte FileExtentInline = 0;
    public const byte FileExtentReg = 1;
    public const byte FileExtentPrealloc = 2;

    // Directory entry file types
    public const byte FtUnknown = 0;
    public const byte FtRegFile = 1;
    public const byte FtDir = 2;
    public const byte FtChrDev = 3;
    public const byte FtBlkDev = 4;
    public const byte FtFifo = 5;
    public const byte FtSock = 6;
    public const byte FtSymlink = 7;
    public const byte FtXattr = 8;

    // POSIX mode bits
    public const uint ModeTypeMask = 0xF000; // 0170000
    public const uint ModeFifo = 0x1000;     // 0010000
    public const uint ModeChrDev = 0x2000;   // 0020000
    public const uint ModeDir = 0x4000;      // 0040000
    public const uint ModeBlkDev = 0x6000;   // 0060000
    public const uint ModeReg = 0x8000;      // 0100000
    public const uint ModeSymlink = 0xA000;  // 0120000
    public const uint ModeSock = 0xC000;     // 0140000

    // Block group / chunk flags
    public const ulong BlockGroupData = 1UL << 0;
    public const ulong BlockGroupSystem = 1UL << 1;
    public const ulong BlockGroupMetadata = 1UL << 2;
    public const ulong BlockGroupRaid0 = 1UL << 3;
    public const ulong BlockGroupRaid1 = 1UL << 4;
    public const ulong BlockGroupDup = 1UL << 5;
    public const ulong BlockGroupRaid10 = 1UL << 6;
    public const ulong BlockGroupRaid5 = 1UL << 7;
    public const ulong BlockGroupRaid6 = 1UL << 8;
    public const ulong BlockGroupRaid1C3 = 1UL << 9;
    public const ulong BlockGroupRaid1C4 = 1UL << 10;

    public const ulong BlockGroupTypeMask = BlockGroupData | BlockGroupSystem | BlockGroupMetadata;
    public const ulong BlockGroupProfileMask = BlockGroupRaid0 | BlockGroupRaid1 | BlockGroupDup |
        BlockGroupRaid10 | BlockGroupRaid5 | BlockGroupRaid6 | BlockGroupRaid1C3 | BlockGroupRaid1C4;

    // Superblock compat_ro_flags
    public const ulong CompatRoFreeSpaceTree = 1UL << 0;
    public const ulong CompatRoFreeSpaceTreeValid = 1UL << 1;
    public const ulong CompatRoVerity = 1UL << 2;
    public const ulong CompatRoBlockGroupTree = 1UL << 3;

    public const ulong SupportedCompatRoFlags =
        CompatRoFreeSpaceTree |
        CompatRoFreeSpaceTreeValid |
        CompatRoVerity |
        CompatRoBlockGroupTree;

    // Superblock incompat_flags
    public const ulong IncompatMixedBackref = 1UL << 0;
    public const ulong IncompatDefaultSubvol = 1UL << 1;
    public const ulong IncompatMixedGroups = 1UL << 2;
    public const ulong IncompatCompressLzo = 1UL << 3;
    public const ulong IncompatCompressZstd = 1UL << 4;
    public const ulong IncompatBigMetadata = 1UL << 5;
    public const ulong IncompatExtendedIref = 1UL << 6;
    public const ulong IncompatRaid56 = 1UL << 7;
    public const ulong IncompatSkinnyMetadata = 1UL << 8;
    public const ulong IncompatNoHoles = 1UL << 9;
    public const ulong IncompatMetadataUuid = 1UL << 10;
    public const ulong IncompatRaid1C34 = 1UL << 11;
    public const ulong IncompatZoned = 1UL << 12;
    public const ulong IncompatExtentTreeV2 = 1UL << 13;
    public const ulong IncompatRaidStripeTree = 1UL << 14;
    public const ulong IncompatSimpleQuota = 1UL << 16;

    public const ulong SupportedIncompatFlags =
        IncompatMixedBackref |
        IncompatDefaultSubvol |
        IncompatMixedGroups |
        IncompatCompressLzo |
        IncompatCompressZstd |
        IncompatBigMetadata |
        IncompatExtendedIref |
        IncompatRaid56 |
        IncompatSkinnyMetadata |
        IncompatNoHoles |
        IncompatMetadataUuid |
        IncompatRaid1C34 |
        IncompatZoned |
        IncompatRaidStripeTree |
        IncompatSimpleQuota;

    // Header / superblock flags
    public const ulong HeaderFlagWritten = 1UL << 0;
    public const ulong HeaderFlagReloc = 1UL << 1;
    public const ulong HeaderBackrefRev1 = 1UL << 56;

    // Inode flags (low 32 bits = flags, high 32 bits = ro_flags)
    public const ulong InodeNoDataSum = 1UL << 0;
    public const ulong InodeNoDataCow = 1UL << 1;
    public const ulong InodeReadOnly = 1UL << 2;
    public const ulong InodeNoCompress = 1UL << 3;
    public const ulong InodePrealloc = 1UL << 4;
    public const ulong InodeRoVerity = 1UL << 32;

    // Qgroup status & limit flags
    public const ulong QgroupStatusVersion = 1UL;
    public const ulong QgroupStatusFlagOn = 1UL << 0;
    public const ulong QgroupStatusFlagRescan = 1UL << 1;
    public const ulong QgroupStatusFlagInconsistent = 1UL << 2;
    public const ulong QgroupStatusFlagSimpleMode = 1UL << 3;
    public const ulong QgroupLimitMaxRfer = 1UL << 0;
    public const ulong QgroupLimitMaxExcl = 1UL << 1;

    // fs-verity constants
    public const byte FsVerityHashAlgSha256 = 1;
    public const int FsVerityDescriptorSize = 256;
    public const int BtrfsVerityDescItemSize = 25;

    // Root flags
    public const ulong RootSubvolReadOnly = 1UL << 0;

    // Extent item flags
    public const ulong ExtentFlagData = 1UL << 0;
    public const ulong ExtentFlagTreeBlock = 1UL << 1;
    public const ulong BlockFlagFullBackref = 1UL << 8;

    // Free space info flags
    public const uint FreeSpaceUsingBitmaps = 1u << 0;

    // On-disk structure sizes
    public const int HeaderSize = 101;
    public const int DiskKeySize = 17;
    public const int ItemSize = 25;
    public const int KeyPtrSize = 33;
    public const int DevItemSize = 98;
    public const int RootBackupSize = 168;
    public const int InodeItemSize = 160;
    public const int RootItemSizeV1 = 239;
    public const int RootItemSizeV2 = 439;
    public const int DirItemHdrSize = 30;
    public const int InodeRefHdrSize = 10;
    public const int InodeExtRefHdrSize = 18;
    public const int FileExtentInlineOffset = 21;
    public const int FileExtentRegSize = 53;
    public const int ChunkFixedSize = 48;
    public const int StripeSize = 32;
    public const int BlockGroupItemSize = 24;
    public const int ExtentItemSize = 24;
    public const int TreeBlockInfoSize = 18;
    public const int ExtentDataRefSize = 28;
    public const int FreeSpaceInfoSize = 8;
    public const int DevExtentSize = 48;
}
