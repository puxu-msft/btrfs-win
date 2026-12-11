using System.Buffers.Binary;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.WinFsp;

public static class WinFspAbi
{
    // NTSTATUS codes
    public const uint StatusSuccess = 0x00000000u;
    public const uint StatusReparse = 0x00000104u;
    public const uint StatusBufferOverflow = 0x80000005u;
    public const uint StatusInvalidEaName = 0x80000013u;
    public const uint StatusEaListInconsistent = 0x80000014u;
    public const uint StatusEndOfFile = 0xC0000011u;
    public const uint StatusInvalidParameter = 0xC000000Du;
    public const uint StatusInvalidDeviceRequest = 0xC0000010u;
    public const uint StatusAccessDenied = 0xC0000022u;
    public const uint StatusBufferTooSmall = 0xC0000023u;
    public const uint StatusEaTooLarge = 0xC0000050u;
    public const uint StatusNoEasOnFile = 0xC0000052u;
    public const uint StatusInsufficientResources = 0xC000009Au;
    public const uint StatusNotAReparsePoint = 0xC0000275u;
    public const uint StatusIoReparseTagMismatch = 0xC0000276u;
    public const uint StatusIoReparseDataInvalid = 0xC0000277u;
    public const uint StatusIoReparseTagInvalid = 0xC0000278u;
    public const uint StatusIoReparseTagNotHandled = 0xC0000279u;

    // Reparse point constants
    public const uint IoReparse = 0u;
    public const uint IoReparseTagSymlink = 0xA000000Cu;
    public const uint SymlinkFlagRelative = 0x00000001u;
    public const int ReparseDataBufferHeaderSize = 8;
    public const int SymlinkReparseHeaderSize = 20; // 8B generic header + 12B SymbolicLinkReparseBuffer header

    // Windows FSCTL / IOCTL codes for reflink extent cloning
    public const uint FsctlDuplicateExtentsToFile = 0x00098344u;
    public const uint IoctlBtrfsDuplicateExtents = 0x80098344u;
    public const uint IoctlBtrfsCloneRange = 0x80422004u;
    public const uint IoctlBtrfsGetCaseSensitive = 0x80422008u;
    public const uint IoctlBtrfsSetCaseSensitive = 0x8042200Cu;

    public const uint FileCsFlagCaseSensitiveDir = 0x00000001u;
    public const uint OwnerSecurityInformation = 0x00000001u;
    public const uint GroupSecurityInformation = 0x00000002u;
    public const uint FileWriteAttributes = 0x00000100u;
    public const uint StatusObjectNameInvalid = 0xC0000033u;
    public const uint StatusObjectNameNotFound = 0xC0000034u;
    public const uint StatusObjectNameCollision = 0xC0000035u;
    public const uint StatusObjectPathNotFound = 0xC000003Au;
    public const uint StatusDiskFull = 0xC000007Fu;
    public const uint StatusMediaWriteProtected = 0xC00000A2u;
    public const uint StatusDeviceNotReady = 0xC00000A3u;
    public const uint StatusFileIsADirectory = 0xC00000BAu;
    public const uint StatusNotSupported = 0xC00000BBu;
    public const uint StatusDirectoryNotEmpty = 0xC0000101u;
    public const uint StatusNotADirectory = 0xC0000103u;
    public const uint StatusCancelled = 0xC0000120u;
    public const uint StatusInternalError = 0xC00000E5u;

    // Win32 access rights masks (used for WFS-06 IOCTL authorization checks).
    public const uint FileReadData = 0x00000001u;
    public const uint FileWriteData = 0x00000002u;
    public const uint FileAppendData = 0x00000004u;
    public const uint GenericAll = 0x10000000u;
    public const uint GenericWrite = 0x40000000u;
    public const uint GenericRead = 0x80000000u;
    public const uint AccessReadMask = FileReadData | GenericRead | GenericAll;
    public const uint AccessWriteMask = FileWriteData | FileAppendData | GenericWrite | GenericAll;

    // Win32 file attributes
    public const uint FileAttributeReadOnly = 0x00000001u;
    public const uint FileAttributeHidden = 0x00000002u;
    public const uint FileAttributeSystem = 0x00000004u;
    public const uint FileAttributeDirectory = 0x00000010u;
    public const uint FileAttributeArchive = 0x00000020u;
    public const uint FileAttributeNormal = 0x00000080u;
    public const uint FileAttributeReparsePoint = 0x00000400u;
    public const uint InvalidFileAttributes = 0xFFFFFFFFu;

    // DOS attributes persisted in user.DOSATTRIB (Samba / WinBtrfs compatible)
    public const uint DosAttribPersistMask =
        FileAttributeReadOnly | FileAttributeHidden | FileAttributeSystem | FileAttributeArchive;
    public const string DosAttribXattrName = "user.DOSATTRIB";
    public const string AdsXattrPrefix = "user.ads.";
    public const string NtAclXattrName = "security.NTACL";

    // NtCreateFile CreateOptions flags
    public const uint FileDirectoryFile = 0x00000001u;
    public const uint FileNonDirectoryFile = 0x00000040u;
    public const uint FileDeleteOnClose = 0x00001000u;
    public const uint FileOpenReparsePoint = 0x00200000u;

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
    public const string NetDeviceName = "WinFsp.Net";

    private const ulong FileTimeUnixEpochDiff = 116444736000000000UL;

    /// <summary>
    /// Validates and normalizes a WinFsp.Net UNC volume prefix (e.g. <c>\btrfs\share</c>).
    /// </summary>
    public static string NormalizeUncPrefix(string uncPrefix)
    {
        if (string.IsNullOrWhiteSpace(uncPrefix))
            return string.Empty;
        string s = uncPrefix.Trim().Replace('/', '\\');
        while (s.StartsWith(@"\\", StringComparison.Ordinal))
            s = s[1..];
        if (!s.StartsWith('\\'))
            s = @"\" + s;
        s = s.TrimEnd('\\');
        string[] segs = s.Split('\\', StringSplitOptions.RemoveEmptyEntries);
        if (segs.Length < 2)
            throw new ArgumentException($"winfsp: UNC prefix '{uncPrefix}' must have form \\<server>\\<share> (e.g. \\btrfs\\share)");
        string normalized = @"\" + string.Join('\\', segs);
        if (normalized.Length >= 192)
            throw new ArgumentException($"winfsp: UNC prefix '{normalized}' exceeds 191 characters");
        return normalized;
    }

    public static bool TryParseFullEaBuffer(ReadOnlySpan<byte> buf, out List<(string Name, byte[] Value, byte Flags)> entries)
    {
        entries = [];
        if (buf.IsEmpty)
            return true;
        int off = 0;
        while (off < buf.Length)
        {
            if (off + 8 > buf.Length)
                return false;
            uint nextOff = BinaryPrimitives.ReadUInt32LittleEndian(buf.Slice(off, 4));
            byte flags = buf[off + 4];
            byte nameLen = buf[off + 5];
            ushort valLen = BinaryPrimitives.ReadUInt16LittleEndian(buf.Slice(off + 6, 2));
            if (nameLen == 0)
                return false;
            int minLen = 8 + nameLen + 1 + valLen;
            if (off + minLen > buf.Length || buf[off + 8 + nameLen] != 0)
                return false;
            string name = Encoding.ASCII.GetString(buf.Slice(off + 8, nameLen));
            byte[] val = buf.Slice(off + 8 + nameLen + 1, valLen).ToArray();
            entries.Add((name, val, flags));
            if (nextOff == 0)
                return true;
            if (nextOff < (uint)minLen || (ulong)off + nextOff > (ulong)buf.Length)
                return false;
            off += (int)nextOff;
        }
        return true;
    }

    public static byte[] SerializeFullEaBuffer(IReadOnlyList<(string Name, byte[] Value, byte Flags)> entries)
    {
        if (entries.Count == 0)
            return [];
        int total = 0;
        for (int i = 0; i < entries.Count; i++)
        {
            int nameLen = Math.Min(255, Encoding.ASCII.GetByteCount(entries[i].Name));
            int valLen = Math.Min(65535, entries[i].Value.Length);
            int recLen = 8 + nameLen + 1 + valLen;
            if (i + 1 < entries.Count)
                recLen = (recLen + 3) & ~3;
            total += recLen;
        }
        byte[] buf = new byte[total];
        int off = 0;
        for (int i = 0; i < entries.Count; i++)
        {
            byte[] nameBytes = Encoding.ASCII.GetBytes(entries[i].Name);
            int nameLen = Math.Min(255, nameBytes.Length);
            int valLen = Math.Min(65535, entries[i].Value.Length);
            int recLen = 8 + nameLen + 1 + valLen;
            uint nextOff = 0;
            if (i + 1 < entries.Count)
            {
                recLen = (recLen + 3) & ~3;
                nextOff = (uint)recLen;
            }
            BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(off, 4), nextOff);
            buf[off + 4] = entries[i].Flags;
            buf[off + 5] = (byte)nameLen;
            BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(off + 6, 2), (ushort)valLen);
            nameBytes.AsSpan(0, nameLen).CopyTo(buf.AsSpan(off + 8));
            buf[off + 8 + nameLen] = 0;
            entries[i].Value.AsSpan(0, valLen).CopyTo(buf.AsSpan(off + 8 + nameLen + 1));
            off += recLen;
        }
        return buf;
    }

    /// <summary>
    /// Splits a Windows path that may reference an NTFS Alternate Data Stream (e.g. <c>\dir\a.txt:stream:$DATA</c>).
    /// Returns false if the stream syntax is invalid or specifies a non-<c>$DATA</c> stream type.
    /// </summary>
    public static bool TrySplitStreamPath(string winPath, out string basePath, out string? streamName)
    {
        basePath = winPath;
        streamName = null;
        if (string.IsNullOrEmpty(winPath))
            return true;

        int lastSlash = winPath.LastIndexOfAny(['\\', '/']);
        int colon = winPath.IndexOf(':', lastSlash + 1);
        if (colon < 0)
            return true;

        basePath = winPath[..colon];
        if (basePath.Length == 0)
            basePath = @"\";

        string tail = winPath[(colon + 1)..];
        int typeColon = tail.IndexOf(':');
        if (typeColon >= 0)
        {
            string streamType = tail[(typeColon + 1)..];
            if (!streamType.Equals("$DATA", StringComparison.OrdinalIgnoreCase))
                return false;
            tail = tail[..typeColon];
        }

        if (tail.Length == 0)
        {
            // Unnamed main data stream (e.g. file.txt::$DATA).
            streamName = null;
            return true;
        }
        if (tail.Contains('\\') || tail.Contains('/') || tail.Contains(':'))
            return false;

        streamName = tail;
        return true;
    }

    /// <summary>
    /// Builds a Windows <c>REPARSE_DATA_BUFFER</c> (<c>IO_REPARSE_TAG_SYMLINK</c>) from a Btrfs POSIX symlink target.
    /// </summary>
    public static byte[] BuildSymlinkReparseData(string posixTarget)
    {
        string target = posixTarget ?? string.Empty;
        bool isRelative;
        string subName;
        string printName;

        if (target.StartsWith('/'))
        {
            isRelative = false;
            string winRel = target.Replace('/', '\\');
            subName = winRel;
            printName = winRel;
        }
        else if (target.Length >= 2 && char.IsAsciiLetter(target[0]) && target[1] == ':')
        {
            isRelative = false;
            string winAbs = target.Replace('/', '\\');
            subName = @"\??\" + winAbs;
            printName = winAbs;
        }
        else
        {
            isRelative = true;
            string winRel = target.Replace('/', '\\');
            subName = winRel;
            printName = winRel;
        }

        byte[] subBytes = Encoding.Unicode.GetBytes(subName);
        byte[] printBytes = Encoding.Unicode.GetBytes(printName);
        int totalLen = SymlinkReparseHeaderSize + subBytes.Length + printBytes.Length;
        byte[] buf = new byte[totalLen];

        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(0, 4), IoReparseTagSymlink);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(4, 2), checked((ushort)(12 + subBytes.Length + printBytes.Length)));
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(6, 2), 0);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(8, 2), 0);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(10, 2), checked((ushort)subBytes.Length));
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(12, 2), checked((ushort)subBytes.Length));
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(14, 2), checked((ushort)printBytes.Length));
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(16, 4), isRelative ? SymlinkFlagRelative : 0u);
        subBytes.CopyTo(buf.AsSpan(SymlinkReparseHeaderSize));
        printBytes.CopyTo(buf.AsSpan(SymlinkReparseHeaderSize + subBytes.Length));
        return buf;
    }

    /// <summary>
    /// Parses a Windows <c>REPARSE_DATA_BUFFER</c> (<c>IO_REPARSE_TAG_SYMLINK</c>) into a POSIX symlink target.
    /// </summary>
    public static uint TryParseSymlinkReparseData(ReadOnlySpan<byte> buf, string? mountDriveLetter, out string posixTarget)
    {
        posixTarget = string.Empty;
        if (buf.Length < ReparseDataBufferHeaderSize)
            return StatusIoReparseDataInvalid;

        uint tag = BinaryPrimitives.ReadUInt32LittleEndian(buf.Slice(0, 4));
        if (tag != IoReparseTagSymlink)
            return StatusIoReparseTagInvalid;

        ushort dataLen = BinaryPrimitives.ReadUInt16LittleEndian(buf.Slice(4, 2));
        if (buf.Length < SymlinkReparseHeaderSize || dataLen < 12 || ReparseDataBufferHeaderSize + dataLen > buf.Length)
            return StatusIoReparseDataInvalid;

        ushort subOff = BinaryPrimitives.ReadUInt16LittleEndian(buf.Slice(8, 2));
        ushort subLen = BinaryPrimitives.ReadUInt16LittleEndian(buf.Slice(10, 2));
        ushort printOff = BinaryPrimitives.ReadUInt16LittleEndian(buf.Slice(12, 2));
        ushort printLen = BinaryPrimitives.ReadUInt16LittleEndian(buf.Slice(14, 2));
        uint flags = BinaryPrimitives.ReadUInt32LittleEndian(buf.Slice(16, 4));

        ReadOnlySpan<byte> pathBuf = buf.Slice(SymlinkReparseHeaderSize, dataLen - 12);
        string rawWin;
        if (subLen > 0)
        {
            if ((subOff & 1) != 0 || (subLen & 1) != 0 || subOff + subLen > pathBuf.Length)
                return StatusIoReparseDataInvalid;
            rawWin = Encoding.Unicode.GetString(pathBuf.Slice(subOff, subLen));
        }
        else if (printLen > 0)
        {
            if ((printOff & 1) != 0 || (printLen & 1) != 0 || printOff + printLen > pathBuf.Length)
                return StatusIoReparseDataInvalid;
            rawWin = Encoding.Unicode.GetString(pathBuf.Slice(printOff, printLen));
        }
        else
        {
            return StatusIoReparseDataInvalid;
        }

        if (rawWin.StartsWith(@"\??\", StringComparison.Ordinal) || rawWin.StartsWith(@"\\?\", StringComparison.Ordinal))
            rawWin = rawWin[4..];

        bool isRelative = (flags & SymlinkFlagRelative) != 0;
        if (!isRelative && !string.IsNullOrEmpty(mountDriveLetter) &&
            rawWin.Length >= 2 &&
            char.ToUpperInvariant(rawWin[0]) == char.ToUpperInvariant(mountDriveLetter[0]) &&
            rawWin[1] == ':')
        {
            rawWin = rawWin.Length == 2 ? @"\" : rawWin[2..];
        }

        posixTarget = rawWin.Replace('\\', '/');
        return StatusSuccess;
    }

    /// <summary>
    /// Maps a Btrfs filesystem sector size (4 KiB / 16 KiB / 64 KiB) safely to WinFsp's 16-bit
    /// SectorSize and SectorsPerAllocationUnit fields (avoiding uint16 overflow at 65536).
    /// </summary>
    public static void MapVolumeSectorGeometry(uint btrfsSectorSize, out ushort winFspSectorSize, out ushort sectorsPerAllocUnit)
    {
        if (btrfsSectorSize == 0)
            btrfsSectorSize = 4096u;
        if (btrfsSectorSize <= 4096u)
        {
            winFspSectorSize = (ushort)btrfsSectorSize;
            sectorsPerAllocUnit = 1;
        }
        else
        {
            winFspSectorSize = 4096;
            sectorsPerAllocUnit = checked((ushort)(btrfsSectorSize / 4096u));
        }
    }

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

    /// <summary>
    /// Formats Windows DOS attributes as a Samba/WinBtrfs-compatible lowercase hex string ("0x%x").
    /// </summary>
    public static byte[] FormatDosAttrib(uint fileAttributes) =>
        Encoding.ASCII.GetBytes($"0x{fileAttributes & DosAttribPersistMask:x}");

    /// <summary>
    /// Parses a <c>user.DOSATTRIB</c> xattr value supporting both ASCII hex strings ("0x...") and
    /// Samba / Linux ksmbd NDR binary v1/v3/v4/v5 <c>xattr_DOSATTRIB</c> payloads.
    /// </summary>
    public static bool TryParseDosAttrib(ReadOnlySpan<byte> raw, out uint dosAttrib)
    {
        dosAttrib = 0;
        if (raw.IsEmpty)
            return false;

        int nulIdx = raw.IndexOf((byte)0);

        // 1. Samba / ksmbd NDR binary xattr_DOSATTRIB: NUL-terminated ASCII prefix + 2-byte aligned u16 version + union switch + DosInfo.
        if (nulIdx >= 0 && nulIdx + 1 < raw.Length)
        {
            int off = (nulIdx + 2) & ~1;
            if (off + 2 <= raw.Length)
            {
                ushort ver = BinaryPrimitives.ReadUInt16LittleEndian(raw.Slice(off, 2));
                int swOff = off + 2;
                if (ver is 3 or 4 or 5)
                {
                    // Check ksmbd / aligned Samba layout: u32(version) followed by u32 valid_flags, u32 attrib.
                    if (swOff + 12 <= raw.Length &&
                        BinaryPrimitives.ReadUInt32LittleEndian(raw.Slice(swOff, 4)) == ver)
                    {
                        uint validFlags = BinaryPrimitives.ReadUInt32LittleEndian(raw.Slice(swOff + 4, 4));
                        uint attrib = BinaryPrimitives.ReadUInt32LittleEndian(raw.Slice(swOff + 8, 4));
                        if ((validFlags & 0x1u) != 0)
                        {
                            dosAttrib = attrib;
                            return true;
                        }
                    }
                    // Check compact Samba NDR layout where switch u16 ends on a 4-byte boundary.
                    if (swOff + 2 <= raw.Length &&
                        BinaryPrimitives.ReadUInt16LittleEndian(raw.Slice(swOff, 2)) == ver)
                    {
                        int structOff = (swOff + 2 + 3) & ~3;
                        if (structOff + 8 <= raw.Length)
                        {
                            uint validFlags = BinaryPrimitives.ReadUInt32LittleEndian(raw.Slice(structOff, 4));
                            uint attrib = BinaryPrimitives.ReadUInt32LittleEndian(raw.Slice(structOff + 4, 4));
                            if ((validFlags & 0x1u) != 0)
                            {
                                dosAttrib = attrib;
                                return true;
                            }
                        }
                    }
                }
                else if (ver == 1 && swOff + 2 <= raw.Length &&
                         BinaryPrimitives.ReadUInt16LittleEndian(raw.Slice(swOff, 2)) == 1)
                {
                    int structOff = (swOff + 2 + 3) & ~3;
                    if (structOff + 4 <= raw.Length)
                    {
                        dosAttrib = BinaryPrimitives.ReadUInt32LittleEndian(raw.Slice(structOff, 4));
                        return true;
                    }
                }
            }
        }

        // 2. WinBtrfs / legacy Samba ASCII hex string ("0x22", "0x20\0", etc.).
        ReadOnlySpan<byte> asciiSpan = nulIdx >= 0 ? raw[..nulIdx] : raw;
        while (asciiSpan.Length > 0 && asciiSpan[0] == (byte)' ') asciiSpan = asciiSpan[1..];
        while (asciiSpan.Length > 0 && (asciiSpan[^1] == (byte)' ' || asciiSpan[^1] == (byte)'\r' || asciiSpan[^1] == (byte)'\n'))
            asciiSpan = asciiSpan[..^1];
        if (asciiSpan.Length >= 3 && asciiSpan[0] == (byte)'0' && (asciiSpan[1] == (byte)'x' || asciiSpan[1] == (byte)'X'))
        {
            if (uint.TryParse(asciiSpan[2..], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out uint hexVal))
            {
                dosAttrib = hexVal;
                return true;
            }
        }

        // 3. Raw xattr_DosAttrib without leading string prefix: u16 ver + u16 switch + u32 valid_flags + u32 attrib.
        if (raw.Length >= 12)
        {
            ushort ver = BinaryPrimitives.ReadUInt16LittleEndian(raw[0..2]);
            if (ver is 3 or 4 or 5 && BinaryPrimitives.ReadUInt16LittleEndian(raw[2..4]) == ver)
            {
                uint validFlags = BinaryPrimitives.ReadUInt32LittleEndian(raw[4..8]);
                uint attrib = BinaryPrimitives.ReadUInt32LittleEndian(raw[8..12]);
                if ((validFlags & 0x1u) != 0)
                {
                    dosAttrib = attrib;
                    return true;
                }
            }
        }

        return false;
    }

    public static void FillFileInfo(
        ref FspFileInfo dst,
        BtrfsFileInfo src,
        ulong sectorSize,
        uint? dosAttrib = null,
        uint eaSize = 0,
        bool hideDotFiles = false)
    {
        uint attrs;
        uint reparseTag = 0;
        if (src.IsSymlink)
        {
            attrs = dosAttrib.HasValue
                ? (dosAttrib.Value & (DosAttribPersistMask | FileAttributeDirectory))
                : 0u;
            attrs |= FileAttributeReparsePoint;
            reparseTag = IoReparseTagSymlink;
        }
        else if (dosAttrib.HasValue)
        {
            attrs = dosAttrib.Value & DosAttribPersistMask;
            if (src.IsDir)
                attrs |= FileAttributeDirectory;
            else if ((src.Mode & 0x92u) == 0) // honor POSIX read-only bits as well
                attrs |= FileAttributeReadOnly;
        }
        else
        {
            attrs = src.IsDir ? FileAttributeDirectory : FileAttributeArchive;
            if (!src.IsDir && (src.Mode & 0x92u) == 0) // 0222 octal
                attrs |= FileAttributeReadOnly;
        }

        if (hideDotFiles && src.Name.StartsWith('.') && src.Name != "." && src.Name != "..")
            attrs |= FileAttributeHidden;
        if (attrs == 0)
            attrs = FileAttributeNormal;

        bool hideSize = src.IsDir || src.IsSymlink;
        ulong allocSize = 0;
        if (!hideSize && src.Size > 0)
        {
            ulong ss = sectorSize == 0 ? 4096UL : sectorSize;
            allocSize = ((src.Size + ss - 1) / ss) * ss;
        }

        DateTime ctime = src.OTime != default ? src.OTime : src.CTime;
        dst = new FspFileInfo
        {
            FileAttributes = attrs,
            ReparseTag = reparseTag,
            AllocationSize = hideSize ? 0 : allocSize,
            FileSize = hideSize ? 0 : src.Size,
            CreationTime = DateTimeToFileTime(ctime),
            LastAccessTime = DateTimeToFileTime(src.ATime),
            LastWriteTime = DateTimeToFileTime(src.MTime),
            ChangeTime = DateTimeToFileTime(src.CTime),
            IndexNumber = (src.SubvolId << 48) | (src.Ino & 0x0000FFFFFFFFFFFFUL),
            HardLinks = 0,
            EaSize = eaSize,
        };
    }

    public static uint MapErrorKindToNtStatus(BtrfsErrorKind kind) => kind switch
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
        BtrfsErrorKind.Busy or BtrfsErrorKind.NotRunning => StatusDeviceNotReady,
        BtrfsErrorKind.AccessDenied => StatusAccessDenied,
        BtrfsErrorKind.Cancelled => StatusCancelled,
        _ => StatusInternalError,
    };

    public static uint MapErrorToNtStatus(Exception? ex)
    {
        if (ex is null) return StatusSuccess;
        if (ex is BtrfsException be)
            return MapErrorKindToNtStatus(be.Kind);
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

/// <summary>Matches fixed 8-byte header of Windows FILE_FULL_EA_INFORMATION before EaName[].</summary>
[StructLayout(LayoutKind.Sequential)]
public struct FspFullEaInfoHeader
{
    public uint NextEntryOffset;
    public byte Flags;
    public byte EaNameLength;
    public ushort EaValueLength;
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

/// <summary>Matches 24-byte fixed prefix of FSP_FSCTL_STREAM_INFO on x64 (6B padding after Size).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct FspStreamInfoHeader
{
    public ushort Size;
    public ulong StreamSize;
    public ulong StreamAllocationSize;
}

/// <summary>Matches Windows IO_STATUS_BLOCK (16 bytes on x64/arm64).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct IoStatusBlock
{
    public uint Status;
    public nuint Information;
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
