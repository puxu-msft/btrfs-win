#pragma once

#include <ntifs.h>
#include <ntdddisk.h>
#include <ntddstor.h>
#include <ntstrsafe.h>
#include <wdmsec.h>

/* Pool tags (little-endian 4-byte ASCII) */
#define BTRFS_TAG_VCB    'VrtB'
#define BTRFS_TAG_FCB    'FrtB'
#define BTRFS_TAG_CCB    'CrtB'
#define BTRFS_TAG_NODE   'NrtB'
#define BTRFS_TAG_CHUNK  'KrtB'
#define BTRFS_TAG_EXTENT 'ErtB'
#define BTRFS_TAG_BUF    'BrtB'
#define BTRFS_TAG_STR    'SrtB'
#define BTRFS_TAG_DIR    'DrtB'

/* Node type codes for FSRTL_ADVANCED_FCB_HEADER */
#define BTRFS_NODE_TYPE_VCB 0x4254
#define BTRFS_NODE_TYPE_FCB 0x4246
#define BTRFS_NODE_TYPE_CCB 0x4243

/* Device names & control IOCTL for privileged management */
#define BTRFSKM_DEVICE_NAME  L"\\Device\\BtrfsKm"
#define BTRFSKM_FS_DEV_NAME  L"\\Device\\BtrfsKmFs"
#define BTRFSKM_SYMLINK_NAME L"\\DosDevices\\BtrfsKm"

/* Mutating management IOCTLs require FILE_WRITE_DATA; queries require FILE_READ_DATA */
#define IOCTL_BTRFSKM_UNREGISTER \
    CTL_CODE(FILE_DEVICE_DISK_FILE_SYSTEM, 0x801, METHOD_BUFFERED, FILE_WRITE_DATA)
#define IOCTL_BTRFSKM_STATUS \
    CTL_CODE(FILE_DEVICE_DISK_FILE_SYSTEM, 0x802, METHOD_BUFFERED, FILE_READ_DATA)
#define IOCTL_BTRFSKM_SET_DEVDRV_MODE \
    CTL_CODE(FILE_DEVICE_DISK_FILE_SYSTEM, 0x803, METHOD_BUFFERED, FILE_WRITE_DATA)
#define IOCTL_BTRFSKM_GET_TELEMETRY \
    CTL_CODE(FILE_DEVICE_DISK_FILE_SYSTEM, 0x804, METHOD_BUFFERED, FILE_READ_DATA)

/* DevDrive experiment modes (strictly OFF by default) */
#define BTRFSKM_DEVDRV_MODE_OFF       0U
#define BTRFSKM_DEVDRV_MODE_BTRFS     1U
#define BTRFSKM_DEVDRV_MODE_REFS_ATTR 2U

#ifndef PERSISTENT_VOLUME_STATE_SHORT_NAME_CREATION_DISABLED
#define PERSISTENT_VOLUME_STATE_SHORT_NAME_CREATION_DISABLED (0x00000001UL)
#endif
#ifndef PERSISTENT_VOLUME_STATE_DEV_VOLUME
#define PERSISTENT_VOLUME_STATE_DEV_VOLUME                   (0x00002000UL)
#endif
#ifndef PERSISTENT_VOLUME_STATE_TRUSTED_VOLUME
#define PERSISTENT_VOLUME_STATE_TRUSTED_VOLUME               (0x00004000UL)
#endif

/* Windows 11 23H2+ FileFsGuidInformation (FS_INFORMATION_CLASS = 15) */
#define BTRFS_FILE_FS_GUID_INFORMATION_CLASS 15U

typedef struct _BTRFS_FILE_FS_GUID_INFORMATION {
    GUID FsGuid;
} BTRFS_FILE_FS_GUID_INFORMATION, *PBTRFS_FILE_FS_GUID_INFORMATION;
C_ASSERT(sizeof(BTRFS_FILE_FS_GUID_INFORMATION) == 16);

/*
 * Windows 11 / WS2025 IRP_MN_MOUNT_VOLUME output buffer (0x2C bytes)
 * consumed by FltMgr (FltpFsControlMountVolume) to apply DevDrive filter
 * attachment policy without requiring ReFS.
 */
typedef struct _BTRFS_MOUNT_VOLUME_OUTPUT {
    ULONG Reserved;
    ULONG ValidFlagsMask;
    ULONG PersistentVolumeFlags;
    GUID  VolumeGuid;
    GUID  FsGuid;
} BTRFS_MOUNT_VOLUME_OUTPUT, *PBTRFS_MOUNT_VOLUME_OUTPUT;
C_ASSERT(sizeof(BTRFS_MOUNT_VOLUME_OUTPUT) == 0x2C);

#ifndef _IO_VOLUME_DEVICE_TO_GUID_DECLARED
#define _IO_VOLUME_DEVICE_TO_GUID_DECLARED
NTKERNELAPI
NTSTATUS
IoVolumeDeviceToGuid(
    _In_  PVOID VolumeDeviceObject,
    _Out_ GUID* Guid
    );
#endif

#define BTRFSKM_TELEMETRY_RING_CAP 64U

#define BTRFSKM_EVT_FSCTL          1U
#define BTRFSKM_EVT_QUERY_VOL_INFO 2U
#define BTRFSKM_EVT_MOUNT          3U
#define BTRFSKM_EVT_DISMOUNT       4U

typedef struct _BTRFSKM_STATUS_INFO {
    ULONG Version;
    ULONG MountedVolumes;
    ULONG Registered;
    ULONG DeviceCount;
    ULONG ControlRefCount;
    ULONG ControlAttached;
    ULONG ExtraDevRefSum;
    ULONG ExtraDevAttached;
} BTRFSKM_STATUS_INFO, *PBTRFSKM_STATUS_INFO;

typedef struct _BTRFSKM_DEVDRV_CONFIG {
    ULONG Mode;
    ULONG ReservedFlags; /* Must be 0; per-volume trust is never set globally */
    ULONG ResetTelemetry;
    ULONG Reserved;
} BTRFSKM_DEVDRV_CONFIG, *PBTRFSKM_DEVDRV_CONFIG;

typedef struct _BTRFSKM_TELEMETRY_EVENT {
    ULONG Seq;
    ULONG Kind;
    ULONG Code;
    ULONG RequestorMode;
    ULONG Param1;
    ULONG Param2;
    ULONG Param3;
    LONG  Status;
} BTRFSKM_TELEMETRY_EVENT, *PBTRFSKM_TELEMETRY_EVENT;

typedef struct _BTRFSKM_TELEMETRY_SNAPSHOT {
    ULONG DevDriveMode;
    ULONG LastMountedTrusted;
    ULONG QueryPersistentCount;
    ULONG SetPersistentCount;
    ULONG LastQueryFlagMask;
    ULONG LastQueryReturnedFlags;
    ULONG LastSetFlagMask;
    ULONG LastSetVolumeFlags;
    ULONG TotalEvents;
    ULONG ReturnedEvents;
    BTRFSKM_TELEMETRY_EVENT Events[BTRFSKM_TELEMETRY_RING_CAP];
} BTRFSKM_TELEMETRY_SNAPSHOT, *PBTRFSKM_TELEMETRY_SNAPSHOT;

/* ===================== Btrfs On-Disk Constants ===================== */

#define BTRFS_SUPER_OFFSET_0   0x10000ULL
#define BTRFS_SUPER_OFFSET_1   0x4000000ULL
#define BTRFS_SUPER_SIZE       4096U
#define BTRFS_SUPER_MAGIC_U64  0x4D5F53665248425FULL /* "_BHRfS_M" LE */

#define BTRFS_ROOT_TREE_OBJECTID        1ULL
#define BTRFS_EXTENT_TREE_OBJECTID      2ULL
#define BTRFS_CHUNK_TREE_OBJECTID       3ULL
#define BTRFS_DEV_TREE_OBJECTID         4ULL
#define BTRFS_FS_TREE_OBJECTID          5ULL
#define BTRFS_ROOT_TREE_DIR_OBJECTID    6ULL
#define BTRFS_CSUM_TREE_OBJECTID        7ULL
#define BTRFS_FIRST_CHUNK_TREE_OBJECTID 256ULL
#define BTRFS_EXTENT_CSUM_OBJECTID      ((ULONGLONG)-10LL)
#define BTRFS_EMPTY_SUBVOL_DIR_OBJECTID 2ULL

#define BTRFS_INODE_ITEM_KEY   1U
#define BTRFS_INODE_REF_KEY    12U
#define BTRFS_DIR_ITEM_KEY     84U
#define BTRFS_DIR_INDEX_KEY    96U
#define BTRFS_EXTENT_DATA_KEY  108U
#define BTRFS_EXTENT_CSUM_KEY  128U
#define BTRFS_ROOT_ITEM_KEY    132U
#define BTRFS_ROOT_BACKREF_KEY 144U
#define BTRFS_CHUNK_ITEM_KEY   228U

#define BTRFS_CSUM_TYPE_CRC32C 0U

#define BTRFS_COMPRESS_NONE    0U

#define BTRFS_FILE_EXTENT_INLINE   0U
#define BTRFS_FILE_EXTENT_REG      1U
#define BTRFS_FILE_EXTENT_PREALLOC 2U

#define BTRFS_FT_UNKNOWN  0U
#define BTRFS_FT_REG_FILE 1U
#define BTRFS_FT_DIR      2U
#define BTRFS_FT_SYMLINK  7U

#define BTRFS_MODE_TYPE_MASK 0170000U
#define BTRFS_MODE_DIR       0040000U
#define BTRFS_MODE_REG       0100000U
#define BTRFS_MODE_SYMLINK   0120000U

#define BTRFS_INODE_NODATASUM (1ULL << 0)

#define BTRFS_BLOCK_GROUP_DATA      (1ULL << 0)
#define BTRFS_BLOCK_GROUP_SYSTEM    (1ULL << 1)
#define BTRFS_BLOCK_GROUP_METADATA  (1ULL << 2)
#define BTRFS_BLOCK_GROUP_RAID0     (1ULL << 3)
#define BTRFS_BLOCK_GROUP_RAID1     (1ULL << 4)
#define BTRFS_BLOCK_GROUP_DUP       (1ULL << 5)
#define BTRFS_BLOCK_GROUP_RAID10    (1ULL << 6)
#define BTRFS_BLOCK_GROUP_RAID5     (1ULL << 7)
#define BTRFS_BLOCK_GROUP_RAID6     (1ULL << 8)
#define BTRFS_BLOCK_GROUP_RAID1C3   (1ULL << 9)
#define BTRFS_BLOCK_GROUP_RAID1C4   (1ULL << 10)

#define BTRFS_BLOCK_GROUP_PROFILE_MASK ( \
    BTRFS_BLOCK_GROUP_RAID0   | BTRFS_BLOCK_GROUP_RAID1   | \
    BTRFS_BLOCK_GROUP_DUP     | BTRFS_BLOCK_GROUP_RAID10  | \
    BTRFS_BLOCK_GROUP_RAID5   | BTRFS_BLOCK_GROUP_RAID6   | \
    BTRFS_BLOCK_GROUP_RAID1C3 | BTRFS_BLOCK_GROUP_RAID1C4)

#define BTRFS_INCOMPAT_MIXED_BACKREF    (1ULL << 0)
#define BTRFS_INCOMPAT_DEFAULT_SUBVOL   (1ULL << 1)
#define BTRFS_INCOMPAT_MIXED_GROUPS     (1ULL << 2)
#define BTRFS_INCOMPAT_COMPRESS_LZO     (1ULL << 3)
#define BTRFS_INCOMPAT_COMPRESS_ZSTD    (1ULL << 4)
#define BTRFS_INCOMPAT_BIG_METADATA     (1ULL << 5)
#define BTRFS_INCOMPAT_EXTENDED_IREF    (1ULL << 6)
#define BTRFS_INCOMPAT_RAID56           (1ULL << 7)
#define BTRFS_INCOMPAT_SKINNY_METADATA  (1ULL << 8)
#define BTRFS_INCOMPAT_NO_HOLES         (1ULL << 9)
#define BTRFS_INCOMPAT_METADATA_UUID    (1ULL << 10)
#define BTRFS_INCOMPAT_RAID1C34         (1ULL << 11)
#define BTRFS_INCOMPAT_ZONED            (1ULL << 12)
#define BTRFS_INCOMPAT_EXTENT_TREE_V2   (1ULL << 13)
#define BTRFS_INCOMPAT_RAID_STRIPE_TREE (1ULL << 14)

/* Strict allowlist of incompat features supported by this read-only driver */
#define BTRFS_SUPPORTED_INCOMPAT ( \
    BTRFS_INCOMPAT_MIXED_BACKREF   | \
    BTRFS_INCOMPAT_DEFAULT_SUBVOL  | \
    BTRFS_INCOMPAT_MIXED_GROUPS    | \
    BTRFS_INCOMPAT_BIG_METADATA    | \
    BTRFS_INCOMPAT_EXTENDED_IREF   | \
    BTRFS_INCOMPAT_SKINNY_METADATA | \
    BTRFS_INCOMPAT_NO_HOLES        | \
    BTRFS_INCOMPAT_METADATA_UUID)

/* Memory and traversal safety budgets */
#define BTRFS_MAX_TREE_DEPTH         8U
#define BTRFS_NODE_CACHE_CAPACITY    256U
#define BTRFS_NODE_CACHE_HARD_LIMIT  384U
#define BTRFS_NODE_CACHE_BUCKETS     256U
#define BTRFS_FCB_HASH_BUCKETS       128U
#define BTRFS_MAX_CHUNKS             4096U
#define BTRFS_MAX_SUBVOLS            1024U
#define BTRFS_MAX_FILE_EXTENTS       65536U
#define BTRFS_MAX_READ_CHUNK_BYTES   (1024U * 1024U)
#define BTRFS_MAX_SEARCH_PATTERN_BYTES 4096U

/* ===================== Btrfs Packed On-Disk Structures ===================== */

#pragma pack(push, 1)

typedef struct _BTRFS_DISK_KEY {
    ULONGLONG ObjectId;
    UCHAR     Type;
    ULONGLONG Offset;
} BTRFS_DISK_KEY, *PBTRFS_DISK_KEY;
C_ASSERT(sizeof(BTRFS_DISK_KEY) == 17);

typedef struct _BTRFS_TIMESPEC {
    LONGLONG Sec;
    ULONG    Nsec;
} BTRFS_TIMESPEC, *PBTRFS_TIMESPEC;
C_ASSERT(sizeof(BTRFS_TIMESPEC) == 12);

typedef struct _BTRFS_DEV_ITEM {
    ULONGLONG DevId;
    ULONGLONG TotalBytes;
    ULONGLONG BytesUsed;
    ULONG     IoAlign;
    ULONG     IoWidth;
    ULONG     SectorSize;
    ULONGLONG Type;
    ULONGLONG Generation;
    ULONGLONG StartOffset;
    ULONG     DevGroup;
    UCHAR     SeekSpeed;
    UCHAR     Bandwidth;
    UCHAR     Uuid[16];
    UCHAR     Fsid[16];
} BTRFS_DEV_ITEM, *PBTRFS_DEV_ITEM;
C_ASSERT(sizeof(BTRFS_DEV_ITEM) == 98);

typedef struct _BTRFS_SUPER_BLOCK {
    UCHAR          Csum[32];              /* 0x000 */
    UCHAR          Fsid[16];              /* 0x020 */
    ULONGLONG      Bytenr;                /* 0x030 */
    ULONGLONG      Flags;                 /* 0x038 */
    ULONGLONG      Magic;                 /* 0x040 */
    ULONGLONG      Generation;            /* 0x048 */
    ULONGLONG      Root;                  /* 0x050 */
    ULONGLONG      ChunkRoot;             /* 0x058 */
    ULONGLONG      LogRoot;               /* 0x060 */
    ULONGLONG      LogRootTransId;        /* 0x068 */
    ULONGLONG      TotalBytes;            /* 0x070 */
    ULONGLONG      BytesUsed;             /* 0x078 */
    ULONGLONG      RootDirObjectId;       /* 0x080 */
    ULONGLONG      NumDevices;            /* 0x088 */
    ULONG          SectorSize;            /* 0x090 */
    ULONG          NodeSize;              /* 0x094 */
    ULONG          UnusedLeafSize;        /* 0x098 */
    ULONG          StripeSize;            /* 0x09C */
    ULONG          SysChunkArraySize;     /* 0x0A0 */
    ULONGLONG      ChunkRootGeneration;   /* 0x0A4 */
    ULONGLONG      CompatFlags;           /* 0x0AC */
    ULONGLONG      CompatRoFlags;         /* 0x0B4 */
    ULONGLONG      IncompatFlags;         /* 0x0BC */
    USHORT         CsumType;              /* 0x0C4 */
    UCHAR          RootLevel;             /* 0x0C6 */
    UCHAR          ChunkRootLevel;        /* 0x0C7 */
    UCHAR          LogRootLevel;          /* 0x0C8 */
    BTRFS_DEV_ITEM DevItem;               /* 0x0C9 .. 0x12A */
    CHAR           Label[256];            /* 0x12B .. 0x22A */
    ULONGLONG      CacheGeneration;       /* 0x22B */
    ULONGLONG      UuidTreeGeneration;    /* 0x233 */
    UCHAR          MetadataUuid[16];      /* 0x23B */
    UCHAR          Reserved[224];         /* 0x24B .. 0x32A */
    UCHAR          SysChunkArray[2048];   /* 0x32B .. 0xB2A */
    UCHAR          SuperRoots[672];       /* 0xB2B .. 0xDCA */
    UCHAR          Tail[565];             /* 0xDCB .. 0xFFF */
} BTRFS_SUPER_BLOCK, *PBTRFS_SUPER_BLOCK;
C_ASSERT(sizeof(BTRFS_SUPER_BLOCK) == 4096);
C_ASSERT(FIELD_OFFSET(BTRFS_SUPER_BLOCK, Magic) == 0x40);
C_ASSERT(FIELD_OFFSET(BTRFS_SUPER_BLOCK, CsumType) == 0xC4);
C_ASSERT(FIELD_OFFSET(BTRFS_SUPER_BLOCK, DevItem) == 0xC9);
C_ASSERT(FIELD_OFFSET(BTRFS_SUPER_BLOCK, Label) == 0x12B);
C_ASSERT(FIELD_OFFSET(BTRFS_SUPER_BLOCK, MetadataUuid) == 0x23B);
C_ASSERT(FIELD_OFFSET(BTRFS_SUPER_BLOCK, SysChunkArray) == 0x32B);

typedef struct _BTRFS_HEADER {
    UCHAR     Csum[32];
    UCHAR     Fsid[16];
    ULONGLONG Bytenr;
    ULONGLONG Flags;
    UCHAR     ChunkTreeUuid[16];
    ULONGLONG Generation;
    ULONGLONG Owner;
    ULONG     NrItems;
    UCHAR     Level;
} BTRFS_HEADER, *PBTRFS_HEADER;
C_ASSERT(sizeof(BTRFS_HEADER) == 101);

typedef struct _BTRFS_ITEM {
    BTRFS_DISK_KEY Key;
    ULONG          Offset;
    ULONG          Size;
} BTRFS_ITEM, *PBTRFS_ITEM;
C_ASSERT(sizeof(BTRFS_ITEM) == 25);

typedef struct _BTRFS_KEY_PTR {
    BTRFS_DISK_KEY Key;
    ULONGLONG      BlockPtr;
    ULONGLONG      Generation;
} BTRFS_KEY_PTR, *PBTRFS_KEY_PTR;
C_ASSERT(sizeof(BTRFS_KEY_PTR) == 33);

typedef struct _BTRFS_STRIPE {
    ULONGLONG DevId;
    ULONGLONG Offset;
    UCHAR     DevUuid[16];
} BTRFS_STRIPE, *PBTRFS_STRIPE;
C_ASSERT(sizeof(BTRFS_STRIPE) == 32);

typedef struct _BTRFS_CHUNK_RAW {
    ULONGLONG Length;
    ULONGLONG Owner;
    ULONGLONG StripeLen;
    ULONGLONG Type;
    ULONG     IoAlign;
    ULONG     IoWidth;
    ULONG     SectorSize;
    USHORT    NumStripes;
    USHORT    SubStripes;
} BTRFS_CHUNK_RAW, *PBTRFS_CHUNK_RAW;
C_ASSERT(sizeof(BTRFS_CHUNK_RAW) == 48);

typedef struct _BTRFS_INODE_ITEM {
    ULONGLONG      Generation;
    ULONGLONG      TransId;
    ULONGLONG      Size;
    ULONGLONG      NBytes;
    ULONGLONG      BlockGroup;
    ULONG          NLink;
    ULONG          Uid;
    ULONG          Gid;
    ULONG          Mode;
    ULONGLONG      RDev;
    ULONGLONG      Flags;
    ULONGLONG      Sequence;
    ULONGLONG      Reserved[4];
    BTRFS_TIMESPEC ATime;
    BTRFS_TIMESPEC CTime;
    BTRFS_TIMESPEC MTime;
    BTRFS_TIMESPEC OTime;
} BTRFS_INODE_ITEM, *PBTRFS_INODE_ITEM;
C_ASSERT(sizeof(BTRFS_INODE_ITEM) == 160);

typedef struct _BTRFS_ROOT_ITEM_V1 {
    BTRFS_INODE_ITEM Inode;
    ULONGLONG        Generation;
    ULONGLONG        RootDirId;
    ULONGLONG        Bytenr;
    ULONGLONG        ByteLimit;
    ULONGLONG        BytesUsed;
    ULONGLONG        LastSnapshot;
    ULONGLONG        Flags;
    ULONG            Refs;
    BTRFS_DISK_KEY   DropProgress;
    UCHAR            DropLevel;
    UCHAR            Level;
} BTRFS_ROOT_ITEM_V1, *PBTRFS_ROOT_ITEM_V1;
C_ASSERT(sizeof(BTRFS_ROOT_ITEM_V1) == 239);

typedef struct _BTRFS_DIR_ITEM {
    BTRFS_DISK_KEY Location;
    ULONGLONG      TransId;
    USHORT         DataLen;
    USHORT         NameLen;
    UCHAR          Type;
} BTRFS_DIR_ITEM, *PBTRFS_DIR_ITEM;
C_ASSERT(sizeof(BTRFS_DIR_ITEM) == 30);

typedef struct _BTRFS_FILE_EXTENT_HEAD {
    ULONGLONG Generation;
    ULONGLONG RamBytes;
    UCHAR     Compression;
    UCHAR     Encryption;
    USHORT    OtherEncoding;
    UCHAR     Type;
} BTRFS_FILE_EXTENT_HEAD, *PBTRFS_FILE_EXTENT_HEAD;
C_ASSERT(sizeof(BTRFS_FILE_EXTENT_HEAD) == 21);

typedef struct _BTRFS_FILE_EXTENT_REG_ITEM {
    BTRFS_FILE_EXTENT_HEAD Head;
    ULONGLONG              DiskBytenr;
    ULONGLONG              DiskNumBytes;
    ULONGLONG              Offset;
    ULONGLONG              NumBytes;
} BTRFS_FILE_EXTENT_REG_ITEM, *PBTRFS_FILE_EXTENT_REG_ITEM;
C_ASSERT(sizeof(BTRFS_FILE_EXTENT_REG_ITEM) == 53);

#pragma pack(pop)

/* ===================== In-Memory Kernel Structures ===================== */

typedef struct _BTRFS_CHUNK_ENTRY {
    ULONGLONG Logical;
    ULONGLONG Length;
    ULONGLONG Type;
    ULONG     NumStripes;
    ULONGLONG PhysicalOffsets[2]; /* SINGLE (1) or DUP (2) */
} BTRFS_CHUNK_ENTRY, *PBTRFS_CHUNK_ENTRY;

typedef struct _BTRFS_SUBVOL_ENTRY {
    ULONGLONG SubvolId;
    ULONGLONG RootBytenr;
    ULONGLONG RootDirId;
    UCHAR     RootLevel;
} BTRFS_SUBVOL_ENTRY, *PBTRFS_SUBVOL_ENTRY;

typedef struct _BTRFS_NODE_CACHE_ENTRY {
    LIST_ENTRY HashLink;
    LIST_ENTRY LruLink;
    ULONGLONG  Logical;
    LONG       RefCount;
    ULONG      NodeSize;
    PUCHAR     Data; /* NodeSize validated raw bytes */
} BTRFS_NODE_CACHE_ENTRY, *PBTRFS_NODE_CACHE_ENTRY;

typedef struct _BTRFS_CACHED_EXTENT {
    ULONGLONG FileOffset;
    ULONGLONG NumBytes;
    ULONGLONG RamBytes;
    ULONGLONG DiskBytenr;
    ULONGLONG DiskNumBytes;
    ULONGLONG ExtentOffset;
    UCHAR     Type;
    UCHAR     Compression;
    ULONG     InlineDataLen;
    PUCHAR    InlineData; /* allocated only for inline extents */
} BTRFS_CACHED_EXTENT, *PBTRFS_CACHED_EXTENT;

typedef struct _BTRFS_DIR_ENUM_ITEM {
    ULONGLONG Ino;
    ULONGLONG SubvolId;
    ULONGLONG DirIndex;
    ULONGLONG Size;
    ULONGLONG NBytes;
    ULONG     FileAttributes;
    LARGE_INTEGER CreationTime;
    LARGE_INTEGER LastAccessTime;
    LARGE_INTEGER LastWriteTime;
    LARGE_INTEGER ChangeTime;
    UNICODE_STRING Name; /* Buffer allocated from BTRFS_TAG_DIR */
} BTRFS_DIR_ENUM_ITEM, *PBTRFS_DIR_ENUM_ITEM;

struct _BTRFS_VCB;
struct _BTRFS_FCB;

typedef struct _BTRFS_FCB {
    /* MUST be the first field for Cache Manager / FsRtl compatibility */
    FSRTL_ADVANCED_FCB_HEADER Header;
    FAST_MUTEX                FastMutex;
    ERESOURCE                 MainResource;
    ERESOURCE                 PagingIoResource;
    SECTION_OBJECT_POINTERS   SectionObjectPointers;
    FILE_LOCK                 FileLock;

    struct _BTRFS_VCB*        Vcb;
    LIST_ENTRY                VcbListLink;
    LIST_ENTRY                HashLink;

    ULONGLONG                 SubvolId;
    ULONGLONG                 Ino;
    BTRFS_INODE_ITEM          Inode;
    BOOLEAN                   IsVolumeFcb;
    BOOLEAN                   IsDirectory;
    ULONG                     FileAttributes;

    LARGE_INTEGER             CreationTime;
    LARGE_INTEGER             LastAccessTime;
    LARGE_INTEGER             LastWriteTime;
    LARGE_INTEGER             ChangeTime;

    UNICODE_STRING            FullPath; /* e.g. L"\\bench\\seq32m.bin" */

    volatile LONG             RefCount;
    volatile LONG             OpenCount;

    /* Lazily populated extent map for regular files (O(log E) reads) */
    ERESOURCE                 ExtentLock;
    BOOLEAN                   ExtentsLoaded;
    ULONG                     ExtentCount;
    PBTRFS_CACHED_EXTENT      Extents;
} BTRFS_FCB, *PBTRFS_FCB;

typedef struct _BTRFS_CCB {
    USHORT               NodeTypeCode;
    USHORT               NodeByteSize;
    PBTRFS_FCB           Fcb;

    /* Streaming directory enumeration cursor (O(1) memory per open handle) */
    ERESOURCE            DirLock;
    BOOLEAN              DirQueryStarted;
    BOOLEAN              HasWildCard;
    BOOLEAN              ExactLookupMode;
    UNICODE_STRING       SearchPattern;      /* Uppercase pattern in PagedPool */
    ULONG                DirPhase;           /* 0='.', 1='..', 2=DIR_INDEX stream, 3=EOF */
    ULONGLONG            NextBtrfsDirIndex;  /* Next Btrfs DIR_INDEX key offset */
} BTRFS_CCB, *PBTRFS_CCB;

typedef struct _BTRFS_VCB {
    USHORT             NodeTypeCode;
    USHORT             NodeByteSize;

    LIST_ENTRY         GlobalListLink;
    PDEVICE_OBJECT     VolumeDeviceObject;
    PDEVICE_OBJECT     TargetDeviceObject;
    PDEVICE_OBJECT     RealDeviceObject;
    PVPB               Vpb;

    ERESOURCE          VcbResource;
    EX_RUNDOWN_REF     VcbRundown;
    volatile LONG      RundownStarted;
    volatile LONG      RundownDone;
    KEVENT             RundownCompletedEvent;
    BOOLEAN            Dismounted;

    /* Exclusive volume lock state (FSCTL_LOCK_VOLUME / FSCTL_UNLOCK_VOLUME) */
    BOOLEAN            VolumeLocked;
    PFILE_OBJECT       LockFileObject;

    ULONGLONG          DiskSize;
    ULONG              DeviceSectorSize;
    ULONG              SectorSize;
    ULONG              NodeSize;
    ULONGLONG          TotalBytes;
    ULONGLONG          BytesUsed;
    ULONGLONG          DevId;
    UCHAR              Fsid[16];
    UCHAR              EffectiveMetadataUuid[16];
    ULONG              SerialNumber;
    UNICODE_STRING     VolumeLabel;

    /* System trees */
    ULONGLONG          RootTreeBytenr;
    ULONGLONG          ChunkTreeBytenr;
    ULONGLONG          CsumTreeBytenr;
    ULONGLONG          DefaultSubvolId;

    /* Subvolumes */
    ULONG              SubvolCount;
    ULONG              SubvolCapacity;
    PBTRFS_SUBVOL_ENTRY Subvols;

    /* Sorted Chunk array */
    ULONG              ChunkCount;
    ULONG              ChunkCapacity;
    PBTRFS_CHUNK_ENTRY Chunks;

    /* Node LRU cache (protected by NodeCacheResource) */
    ERESOURCE          NodeCacheResource;
    LIST_ENTRY         NodeHashBuckets[BTRFS_NODE_CACHE_BUCKETS];
    LIST_ENTRY         NodeLruList;
    ULONG              NodeCacheCount;

    /* Fast lockless 4 KiB bounce-buffer lookaside list for random I/O */
    NPAGED_LOOKASIDE_LIST SectorBufLookaside;
    BOOLEAN               LookasideInitialized;

    /* FCB table (protected by FcbTableLock) */
    FAST_MUTEX         FcbTableLock;
    LIST_ENTRY         FcbList;
    LIST_ENTRY         FcbHashBuckets[BTRFS_FCB_HASH_BUCKETS];
    PBTRFS_FCB         VolumeFcb;
    PBTRFS_FCB         RootFcb;

    volatile LONG      OpenHandleCount;
    volatile LONG      FcbRefTotal;

    /* Experimental DevDrive volume state (0 = OFF by default; trust is strictly per-volume) */
    ULONG              DevDriveMode;
    ULONG              PersistentVolumeFlags;
    GUID               VolumeGuid;
    BOOLEAN            HasVolumeGuid;
} BTRFS_VCB, *PBTRFS_VCB;

/* ===================== Global Driver State ===================== */

extern PDRIVER_OBJECT          g_DriverObject;
extern PDEVICE_OBJECT          g_ControlDevice;
extern PDEVICE_OBJECT          g_FsDevice;
extern FAST_MUTEX              g_GlobalLock;
extern LIST_ENTRY              g_VcbList;
extern ULONG                   g_MountedVolumeCount;
extern BOOLEAN                 g_FsRegistered;
extern ULONG                   g_DevDriveMode;
extern CACHE_MANAGER_CALLBACKS g_CacheManagerCallbacks;
extern FAST_IO_DISPATCH        g_FastIoDispatch;

#define BTRFS_IS_NON_VOLUME_DEVICE(dev) ((dev) == g_ControlDevice || (dev) == g_FsDevice)

/* ===================== Function Prototypes ===================== */

/* driver.c telemetry */
VOID BtrfsRecordTelemetry(
    _In_ ULONG    Kind,
    _In_ ULONG    Code,
    _In_ ULONG    RequestorMode,
    _In_ ULONG    Param1,
    _In_ ULONG    Param2,
    _In_ ULONG    Param3,
    _In_ NTSTATUS Status);

/* crc32c.c */
VOID      BtrfsCrc32cInit(VOID);
ULONG     BtrfsCrc32c(ULONG InitialCrc, const UCHAR* Data, SIZE_T Length);
ULONG     BtrfsCrc32cBtrfs(const UCHAR* Data, SIZE_T Length);
ULONGLONG BtrfsNameHash(const CHAR* Name, SIZE_T Length);

/* btrfs_engine.c */
NTSTATUS BtrfsQueryDiskGeometry(
    _In_  PDEVICE_OBJECT TargetDevice,
    _Out_ PULONGLONG     DiskSize,
    _Out_ PULONG         BytesPerSector);

NTSTATUS BtrfsReadDevice(
    _In_ PDEVICE_OBJECT TargetDevice,
    _In_ ULONG          DeviceSectorSize,
    _In_ ULONGLONG      Offset,
    _Out_writes_bytes_(Length) PVOID Buffer,
    _In_ ULONG          Length);

NTSTATUS BtrfsMountParseVolume(
    _Inout_ PBTRFS_VCB Vcb);

VOID BtrfsFreeVolumeEngine(
    _Inout_ PBTRFS_VCB Vcb);

NTSTATUS BtrfsVerifySuperblockStillMatches(
    _In_ PBTRFS_VCB Vcb);

typedef NTSTATUS (*BTRFS_SCAN_CALLBACK)(
    _In_ const BTRFS_DISK_KEY* Key,
    _In_reads_bytes_(DataLen) const UCHAR* Data,
    _In_ ULONG DataLen,
    _In_opt_ PVOID Context,
    _Out_ PBOOLEAN StopScan);

NTSTATUS BtrfsTreeSearchExact(
    _In_  PBTRFS_VCB            Vcb,
    _In_  ULONGLONG             RootBytenr,
    _In_  const BTRFS_DISK_KEY* Target,
    _Out_ PUCHAR*               OutData,
    _Out_ PULONG                OutLen);

NTSTATUS BtrfsTreeSearchLower(
    _In_  PBTRFS_VCB            Vcb,
    _In_  ULONGLONG             RootBytenr,
    _In_  const BTRFS_DISK_KEY* Target,
    _Out_ BTRFS_DISK_KEY*       OutKey,
    _Out_ PUCHAR*               OutData,
    _Out_ PULONG                OutLen);

NTSTATUS BtrfsTreeScanRange(
    _In_     PBTRFS_VCB            Vcb,
    _In_     ULONGLONG             RootBytenr,
    _In_     const BTRFS_DISK_KEY* MinKey,
    _In_     const BTRFS_DISK_KEY* MaxKey,
    _In_     BTRFS_SCAN_CALLBACK   Callback,
    _In_opt_ PVOID                 Context);

NTSTATUS BtrfsGetSubvolRoot(
    _In_  PBTRFS_VCB Vcb,
    _In_  ULONGLONG  SubvolId,
    _Out_ PULONGLONG RootBytenr,
    _Out_ PULONGLONG RootDirId);

NTSTATUS BtrfsReadInode(
    _In_  PBTRFS_VCB        Vcb,
    _In_  ULONGLONG         SubvolId,
    _In_  ULONGLONG         Ino,
    _Out_ BTRFS_INODE_ITEM* OutInode);

NTSTATUS BtrfsLookupComponentInDir(
    _In_  PBTRFS_VCB       Vcb,
    _In_  ULONGLONG        SubvolId,
    _In_  ULONGLONG        DirIno,
    _In_  PCUNICODE_STRING Name,
    _Out_ PULONGLONG       OutSubvolId,
    _Out_ PULONGLONG       OutIno,
    _Out_opt_ PUNICODE_STRING OutActualName);

NTSTATUS BtrfsLoadFileExtents(
    _In_    PBTRFS_VCB Vcb,
    _Inout_ PBTRFS_FCB Fcb);

NTSTATUS BtrfsReadFileData(
    _In_  PBTRFS_VCB Vcb,
    _In_  PBTRFS_FCB Fcb,
    _In_  ULONGLONG  FileOffset,
    _Out_writes_bytes_(Length) PUCHAR Buffer,
    _In_  ULONG      Length,
    _Out_ PULONG     BytesRead);

typedef NTSTATUS (*BTRFS_DIR_ENTRY_CALLBACK)(
    _In_     const BTRFS_DIR_ENUM_ITEM* Item,
    _In_opt_ PVOID                      Context,
    _Out_    PBOOLEAN                   StopScan);

NTSTATUS BtrfsStreamDirectoryEntries(
    _In_     PBTRFS_VCB               Vcb,
    _In_     PBTRFS_FCB               DirFcb,
    _In_     ULONGLONG                StartDirIndex,
    _In_     BTRFS_DIR_ENTRY_CALLBACK Callback,
    _In_opt_ PVOID                    Context);

NTSTATUS BtrfsProbeSuperblockDevice(
    _In_ PDEVICE_OBJECT TargetDevice,
    _In_ ULONG          DeviceSectorSize,
    _In_ ULONGLONG      DiskSize);

/* fcb.c */
LARGE_INTEGER BtrfsTimespecToFileTime(_In_ const BTRFS_TIMESPEC* Ts);
ULONG         BtrfsModeToWinAttributes(_In_ ULONG Mode);
NTSTATUS      BtrfsUtf8ToUnicode(_In_reads_bytes_(Utf8Len) const CHAR* Utf8, _In_ ULONG Utf8Len, _Out_ PUNICODE_STRING OutStr, _In_ ULONG PoolTag);
NTSTATUS      BtrfsUnicodeToUtf8(_In_ PCUNICODE_STRING InStr, _Out_ PCHAR* OutBuf, _Out_ PULONG OutLen, _In_ ULONG PoolTag);

PBTRFS_FCB BtrfsCreateSpecialFcb(
    _In_ PBTRFS_VCB Vcb,
    _In_ BOOLEAN    IsVolumeFcb,
    _In_ ULONGLONG  SubvolId,
    _In_ ULONGLONG  Ino,
    _In_opt_ const BTRFS_INODE_ITEM* InodeOpt,
    _In_ PCUNICODE_STRING FullPath);

NTSTATUS BtrfsGetOrCreateFcb(
    _In_  PBTRFS_VCB              Vcb,
    _In_  ULONGLONG               SubvolId,
    _In_  ULONGLONG               Ino,
    _In_  const BTRFS_INODE_ITEM* Inode,
    _In_  PCUNICODE_STRING        FullPath,
    _Out_ PBTRFS_FCB*             OutFcb);

VOID       BtrfsReferenceFcb(_Inout_ PBTRFS_FCB Fcb);
VOID       BtrfsDereferenceFcb(_Inout_ PBTRFS_FCB Fcb, _In_ BOOLEAN AllowVcbCleanup);
PBTRFS_CCB BtrfsAllocateCcb(_In_ PBTRFS_FCB Fcb);
VOID       BtrfsFreeCcb(_Inout_ PBTRFS_CCB Ccb);
BOOLEAN    BtrfsPurgeAllVolumeCaches(_Inout_ PBTRFS_VCB Vcb);
VOID       BtrfsWaitVcbRundown(_Inout_ PBTRFS_VCB Vcb);
VOID       BtrfsTryCleanupVcb(_Inout_ PBTRFS_VCB Vcb);

/* driver.c helpers */
BOOLEAN    BtrfsCallerIsAdminOrSystem(_In_ PIRP Irp);

/* dispatch.c */
NTSTATUS BtrfsDispatchCreate(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchCleanup(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchClose(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchRead(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchQueryInfo(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchSetInfo(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchQueryVolumeInfo(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchDirectoryControl(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchLockControl(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchFlush(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchReadOnlyReject(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchNotSupported(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);

VOID     BtrfsInitFastIoAndCacheCallbacks(VOID);

/* driver.c */
NTSTATUS BtrfsDispatchFsControl(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchDeviceControl(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchPnp(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
NTSTATUS BtrfsDispatchShutdown(_In_ PDEVICE_OBJECT DeviceObject, _Inout_ PIRP Irp);
