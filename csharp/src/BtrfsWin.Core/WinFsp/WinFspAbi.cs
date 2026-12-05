using System.Runtime.InteropServices;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.WinFsp;

public static class WinFspAbi
{
    // NTSTATUS codes
    public const uint StatusSuccess = 0x00000000u;
    public const uint StatusBufferOverflow = 0x80000005u;
    public const uint StatusEndOfFile = 0xC0000011u;
    public const uint StatusInvalidParameter = 0xC000000Du;
    public const uint StatusInvalidDeviceRequest = 0xC0000010u;
    public const uint StatusAccessDenied = 0xC0000022u;

    // Windows FSCTL / IOCTL codes for reflink extent cloning
    public const uint FsctlDuplicateExtentsToFile = 0x00098344u;
    public const uint IoctlBtrfsDuplicateExtents = 0x80098344u;
    public const uint IoctlBtrfsCloneRange = 0x80422004u;
    public const uint StatusObjectNameInvalid = 0xC0000033u;
    public const uint StatusObjectNameNotFound = 0xC0000034u;
    public const uint StatusObjectNameCollision = 0xC0000035u;
    public const uint StatusObjectPathNotFound = 0xC000003Au;
    public const uint StatusDiskFull = 0xC000007Fu;
    public const uint StatusMediaWriteProtected = 0xC00000A2u;
    public const uint StatusFileIsADirectory = 0xC00000BAu;
    public const uint StatusNotSupported = 0xC00000BBu;
    public const uint StatusDirectoryNotEmpty = 0xC0000101u;
    public const uint StatusNotADirectory = 0xC0000103u;
    public const uint StatusInternalError = 0xC00000E5u;

    // Win32 file attributes
    public const uint FileAttributeReadOnly = 0x00000001u;
    public const uint FileAttributeHidden = 0x00000002u;
    public const uint FileAttributeSystem = 0x00000004u;
    public const uint FileAttributeDirectory = 0x00000010u;
    public const uint FileAttributeArchive = 0x00000020u;
    public const uint FileAttributeNormal = 0x00000080u;
    public const uint InvalidFileAttributes = 0xFFFFFFFFu;

    // NtCreateFile CreateOptions flags
    public const uint FileDirectoryFile = 0x00000001u;
    public const uint FileNonDirectoryFile = 0x00000040u;
    public const uint FileDeleteOnClose = 0x00001000u;

    // WinFsp Cleanup flags
    public const uint FspCleanupDelete = 0x01u;
    public const uint FspCleanupSetAllocationSize = 0x02u;
    public const uint FspCleanupSetArchiveBit = 0x10u;
    public const uint FspCleanupSetLastAccessTime = 0x20u;
    public const uint FspCleanupSetLastWriteTime = 0x40u;
    public const uint FspCleanupSetChangeTime = 0x80u;

    // Operation guard strategies
    public const uint OpGuardStrategyFine = 0u;
    public const uint OpGuardStrategyCoarse = 1u;

    // FSP_FSCTL_VOLUME_PARAMS V0 Flags at offset 0x24
    public const uint VolFlagCaseSensitiveSearch = 1u << 0;
    public const uint VolFlagCasePreservedNames = 1u << 1;
    public const uint VolFlagUnicodeOnDisk = 1u << 2;
    public const uint VolFlagPersistentAcls = 1u << 3;
    public const uint VolFlagReparsePoints = 1u << 4;
    public const uint VolFlagReparsePointsAccessCheck = 1u << 5;
    public const uint VolFlagNamedStreams = 1u << 6;
    public const uint VolFlagHardLinks = 1u << 7;
    public const uint VolFlagExtendedAttributes = 1u << 8;
    public const uint VolFlagReadOnlyVolume = 1u << 9;
    public const uint VolFlagPostCleanupWhenModifiedOnly = 1u << 10;
    public const uint VolFlagPassQueryDirectoryPattern = 1u << 11;
    public const uint VolFlagAlwaysUseDoubleBuffering = 1u << 12;
    public const uint VolFlagPassQueryDirectoryFileName = 1u << 13;
    public const uint VolFlagFlushAndPurgeOnCleanup = 1u << 14;
    public const uint VolFlagDeviceControl = 1u << 15;
    public const uint VolFlagUmFileContextIsUserContext2 = 1u << 16;
    public const uint VolFlagUmFileContextIsFullContext = 1u << 17;
    public const uint VolFlagUmNoReparsePointsDirCheck = 1u << 18;
    public const uint VolFlagAllowOpenInKernelMode = 1u << 24;
    public const uint VolFlagSupportsPosixUnlinkRename = 1u << 29;
    public const uint VolFlagPostDispositionWhenNecessaryOnly = 1u << 30;

    // FileInfoTimeout = INFINITE unlocks WinFsp kernel Cache Manager (FO_CACHE_SUPPORTED + Read-Ahead + FastIo).
    public const uint FileInfoTimeoutInfinite = 0xFFFFFFFFu;

    // FSP_FSCTL_VOLUME_PARAMS V1 Flags at offset 456 (0x1C8)
    public const uint VolFlagV1VolumeInfoTimeoutValid = 1u << 0;
    public const uint VolFlagV1DirInfoTimeoutValid = 1u << 1;
    public const uint VolFlagV1SecurityTimeoutValid = 1u << 2;
    public const uint VolFlagV1StreamInfoTimeoutValid = 1u << 3;
    public const uint VolFlagV1EaTimeoutValid = 1u << 4;

    public const string DiskDeviceName = "WinFsp.Disk";

    private const ulong FileTimeUnixEpochDiff = 116444736000000000UL;

    public static ulong DateTimeToFileTime(DateTime dt)
    {
        if (dt == default)
            return FileTimeUnixEpochDiff;
        DateTime utc = dt.Kind == DateTimeKind.Utc ? dt : dt.ToUniversalTime();
        long ticksSinceUnix = utc.Ticks - DateTime.UnixEpoch.Ticks;
        if (ticksSinceUnix < 0)
            return FileTimeUnixEpochDiff;
        return (ulong)ticksSinceUnix + FileTimeUnixEpochDiff;
    }

    public static DateTime? FileTimeToDateTime(ulong ft)
    {
        if (ft == 0 || ft == ulong.MaxValue || ft == ulong.MaxValue - 1)
            return null;
        if (ft <= FileTimeUnixEpochDiff)
            return DateTime.UnixEpoch;
        ulong ticksSinceUnix = ft - FileTimeUnixEpochDiff;
        long totalTicks = DateTime.UnixEpoch.Ticks + (long)ticksSinceUnix;
        if (totalTicks < DateTime.MinValue.Ticks || totalTicks > DateTime.MaxValue.Ticks)
            return DateTime.UnixEpoch;
        return new DateTime(totalTicks, DateTimeKind.Utc);
    }

    public static unsafe ushort CopyUtf16Fixed(ushort* dst, int capacityChars, string value)
    {
        int count = Math.Min(value.Length, capacityChars);
        for (int i = 0; i < count; i++)
            dst[i] = value[i];
        if (count < capacityChars)
            dst[count] = 0;
        return (ushort)(count * 2);
    }

    public static string WinPathToBtrfs(string winPath)
    {
        string p = winPath.Replace('\\', '/');
        if (p.Length == 0 || p[0] != '/')
            p = "/" + p;
        if (p.Length > 1)
            p = p.TrimEnd('/');
        return p.Length == 0 ? "/" : p;
    }

    public static string BtrfsPathToWin(string btrfsPath)
    {
        if (string.IsNullOrEmpty(btrfsPath) || btrfsPath == "/")
            return @"\";
        string p = btrfsPath.Replace('/', '\\');
        return p[0] == '\\' ? p : @"\" + p;
    }

    public static void FillFileInfo(ref FspFileInfo dst, BtrfsFileInfo src, ulong sectorSize)
    {
        uint attrs = src.IsDir ? FileAttributeDirectory : FileAttributeArchive;
        if (!src.IsDir && (src.Mode & 0x92u) == 0) // 0222 octal
            attrs |= FileAttributeReadOnly;
        if (src.Name.StartsWith('.') && src.Name != "." && src.Name != "..")
            attrs |= FileAttributeHidden;
        if (attrs == 0)
            attrs = FileAttributeNormal;

        ulong allocSize = 0;
        if (!src.IsDir && src.Size > 0)
        {
            ulong ss = sectorSize == 0 ? 4096UL : sectorSize;
            allocSize = ((src.Size + ss - 1) / ss) * ss;
        }

        DateTime ctime = src.OTime != default ? src.OTime : src.CTime;
        dst = new FspFileInfo
        {
            FileAttributes = attrs,
            ReparseTag = 0,
            AllocationSize = src.IsDir ? 0 : allocSize,
            FileSize = src.IsDir ? 0 : src.Size,
            CreationTime = DateTimeToFileTime(ctime),
            LastAccessTime = DateTimeToFileTime(src.ATime),
            LastWriteTime = DateTimeToFileTime(src.MTime),
            ChangeTime = DateTimeToFileTime(src.CTime),
            IndexNumber = (src.SubvolId << 48) | (src.Ino & 0x0000FFFFFFFFFFFFUL),
            HardLinks = 0,
            EaSize = 0,
        };
    }

    public static uint MapErrorToNtStatus(Exception? ex)
    {
        if (ex is null) return StatusSuccess;
        if (ex is BtrfsException be)
        {
            return be.Kind switch
            {
                BtrfsErrorKind.NotFound => StatusObjectNameNotFound,
                BtrfsErrorKind.NotDir => StatusNotADirectory,
                BtrfsErrorKind.IsDir => StatusFileIsADirectory,
                BtrfsErrorKind.AlreadyExists => StatusObjectNameCollision,
                BtrfsErrorKind.NotEmpty => StatusDirectoryNotEmpty,
                BtrfsErrorKind.ReadOnlyFs => StatusMediaWriteProtected,
                BtrfsErrorKind.NoSpace => StatusDiskFull,
                BtrfsErrorKind.InvalidPath => StatusObjectNameInvalid,
                BtrfsErrorKind.Unsupported => StatusNotSupported,
                _ => StatusInternalError,
            };
        }
        return StatusInternalError;
    }
}

/// <summary>Matches FSP_FSCTL_VOLUME_PARAMS (504 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public unsafe struct FspVolumeParams
{
    public ushort Version;
    public ushort SectorSize;
    public ushort SectorsPerAllocationUnit;
    public ushort MaxComponentLength;
    public ulong VolumeCreationTime;
    public uint VolumeSerialNumber;
    public uint TransactTimeout;
    public uint IrpTimeout;
    public uint IrpCapacity;
    public uint FileInfoTimeout;
    public uint Flags;
    public fixed ushort Prefix[192];
    public fixed ushort FileSystemName[16];
    // V1 extension fields (48 bytes)
    public uint FlagsV1;
    public uint VolumeInfoTimeout;
    public uint DirInfoTimeout;
    public uint SecurityTimeout;
    public uint StreamInfoTimeout;
    public uint EaTimeout;
    public uint FsextControlCode;
    public uint Reserved32;
    public fixed ulong Reserved64[2];
}

/// <summary>Matches FSP_FSCTL_VOLUME_INFO (88 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public unsafe struct FspVolumeInfo
{
    public ulong TotalSize;
    public ulong FreeSize;
    public ushort VolumeLabelLength;
    public fixed ushort VolumeLabel[32];
}

/// <summary>Matches FSP_FSCTL_FILE_INFO (72 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct FspFileInfo
{
    public uint FileAttributes;
    public uint ReparseTag;
    public ulong AllocationSize;
    public ulong FileSize;
    public ulong CreationTime;
    public ulong LastAccessTime;
    public ulong LastWriteTime;
    public ulong ChangeTime;
    public ulong IndexNumber;
    public uint HardLinks;
    public uint EaSize;
}

/// <summary>Matches Windows DUPLICATE_EXTENTS_DATA (32 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct DuplicateExtentsData
{
    public nint FileHandle;
    public long SourceFileOffset;
    public long TargetFileOffset;
    public long ByteCount;
}

/// <summary>Matches FSP_FSCTL_OPEN_FILE_INFO (88 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct FspOpenFileInfo
{
    public FspFileInfo FileInfo;
    public nint NormalizedName;
    public ushort NormalizedNameSize;
}

/// <summary>Matches 104-byte fixed prefix of FSP_FSCTL_DIR_INFO on x64 (6B padding after Size).</summary>
[StructLayout(LayoutKind.Sequential)]
public unsafe struct FspDirInfoHeader
{
    public ushort Size;
    public FspFileInfo FileInfo;
    public fixed byte Padding[24];
}

/// <summary>Matches FSP_FILE_SYSTEM (792 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public unsafe struct FspFileSystem
{
    public ushort Version;
    public nint UserContext;
    public fixed ushort VolumeName[256];
    public nint VolumeHandle;
    public nint EnterOperation;
    public nint LeaveOperation;
    public fixed long Operations[22];
    public nint Interface;
    public nint DispatcherThread;
    public uint DispatcherThreadCount;
    public int DispatcherResult;
    public nint MountPoint;
    public nint MountHandle;
    public uint DebugLog;
    public uint OpGuardStrategy;
    public nint OpGuardLock;
    public byte UmFileContextIsUserContext2;
    public byte UmFileContextIsFullContext;
    public ushort BitFlags;
}

/// <summary>Matches FSP_FILE_SYSTEM_INTERFACE (64 function pointers = 512 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public unsafe struct FspFileSystemInterface
{
    public nint GetVolumeInfo;        // 0
    public nint SetVolumeLabel;       // 1
    public nint GetSecurityByName;    // 2
    public nint Create;               // 3
    public nint Open;                 // 4
    public nint Overwrite;            // 5
    public nint Cleanup;              // 6
    public nint Close;                // 7
    public nint Read;                 // 8
    public nint Write;                // 9
    public nint Flush;                // 10
    public nint GetFileInfo;          // 11
    public nint SetBasicInfo;         // 12
    public nint SetFileSize;          // 13
    public nint CanDelete;            // 14
    public nint Rename;               // 15
    public nint GetSecurity;          // 16
    public nint SetSecurity;          // 17
    public nint ReadDirectory;        // 18
    public nint ResolveReparsePoints; // 19
    public nint GetReparsePoint;      // 20
    public nint SetReparsePoint;      // 21
    public nint DeleteReparsePoint;   // 22
    public nint GetStreamInfo;        // 23
    public nint GetDirInfoByName;     // 24
    public nint Control;              // 25
    public nint SetDelete;            // 26
    public nint CreateEx;             // 27
    public nint OverwriteEx;          // 28
    public nint GetEa;                // 29
    public nint SetEa;                // 30
    public nint Obsolete0;            // 31
    public nint DispatcherStopped;    // 32
    public fixed long Reserved[31];   // 33..63
}
