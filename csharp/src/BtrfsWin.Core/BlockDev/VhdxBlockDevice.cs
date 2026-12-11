using System.Buffers;
using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using BtrfsWin.Core.Btrfs;
using Microsoft.Win32.SafeHandles;

namespace BtrfsWin.Core.BlockDev;

/// <summary>
/// Windows native VHDX 1.0 creation via virtdisk.dll (unprivileged — does not require Administrator).
/// </summary>
public static unsafe class VhdxNative
{
    private const uint VirtualStorageTypeDeviceVhdx = 3;
    private const uint CreateVirtualDiskVersion2 = 2;
    private const uint CreateVirtualDiskFlagNone = 0x00000000;
    private const uint CreateVirtualDiskFlagFullPhysicalAllocation = 0x00000001;
    private const ulong OneMiB = 1024UL * 1024UL;

    // VIRTUAL_STORAGE_TYPE_VENDOR_MICROSOFT = {EC984AEC-A0F9-47e9-901F-71415A66345B}
    private static ReadOnlySpan<byte> VendorMicrosoftGuid =>
    [
        0xec, 0x4a, 0x98, 0xec, 0xf9, 0xa0, 0xe9, 0x47,
        0x90, 0x1f, 0x71, 0x41, 0x5a, 0x66, 0x34, 0x5b,
    ];

    private static readonly object s_dllLock = new();
    private static nint s_virtDiskHandle;
    private static delegate* unmanaged[Stdcall]<byte*, char*, uint, nint, uint, uint, byte*, nint, nint*, uint> s_createVirtualDisk;

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(nint hObject);

    private static void EnsureLoaded()
    {
        if (s_createVirtualDisk != null)
            return;
        lock (s_dllLock)
        {
            if (s_createVirtualDisk != null)
                return;
            if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
                throw new PlatformNotSupportedException("vhdx: CreateVirtualDisk is only supported on Windows");
            if (!NativeLibrary.TryLoad("virtdisk.dll", out s_virtDiskHandle))
                throw new InvalidOperationException("vhdx: failed to load virtdisk.dll");
            if (!NativeLibrary.TryGetExport(s_virtDiskHandle, "CreateVirtualDisk", out nint proc))
                throw new InvalidOperationException("vhdx: CreateVirtualDisk export not found in virtdisk.dll");
            s_createVirtualDisk = (delegate* unmanaged[Stdcall]<byte*, char*, uint, nint, uint, uint, byte*, nint, nint*, uint>)proc;
        }
    }

    /// <summary>
    /// Creates a Windows-native VHDX 1.0 container (dynamic or fixed) via virtdisk.dll without Administrator privileges.
    /// </summary>
    public static void Create(string path, ulong sizeBytes, bool fixedSize = false, bool overwrite = false)
    {
        if (sizeBytes < 4 * OneMiB)
            throw new ArgumentOutOfRangeException(nameof(sizeBytes), $"vhdx: minimum virtual disk size is 4 MiB (got {sizeBytes})");
        if (sizeBytes % OneMiB != 0)
            sizeBytes = ((sizeBytes + OneMiB - 1) / OneMiB) * OneMiB;

        EnsureLoaded();

        string absPath = Path.GetFullPath(path);
        string? parentDir = Path.GetDirectoryName(absPath);
        if (!string.IsNullOrEmpty(parentDir))
            Directory.CreateDirectory(parentDir);

        if (File.Exists(absPath))
        {
            if (!overwrite)
                throw new IOException($"vhdx: '{absPath}' already exists (pass -force to overwrite)");
            File.Delete(absPath);
        }

        // VIRTUAL_STORAGE_TYPE (20 bytes): DeviceId (u32 @ 0) + VendorId (16B GUID @ 4)
        Span<byte> vst = stackalloc byte[20];
        vst.Clear();
        BinaryPrimitives.WriteUInt32LittleEndian(vst[0..4], VirtualStorageTypeDeviceVhdx);
        VendorMicrosoftGuid.CopyTo(vst[4..20]);

        uint blockSize = sizeBytes >= 1024UL * OneMiB ? (uint)(32 * OneMiB) : (uint)(2 * OneMiB);

        // CREATE_VIRTUAL_DISK_PARAMETERS (Version 2, x64 layout = 128 bytes)
        Span<byte> paramBuf = stackalloc byte[128];
        paramBuf.Clear();
        BinaryPrimitives.WriteUInt32LittleEndian(paramBuf[0..4], CreateVirtualDiskVersion2);
        BinaryPrimitives.WriteUInt64LittleEndian(paramBuf[24..32], sizeBytes);
        BinaryPrimitives.WriteUInt32LittleEndian(paramBuf[32..36], blockSize);
        BinaryPrimitives.WriteUInt32LittleEndian(paramBuf[36..40], 512);
        BinaryPrimitives.WriteUInt32LittleEndian(paramBuf[40..44], 4096);

        uint flags = fixedSize ? CreateVirtualDiskFlagFullPhysicalAllocation : CreateVirtualDiskFlagNone;
        nint handle = 0;

        fixed (byte* pVst = vst)
        fixed (byte* pParams = paramBuf)
        fixed (char* pPath = absPath)
        {
            // VirtualDiskAccessMask MUST be VIRTUAL_DISK_ACCESS_NONE (0) for CREATE_VIRTUAL_DISK_VERSION_2.
            uint rc = s_createVirtualDisk(pVst, pPath, 0, 0, flags, 0, pParams, 0, &handle);
            if (rc != 0)
            {
                throw new IOException(
                    $"vhdx: CreateVirtualDisk('{absPath}', {sizeBytes} bytes, fixed={fixedSize}) failed: win32={rc} (0x{rc:x})");
            }
        }

        if (handle != 0)
            CloseHandle(handle);
    }

    /// <summary>
    /// Creates a Windows-native differencing VHDX (.avhdx / .vhdx) linked to <paramref name="parentPath"/>
    /// via virtdisk.dll without Administrator privileges.
    /// </summary>
    public static void CreateDifferencing(string parentPath, string childPath, bool overwrite = false)
    {
        EnsureLoaded();

        string absParent = Path.GetFullPath(parentPath);
        if (!File.Exists(absParent))
            throw new FileNotFoundException($"vhdx: parent disk '{absParent}' not found", absParent);

        string absChild = Path.GetFullPath(childPath);
        string? childDir = Path.GetDirectoryName(absChild);
        if (!string.IsNullOrEmpty(childDir))
            Directory.CreateDirectory(childDir);

        if (File.Exists(absChild))
        {
            if (!overwrite)
                throw new IOException($"vhdx: '{absChild}' already exists (pass -force to overwrite)");
            File.Delete(absChild);
        }

        Span<byte> vst = stackalloc byte[20];
        vst.Clear();
        BinaryPrimitives.WriteUInt32LittleEndian(vst[0..4], VirtualStorageTypeDeviceVhdx);
        VendorMicrosoftGuid.CopyTo(vst[4..20]);

        // CREATE_VIRTUAL_DISK_PARAMETERS Version 2 (128 bytes):
        // ParentPath pointer at offset 48, ParentVirtualStorageType (20B) at offset 68.
        Span<byte> paramBuf = stackalloc byte[128];
        paramBuf.Clear();
        BinaryPrimitives.WriteUInt32LittleEndian(paramBuf[0..4], CreateVirtualDiskVersion2);
        BinaryPrimitives.WriteUInt32LittleEndian(paramBuf[68..72], VirtualStorageTypeDeviceVhdx);
        VendorMicrosoftGuid.CopyTo(paramBuf[72..88]);

        nint handle = 0;
        fixed (byte* pVst = vst)
        fixed (byte* pParams = paramBuf)
        fixed (char* pChild = absChild)
        fixed (char* pParent = absParent)
        {
            BinaryPrimitives.WriteUInt64LittleEndian(paramBuf[48..56], (ulong)(nuint)pParent);
            uint rc = s_createVirtualDisk(pVst, pChild, 0, 0, CreateVirtualDiskFlagNone, 0, pParams, 0, &handle);
            if (rc != 0)
            {
                string hint = rc == 0xC03A001Au
                    ? " (parent VHDX has the NTFS sparse attribute set, e.g. from Discard; run 'vhdx compact' on the parent first)"
                    : string.Empty;
                throw new IOException(
                    $"vhdx: CreateVirtualDisk differencing('{absChild}' -> '{absParent}') failed: win32={rc} (0x{rc:x}){hint}");
            }
        }

        if (handle != 0)
            CloseHandle(handle);
    }
}

/// <summary>
/// Full [MS-VHDX] 1.0 pure-managed, unprivileged block device supporting fixed, dynamic, and differencing (.avhdx/.vhdx)
/// disks, strict Header/Region/Metadata validation, first-write GUID rotation, [MS-VHDX] §4.3 circular log replay
/// (RO overlay &amp; RW commit), sparse Discard hole-punching, physical Compact, and opt-in metadata write-log journaling.
/// </summary>
public sealed unsafe partial class VhdxBlockDevice : IBlockDevice
{
    private const ulong BatStateNotPresent = 0;
    private const ulong BatStateUndefined = 1;
    private const ulong BatStateZero = 2;
    private const ulong BatStateUnmapped = 3;
    private const ulong BatStateFullyPresent = 6;
    private const ulong BatStatePartiallyPresent = 7;

    private const ulong SbBlockNotPresent = 0;
    private const ulong SbBlockPresent = 6;

    private const long VhdxMiB = 1024L * 1024L;
    private const int MaxParentChainDepth = 64;

    private static ReadOnlySpan<byte> FileSig => "vhdxfile"u8;
    private static ReadOnlySpan<byte> HeaderSig => "head"u8;
    private static ReadOnlySpan<byte> RegionSig => "regi"u8;
    private static ReadOnlySpan<byte> MetaSig => "metadata"u8;

    private static ReadOnlySpan<byte> GuidRegionBat =>
    [
        0x66, 0x77, 0xc2, 0x2d, 0x23, 0xf6, 0x00, 0x42,
        0x9d, 0x64, 0x11, 0x5e, 0x9b, 0xfd, 0x4a, 0x08,
    ];

    private static ReadOnlySpan<byte> GuidRegionMetadata =>
    [
        0x06, 0xa2, 0x7c, 0x8b, 0x90, 0x47, 0x9a, 0x4b,
        0xb8, 0xfe, 0x57, 0x5f, 0x05, 0x0f, 0x88, 0x6e,
    ];

    private static ReadOnlySpan<byte> GuidMetaFileParameters =>
    [
        0x37, 0x67, 0xa1, 0xca, 0x36, 0xfa, 0x43, 0x4d,
        0xb3, 0xb6, 0x33, 0xf0, 0xaa, 0x44, 0xe7, 0x6b,
    ];

    private static ReadOnlySpan<byte> GuidMetaVirtualDiskSize =>
    [
        0x24, 0x42, 0xa5, 0x2f, 0x1b, 0xcd, 0x76, 0x48,
        0xb2, 0x11, 0x5d, 0xbe, 0xd8, 0x3b, 0xf4, 0xb8,
    ];

    private static ReadOnlySpan<byte> GuidMetaPage83Data =>
    [
        0xab, 0x12, 0xca, 0xbe, 0xe6, 0xb2, 0x23, 0x45,
        0x93, 0xef, 0xc3, 0x09, 0xe0, 0x00, 0xc7, 0x46,
    ];

    private static ReadOnlySpan<byte> GuidMetaLogicalSectorSize =>
    [
        0x1d, 0xbf, 0x41, 0x81, 0x6f, 0xa9, 0x09, 0x47,
        0xba, 0x47, 0xf2, 0x33, 0xa8, 0xfa, 0xab, 0x5f,
    ];

    private static ReadOnlySpan<byte> GuidMetaPhysicalSectorSize =>
    [
        0xc7, 0x48, 0xa3, 0xcd, 0x5d, 0x44, 0x71, 0x44,
        0x9c, 0xc9, 0xe9, 0x88, 0x52, 0x51, 0xc5, 0x56,
    ];

    private static ReadOnlySpan<byte> GuidMetaParentLocator =>
    [
        0x2d, 0x5f, 0xd3, 0xa8, 0x0b, 0xb3, 0x4d, 0x45,
        0xab, 0xf7, 0xd3, 0xd8, 0x48, 0x34, 0xab, 0x0c,
    ];

    // {B04AEFB7-D19E-4A81-B789-25B8E9445913}
    private static ReadOnlySpan<byte> GuidParentLocatorVhdx =>
    [
        0xb7, 0xef, 0x4a, 0xb0, 0x9e, 0xd1, 0x81, 0x4a,
        0xb7, 0x89, 0x25, 0xb8, 0xe9, 0x44, 0x59, 0x13,
    ];

    private readonly ReaderWriterLockSlim _rwLock = new(LockRecursionPolicy.NoRecursion);
    private SafeFileHandle? _handle;
    private readonly VhdxHeaderState _header;
    private readonly long _virtualSize;
    private readonly ulong _blockSize;
    private readonly int _sectorSize;
    private readonly ulong _chunkRatio;
    private readonly long _batFileOff;
    private readonly uint _batLen;
    private readonly long _metaFileOff;
    private readonly uint _metaLen;
    private readonly uint _vdsItemOff;
    private readonly byte[] _regTableBuf;
    private readonly ulong[] _batEntries;
    private readonly List<(long Start, long End)> _fixedRegions;
    private readonly Dictionary<long, byte[]>? _readOverlay;
    private readonly VhdxBlockDevice? _parent;
    private readonly string? _parentPath;
    private readonly bool _hasParent;
    private readonly bool _leaveAllocated;
    private readonly bool _enableWriteLog;
    private Dictionary<ulong, byte[]>? _sectorBitmaps;
    private readonly HashSet<ulong> _pendingBatIndices = [];

    public VhdxMetrics Metrics { get; } = new();
    internal int PendingBatCount => _pendingBatIndices.Count;

    private long _fileEndOff;
    private bool _fileWriteGuidRotated;
    private bool _dataWriteGuidRotated;
    private int _writeGuidsReady;
    private bool _logActive;
    private ulong _logNextSeq = 1;
    private uint _logWriteOffset;
    private int _sparseAttempted;
    private int _sparseSupported;

    // Test-only hook to simulate sudden power loss with an uncommitted dirty log left in place.
    internal bool LeaveLogDirtyOnDisposeForTest { get; set; }

    // Test-only hook to exercise multi-batch circular log chunking with >1 MiB metadata sector updates
    // without allocating multi-gigabyte payload blocks on CI runners.
    internal void CommitJournaledMetadataSectorsForTest(Dictionary<ulong, byte[]> sectorUpdates)
    {
        _rwLock.EnterWriteLock();
        try
        {
            var handle = _handle ?? throw new ObjectDisposedException(nameof(VhdxBlockDevice));
            EnsureWriteGuidsRotatedLocked(handle, rotateDataGuid: true);
            CommitJournaledMetadataSectorsLocked(handle, sectorUpdates);
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
    }

    public long Size => _virtualSize;
    public int SectorSize => _sectorSize;
    public bool ReadOnly { get; }
    public bool IsFixed => _leaveAllocated;
    public bool HasParent => _hasParent;
    public string? ParentPath => _parentPath;
    public ulong BlockSize => _blockSize;
    public bool WriteLogEnabled => _enableWriteLog;
    public int ReplayedLogEntries { get; }
    public Guid FileWriteGuid => new(_header.FileWriteGuid);
    public Guid DataWriteGuid => new(_header.DataWriteGuid);
    public ulong HeaderSequenceNumber => _header.SequenceNumber;

    private VhdxBlockDevice(
        SafeFileHandle handle,
        bool readOnly,
        VhdxHeaderState header,
        long virtualSize,
        ulong blockSize,
        int sectorSize,
        ulong chunkRatio,
        long batFileOff,
        uint batLen,
        long metaFileOff,
        uint metaLen,
        uint vdsItemOff,
        byte[] regTableBuf,
        ulong[] batEntries,
        long fileEndOff,
        bool leaveAllocated,
        bool hasParent,
        List<(long Start, long End)> fixedRegions,
        Dictionary<long, byte[]>? readOverlay,
        int replayedLogEntries,
        VhdxBlockDevice? parent,
        string? parentPath,
        bool enableWriteLog)
    {
        _handle = handle;
        ReadOnly = readOnly;
        _header = header;
        _virtualSize = virtualSize;
        _blockSize = blockSize;
        _sectorSize = sectorSize;
        _chunkRatio = chunkRatio;
        _batFileOff = batFileOff;
        _batLen = batLen;
        _metaFileOff = metaFileOff;
        _metaLen = metaLen;
        _vdsItemOff = vdsItemOff;
        _regTableBuf = regTableBuf;
        _batEntries = batEntries;
        _fileEndOff = fileEndOff;
        _leaveAllocated = leaveAllocated;
        _hasParent = hasParent;
        _fixedRegions = fixedRegions;
        _readOverlay = readOverlay;
        ReplayedLogEntries = replayedLogEntries;
        _parent = parent;
        _parentPath = parentPath;
        _enableWriteLog = !readOnly && enableWriteLog;
        if (hasParent)
            _sectorBitmaps = new Dictionary<ulong, byte[]>();
    }

    public static bool IsVhdxPath(string path)
    {
        if (string.IsNullOrEmpty(path))
            return false;
        string ext = Path.GetExtension(path);
        return ext.Equals(".vhdx", StringComparison.OrdinalIgnoreCase) ||
               ext.Equals(".avhdx", StringComparison.OrdinalIgnoreCase);
    }

    public static bool HasVhdxSignature(string path)
    {
        try
        {
            if (string.IsNullOrEmpty(path) || !File.Exists(path))
                return false;
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            if (fs.Length < 8)
                return false;
            Span<byte> sig = stackalloc byte[8];
            return fs.Read(sig) == 8 && sig.SequenceEqual(FileSig);
        }
        catch
        {
            return false;
        }
    }

    public static VhdxBlockDevice Open(string path, bool readOnly, VhdxOpenOptions? options = null) =>
        OpenInternal(path, readOnly, options ?? VhdxOpenOptions.Default, depth: 0);

    private static VhdxBlockDevice OpenInternal(string path, bool readOnly, VhdxOpenOptions options, int depth)
    {
        if (depth > MaxParentChainDepth)
            throw new IOException($"vhdx: parent differencing chain exceeds maximum depth ({MaxParentChainDepth})");

        // vhdx-multiwriter: enforce OS-level single-writer lease on RW opens AND write-protection on parent chain!
        FileShare shareMode = (!readOnly || depth > 0) ? FileShare.Read : FileShare.ReadWrite;
        SafeFileHandle handle = File.OpenHandle(
            path,
            FileMode.Open,
            readOnly ? FileAccess.Read : FileAccess.ReadWrite,
            shareMode,
            FileOptions.RandomAccess | FileOptions.Asynchronous);

        VhdxBlockDevice? parentDev = null;
        try
        {
            long fileLen = RandomAccess.GetLength(handle);
            if (fileLen < VhdxMiB)
                throw new IOException($"vhdx: file '{path}' too small ({fileLen} bytes)");

            Span<byte> sig = stackalloc byte[8];
            ReadExact(handle, sig, 0);
            if (!sig.SequenceEqual(FileSig))
                throw new IOException($"vhdx: invalid signature in '{path}'");

            // 1. [MS-VHDX] §2.2.2 Active Header selection: pick highest valid SequenceNumber FIRST (reject equal
            //    sequence numbers on two valid headers), THEN enforce Version == 1 so newer active headers aren't bypassed!
            VhdxHeaderState?[] slotHdrs = new VhdxHeaderState?[2];
            byte[] hdrBuf = new byte[4096];
            for (int slot = 0; slot < 2; slot++)
            {
                long off = slot == 0 ? 0x10000L : 0x20000L;
                if (off + hdrBuf.Length > fileLen)
                    continue;
                ReadExact(handle, hdrBuf, off);
                if (!hdrBuf.AsSpan(0, 4).SequenceEqual(HeaderSig))
                    continue;
                uint storedCrc = BinaryPrimitives.ReadUInt32LittleEndian(hdrBuf.AsSpan(4, 4));
                BinaryPrimitives.WriteUInt32LittleEndian(hdrBuf.AsSpan(4, 4), 0);
                if (Checksums.Crc32c(hdrBuf) != storedCrc)
                    continue;

                slotHdrs[slot] = new VhdxHeaderState
                {
                    ActiveSlot = slot,
                    SequenceNumber = BinaryPrimitives.ReadUInt64LittleEndian(hdrBuf.AsSpan(8, 8)),
                    FileWriteGuid = hdrBuf.AsSpan(16, 16).ToArray(),
                    DataWriteGuid = hdrBuf.AsSpan(32, 16).ToArray(),
                    LogGuid = hdrBuf.AsSpan(48, 16).ToArray(),
                    LogVersion = BinaryPrimitives.ReadUInt16LittleEndian(hdrBuf.AsSpan(64, 2)),
                    Version = BinaryPrimitives.ReadUInt16LittleEndian(hdrBuf.AsSpan(66, 2)),
                    LogLength = BinaryPrimitives.ReadUInt32LittleEndian(hdrBuf.AsSpan(68, 4)),
                    LogOffset = BinaryPrimitives.ReadUInt64LittleEndian(hdrBuf.AsSpan(72, 8)),
                };
            }

            VhdxHeaderState? bestHdr;
            if (slotHdrs[0] is not null && slotHdrs[1] is not null)
            {
                if (slotHdrs[0]!.SequenceNumber == slotHdrs[1]!.SequenceNumber)
                    throw new IOException($"vhdx: both headers in '{path}' share identical SequenceNumber {slotHdrs[0]!.SequenceNumber}");
                bestHdr = slotHdrs[0]!.SequenceNumber > slotHdrs[1]!.SequenceNumber ? slotHdrs[0] : slotHdrs[1];
            }
            else
            {
                bestHdr = slotHdrs[0] ?? slotHdrs[1];
            }

            if (bestHdr is null)
                throw new IOException($"vhdx: no valid VHDX header found in '{path}'");
            if (bestHdr.Version != 1)
                throw new IOException($"vhdx: unsupported active VHDX header version {bestHdr.Version} in '{path}' (only v1 is supported)");

            // 2. [MS-VHDX] §4.3 Log Replay: ALWAYS build read-only overlay first and validate ALL regions,
            //    metadata, and BAT extents BEFORE writing any replay sectors to disk (vhdx-open-validation)!
            VhdxLogReplayOverlay? pendingOverlay = null;
            Dictionary<long, byte[]>? readOverlay = null;
            int replayedEntries = 0;
            long rawFileLen = fileLen;
            if (!CpuCapabilities.IsAllZero(bestHdr.LogGuid))
            {
                var ov = VhdxLog.BuildOverlay(handle, bestHdr, fileLen);
                pendingOverlay = ov;
                readOverlay = ov.Sectors;
                replayedEntries = ov.EntriesReplayed;
                fileLen = ov.EffectiveFileLength;
            }

            // 3. Strict dual Region Table validation (0x30000 & 0x40000) including alignment, bounds, non-overlap & Required flag.
            long batOff = 0, metaOff = 0;
            uint batLen = 0, metaLen = 0;
            var fixedRegions = new List<(long Start, long End)>();
            byte[] regBuf = new byte[65536];
            byte[] savedRegBuf = new byte[65536];
            int validRegTables = 0;

            long logStart = bestHdr.LogLength > 0 && bestHdr.LogOffset >= (ulong)VhdxMiB ? checked((long)bestHdr.LogOffset) : 0;
            long logEnd = logStart > 0 ? checked(logStart + (long)bestHdr.LogLength) : 0;

            foreach (long off in new long[] { 0x30000L, 0x40000L })
            {
                if (off + regBuf.Length > fileLen)
                    continue;
                ReadExactWithOverlay(handle, readOverlay, regBuf, off);
                if (!regBuf.AsSpan(0, 4).SequenceEqual(RegionSig))
                    continue;
                uint storedCrc = BinaryPrimitives.ReadUInt32LittleEndian(regBuf.AsSpan(4, 4));
                BinaryPrimitives.WriteUInt32LittleEndian(regBuf.AsSpan(4, 4), 0);
                if (Checksums.Crc32c(regBuf) != storedCrc)
                    continue;

                uint entryCount = BinaryPrimitives.ReadUInt32LittleEndian(regBuf.AsSpan(8, 4));
                if (entryCount > 2047)
                    continue;

                validRegTables++;
                bool takeRegions = validRegTables == 1;
                if (takeRegions)
                {
                    BinaryPrimitives.WriteUInt32LittleEndian(regBuf.AsSpan(4, 4), storedCrc);
                    Buffer.BlockCopy(regBuf, 0, savedRegBuf, 0, regBuf.Length);
                }
                for (uint i = 0; i < entryCount && 16 + (i + 1) * 32 <= regBuf.Length; i++)
                {
                    int b = 16 + (int)(i * 32);
                    ReadOnlySpan<byte> g = regBuf.AsSpan(b, 16);
                    ulong rOffU64 = BinaryPrimitives.ReadUInt64LittleEndian(regBuf.AsSpan(b + 16, 8));
                    uint rLen = BinaryPrimitives.ReadUInt32LittleEndian(regBuf.AsSpan(b + 24, 4));
                    uint required = BinaryPrimitives.ReadUInt32LittleEndian(regBuf.AsSpan(b + 28, 4));

                    if (g.SequenceEqual(GuidRegionBat))
                    {
                        if (takeRegions) { batOff = (long)rOffU64; batLen = rLen; }
                    }
                    else if (g.SequenceEqual(GuidRegionMetadata))
                    {
                        if (rLen > (uint)VhdxMiB)
                            throw new IOException($"vhdx: metadata region length 0x{rLen:x} exceeds 1 MiB specification cap in '{path}'");
                        if (takeRegions) { metaOff = (long)rOffU64; metaLen = rLen; }
                    }
                    else if (required != 0)
                    {
                        throw new NotSupportedException($"vhdx: unsupported required region {new Guid(g)} in '{path}'");
                    }
                    else if (rOffU64 == 0 && rLen == 0)
                    {
                        // Optional unknown region with zero length/offset occupies no file extent.
                        continue;
                    }

                    // Validate region alignment (1 MiB) and host file bounds strictly without overflow.
                    if (rOffU64 < (ulong)VhdxMiB || (rOffU64 % (ulong)VhdxMiB) != 0 || rLen == 0 || (rLen % (uint)VhdxMiB) != 0)
                        throw new IOException($"vhdx: misaligned or empty region [0x{rOffU64:x}, +0x{rLen:x}) in '{path}'");
                    if (rOffU64 > (ulong)fileLen || rLen > (ulong)fileLen - rOffU64)
                        throw new IOException($"vhdx: region [0x{rOffU64:x}, +0x{rLen:x}) exceeds file length {fileLen} in '{path}'");

                    long rOff = (long)rOffU64;
                    long rEnd = rOff + rLen;

                    if (takeRegions)
                    {
                        // Check non-overlap against log region and all prior fixed regions.
                        if (logEnd > logStart && rOff < logEnd && rEnd > logStart)
                            throw new IOException($"vhdx: region [0x{rOff:x}, 0x{rEnd:x}) overlaps log region [0x{logStart:x}, 0x{logEnd:x})");
                        foreach (var (s, e) in fixedRegions)
                        {
                            if (rOff < e && rEnd > s)
                                throw new IOException($"vhdx: overlapping regions [0x{rOff:x}, 0x{rEnd:x}) and [0x{s:x}, 0x{e:x})");
                        }
                        fixedRegions.Add((rOff, rEnd));
                    }
                }
            }

            if (validRegTables == 0 || batOff == 0 || metaOff == 0)
                throw new IOException($"vhdx: missing valid BAT or Metadata region in '{path}'");

            // 4. Strict Metadata Table validation (bounded <= 1 MiB) including unknown IsRequired (bit 2 = 0x4) items.
            if (metaLen < 65536 || metaLen > (uint)VhdxMiB)
                throw new IOException($"vhdx: invalid metadata region length {metaLen} in '{path}'");
            byte[] metaBuf = new byte[metaLen];
            ReadExactWithOverlay(handle, readOverlay, metaBuf, metaOff);
            if (!metaBuf.AsSpan(0, 8).SequenceEqual(MetaSig))
                throw new IOException($"vhdx: invalid metadata table signature in '{path}'");
            ushort metaCount = BinaryPrimitives.ReadUInt16LittleEndian(metaBuf.AsSpan(10, 2));
            if (metaCount > 2047)
                throw new IOException($"vhdx: invalid metadata entry count {metaCount} in '{path}'");

            ulong blockSize = 0;
            ulong virtualSize = 0;
            uint vdsItemOff = 0;
            uint logicalSectorSize = 512;
            bool leaveAlloc = false;
            bool hasParent = false;
            ParentLocatorInfo? parentLocator = null;

            for (int i = 0; i < metaCount && 32 + (i + 1) * 32 <= metaBuf.Length; i++)
            {
                int b = 32 + i * 32;
                ReadOnlySpan<byte> g = metaBuf.AsSpan(b, 16);
                uint itemOff = BinaryPrimitives.ReadUInt32LittleEndian(metaBuf.AsSpan(b + 16, 4));
                uint itemLen = BinaryPrimitives.ReadUInt32LittleEndian(metaBuf.AsSpan(b + 20, 4));
                uint itemFlags = BinaryPrimitives.ReadUInt32LittleEndian(metaBuf.AsSpan(b + 24, 4));
                bool isRequired = (itemFlags & 0x4u) != 0;

                bool boundsOk = itemLen == 0 || (itemOff >= 65536u && (ulong)itemOff + itemLen <= (ulong)metaBuf.Length);
                if (!boundsOk)
                    throw new IOException($"vhdx: metadata item {i} span [0x{itemOff:x}, +0x{itemLen:x}) out of bounds");
                ReadOnlySpan<byte> val = itemLen > 0 ? metaBuf.AsSpan((int)itemOff, (int)itemLen) : ReadOnlySpan<byte>.Empty;

                if (g.SequenceEqual(GuidMetaFileParameters))
                {
                    if (val.Length < 8)
                        throw new IOException("vhdx: FileParameters metadata item truncated");
                    blockSize = BinaryPrimitives.ReadUInt32LittleEndian(val[0..4]);
                    uint flagsVal = BinaryPrimitives.ReadUInt32LittleEndian(val[4..8]);
                    leaveAlloc = (flagsVal & 1u) != 0;
                    hasParent = (flagsVal & 2u) != 0;
                }
                else if (g.SequenceEqual(GuidMetaVirtualDiskSize))
                {
                    if (val.Length < 8)
                        throw new IOException("vhdx: VirtualDiskSize metadata item truncated");
                    virtualSize = BinaryPrimitives.ReadUInt64LittleEndian(val[0..8]);
                    vdsItemOff = itemOff;
                }
                else if (g.SequenceEqual(GuidMetaLogicalSectorSize))
                {
                    if (val.Length < 4)
                        throw new IOException("vhdx: LogicalSectorSize metadata item truncated");
                    logicalSectorSize = BinaryPrimitives.ReadUInt32LittleEndian(val[0..4]);
                }
                else if (g.SequenceEqual(GuidMetaPhysicalSectorSize) || g.SequenceEqual(GuidMetaPage83Data))
                {
                    // Recognized standard metadata items.
                }
                else if (g.SequenceEqual(GuidMetaParentLocator))
                {
                    parentLocator = ParseParentLocator(val);
                }
                else if (isRequired)
                {
                    throw new NotSupportedException($"vhdx: unsupported required metadata item {new Guid(g)} in '{path}'");
                }
            }

            // Validate [MS-VHDX] §2.2.4 geometry invariants strictly (prevent chunkRatio==0 or malformed capacities!).
            if (logicalSectorSize is not (512u or 4096u))
                throw new IOException($"vhdx: invalid LogicalSectorSize {logicalSectorSize} in '{path}' (expected 512 or 4096)");
            if (blockSize < (ulong)VhdxMiB || blockSize > 256UL * (ulong)VhdxMiB || (blockSize & (blockSize - 1)) != 0)
                throw new IOException($"vhdx: invalid BlockSize 0x{blockSize:x} in '{path}' (must be power of 2 in 1..256 MiB)");
            const ulong maxVirtualDiskSize = 64UL * 1024 * 1024 * 1024 * 1024; // 64 TiB [MS-VHDX] limit
            if (virtualSize == 0 || virtualSize > maxVirtualDiskSize || (virtualSize % logicalSectorSize) != 0)
                throw new IOException($"vhdx: invalid VirtualDiskSize {virtualSize} for sectorSize {logicalSectorSize} in '{path}'");

            ulong chunkRatio = ((1UL << 23) * logicalSectorSize) / blockSize;
            if (chunkRatio == 0)
                throw new IOException($"vhdx: computed chunkRatio is 0 (blockSize={blockSize}, sectorSize={logicalSectorSize})");

            // 5. Differencing chain: evaluate candidates in spec order, opening & verifying DataWriteGuid + geometry on each!
            string? resolvedParentPath = null;
            if (hasParent)
            {
                if (parentLocator is null)
                    throw new IOException($"vhdx: differencing disk '{path}' is missing ParentLocator metadata");
                (parentDev, resolvedParentPath) = OpenValidatedParentChain(
                    path,
                    parentLocator,
                    checked((long)virtualSize),
                    checked((int)logicalSectorSize),
                    depth + 1);
            }

            // 6. Load & validate complete BAT (alignment, valid state, host file bounds, no overlap with headers/regions/blocks!).
            ulong totalPayloadBlocks = (virtualSize + blockSize - 1) / blockSize;
            ulong totalBatEntries;
            if (totalPayloadBlocks == 0)
            {
                totalBatEntries = 0;
            }
            else if (hasParent)
            {
                ulong sbBlocksCount = (totalPayloadBlocks + chunkRatio - 1) / chunkRatio;
                totalBatEntries = sbBlocksCount * (chunkRatio + 1);
            }
            else
            {
                totalBatEntries = totalPayloadBlocks + (totalPayloadBlocks - 1) / chunkRatio;
            }

            if (totalBatEntries > (ulong)batLen / 8)
                throw new IOException($"vhdx: BAT region too small ({batLen} < {totalBatEntries * 8})");

            byte[] batRaw = new byte[checked((int)(totalBatEntries * 8))];
            ReadExactWithOverlay(handle, readOverlay, batRaw, batOff);
            var batEntries = new ulong[totalBatEntries];
            for (int i = 0; i < batEntries.Length; i++)
                batEntries[i] = BinaryPrimitives.ReadUInt64LittleEndian(batRaw.AsSpan(i * 8, 8));

            ValidateBatExtents(batEntries, totalPayloadBlocks, chunkRatio, blockSize, hasParent, fileLen, logStart, logEnd, fixedRegions, path);

            // 7. Only NOW that ALL candidate regions, metadata, parent linkage, and BAT extents passed validation,
            //    commit the RW log replay to disk (with FileWriteGuid rotation BEFORE any disk mutation)!
            bool fileGuidRotatedDuringReplay = false;
            if (pendingOverlay.HasValue && !readOnly)
            {
                VhdxLog.ApplyOverlayAndClearLog(handle, bestHdr, pendingOverlay.Value, rawFileLen, WriteBothHeaders);
                readOverlay = null;
                fileLen = RandomAccess.GetLength(handle);
                fileGuidRotatedDuringReplay = true;
            }

            long fileEnd = fileLen;
            long rem = fileEnd % VhdxMiB;
            if (rem != 0)
                fileEnd += VhdxMiB - rem;

            var dev = new VhdxBlockDevice(
                handle,
                readOnly,
                bestHdr,
                checked((long)virtualSize),
                blockSize,
                checked((int)logicalSectorSize),
                chunkRatio,
                batOff,
                batLen,
                metaOff,
                metaLen,
                vdsItemOff,
                savedRegBuf,
                batEntries,
                fileEnd,
                leaveAlloc,
                hasParent,
                fixedRegions,
                readOverlay,
                replayedEntries,
                parentDev,
                resolvedParentPath,
                options.EnableWriteLog);
            if (fileGuidRotatedDuringReplay)
                dev._fileWriteGuidRotated = true;
            return dev;
        }
        catch
        {
            parentDev?.Dispose();
            handle.Dispose();
            throw;
        }
    }

    private readonly record struct BatExtentEntry(long Start, long End, long BatIdx);

    private static void ValidateBatExtents(
        ulong[] batEntries,
        ulong totalPayloadBlocks,
        ulong chunkRatio,
        ulong blockSize,
        bool hasParent,
        long effectiveFileLen,
        long logStart,
        long logEnd,
        List<(long Start, long End)> fixedRegions,
        string path)
    {
        // O(N log N) collect -> sort -> single linear overlap scan (eliminates O(N^2) List.Insert shifts on large/fragmented VHDX).
        var extents = new List<BatExtentEntry>(fixedRegions.Count + Math.Min(batEntries.Length, 4096) + 4)
        {
            new(0, VhdxMiB, -1),
        };
        if (logEnd > logStart)
            extents.Add(new(logStart, logEnd, -1));
        foreach (var r in fixedRegions)
            extents.Add(new(r.Start, r.End, -1));

        ulong sbBlocksCount = hasParent && totalPayloadBlocks > 0
            ? (totalPayloadBlocks + chunkRatio - 1) / chunkRatio
            : 0;

        for (ulong i = 0; i < (ulong)batEntries.Length; i++)
        {
            ulong entry = batEntries[i];
            ulong state = entry & 0x7UL;
            ulong reservedBits = (entry >> 3) & 0x1FFFFUL;
            if (reservedBits != 0)
                throw new IOException($"vhdx: BAT entry {i} has non-zero reserved bits (0x{entry:x}) in '{path}'");

            bool isSbSlot = (i % (chunkRatio + 1)) == chunkRatio;
            if (isSbSlot)
            {
                if (state == 0) continue; // SB_BLOCK_NOT_PRESENT
                if (state != SbBlockPresent)
                    throw new IOException($"vhdx: invalid sector bitmap BAT state {state} at index {i} in '{path}'");
                if (!hasParent)
                    throw new IOException($"vhdx: sector bitmap BAT entry present on non-differencing disk '{path}'");

                ulong offMb = entry >> 20;
                if (offMb == 0 || offMb > (ulong)(effectiveFileLen / VhdxMiB) - 1)
                    throw new IOException($"vhdx: sector bitmap BAT[{i}] offset 0x{offMb << 20:x} out of bounds (fileLen={effectiveFileLen})");
                long physOff = (long)(offMb * (ulong)VhdxMiB);
                extents.Add(new(physOff, physOff + VhdxMiB, (long)i));
            }
            else
            {
                if (state is BatStateNotPresent or BatStateUndefined or BatStateZero or BatStateUnmapped)
                    continue;
                if (state is not (BatStateFullyPresent or BatStatePartiallyPresent))
                    throw new IOException($"vhdx: invalid payload BAT state {state} at index {i} in '{path}'");
                if (state == BatStatePartiallyPresent && !hasParent)
                    throw new IOException($"vhdx: PARTIALLY_PRESENT payload block at index {i} on non-differencing disk '{path}'");

                ulong offMb = entry >> 20;
                ulong blkMbs = blockSize / (ulong)VhdxMiB;
                if (offMb == 0 || blkMbs > (ulong)(effectiveFileLen / VhdxMiB) || offMb > (ulong)(effectiveFileLen / VhdxMiB) - blkMbs)
                    throw new IOException($"vhdx: payload BAT[{i}] extent [0x{offMb << 20:x}, +0x{blockSize:x}) exceeds file length {effectiveFileLen} in '{path}'");
                long physOff = (long)(offMb * (ulong)VhdxMiB);
                extents.Add(new(physOff, physOff + (long)blockSize, (long)i));
            }
        }

        extents.Sort(static (a, b) =>
        {
            int c = a.Start.CompareTo(b.Start);
            return c != 0 ? c : a.BatIdx.CompareTo(b.BatIdx);
        });

        for (int i = 1; i < extents.Count; i++)
        {
            var prev = extents[i - 1];
            var cur = extents[i];
            if (cur.Start < prev.End)
            {
                long culprit = cur.BatIdx >= 0 ? cur.BatIdx : prev.BatIdx;
                var a = cur.BatIdx >= 0 ? cur : prev;
                var b = cur.BatIdx >= 0 ? prev : cur;
                throw new IOException(
                    $"vhdx: BAT[{culprit}] extent [0x{a.Start:x}, 0x{a.End:x}) overlaps existing container/block extent [0x{b.Start:x}, 0x{b.End:x}) in '{path}'");
            }
        }
        _ = sbBlocksCount;
    }

    private ulong PayloadBatIndex(ulong blkIdx) => blkIdx + (blkIdx / _chunkRatio);

    private ulong SectorBitmapBatIndex(ulong chunkIdx) => chunkIdx * (_chunkRatio + 1) + _chunkRatio;

    private byte[] GetOrLoadSectorBitmapLocked(SafeFileHandle handle, ulong chunkIdx)
    {
        _sectorBitmaps ??= new Dictionary<ulong, byte[]>();
        if (_sectorBitmaps.TryGetValue(chunkIdx, out byte[]? cached))
            return cached;

        ulong sbBatIdx = SectorBitmapBatIndex(chunkIdx);
        ulong sbEntry = _batEntries[sbBatIdx];
        if ((sbEntry & 0x7UL) != SbBlockPresent)
            throw new IOException($"vhdx: missing sector bitmap block (state={sbEntry & 0x7UL}) for chunk {chunkIdx}");

        long sbPhysOff = (long)((sbEntry >> 20) << 20);
        byte[] sb = new byte[VhdxMiB];
        ReadExactWithOverlay(handle, _readOverlay, sb, sbPhysOff);
        _sectorBitmaps[chunkIdx] = sb;
        return sb;
    }

    private (byte[] Bitmap, long PhysOffset, bool NewlyAllocated, ulong SbBatIdx, ulong NewSbBatEntry) EnsureSectorBitmapAllocatedLocked(
        SafeFileHandle handle,
        ulong chunkIdx)
    {
        ulong sbBatIdx = SectorBitmapBatIndex(chunkIdx);
        ulong sbEntry = _batEntries[sbBatIdx];
        if ((sbEntry & 0x7UL) == SbBlockPresent)
        {
            long physOff = (long)((sbEntry >> 20) << 20);
            return (GetOrLoadSectorBitmapLocked(handle, chunkIdx), physOff, false, sbBatIdx, sbEntry);
        }

        long newPhysOff = _fileEndOff;
        long newEnd = newPhysOff + VhdxMiB;
        RandomAccess.SetLength(handle, newEnd);
        _fileEndOff = newEnd;

        byte[] sb = new byte[VhdxMiB];
        _sectorBitmaps ??= new Dictionary<ulong, byte[]>();
        _sectorBitmaps[chunkIdx] = sb;

        ulong newEntry = (((ulong)newPhysOff / (ulong)VhdxMiB) << 20) | SbBlockPresent;
        return (sb, newPhysOff, true, sbBatIdx, newEntry);
    }

    public int ReadAt(Span<byte> buffer, long offset)
    {
        if (buffer.Length == 0)
            return 0;
        if (offset < 0 || offset + buffer.Length > _virtualSize)
            throw new ArgumentOutOfRangeException(nameof(offset), $"vhdx: read off={offset} len={buffer.Length} size={_virtualSize}");

        if (!_rwLock.TryEnterReadLock(0))
        {
            long lockT0 = Stopwatch.GetTimestamp();
            _rwLock.EnterReadLock();
            long lockWait = Stopwatch.GetTimestamp() - lockT0;
            if (lockWait > 0) Interlocked.Add(ref Metrics.RwLockWaitTicks, lockWait);
        }
        try
        {
            Interlocked.Increment(ref Metrics.ReadCalls);
            Interlocked.Add(ref Metrics.ReadBytes, buffer.Length);
            var handle = _handle ?? throw new ObjectDisposedException(nameof(VhdxBlockDevice));
            int done = 0;
            while (done < buffer.Length)
            {
                ulong curOff = (ulong)(offset + done);
                ulong blkIdx = curOff / _blockSize;
                ulong inBlk = curOff % _blockSize;
                int n = (int)Math.Min((ulong)(buffer.Length - done), _blockSize - inBlk);

                ulong entry = _batEntries[PayloadBatIndex(blkIdx)];
                ulong state = entry & 0x7UL;
                switch (state)
                {
                    case BatStateFullyPresent:
                    {
                        long physBlkOff = (long)((entry >> 20) << 20);
                        ReadExactWithOverlay(handle, _readOverlay, buffer.Slice(done, n), physBlkOff + (long)inBlk);
                        break;
                    }
                    case BatStateNotPresent:
                    {
                        if (_parent is not null)
                            _parent.ReadAt(buffer.Slice(done, n), (long)curOff);
                        else
                            buffer.Slice(done, n).Clear();
                        break;
                    }
                    case BatStateUndefined:
                    case BatStateZero:
                    case BatStateUnmapped:
                    {
                        buffer.Slice(done, n).Clear();
                        break;
                    }
                    case BatStatePartiallyPresent:
                    {
                        if (_parent is null)
                            throw new IOException($"vhdx: PAYLOAD_BLOCK_PARTIALLY_PRESENT is invalid on non-differencing disk (block {blkIdx})");
                        long physBlkOff = (long)((entry >> 20) << 20);
                        ReadPartiallyPresentBlockLocked(handle, blkIdx, inBlk, physBlkOff, buffer.Slice(done, n));
                        break;
                    }
                    default:
                        throw new IOException($"vhdx: unsupported BAT state {state} for block {blkIdx}");
                }
                done += n;
            }
            return done;
        }
        finally
        {
            _rwLock.ExitReadLock();
        }
    }

    private void ReadPartiallyPresentBlockLocked(
        SafeFileHandle handle,
        ulong blkIdx,
        ulong inBlk,
        long physBlkOff,
        Span<byte> dest)
    {
        ulong chunkIdx = blkIdx / _chunkRatio;
        ulong secSize = (ulong)_sectorSize;
        ulong sectorsPerBlock = _blockSize / secSize;
        ulong blockBaseSectorInChunk = (blkIdx % _chunkRatio) * sectorsPerBlock;

        // Safe concurrent cache read: under read lock, load on demand with lock on _sectorBitmaps.
        byte[] sb;
        lock (_sectorBitmaps!)
        {
            sb = GetOrLoadSectorBitmapLocked(handle, chunkIdx);
        }

        int pos = 0;
        while (pos < dest.Length)
        {
            ulong curInBlk = inBlk + (ulong)pos;
            ulong secInBlk = curInBlk / secSize;
            ulong secInChunk = blockBaseSectorInChunk + secInBlk;
            bool present = (sb[secInChunk >> 3] & (1 << (int)(secInChunk & 7))) != 0;

            // Coalesce consecutive sectors having the same present/absent state into one contiguous read!
            int runBytes = (int)Math.Min((ulong)(dest.Length - pos), secSize - (curInBlk % secSize));
            ulong nextSecInBlk = secInBlk + 1;
            while (pos + runBytes < dest.Length && nextSecInBlk < sectorsPerBlock)
            {
                ulong nextSecInChunk = blockBaseSectorInChunk + nextSecInBlk;
                bool nextPresent = (sb[nextSecInChunk >> 3] & (1 << (int)(nextSecInChunk & 7))) != 0;
                if (nextPresent != present)
                    break;
                int add = (int)Math.Min((ulong)(dest.Length - pos - runBytes), secSize);
                runBytes += add;
                nextSecInBlk++;
            }

            if (present)
            {
                ReadExactWithOverlay(handle, _readOverlay, dest.Slice(pos, runBytes), physBlkOff + (long)curInBlk);
            }
            else
            {
                long virtualOff = checked((long)(blkIdx * _blockSize + curInBlk));
                _parent!.ReadAt(dest.Slice(pos, runBytes), virtualOff);
            }
            pos += runBytes;
        }
    }

    public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
    {
        if (ReadOnly)
            throw new InvalidOperationException("vhdx: device is read-only");
        if (buffer.Length == 0)
            return 0;
        if (offset < 0 || offset + buffer.Length > _virtualSize)
            throw new ArgumentOutOfRangeException(nameof(offset), $"vhdx: write off={offset} len={buffer.Length} size={_virtualSize}");

        int done = 0;

        // Concurrent ReadLock fast path: once FileWriteGuid & DataWriteGuid are rotated and persisted,
        // already-allocated BatStateFullyPresent payload blocks have immutable physical offsets while
        // Sync/Discard/Compact/Dispose take the exclusive WriteLock, and Windows RandomAccess.Write uses
        // stateless OVERLAPPED offsets natively supporting multi-threaded concurrent I/O.
        if (Volatile.Read(ref _writeGuidsReady) != 0)
        {
            if (!_rwLock.TryEnterReadLock(0))
            {
                long rLockT0 = Stopwatch.GetTimestamp();
                _rwLock.EnterReadLock();
                long rLockWait = Stopwatch.GetTimestamp() - rLockT0;
                if (rLockWait > 0) Interlocked.Add(ref Metrics.RwLockWaitTicks, rLockWait);
            }
            try
            {
                var handle = _handle ?? throw new ObjectDisposedException(nameof(VhdxBlockDevice));
                while (done < buffer.Length)
                {
                    ulong curOff = (ulong)(offset + done);
                    ulong blkIdx = curOff / _blockSize;
                    ulong inBlk = curOff % _blockSize;
                    int n = (int)Math.Min((ulong)(buffer.Length - done), _blockSize - inBlk);

                    ulong batIdx = PayloadBatIndex(blkIdx);
                    ulong entry = _batEntries[batIdx];
                    if ((entry & 0x7UL) != BatStateFullyPresent)
                        break;

                    long physBlkOff = (long)((entry >> 20) << 20);
                    RandomAccess.Write(handle, buffer.Slice(done, n), physBlkOff + (long)inBlk);
                    done += n;
                }
            }
            finally
            {
                _rwLock.ExitReadLock();
            }

            if (done == buffer.Length)
            {
                Interlocked.Increment(ref Metrics.WriteCalls);
                Interlocked.Add(ref Metrics.WriteBytes, buffer.Length);
                return done;
            }
        }

        // Slow path: first-write GUID rotation or unallocated / differencing block allocation requires WriteLock.
        long lockT0 = Stopwatch.GetTimestamp();
        _rwLock.EnterWriteLock();
        long lockWait = Stopwatch.GetTimestamp() - lockT0;
        if (lockWait > 0) Interlocked.Add(ref Metrics.RwLockWaitTicks, lockWait);
        try
        {
            Interlocked.Increment(ref Metrics.WriteCalls);
            Interlocked.Add(ref Metrics.WriteBytes, buffer.Length);
            var handle = _handle ?? throw new ObjectDisposedException(nameof(VhdxBlockDevice));
            EnsureWriteGuidsRotatedLocked(handle, rotateDataGuid: true);

            while (done < buffer.Length)
            {
                ulong curOff = (ulong)(offset + done);
                ulong blkIdx = curOff / _blockSize;
                ulong inBlk = curOff % _blockSize;
                int n = (int)Math.Min((ulong)(buffer.Length - done), _blockSize - inBlk);
                ReadOnlySpan<byte> slice = buffer.Slice(done, n);

                ulong batIdx = PayloadBatIndex(blkIdx);
                ulong entry = _batEntries[batIdx];
                ulong state = entry & 0x7UL;

                if (state == BatStateFullyPresent)
                {
                    // Zero-overhead hot path for already-allocated payload blocks (fixed, dynamic, or differencing).
                    long physBlkOff = (long)((entry >> 20) << 20);
                    RandomAccess.Write(handle, slice, physBlkOff + (long)inBlk);
                }
                else if (_parent is null)
                {
                    // Standalone dynamic VHDX allocation path: extend file & write payload now,
                    // deferring BAT publication until Sync()/Dispose() so all blocks allocated in a transaction
                    // share ONE payload FlushToDisk barrier -> ONE coalesced BAT write -> ONE BAT FlushToDisk barrier.
                    // On crash before Sync(), on-disk BAT remains NotPresent so BAT never points to unflushed payload.
                    if (!CpuCapabilities.IsAllZero(slice))
                    {
                        long physBlkOff = _fileEndOff;
                        long newEnd = physBlkOff + (long)_blockSize;
                        long slT0 = Stopwatch.GetTimestamp();
                        RandomAccess.SetLength(handle, newEnd);
                        Interlocked.Add(ref Metrics.SetLengthTicks, Stopwatch.GetTimestamp() - slT0);
                        _fileEndOff = newEnd;

                        RandomAccess.Write(handle, slice, physBlkOff + (long)inBlk);

                        ulong newEntry = (((ulong)physBlkOff / (ulong)VhdxMiB) << 20) | BatStateFullyPresent;
                        _batEntries[batIdx] = newEntry;
                        _pendingBatIndices.Add(batIdx);
                        Interlocked.Increment(ref Metrics.BlocksAllocated);
                    }
                }
                else
                {
                    WriteDifferencingBlockLocked(handle, blkIdx, batIdx, entry, state, inBlk, slice);
                }

                done += n;
            }
            return done;
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
    }

    private void WriteDifferencingBlockLocked(
        SafeFileHandle handle,
        ulong blkIdx,
        ulong batIdx,
        ulong entry,
        ulong state,
        ulong inBlk,
        ReadOnlySpan<byte> slice)
    {
        if (state is BatStateZero or BatStateUnmapped or BatStateUndefined)
        {
            // Logically all-zero (shadows parent); only allocate if writing non-zero bytes.
            if (CpuCapabilities.IsAllZero(slice))
                return;

            long physBlkOff = _fileEndOff;
            long newEnd = physBlkOff + (long)_blockSize;
            RandomAccess.SetLength(handle, newEnd);
            _fileEndOff = newEnd;

            RandomAccess.Write(handle, slice, physBlkOff + (long)inBlk);
            RandomAccess.FlushToDisk(handle);

            ulong newEntry = (((ulong)physBlkOff / (ulong)VhdxMiB) << 20) | BatStateFullyPresent;
            WriteBatEntryLocked(handle, batIdx, newEntry);
            return;
        }

        // Full-block overwrite on NotPresent can bypass Sector Bitmap completely!
        if (state == BatStateNotPresent && inBlk == 0 && (ulong)slice.Length == _blockSize)
        {
            if (CpuCapabilities.IsAllZero(slice))
            {
                WriteBatEntryLocked(handle, batIdx, BatStateZero);
                return;
            }
            long physBlkOff = _fileEndOff;
            long newEnd = physBlkOff + (long)_blockSize;
            RandomAccess.SetLength(handle, newEnd);
            _fileEndOff = newEnd;

            RandomAccess.Write(handle, slice, physBlkOff);
            RandomAccess.FlushToDisk(handle);

            ulong newEntry = (((ulong)physBlkOff / (ulong)VhdxMiB) << 20) | BatStateFullyPresent;
            WriteBatEntryLocked(handle, batIdx, newEntry);
            return;
        }

        // Partial block write on NotPresent or PartiallyPresent -> maintain Sector Bitmap!
        ulong chunkIdx = blkIdx / _chunkRatio;
        ulong secSize = (ulong)_sectorSize;
        ulong sectorsPerBlock = _blockSize / secSize;
        ulong blockBaseSectorInChunk = (blkIdx % _chunkRatio) * sectorsPerBlock;

        bool newlyAllocatedBlock = state == BatStateNotPresent;
        long targetPhysOff;
        if (newlyAllocatedBlock)
        {
            targetPhysOff = _fileEndOff;
            long newEnd = targetPhysOff + (long)_blockSize;
            RandomAccess.SetLength(handle, newEnd);
            _fileEndOff = newEnd;
        }
        else if (state == BatStatePartiallyPresent)
        {
            targetPhysOff = (long)((entry >> 20) << 20);
        }
        else
        {
            throw new IOException($"vhdx: unsupported BAT state {state} for block {blkIdx}");
        }

        var (sb, sbPhysOff, newlyAllocatedSb, sbBatIdx, newSbEntry) = EnsureSectorBitmapAllocatedLocked(handle, chunkIdx);

        // VHDX-DIFF-BITMAP-DURABILITY: for a newly allocated payload block, explicitly clear its bitmap range
        // first so stale bits from an earlier crashed partial write can never be inherited!
        int blockFirstSbByte = (int)(blockBaseSectorInChunk >> 3);
        int blockLastSbByte = (int)((blockBaseSectorInChunk + sectorsPerBlock - 1) >> 3);
        if (newlyAllocatedBlock)
            Array.Clear(sb, blockFirstSbByte, blockLastSbByte - blockFirstSbByte + 1);

        // Handle unaligned leading/trailing sub-sector edges by seeding absent edge sectors from parent.
        ulong firstSecInBlk = inBlk / secSize;
        ulong lastByteInBlk = inBlk + (ulong)slice.Length;
        ulong lastSecInBlk = (lastByteInBlk - 1) / secSize;

        if ((inBlk % secSize) != 0)
        {
            ulong sChunk = blockBaseSectorInChunk + firstSecInBlk;
            bool alreadyPresent = !newlyAllocatedBlock && ((sb[sChunk >> 3] & (1 << (int)(sChunk & 7))) != 0);
            if (!alreadyPresent)
            {
                byte[] edgeSec = new byte[_sectorSize];
                _parent!.ReadAt(edgeSec, checked((long)(blkIdx * _blockSize + firstSecInBlk * secSize)));
                RandomAccess.Write(handle, edgeSec, targetPhysOff + (long)(firstSecInBlk * secSize));
            }
        }
        if ((lastByteInBlk % secSize) != 0 && (lastSecInBlk != firstSecInBlk || (inBlk % secSize) == 0))
        {
            ulong sChunk = blockBaseSectorInChunk + lastSecInBlk;
            bool alreadyPresent = !newlyAllocatedBlock && ((sb[sChunk >> 3] & (1 << (int)(sChunk & 7))) != 0);
            if (!alreadyPresent)
            {
                byte[] edgeSec = new byte[_sectorSize];
                _parent!.ReadAt(edgeSec, checked((long)(blkIdx * _blockSize + lastSecInBlk * secSize)));
                RandomAccess.Write(handle, edgeSec, targetPhysOff + (long)(lastSecInBlk * secSize));
            }
        }

        // Write payload bytes to child block and flush BEFORE publishing Sector Bitmap & BAT!
        RandomAccess.Write(handle, slice, targetPhysOff + (long)inBlk);
        RandomAccess.FlushToDisk(handle);

        // Mark all touched logical sectors present in the Sector Bitmap.
        int firstSbByte = newlyAllocatedBlock ? blockFirstSbByte : (int)((blockBaseSectorInChunk + firstSecInBlk) >> 3);
        int lastSbByte = newlyAllocatedBlock ? blockLastSbByte : (int)((blockBaseSectorInChunk + lastSecInBlk) >> 3);
        for (ulong s = firstSecInBlk; s <= lastSecInBlk; s++)
        {
            ulong sc = blockBaseSectorInChunk + s;
            sb[sc >> 3] |= (byte)(1 << (int)(sc & 7));
        }

        // Check if every sector in this payload block is now present -> promote to FullyPresent!
        bool allSectorsPresent = IsWholeBlockMarkedPresent(sb, blockBaseSectorInChunk, sectorsPerBlock);
        ulong nextBlockState = allSectorsPresent ? BatStateFullyPresent : BatStatePartiallyPresent;
        ulong nextBlockEntry = (((ulong)targetPhysOff / (ulong)VhdxMiB) << 20) | nextBlockState;

        if (_enableWriteLog)
        {
            var sectorUpdates = new Dictionary<ulong, byte[]>();
            int firstSbPage = firstSbByte / VhdxLog.LogSectorSize;
            int lastSbPage = lastSbByte / VhdxLog.LogSectorSize;
            for (int page = firstSbPage; page <= lastSbPage; page++)
            {
                ulong pageFileOff = (ulong)(sbPhysOff + page * VhdxLog.LogSectorSize);
                byte[] pageCopy = new byte[VhdxLog.LogSectorSize];
                Buffer.BlockCopy(sb, page * VhdxLog.LogSectorSize, pageCopy, 0, VhdxLog.LogSectorSize);
                sectorUpdates[pageFileOff] = pageCopy;
            }

            if (newlyAllocatedSb)
                _batEntries[sbBatIdx] = newSbEntry;
            _batEntries[batIdx] = nextBlockEntry;

            if (newlyAllocatedSb)
                AddBatPageToUpdates(sectorUpdates, sbBatIdx);
            if (newlyAllocatedBlock || nextBlockEntry != entry)
                AddBatPageToUpdates(sectorUpdates, batIdx);

            CommitJournaledMetadataSectorsLocked(handle, sectorUpdates);
        }
        else
        {
            // Direct write with strict ordering: payload flushed above -> Sector Bitmap flushed -> BAT flushed!
            int sbLen = lastSbByte - firstSbByte + 1;
            RandomAccess.Write(handle, sb.AsSpan(firstSbByte, sbLen), sbPhysOff + firstSbByte);
            RandomAccess.FlushToDisk(handle);

            Span<byte> eb = stackalloc byte[8];
            if (newlyAllocatedSb)
            {
                _batEntries[sbBatIdx] = newSbEntry;
                BinaryPrimitives.WriteUInt64LittleEndian(eb, newSbEntry);
                RandomAccess.Write(handle, eb, _batFileOff + (long)sbBatIdx * 8);
            }
            if (newlyAllocatedBlock || nextBlockEntry != entry)
            {
                _batEntries[batIdx] = nextBlockEntry;
                BinaryPrimitives.WriteUInt64LittleEndian(eb, nextBlockEntry);
                RandomAccess.Write(handle, eb, _batFileOff + (long)batIdx * 8);
            }
            RandomAccess.FlushToDisk(handle);
        }
    }

    private static bool IsWholeBlockMarkedPresent(byte[] sb, ulong startSectorInChunk, ulong sectorCount)
    {
        // sectorsPerBlock is always a multiple of 8 (min BlockSize=1MiB / max LogicalSectorSize=4096 = 256 sectors = 32 bytes).
        if ((startSectorInChunk & 7) == 0 && (sectorCount & 7) == 0)
        {
            int byteStart = (int)(startSectorInChunk >> 3);
            int byteCount = (int)(sectorCount >> 3);
            for (int i = 0; i < byteCount; i++)
            {
                if (sb[byteStart + i] != 0xFF)
                    return false;
            }
            return true;
        }
        for (ulong i = 0; i < sectorCount; i++)
        {
            ulong sc = startSectorInChunk + i;
            if ((sb[sc >> 3] & (1 << (int)(sc & 7))) == 0)
                return false;
        }
        return true;
    }

    private void WriteBatEntryLocked(SafeFileHandle handle, ulong batIdx, ulong newEntry, bool forceLog = false)
    {
        _batEntries[batIdx] = newEntry;
        if (!_enableWriteLog && !forceLog)
        {
            Span<byte> eb = stackalloc byte[8];
            BinaryPrimitives.WriteUInt64LittleEndian(eb, newEntry);
            RandomAccess.Write(handle, eb, _batFileOff + (long)batIdx * 8);
            RandomAccess.FlushToDisk(handle);
            return;
        }

        var updates = new Dictionary<ulong, byte[]>(1);
        AddBatPageToUpdates(updates, batIdx);
        CommitJournaledMetadataSectorsLocked(handle, updates);
    }

    private void AddBatPageToUpdates(Dictionary<ulong, byte[]> updates, ulong batIdx)
    {
        long byteOff = (long)batIdx * 8;
        long pageStart = (byteOff / VhdxLog.LogSectorSize) * VhdxLog.LogSectorSize;
        ulong fileOff = (ulong)(_batFileOff + pageStart);

        byte[] page = new byte[VhdxLog.LogSectorSize];
        int firstEntry = (int)(pageStart / 8);
        int entriesInPage = VhdxLog.LogSectorSize / 8;
        for (int i = 0; i < entriesInPage && firstEntry + i < _batEntries.Length; i++)
            BinaryPrimitives.WriteUInt64LittleEndian(page.AsSpan(i * 8, 8), _batEntries[firstEntry + i]);

        updates[fileOff] = page;
    }

    private void CommitJournaledMetadataSectorsLocked(SafeFileHandle handle, Dictionary<ulong, byte[]> sectorUpdates)
    {
        if (sectorUpdates.Count == 0)
            return;

        var list = new List<(ulong FileOffset, byte[] Sector4K)>(sectorUpdates.Count);
        foreach (var (off, data) in sectorUpdates)
            list.Add((off, data));
        if (list.Count > 1)
            list.Sort(static (a, b) => a.FileOffset.CompareTo(b.FileOffset));

        // Ensure the circular log region exists before computing per-entry batch capacity.
        if (!_logActive && (_header.LogLength < VhdxMiB || _header.LogOffset < (ulong)VhdxMiB))
        {
            long logOff = _fileEndOff;
            long newEnd = logOff + VhdxMiB;
            RandomAccess.SetLength(handle, newEnd);
            _fileEndOff = newEnd;
            RandomAccess.FlushToDisk(handle);
            _header.LogOffset = (ulong)logOff;
            _header.LogLength = (uint)VhdxMiB;
            _header.LogVersion = 0;
        }

        int maxPerEntry = VhdxLog.MaxDataUpdatesPerEntry(_header.LogLength);
        if (maxPerEntry < 1)
            throw new IOException($"vhdx: log region length {_header.LogLength} is too small for journaled metadata commit");

        // Automatically split large sparse BAT flushes across consecutive crash-safe circular log transactions
        // so oversized batches never exceed _header.LogLength or overwrite the previous valid sequence mid-write.
        if (list.Count <= maxPerEntry)
        {
            CommitSingleJournaledEntryLocked(handle, list);
            return;
        }

        for (int off = 0; off < list.Count; off += maxPerEntry)
        {
            int take = Math.Min(maxPerEntry, list.Count - off);
            var chunk = list.GetRange(off, take);
            CommitSingleJournaledEntryLocked(handle, chunk);
        }
    }

    private void CommitSingleJournaledEntryLocked(SafeFileHandle handle, List<(ulong FileOffset, byte[] Sector4K)> list)
    {
        if (!_logActive)
        {
            // vhdx-first-log-entry: ALWAYS persist the first valid log entry to disk BEFORE writing non-zero
            // LogGuid into the VHDX headers! Every crash boundary is either a clean header or a valid replayable log.
            byte[] pendingLogGuid = new byte[16];
            RandomNumberGenerator.Fill(pendingLogGuid);
            _logNextSeq = 1;
            _logWriteOffset = 0;

            byte[] firstEntry = VhdxLog.BuildLogEntry(
                0u,
                _logNextSeq++,
                pendingLogGuid,
                (ulong)_fileEndOff,
                (ulong)_fileEndOff,
                list);

            if ((uint)firstEntry.Length > _header.LogLength)
                throw new IOException($"vhdx: log entry size {firstEntry.Length} exceeds log region length {_header.LogLength}");

            // 1. Write & flush the first valid log entry while headers STILL have LogGuid == 0!
            VhdxLog.WriteCircularLogEntry(handle, _header.LogOffset, _header.LogLength, 0, firstEntry);
            RandomAccess.FlushToDisk(handle);

            // 2. Now publish non-zero LogGuid into both VHDX headers + flush barrier!
            pendingLogGuid.CopyTo(_header.LogGuid, 0);
            _header.LogVersion = 0;
            WriteBothHeaders(handle, _header);
            RandomAccess.FlushToDisk(handle);
            _logActive = true;

            // 3. Apply metadata sectors in place + flush barrier!
            foreach (var (off, data) in list)
                RandomAccess.Write(handle, data, checked((long)off));
            RandomAccess.FlushToDisk(handle);

            _logWriteOffset = (uint)firstEntry.Length % _header.LogLength;
            return;
        }

        uint entryTail = _logWriteOffset;
        byte[] logEntry = VhdxLog.BuildLogEntry(
            entryTail,
            _logNextSeq++,
            _header.LogGuid,
            (ulong)_fileEndOff,
            (ulong)_fileEndOff,
            list);

        if ((uint)logEntry.Length > _header.LogLength)
            throw new IOException($"vhdx: log entry size {logEntry.Length} exceeds log region length {_header.LogLength}");

        // 1. Persist log entry into circular log + barrier.
        VhdxLog.WriteCircularLogEntry(handle, _header.LogOffset, _header.LogLength, _logWriteOffset, logEntry);
        RandomAccess.FlushToDisk(handle);

        // 2. Apply metadata sectors in place + barrier.
        foreach (var (off, data) in list)
            RandomAccess.Write(handle, data, checked((long)off));
        RandomAccess.FlushToDisk(handle);

        _logWriteOffset = (_logWriteOffset + (uint)logEntry.Length) % _header.LogLength;
    }

    private void ResetActiveLogLocked(SafeFileHandle handle)
    {
        if (!_logActive)
            return;
        RandomAccess.FlushToDisk(handle);
        Array.Clear(_header.LogGuid);
        WriteBothHeaders(handle, _header);
        RandomAccess.FlushToDisk(handle);
        _logActive = false;
    }

    private void FlushPendingBatLocked(SafeFileHandle handle)
    {
        if (_pendingBatIndices.Count == 0)
            return;

        // Barrier 1: Flush all newly allocated payload blocks and file length extension BEFORE publishing BAT.
        long allocFlushT0 = Stopwatch.GetTimestamp();
        RandomAccess.FlushToDisk(handle);
        Interlocked.Add(ref Metrics.AllocFlushTicks, Stopwatch.GetTimestamp() - allocFlushT0);

        long batT0 = Stopwatch.GetTimestamp();
        int count = _pendingBatIndices.Count;
        if (!_enableWriteLog)
        {
            ulong[] sorted = new ulong[count];
            _pendingBatIndices.CopyTo(sorted);
            if (count > 1)
                Array.Sort(sorted);

            Span<byte> eb = stackalloc byte[8];
            int i = 0;
            while (i < count)
            {
                ulong firstIdx = sorted[i];
                int run = 1;
                while (i + run < count && sorted[i + run] == firstIdx + (ulong)run && run < 512)
                    run++;

                if (run == 1)
                {
                    BinaryPrimitives.WriteUInt64LittleEndian(eb, _batEntries[firstIdx]);
                    RandomAccess.Write(handle, eb, _batFileOff + (long)firstIdx * 8);
                }
                else
                {
                    byte[] buf = ArrayPool<byte>.Shared.Rent(run * 8);
                    try
                    {
                        for (int k = 0; k < run; k++)
                            BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(k * 8, 8), _batEntries[firstIdx + (ulong)k]);
                        RandomAccess.Write(handle, buf.AsSpan(0, run * 8), _batFileOff + (long)firstIdx * 8);
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(buf);
                    }
                }
                i += run;
            }

            // Barrier 2: Flush published BAT entries to disk.
            RandomAccess.FlushToDisk(handle);
        }
        else
        {
            var updates = new Dictionary<ulong, byte[]>(count);
            foreach (ulong batIdx in _pendingBatIndices)
                AddBatPageToUpdates(updates, batIdx);
            CommitJournaledMetadataSectorsLocked(handle, updates);
        }
        Interlocked.Add(ref Metrics.BatFlushTicks, Stopwatch.GetTimestamp() - batT0);
        Interlocked.Add(ref Metrics.BatEntriesPublished, count);
        Interlocked.Increment(ref Metrics.BatBatchFlushes);
        _pendingBatIndices.Clear();
    }

    public void Sync()
    {
        if (ReadOnly)
            return;
        long lockT0 = Stopwatch.GetTimestamp();
        _rwLock.EnterWriteLock();
        long lockWait = Stopwatch.GetTimestamp() - lockT0;
        if (lockWait > 0) Interlocked.Add(ref Metrics.RwLockWaitTicks, lockWait);
        try
        {
            if (_handle is not null && !_handle.IsInvalid)
            {
                long syncT0 = Stopwatch.GetTimestamp();
                if (_pendingBatIndices.Count > 0)
                    FlushPendingBatLocked(_handle);
                else
                    RandomAccess.FlushToDisk(_handle);
                long syncDt = Stopwatch.GetTimestamp() - syncT0;
                Interlocked.Increment(ref Metrics.SyncCalls);
                Interlocked.Add(ref Metrics.SyncTicks, syncDt);
                Metrics.SyncLatency.RecordTicks(syncDt);
            }
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
    }

    public bool Discard(long offset, long length)
    {
        if (ReadOnly)
            throw new InvalidOperationException("vhdx: device is read-only");
        if (length <= 0)
            return false;
        if (offset < 0 || offset + length > _virtualSize)
            throw new ArgumentOutOfRangeException(nameof(offset), $"vhdx: discard off={offset} len={length} size={_virtualSize}");

        _rwLock.EnterWriteLock();
        try
        {
            var handle = _handle ?? throw new ObjectDisposedException(nameof(VhdxBlockDevice));
            if (_pendingBatIndices.Count > 0)
                FlushPendingBatLocked(handle);
            if (_leaveAllocated)
                return false;

            ulong start = (ulong)offset;
            ulong end = (ulong)(offset + length);
            ulong firstFull = ((start + _blockSize - 1) / _blockSize) * _blockSize;
            bool any = false;
            for (ulong pos = firstFull; pos + _blockSize <= end; pos += _blockSize)
            {
                ulong blkIdx = pos / _blockSize;
                ulong batIdx = PayloadBatIndex(blkIdx);
                ulong entry = _batEntries[batIdx];
                ulong state = entry & 0x7UL;
                if (state is BatStateFullyPresent or BatStatePartiallyPresent)
                {
                    if (!any)
                        EnsureWriteGuidsRotatedLocked(handle, rotateDataGuid: true);

                    long physBlkOff = (long)((entry >> 20) << 20);
                    // vhdx-unlogged-metadata: persist BatStateZero via crash-safe log/flush barrier BEFORE punching any sparse hole!
                    WriteBatEntryLocked(handle, batIdx, BatStateZero, forceLog: true);

                    // Best-effort OS sparse hole-punch ONLY if the file already has FILE_ATTRIBUTE_SPARSE_FILE.
                    if (physBlkOff >= VhdxMiB)
                        _ = TryPunchSparseHole(handle, physBlkOff, (long)_blockSize);

                    any = true;
                }
            }
            return any;
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
    }

    public void Dispose()
    {
        _rwLock.EnterWriteLock();
        try
        {
            if (_handle is not null && !_handle.IsInvalid)
            {
                if (_pendingBatIndices.Count > 0)
                {
                    try { FlushPendingBatLocked(_handle); } catch { }
                }
                if (_logActive && !LeaveLogDirtyOnDisposeForTest)
                {
                    try { ResetActiveLogLocked(_handle); } catch { }
                }
            }
            _handle?.Dispose();
            _handle = null;
            _parent?.Dispose();
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
        _rwLock.Dispose();
    }

    private static void ReadExact(SafeFileHandle handle, Span<byte> dest, long offset)
    {
        int total = 0;
        while (total < dest.Length)
        {
            int n = RandomAccess.Read(handle, dest[total..], offset + total);
            if (n == 0)
                throw new EndOfStreamException($"vhdx: unexpected EOF reading {dest.Length} bytes at offset 0x{offset:x}");
            total += n;
        }
    }

    private static void ReadExactWithOverlay(SafeFileHandle handle, Dictionary<long, byte[]>? overlay, Span<byte> dest, long offset)
    {
        if (overlay is null || overlay.Count == 0)
        {
            ReadExact(handle, dest, offset);
            return;
        }

        long physLen = RandomAccess.GetLength(handle);
        int pos = 0;
        while (pos < dest.Length)
        {
            long cur = offset + pos;
            long secBase = (cur / VhdxLog.LogSectorSize) * VhdxLog.LogSectorSize;
            int inSec = (int)(cur - secBase);
            int take = Math.Min(dest.Length - pos, VhdxLog.LogSectorSize - inSec);

            if (overlay.TryGetValue(secBase, out byte[]? secData))
            {
                secData.AsSpan(inSec, take).CopyTo(dest.Slice(pos, take));
            }
            else if (cur >= physLen)
            {
                dest.Slice(pos, take).Clear();
            }
            else
            {
                int avail = (int)Math.Min(take, physLen - cur);
                ReadExact(handle, dest.Slice(pos, avail), cur);
                if (avail < take)
                    dest.Slice(pos + avail, take - avail).Clear();
            }
            pos += take;
        }
    }
}
