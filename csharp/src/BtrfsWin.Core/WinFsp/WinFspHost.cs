using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.WinFsp;

public sealed class WinFspMountOptions
{
    public string MountPoint { get; init; } = string.Empty;
    public string VolumeName { get; init; } = string.Empty;
    public string UncPrefix { get; init; } = string.Empty;
    public string Subvol { get; init; } = string.Empty;
    public bool ReadOnly { get; init; }
    public bool SyncMode { get; init; }
    public bool HideDotFiles { get; init; }
    public bool CaseSensitive { get; init; }
    public bool EnableStreams { get; init; } = true;
    public AdsLayout AdsLayout { get; init; } = AdsLayout.Default;
    public bool EnableAcl { get; init; }
    public uint? DefaultUid { get; init; }
    public uint? DefaultGid { get; init; }
    public string UidMapPath { get; init; } = string.Empty;
    public WinFspUidMap? UidMap { get; init; }
    public bool DebugLog { get; init; }
    /// <summary>
    /// Optional WinFsp kernel FileInfoTimeout in milliseconds (null = default: 1000ms in sync mode, infinite in writeback mode;
    /// <see cref="WinFspAbi.FileInfoTimeoutInfinite"/> = explicit infinite; finite ms bounds kernel FILE_OBJECT retention).
    /// </summary>
    public uint? FileInfoTimeoutMs { get; init; }
    /// <summary>
    /// Maximum number of directories cached in the WinFsp case-insensitive lookup cache (default 1024).
    /// </summary>
    public int DirCaseCacheMaxDirs { get; init; } = WinFspDirCaseCache.DefaultMaxDirs;
    /// <summary>
    /// Maximum total entries cached across all directories in the WinFsp case-insensitive lookup cache (default 262144).
    /// </summary>
    public int DirCaseCacheMaxEntries { get; init; } = WinFspDirCaseCache.DefaultMaxTotalEntries;
    /// <summary>
    /// Enables WinFsp 2.x custom OVERLAPPED FSP_IOCTL_TRANSACT dispatcher so the running mount can perform
    /// zero-disconnect live cross-process VolumeHandle + MountHandle handoff (Option D).
    /// Automatically falls back to FspFileSystemStartDispatcher if the WinFsp ABI gate does not match.
    /// </summary>
    public bool EnableLiveUpgrade { get; init; } = true;

    public uint ResolveFileInfoTimeoutMs(bool effectiveSyncMode) =>
        FileInfoTimeoutMs ?? (effectiveSyncMode ? 1000u : WinFspAbi.FileInfoTimeoutInfinite);

    public static uint ParseFileInfoTimeoutMs(string value)
    {
        if (string.IsNullOrWhiteSpace(value))
            throw new ArgumentException("missing value for -file-info-timeout-ms");
        string trimmed = value.Trim();
        if (trimmed.Equals("infinite", StringComparison.OrdinalIgnoreCase) ||
            trimmed.Equals("inf", StringComparison.OrdinalIgnoreCase) ||
            trimmed == "-1")
            return WinFspAbi.FileInfoTimeoutInfinite;
        if (!uint.TryParse(trimmed, System.Globalization.NumberStyles.Integer, System.Globalization.CultureInfo.InvariantCulture, out uint ms))
            throw new ArgumentException($"invalid -file-info-timeout-ms value '{value}' (expected non-negative milliseconds or 'infinite')");
        return ms;
    }
}

[SkipLocalsInit]
public sealed unsafe partial class WinFspHost : IDisposable
{
    internal sealed record HandleInodeTarget(
        ulong SubvolId,
        ulong Ino,
        bool IsDir,
        bool IsSymlink,
        bool IsEmptySubvolStub);

    internal sealed class OpenHandle
    {
        private string _path;
        private string _name;
        private HandleInodeTarget _target;

        public nint Id { get; }
        public string Path
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => Volatile.Read(ref _path);
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            set => Volatile.Write(ref _path, value);
        }
        public string Name
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => Volatile.Read(ref _name);
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            set => Volatile.Write(ref _name, value);
        }
        public HandleInodeTarget Target
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => Volatile.Read(ref _target);
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            set => Volatile.Write(ref _target, value);
        }

        public ulong SubvolId => Volatile.Read(ref _target).SubvolId;
        public ulong Ino => Volatile.Read(ref _target).Ino;
        public bool IsDir => Volatile.Read(ref _target).IsDir;
        public bool IsSymlink => Volatile.Read(ref _target).IsSymlink;
        public bool IsEmptySubvolStub => Volatile.Read(ref _target).IsEmptySubvolStub;
        public string? StreamName { get; }
        public string? StreamXattrKey { get; }
        public bool IsStream => StreamXattrKey is not null;
        public bool IsOrphaned;
        public int RefCount;
        public uint GrantedAccess;
        public bool HadWriter;
        public string LastWinPath = string.Empty;

        // Cached user.DOSATTRIB, NTFS EaSize, and optional security.NTACL for O(1) hot-path lookups.
        // XattrVersion is bumped on every InvalidateXattrSummary so concurrent lock-free Read/Write/Flush
        // callbacks can never populate stale xattr summaries after an overlapping SetBasicInfo/SetEa/Rebind.
        public readonly Lock XattrLock = new();
        public int XattrVersion;
        public bool XattrSummaryLoaded;
        public uint? CachedDosAttrib;
        public uint CachedEaSize;
        public bool SdLoaded;
        public byte[]? CachedSd;

        // Per-FileNode cached directory snapshot for O(1) multi-page ReadDirectory Marker continuation.
        // Allocated lazily / only for directory handles so hundreds of thousands of cached file handles avoid unused Lock objects.
        private Lock? _dirLock;
        internal Lock? DirLockOrNull => Volatile.Read(ref _dirLock);
        public List<(string Name, BtrfsFileInfo Fi)>? DirSnapshot;
        public int LastDirIndex;
        public string? LastDirMarker;

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        internal Lock GetDirLock()
        {
            var lk = Volatile.Read(ref _dirLock);
            if (lk is not null)
                return lk;
            var created = new Lock();
            return Interlocked.CompareExchange(ref _dirLock, created, null) ?? created;
        }

        public OpenHandle(
            nint id,
            string path,
            string name,
            ulong subvolId,
            ulong ino,
            bool isDir,
            bool isSymlink,
            bool isEmptySubvolStub,
            string? streamName = null,
            string? streamXattrKey = null,
            uint grantedAccess = WinFspAbi.GenericAll)
        {
            Id = id;
            _path = path;
            _name = name;
            _target = new HandleInodeTarget(subvolId, ino, isDir, isSymlink, isEmptySubvolStub);
            StreamName = streamName;
            StreamXattrKey = streamXattrKey;
            RefCount = 1;
            GrantedAccess = grantedAccess;
            if (isDir)
                _dirLock = new Lock();
        }
    }

    private static readonly ConcurrentDictionary<nint, WinFspHost> ActiveHosts = new();
    private static readonly Lock InterfaceInitLock = new();
    private static FspFileSystemInterface* _sharedInterface;

    private readonly WinFspApi? _api;
    private BtrfsFileSystem _fs;
    private readonly WinFspMountOptions _opts;
    private readonly WinFspUidMap? _uidMap;
    private readonly ulong _sectorSize;
    private readonly string _mountRootPrefix;
    private readonly string _mountDriveLetter;
    private string _volLabel;
    private readonly byte[] _defaultSd;

    private nint _fsPtr;
    private long _nextHandle;
    private int _aliasFlushBusy;
    private readonly Lock _nodeLock = new();
    private readonly ConcurrentDictionary<nint, OpenHandle> _handles;
    private readonly Dictionary<(ulong SubvolId, ulong Ino, string StreamKey), OpenHandle> _nodesByIno = [];
    private int _stopped;
    private int _dispatcherStoppedExternally;
    private readonly ManualResetEventSlim _stoppedEvent = new(false);
    public Exception? LastStopError { get; private set; }
    public bool EffectiveReadOnly => _opts.ReadOnly;
    public string EffectiveReadOnlyReason => _fs.ReadOnlyForced ? _fs.ReadOnlyReason : string.Empty;
    public uint EffectiveFileInfoTimeoutMs => _opts.ResolveFileInfoTimeoutMs(_opts.SyncMode);
    public int DirCaseCacheMaxDirs => _opts.DirCaseCacheMaxDirs;
    public int DirCaseCacheMaxEntries => _opts.DirCaseCacheMaxEntries;
    public WinFspUidMap? UidMap => _uidMap;
    public bool VolumeCaseSensitive => _opts.CaseSensitive;
    public WinFspMetrics Metrics { get; } = new();
    internal readonly WinFspDirCaseCache _caseCache;
    private readonly CaseInsensitiveDirLookup _caseLookupDelegate;

    public BtrfsMetricsConfigSnapshot BuildMetricsConfigSnapshot() => new(
        EffectiveFileInfoTimeoutMs,
        _opts.DirCaseCacheMaxDirs,
        _opts.DirCaseCacheMaxEntries,
        LiveUpgradeActive,
        _opts.EnableStreams);

    // Internal constructor used for offline unit testing without winfsp-x64.dll / winfsp-a64.dll.
    internal WinFspHost(
        BtrfsFileSystem fs,
        IBlockDevice dev,
        ulong sectorSize,
        bool hideDotFiles = false,
        bool caseSensitive = false,
        bool enableStreams = true,
        bool enableAcl = false,
        string? subvol = null,
        string? mountDriveLetter = null,
        int caseCacheMaxDirs = WinFspDirCaseCache.DefaultMaxDirs,
        int caseCacheMaxEntries = WinFspDirCaseCache.DefaultMaxTotalEntries,
        uint? fileInfoTimeoutMs = null,
        AdsLayout adsLayout = AdsLayout.Default,
        WinFspUidMap? uidMap = null)
    {
        _fs = fs;
        var (_, rootPrefix, svRo) = fs.ResolveSubvolumeMountPrefix(subvol);
        _mountRootPrefix = rootPrefix;
        _mountDriveLetter = mountDriveLetter ?? string.Empty;
        _uidMap = uidMap;
        _opts = new WinFspMountOptions
        {
            ReadOnly = dev.ReadOnly || fs.ReadOnly || fs.ReadOnlyForced || svRo,
            HideDotFiles = hideDotFiles,
            CaseSensitive = caseSensitive,
            EnableStreams = enableStreams,
            AdsLayout = adsLayout,
            EnableAcl = enableAcl,
            UidMap = uidMap,
            Subvol = subvol ?? string.Empty,
            FileInfoTimeoutMs = fileInfoTimeoutMs,
            DirCaseCacheMaxDirs = caseCacheMaxDirs,
            DirCaseCacheMaxEntries = caseCacheMaxEntries,
        };
        _sectorSize = sectorSize;
        _volLabel = !string.IsNullOrEmpty(fs.Superblock.LabelString) ? fs.Superblock.LabelString : "Btrfs";
        _defaultSd = OperatingSystem.IsWindows() ? WinFspApi.BuildDefaultSecurityDescriptor() : [];
        _handles = new ConcurrentDictionary<nint, OpenHandle>();
        _caseCache = new WinFspDirCaseCache(Metrics, caseCacheMaxDirs, caseCacheMaxEntries);
        _caseLookupDelegate = _caseCache.LookupOrLoadSnap;
    }

    private WinFspHost(
        WinFspApi api,
        BtrfsFileSystem fs,
        WinFspMountOptions opts,
        ulong sectorSize,
        string mountRootPrefix,
        string volLabel,
        byte[] defaultSd,
        nint fsPtr,
        int initialHandleCapacity = 0)
    {
        _api = api;
        _fs = fs;
        _opts = opts;
        _uidMap = opts.UidMap;
        _sectorSize = sectorSize;
        _mountRootPrefix = mountRootPrefix;
        _mountDriveLetter = opts.MountPoint.Length >= 2 && opts.MountPoint[1] == ':' ? opts.MountPoint[..2] : string.Empty;
        _volLabel = volLabel;
        _defaultSd = defaultSd;
        _fsPtr = fsPtr;
        _handles = initialHandleCapacity > 64
            ? new ConcurrentDictionary<nint, OpenHandle>(DefaultDispatcherThreadCount(), initialHandleCapacity)
            : new ConcurrentDictionary<nint, OpenHandle>();
        _caseCache = new WinFspDirCaseCache(Metrics, opts.DirCaseCacheMaxDirs, opts.DirCaseCacheMaxEntries);
        _caseLookupDelegate = _caseCache.LookupOrLoadSnap;
    }

    internal static FspFileSystemInterface* GetOrCreateInterface()
    {
        if (_sharedInterface != null)
            return _sharedInterface;

        lock (InterfaceInitLock)
        {
            if (_sharedInterface != null)
                return _sharedInterface;

            var tbl = (FspFileSystemInterface*)NativeMemory.AllocZeroed((nuint)sizeof(FspFileSystemInterface));
            tbl->GetVolumeInfo = (nint)(delegate* unmanaged[Stdcall]<nint, FspVolumeInfo*, uint>)&CbGetVolumeInfo;
            tbl->SetVolumeLabel = (nint)(delegate* unmanaged[Stdcall]<nint, char*, FspVolumeInfo*, uint>)&CbSetVolumeLabel;
            tbl->GetSecurityByName = (nint)(delegate* unmanaged[Stdcall]<nint, char*, uint*, void*, nuint*, uint>)&CbGetSecurityByName;
            tbl->Create = (nint)(delegate* unmanaged[Stdcall]<nint, char*, uint, uint, uint, void*, ulong, nint*, FspOpenFileInfo*, uint>)&CbCreate;
            tbl->Open = (nint)(delegate* unmanaged[Stdcall]<nint, char*, uint, uint, nint*, FspOpenFileInfo*, uint>)&CbOpen;
            tbl->Overwrite = (nint)(delegate* unmanaged[Stdcall]<nint, nint, uint, byte, ulong, FspFileInfo*, uint>)&CbOverwrite;
            tbl->Cleanup = (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, uint, void>)&CbCleanup;
            tbl->Close = (nint)(delegate* unmanaged[Stdcall]<nint, nint, void>)&CbClose;
            tbl->Read = (nint)(delegate* unmanaged[Stdcall]<nint, nint, byte*, ulong, uint, uint*, uint>)&CbRead;
            tbl->Write = (nint)(delegate* unmanaged[Stdcall]<nint, nint, byte*, ulong, uint, byte, byte, uint*, FspFileInfo*, uint>)&CbWrite;
            tbl->Flush = (nint)(delegate* unmanaged[Stdcall]<nint, nint, FspFileInfo*, uint>)&CbFlush;
            tbl->GetFileInfo = (nint)(delegate* unmanaged[Stdcall]<nint, nint, FspFileInfo*, uint>)&CbGetFileInfo;
            tbl->SetBasicInfo = (nint)(delegate* unmanaged[Stdcall]<nint, nint, uint, ulong, ulong, ulong, ulong, FspFileInfo*, uint>)&CbSetBasicInfo;
            tbl->SetFileSize = (nint)(delegate* unmanaged[Stdcall]<nint, nint, ulong, byte, FspFileInfo*, uint>)&CbSetFileSize;
            tbl->CanDelete = (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, uint>)&CbCanDelete;
            tbl->Rename = (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, char*, byte, uint>)&CbRename;
            tbl->GetSecurity = (nint)(delegate* unmanaged[Stdcall]<nint, nint, void*, nuint*, uint>)&CbGetSecurity;
            tbl->SetSecurity = (nint)(delegate* unmanaged[Stdcall]<nint, nint, uint, void*, uint>)&CbSetSecurity;
            tbl->ReadDirectory = (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, char*, void*, uint, uint*, uint>)&CbReadDirectory;
            tbl->ResolveReparsePoints = (nint)(delegate* unmanaged[Stdcall]<nint, char*, uint, byte, IoStatusBlock*, void*, nuint*, uint>)&CbResolveReparsePoints;
            tbl->GetReparsePoint = (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, void*, nuint*, uint>)&CbGetReparsePoint;
            tbl->SetReparsePoint = (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, void*, nuint, uint>)&CbSetReparsePoint;
            tbl->DeleteReparsePoint = (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, void*, nuint, uint>)&CbDeleteReparsePoint;
            tbl->GetStreamInfo = (nint)(delegate* unmanaged[Stdcall]<nint, nint, void*, uint, uint*, uint>)&CbGetStreamInfo;
            tbl->GetDirInfoByName = (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, FspDirInfoHeader*, uint>)&CbGetDirInfoByName;
            tbl->Control = (nint)(delegate* unmanaged[Stdcall]<nint, nint, uint, void*, uint, void*, uint, uint*, uint>)&CbControl;
            tbl->SetDelete = (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, byte, uint>)&CbSetDelete;
            tbl->CreateEx = (nint)(delegate* unmanaged[Stdcall]<nint, char*, uint, uint, uint, void*, ulong, void*, uint, byte, nint*, FspOpenFileInfo*, uint>)&CbCreateEx;
            tbl->OverwriteEx = (nint)(delegate* unmanaged[Stdcall]<nint, nint, uint, byte, ulong, void*, uint, FspFileInfo*, uint>)&CbOverwriteEx;
            tbl->GetEa = (nint)(delegate* unmanaged[Stdcall]<nint, nint, void*, uint, uint*, uint>)&CbGetEa;
            tbl->SetEa = (nint)(delegate* unmanaged[Stdcall]<nint, nint, void*, uint, FspFileInfo*, uint>)&CbSetEa;
            tbl->DispatcherStopped = (nint)(delegate* unmanaged[Stdcall]<nint, byte, void>)&CbDispatcherStopped;
            _sharedInterface = tbl;
            return _sharedInterface;
        }
    }

    public static WinFspHost Mount(BtrfsFileSystem fs, IBlockDevice dev, WinFspMountOptions opts) =>
        Mount(fs, dev.ReadOnly, opts);

    public static WinFspHost Mount(BtrfsFileSystem fs, DeviceSet devices, WinFspMountOptions opts) =>
        Mount(fs, devices.ReadOnly, opts);

    public static WinFspHost Mount(BtrfsFileSystem fs, WinFspMountOptions opts) =>
        Mount(fs, fs.ReadOnly, opts);

    private static WinFspHost Mount(BtrfsFileSystem fs, bool devReadOnly, WinFspMountOptions opts)
    {
        var api = WinFspApi.Load();
        byte[] sdBytes = WinFspApi.BuildDefaultSecurityDescriptor();

        var (_, mountRootPrefix, subvolRo) = fs.ResolveSubvolumeMountPrefix(opts.Subvol);
        string uncPrefix = string.IsNullOrWhiteSpace(opts.UncPrefix) ? string.Empty : WinFspAbi.NormalizeUncPrefix(opts.UncPrefix);
        var uidMap = opts.UidMap ?? WinFspUidMap.Load(opts.UidMapPath, opts.DefaultUid, opts.DefaultGid);

        var sb = fs.Superblock;
        bool readOnly = opts.ReadOnly || devReadOnly || fs.ReadOnly || fs.ReadOnlyForced || subvolRo;
        bool syncMode = opts.SyncMode || fs.Options.SyncMode;
        string volLabel = !string.IsNullOrEmpty(opts.VolumeName)
            ? opts.VolumeName
            : (!string.IsNullOrEmpty(sb.LabelString) ? sb.LabelString : "Btrfs");

        WinFspAbi.MapVolumeSectorGeometry(sb.SectorSize, out ushort winFspSectorSize, out ushort sectorsPerAllocUnit);

        // Always set VolFlagCaseSensitiveSearch so WinFsp's kernel ContextByNameTable isolates
        // case-differing sibling files inside per-directory case-sensitive folders (Alpha.txt vs alpha.txt),
        // while user-mode WinFspDirCaseCache enforces per-directory case sensitivity vs insensitivity.
        uint flags = WinFspAbi.VolFlagCaseSensitiveSearch |
                     WinFspAbi.VolFlagCasePreservedNames |
                     WinFspAbi.VolFlagUnicodeOnDisk |
                     WinFspAbi.VolFlagExtendedAttributes |
                     WinFspAbi.VolFlagReparsePoints |
                     WinFspAbi.VolFlagUmNoReparsePointsDirCheck |
                     WinFspAbi.VolFlagPassQueryDirectoryFileName |
                     WinFspAbi.VolFlagSupportsPosixUnlinkRename |
                     WinFspAbi.VolFlagPostCleanupWhenModifiedOnly |
                     WinFspAbi.VolFlagDeviceControl |
                     WinFspAbi.VolFlagAllowOpenInKernelMode |
                     WinFspAbi.VolFlagPostDispositionWhenNecessaryOnly;
        if (readOnly)
            flags |= WinFspAbi.VolFlagReadOnlyVolume;
        if (opts.EnableStreams)
            flags |= WinFspAbi.VolFlagNamedStreams;
        if (opts.EnableAcl)
            flags |= WinFspAbi.VolFlagPersistentAcls;

        uint effectiveFileInfoTimeout = opts.ResolveFileInfoTimeoutMs(syncMode);
        var volParams = new FspVolumeParams
        {
            Version = (ushort)sizeof(FspVolumeParams), // V1 (504 bytes)
            SectorSize = winFspSectorSize,
            SectorsPerAllocationUnit = sectorsPerAllocUnit,
            MaxComponentLength = 255,
            VolumeCreationTime = WinFspAbi.DateTimeToFileTime(DateTime.UtcNow),
            VolumeSerialNumber = BinaryPrimitives.ReadUInt32LittleEndian(sb.Fsid.AsSpan(0, 4)),
            FileInfoTimeout = effectiveFileInfoTimeout,
            Flags = flags,
            FlagsV1 = WinFspAbi.VolFlagV1VolumeInfoTimeoutValid,
            VolumeInfoTimeout = 1000,
        };
        if (!string.IsNullOrEmpty(uncPrefix))
            WinFspAbi.CopyUtf16Fixed(volParams.Prefix, 192, uncPrefix);
        WinFspAbi.CopyUtf16Fixed(volParams.FileSystemName, 16, "Btrfs");

        FspFileSystemInterface* iface = GetOrCreateInterface();

        string controlDevName = !string.IsNullOrEmpty(uncPrefix)
            ? WinFspAbi.NetDeviceName
            : WinFspAbi.DiskDeviceName;

        nint fsPtr = 0;
        uint status;
        fixed (char* pDevName = controlDevName)
        {
            status = api.FsCreate(pDevName, &volParams, iface, &fsPtr);
        }
        if (status != WinFspAbi.StatusSuccess)
            throw new IOException($"winfsp: FspFileSystemCreate({controlDevName}) failed with NTSTATUS 0x{status:x8}");

        var effectiveOpts = new WinFspMountOptions
        {
            MountPoint = opts.MountPoint,
            VolumeName = volLabel,
            UncPrefix = uncPrefix,
            Subvol = opts.Subvol,
            ReadOnly = readOnly,
            SyncMode = syncMode,
            HideDotFiles = opts.HideDotFiles,
            CaseSensitive = opts.CaseSensitive,
            EnableStreams = opts.EnableStreams,
            AdsLayout = opts.AdsLayout,
            EnableAcl = opts.EnableAcl,
            DefaultUid = opts.DefaultUid,
            DefaultGid = opts.DefaultGid,
            UidMapPath = opts.UidMapPath,
            UidMap = uidMap,
            DebugLog = opts.DebugLog,
            FileInfoTimeoutMs = effectiveFileInfoTimeout,
            DirCaseCacheMaxDirs = opts.DirCaseCacheMaxDirs,
            DirCaseCacheMaxEntries = opts.DirCaseCacheMaxEntries,
            EnableLiveUpgrade = opts.EnableLiveUpgrade,
        };
        var host = new WinFspHost(api, fs, effectiveOpts, sb.SectorSize, mountRootPrefix, volLabel, sdBytes, fsPtr);
        ActiveHosts[fsPtr] = host;

        if (api.FsSetGuardStrategyF != null)
            api.FsSetGuardStrategyF(fsPtr, WinFspAbi.OpGuardStrategyFine);
        if (opts.DebugLog && api.FsSetDebugLogF != null)
            api.FsSetDebugLogF(fsPtr, 0xFFFFFFFFu);

        string mp = opts.MountPoint?.Trim() ?? string.Empty;
        if (mp.Length == 3 && mp[1] == ':' && (mp[2] == '\\' || mp[2] == '/'))
            mp = mp[..2];

        // For WinFsp.Net UNC-only mounts (no drive letter requested), skip SetMountPoint so Windows MUP
        // serves \\<server>\<share> directly without consuming a drive letter.
        if (!string.IsNullOrEmpty(mp))
        {
            fixed (char* pMp = mp)
            {
                status = api.FsSetMountPoint(fsPtr, pMp);
            }
            if (status != WinFspAbi.StatusSuccess)
            {
                host.CleanupOnCreateFail();
                throw new IOException($"winfsp: FspFileSystemSetMountPoint({mp}) failed with NTSTATUS 0x{status:x8}");
            }
        }
        else if (string.IsNullOrEmpty(uncPrefix))
        {
            status = api.FsSetMountPoint(fsPtr, null);
            if (status != WinFspAbi.StatusSuccess)
            {
                host.CleanupOnCreateFail();
                throw new IOException($"winfsp: FspFileSystemSetMountPoint(auto) failed with NTSTATUS 0x{status:x8}");
            }
        }

        if (opts.EnableLiveUpgrade && api.LiveUpgradeSupported)
        {
            host.StartLiveUpgradeDispatcher();
        }
        else
        {
            if (opts.EnableLiveUpgrade && !api.LiveUpgradeSupported)
                host.LiveUpgradeFallbackReason = api.LiveUpgradeFallbackReason;

            status = api.FsStartDispatcher(fsPtr, 0);
            if (status != WinFspAbi.StatusSuccess)
            {
                api.FsRemoveMountPoint(fsPtr);
                host.CleanupOnCreateFail();
                throw new IOException($"winfsp: FspFileSystemStartDispatcher failed with NTSTATUS 0x{status:x8}");
            }
        }

        return host;
    }

    private void CleanupOnCreateFail()
    {
        if (_fsPtr != 0)
        {
            ActiveHosts.TryRemove(_fsPtr, out _);
            _api?.FsDelete(_fsPtr);
            _fsPtr = 0;
        }
    }

    public string MountPoint
    {
        get
        {
            if (_fsPtr != 0 && _api is not null && _api.FsMountPointF != null)
            {
                char* p = _api.FsMountPointF(_fsPtr);
                if (p != null)
                {
                    string s = new(p);
                    if (!string.IsNullOrEmpty(s))
                        return s;
                }
            }
            if (!string.IsNullOrEmpty(_opts.MountPoint))
                return _opts.MountPoint;
            if (!string.IsNullOrEmpty(_opts.UncPrefix))
                return @"\" + _opts.UncPrefix;
            return string.Empty;
        }
    }

    public void Wait() => _stoppedEvent.Wait();

    public void Stop() => _ = StopAndFlush();

    /// <summary>
    /// Cleanly stops the WinFsp mount, verifies Windows Cache Manager flush, reaps any remaining orphaned inodes,
    /// commits all pending Btrfs writeback transactions, and returns any durability error instead of swallowing it
    /// (unmount-durability).
    /// </summary>
    public Exception? StopAndFlush()
    {
        if (Interlocked.Exchange(ref _stopped, 1) != 0)
            return LastStopError;

        if (_handedOff)
        {
            _stoppedEvent.Set();
            return null;
        }

        Exception? firstErr = null;
        void Capture(Exception ex) => firstErr ??= ex;

        if (_fsPtr != 0 && _api is not null)
        {
            // 1. Flush Windows Cache Manager dirty pages through WinFsp BEFORE stopping the dispatcher!
            if (!_opts.ReadOnly && Volatile.Read(ref _dispatcherStoppedExternally) == 0)
            {
                if (!FlushVolumeCacheBeforeStop(MountPoint, out string? cacheErr) && cacheErr is not null)
                    Capture(new IOException($"winfsp: volume cache flush failed on unmount ({MountPoint}): {cacheErr}"));
            }

            // 2. Stop WinFsp dispatcher so all in-flight callbacks drain cleanly.
            nint ptr = _fsPtr;
            _fsPtr = 0;

            if (_useCustomDispatcher)
            {
                StopCustomDispatcherForUnmount(ptr);
            }
            else
            {
                _api.FsStopDispatcher(ptr);
            }

            // 3. Reap any open orphaned inodes whose Close was interrupted by shutdown, then commit Btrfs cleanly.
            if (!_opts.ReadOnly)
            {
                ReapAllRemainingOrphans(Capture);
                try { _fs.Flush(); }
                catch (Exception ex) { Capture(ex); }
            }

            if (_ownsCustomFsStruct)
            {
                CleanupOwnedCustomFsStruct(ptr);
            }
            else
            {
                _api.FsRemoveMountPoint(ptr);
                _api.FsDelete(ptr);
                ActiveHosts.TryRemove(ptr, out _);
            }
        }
        else if (!_opts.ReadOnly)
        {
            ReapAllRemainingOrphans(Capture);
            try { _fs.Flush(); }
            catch (Exception ex) { Capture(ex); }
        }

        _caseCache.Clear();
        LastStopError = firstErr;
        _stoppedEvent.Set();
        return firstErr;
    }

    private void ReapAllRemainingOrphans(Action<Exception> onError)
    {
        List<(ulong SubvolId, ulong Ino)> orphans = [];
        lock (_nodeLock)
        {
            foreach (var oh in _handles.Values)
            {
                if (oh.IsOrphaned && !oh.IsStream && !oh.IsEmptySubvolStub)
                {
                    oh.IsOrphaned = false;
                    orphans.Add((oh.SubvolId, oh.Ino));
                }
            }
        }
        foreach (var (sv, ino) in orphans)
        {
            try { _fs.ReapOrphanInodeByIno(sv, ino); }
            catch (Exception ex) { onError(ex); }
        }
    }

    private static bool FlushVolumeCacheBeforeStop(string mountPoint, out string? error)
    {
        error = null;
        if (string.IsNullOrWhiteSpace(mountPoint))
            return true;
        try
        {
            string rootPath = mountPoint;
            if (rootPath.Length == 2 && rootPath[1] == ':')
                rootPath += @"\";

            const uint genericWrite = 0x40000000u;
            const uint fileShareAll = 0x00000007u;
            const uint openExisting = 3u;
            const uint fileFlagBackupSemantics = 0x02000000u;
            nint invalidHandle = new(-1);

            nint handle;
            fixed (char* pPath = rootPath)
            {
                handle = CreateFileW(pPath, genericWrite, fileShareAll, null, openExisting, fileFlagBackupSemantics, 0);
            }
            if (handle == 0 || handle == invalidHandle)
            {
                error = $"CreateFileW('{rootPath}') failed (win32={Marshal.GetLastPInvokeError()})";
                return false;
            }
            try
            {
                if (!FlushFileBuffers(handle))
                {
                    error = $"FlushFileBuffers('{rootPath}') failed (win32={Marshal.GetLastPInvokeError()})";
                    return false;
                }
                return true;
            }
            finally
            {
                CloseHandle(handle);
            }
        }
        catch (Exception ex)
        {
            error = ex.Message;
            return false;
        }
    }

    public void Dispose()
    {
        Stop();
        _stoppedEvent.Dispose();
    }

    /// <summary>
    /// Standard WinFsp FileNode acquisition: reuses the exact same FileNode context ID with reference counting
    /// across concurrent opens of the same (SubvolId, Ino).
    /// </summary>
    internal nint AllocHandle(string path, BtrfsFileInfo fi, string? streamName = null, string? streamXattrKey = null, uint grantedAccess = WinFspAbi.GenericAll, string? winPath = null)
    {
        bool isStub = fi.Ino == BtrfsConstants.EmptySubvolDirObjectId;
        string sKey = streamXattrKey ?? string.Empty;
        var inoKey = (fi.SubvolId, fi.Ino, sKey);
        bool isWriter = (grantedAccess & WinFspAbi.AccessWriteMask) != 0;
        string effWinPath = !string.IsNullOrEmpty(winPath) ? winPath : FromBtrfsPathToWin(path);
        lock (_nodeLock)
        {
            if (!isStub && _nodesByIno.TryGetValue(inoKey, out var existing))
            {
                existing.RefCount++;
                // Fail-closed intersection across concurrent opens sharing one FileNode so a
                // read-only open on the same inode can NEVER escalate via a co-resident RW open.
                existing.GrantedAccess &= grantedAccess;
                if (isWriter)
                    existing.HadWriter = true;
                if (streamXattrKey is null)
                    existing.LastWinPath = effWinPath;
                existing.Path = path;
                existing.Name = fi.Name;
                return existing.Id;
            }

            nint id = (nint)Interlocked.Increment(ref _nextHandle);
            bool isDir = streamXattrKey is null && fi.IsDir;
            bool isSymlink = streamXattrKey is null && fi.IsSymlink;
            var node = new OpenHandle(id, path, fi.Name, fi.SubvolId, fi.Ino, isDir, isSymlink, isStub, streamName, streamXattrKey, grantedAccess)
            {
                HadWriter = isWriter,
                LastWinPath = effWinPath,
            };
            _handles[id] = node;
            if (!isStub)
                _nodesByIno[inoKey] = node;
            Metrics.SetOpenHandleCount(_handles.Count);
            return id;
        }
    }

    internal bool SyncKernelAliasOnOpen(ulong subvolId, ulong ino, string requestedWinPath, bool isDir)
    {
        if (isDir || _opts.ReadOnly || _fsPtr == 0 || string.IsNullOrEmpty(requestedWinPath) || !OperatingSystem.IsWindows())
            return false;

        string? prevWinPath = null;
        lock (_nodeLock)
        {
            if (_nodesByIno.TryGetValue((subvolId, ino, string.Empty), out var existing) &&
                existing.HadWriter &&
                !string.IsNullOrEmpty(existing.LastWinPath) &&
                !string.Equals(existing.LastWinPath, requestedWinPath, StringComparison.Ordinal))
            {
                prevWinPath = existing.LastWinPath;
            }
        }
        if (prevWinPath is null)
            return false;
        if (Interlocked.CompareExchange(ref _aliasFlushBusy, 1, 0) != 0)
            return false;
        try
        {
            string mp = MountPoint.TrimEnd('\\');
            if (string.IsNullOrEmpty(mp))
                return false;
            string fullPath = mp + prevWinPath;
            const uint GenericWrite = 0x40000000u;
            const uint ShareAll = 0x00000007u;
            const uint OpenExisting = 3u;
            const uint FileAttrNormal = 0x00000080u;
            fixed (char* pPath = fullPath)
            {
                nint fh = CreateFileW(pPath, GenericWrite, ShareAll, null, OpenExisting, FileAttrNormal, 0);
                if (fh == 0 || fh == -1)
                    return false;
                try
                {
                    _ = FlushFileBuffers(fh);
                    return true;
                }
                finally
                {
                    _ = CloseHandle(fh);
                }
            }
        }
        finally
        {
            Volatile.Write(ref _aliasFlushBusy, 0);
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal bool TryGetHandle(nint id, out OpenHandle handle) => _handles.TryGetValue(id, out handle!);

    internal void FreeHandle(nint id)
    {
        (ulong SubvolId, ulong Ino)? orphanToReap = null;
        lock (_nodeLock)
        {
            if (!_handles.TryGetValue(id, out var node))
                return;
            if (--node.RefCount > 0)
                return;
            _handles.TryRemove(id, out _);
            Metrics.SetOpenHandleCount(_handles.Count);
            string sKey = node.StreamXattrKey ?? string.Empty;
            if (!node.IsEmptySubvolStub &&
                _nodesByIno.TryGetValue((node.SubvolId, node.Ino, sKey), out var mapped) &&
                ReferenceEquals(mapped, node))
            {
                _nodesByIno.Remove((node.SubvolId, node.Ino, sKey));
            }
            if (node.IsOrphaned && !node.IsStream && !node.IsEmptySubvolStub)
            {
                node.IsOrphaned = false;
                orphanToReap = (node.SubvolId, node.Ino);
            }
        }

        if (orphanToReap.HasValue && !_opts.ReadOnly)
        {
            try { _fs.ReapOrphanInodeByIno(orphanToReap.Value.SubvolId, orphanToReap.Value.Ino); }
            catch { }
        }
    }

    internal void DetachDeletedNode(OpenHandle node)
    {
        if (node.IsEmptySubvolStub)
            return;
        string sKey = node.StreamXattrKey ?? string.Empty;
        lock (_nodeLock)
        {
            if (_nodesByIno.TryGetValue((node.SubvolId, node.Ino, sKey), out var mapped) &&
                ReferenceEquals(mapped, node))
            {
                _nodesByIno.Remove((node.SubvolId, node.Ino, sKey));
            }
        }
    }

    internal void RebindHandleInode(OpenHandle node, BtrfsFileInfo newFi)
    {
        string sKey = node.StreamXattrKey ?? string.Empty;
        lock (_nodeLock)
        {
            var oldTarget = node.Target;
            if (!oldTarget.IsEmptySubvolStub &&
                _nodesByIno.TryGetValue((oldTarget.SubvolId, oldTarget.Ino, sKey), out var mapped) &&
                ReferenceEquals(mapped, node))
            {
                _nodesByIno.Remove((oldTarget.SubvolId, oldTarget.Ino, sKey));
            }

            var nextTarget = new HandleInodeTarget(
                newFi.SubvolId,
                newFi.Ino,
                IsDir: sKey.Length == 0 && newFi.IsDir,
                IsSymlink: sKey.Length == 0 && newFi.IsSymlink,
                IsEmptySubvolStub: newFi.Ino == BtrfsConstants.EmptySubvolDirObjectId);
            node.Target = nextTarget;
            if (!nextTarget.IsEmptySubvolStub)
                _nodesByIno[(nextTarget.SubvolId, nextTarget.Ino, sKey)] = node;
        }
        InvalidateXattrSummary(node);
    }

    private void UpdateHandlesOnRename(string oldPath, string newPath, OpenHandle renamedNode)
    {
        string prefix = oldPath + "/";
        lock (_nodeLock)
        {
            foreach (var oh in _handles.Values)
            {
                if (oh.Path == oldPath)
                {
                    oh.Path = newPath;
                    oh.Name = PosixBase(newPath);
                }
                else if (oh.Path.StartsWith(prefix, StringComparison.Ordinal))
                {
                    oh.Path = newPath + oh.Path[oldPath.Length..];
                }
                else if (oh.Path == newPath && !ReferenceEquals(oh, renamedNode))
                {
                    string sKey = oh.StreamXattrKey ?? string.Empty;
                    if (!oh.IsEmptySubvolStub &&
                        _nodesByIno.TryGetValue((oh.SubvolId, oh.Ino, sKey), out var mapped) &&
                        ReferenceEquals(mapped, oh))
                    {
                        _nodesByIno.Remove((oh.SubvolId, oh.Ino, sKey));
                    }
                }
            }
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private bool IsMountRoot(string btrfsPath) => btrfsPath == _mountRootPrefix;

    private string ToBtrfsPath(string rawWinPath)
    {
        string rel = WinFspAbi.WinPathToBtrfs(rawWinPath);
        if (_mountRootPrefix == "/")
            return rel;
        if (rel == "/")
            return _mountRootPrefix;
        return _mountRootPrefix + rel;
    }

    private string FromBtrfsPathToWin(string btrfsPath)
    {
        if (_mountRootPrefix == "/")
            return WinFspAbi.BtrfsPathToWin(btrfsPath);
        if (btrfsPath == _mountRootPrefix)
            return @"\";
        if (btrfsPath.StartsWith(_mountRootPrefix + "/", StringComparison.Ordinal))
            return WinFspAbi.BtrfsPathToWin(btrfsPath[_mountRootPrefix.Length..]);
        return WinFspAbi.BtrfsPathToWin(btrfsPath);
    }

    private string PosixParentWithinRoot(string p)
    {
        if (p == _mountRootPrefix)
            return _mountRootPrefix;
        string parent = PosixDir(p);
        if (_mountRootPrefix != "/" && parent.Length < _mountRootPrefix.Length)
            return _mountRootPrefix;
        return parent;
    }

    private static string PosixJoin(string dir, string name) =>
        dir == "/" ? "/" + name : dir + "/" + name;

    private static string PosixDir(string p)
    {
        if (string.IsNullOrEmpty(p) || p == "/") return "/";
        int idx = p.LastIndexOf('/');
        return idx <= 0 ? "/" : p[..idx];
    }

    private static string PosixBase(string p)
    {
        int idx = p.LastIndexOf('/');
        return idx < 0 ? p : p[(idx + 1)..];
    }

    internal (string ResolvedPath, BtrfsFileInfo FileInfo, uint Status) ResolveCaseInsensitive(string rawPath)
    {
        string p = ToBtrfsPath(rawPath);
        try
        {
            if (_fs.TryResolvePathCaseInsensitive(
                    _fs.DefaultSubvolId,
                    _mountRootPrefix,
                    p,
                    _opts.CaseSensitive,
                    _opts.CaseSensitive ? null : _caseLookupDelegate,
                    out string resolved,
                    out var fi,
                    out var errKind,
                    out bool missingIntermediate))
            {
                return (resolved, fi, WinFspAbi.StatusSuccess);
            }

            if (errKind == BtrfsErrorKind.NotFound && p != _mountRootPrefix)
                return (p, default, missingIntermediate ? WinFspAbi.StatusObjectPathNotFound : WinFspAbi.StatusObjectNameNotFound);

            return (p, default, WinFspAbi.MapErrorKindToNtStatus(errKind));
        }
        catch (Exception ex)
        {
            return (p, default, WinFspAbi.MapErrorToNtStatus(ex));
        }
    }

    internal (string TargetPath, uint Status) ResolveParentCaseInsensitive(string rawPath)
    {
        string rel = WinFspAbi.WinPathToBtrfs(rawPath);
        if (rel == "/")
            return (_mountRootPrefix, WinFspAbi.StatusSuccess);

        string dir = PosixDir(rel);
        string baseName = PosixBase(rel);
        var (resolvedDir, _, st) = ResolveCaseInsensitive(dir);
        if (st != WinFspAbi.StatusSuccess)
            return (string.Empty, st == WinFspAbi.StatusObjectNameNotFound ? WinFspAbi.StatusObjectPathNotFound : st);
        return (PosixJoin(resolvedDir, baseName), WinFspAbi.StatusSuccess);
    }

    private static uint CopySdBytes(byte[] sd, void* sdBuf, nuint* pSdSize)
    {
        if (pSdSize == null)
            return WinFspAbi.StatusSuccess;
        nuint need = (nuint)sd.Length;
        if (sdBuf == null)
        {
            *pSdSize = need;
            return WinFspAbi.StatusSuccess;
        }
        if (*pSdSize < need)
        {
            *pSdSize = need;
            return WinFspAbi.StatusBufferOverflow;
        }
        sd.AsSpan().CopyTo(new Span<byte>(sdBuf, sd.Length));
        *pSdSize = need;
        return WinFspAbi.StatusSuccess;
    }

    private byte[] GetEffectiveSdForInode(OpenHandle? oh, ulong subvolId, ulong ino, bool isEmptySubvolStub, BtrfsFileInfo? knownFi = null)
    {
        bool aclEnabled = _opts.EnableAcl;
        bool uidMapEnabled = _uidMap is not null;
        if (!aclEnabled && !uidMapEnabled)
            return _defaultSd;

        int observedVer = 0;
        if (oh is not null)
        {
            lock (oh.XattrLock)
            {
                if (oh.SdLoaded)
                    return oh.CachedSd ?? _defaultSd;
                observedVer = oh.XattrVersion;
            }
        }

        byte[]? stored = null;
        if (aclEnabled && _fs.TryGetXattrByIno(subvolId, ino, WinFspAbi.NtAclXattrName, out var val, isEmptySubvolStub))
        {
            // WFS-05: if security.NTACL exists on disk but is corrupt/invalid, FAIL CLOSED rather than falling back to uid-map or Everyone Full Control!
            if (val.Length < 20)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"winfsp: empty/corrupt {WinFspAbi.NtAclXattrName} on inode {ino}");
            if (OperatingSystem.IsWindows())
            {
                fixed (byte* pVal = val)
                {
                    if (!WinFspApi.IsValidSecurityDescriptor(pVal))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"winfsp: invalid security descriptor in {WinFspAbi.NtAclXattrName} on inode {ino}");
                }
            }
            stored = val;
        }

        if (stored is null && uidMapEnabled && !isEmptySubvolStub && ino != 0)
        {
            uint uid;
            uint gid;
            if (knownFi.HasValue)
            {
                uid = knownFi.Value.Uid;
                gid = knownFi.Value.Gid;
            }
            else
            {
                var stFi = _fs.StatByIno(subvolId, ino, string.Empty, isEmptySubvolStub);
                uid = stFi.Uid;
                gid = stFi.Gid;
            }
            if (_uidMap!.TrySynthesizeSdForInode(uid, gid, out byte[] synthesized))
                stored = synthesized;
        }

        if (oh is not null)
        {
            lock (oh.XattrLock)
            {
                if (oh.XattrVersion == observedVer)
                {
                    oh.CachedSd = stored;
                    oh.SdLoaded = true;
                }
            }
        }

        return stored ?? _defaultSd;
    }

    private uint CopySdForInode(OpenHandle? oh, ulong subvolId, ulong ino, bool isEmptySubvolStub, void* sdBuf, nuint* pSdSize, BtrfsFileInfo? knownFi = null) =>
        CopySdBytes(GetEffectiveSdForInode(oh, subvolId, ino, isEmptySubvolStub, knownFi), sdBuf, pSdSize);

    public bool GetDirCaseSensitiveByPath(string rawPath)
    {
        var (_, fi, st) = ResolveCaseInsensitive(WinFspAbi.BtrfsPathToWin(WinFspAbi.WinPathToBtrfs(rawPath)));
        if (st != WinFspAbi.StatusSuccess)
            throw new BtrfsException(st == WinFspAbi.StatusNotADirectory ? BtrfsErrorKind.NotDir : BtrfsErrorKind.NotFound, $"winfsp: cannot resolve '{rawPath}' (0x{st:x8})");
        if (!fi.IsDir)
            throw new BtrfsException(BtrfsErrorKind.NotDir, $"winfsp: '{rawPath}' is not a directory");
        return _fs.GetDirCaseSensitiveByIno(fi.SubvolId, fi.Ino, fi.Ino == BtrfsConstants.EmptySubvolDirObjectId);
    }

    public void SetDirCaseSensitiveByPath(string rawPath, bool enable)
    {
        if (_opts.ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "winfsp: filesystem is read-only");
        var (_, fi, st) = ResolveCaseInsensitive(WinFspAbi.BtrfsPathToWin(WinFspAbi.WinPathToBtrfs(rawPath)));
        if (st != WinFspAbi.StatusSuccess)
            throw new BtrfsException(st == WinFspAbi.StatusNotADirectory ? BtrfsErrorKind.NotDir : BtrfsErrorKind.NotFound, $"winfsp: cannot resolve '{rawPath}' (0x{st:x8})");
        if (!fi.IsDir)
            throw new BtrfsException(BtrfsErrorKind.NotDir, $"winfsp: '{rawPath}' is not a directory");
        _fs.SetDirCaseSensitiveByIno(fi.SubvolId, fi.Ino, enable, fi.Ino == BtrfsConstants.EmptySubvolDirObjectId);
        _caseCache.InvalidateDir(fi.SubvolId, fi.Ino);
    }

    public AdsLayout EffectiveAdsLayout => _opts.AdsLayout;

    private void GetOrLoadXattrSummary(OpenHandle oh, out uint? dosAttrib, out uint eaSize)
    {
        int observedVer;
        lock (oh.XattrLock)
        {
            if (oh.XattrSummaryLoaded)
            {
                dosAttrib = oh.CachedDosAttrib;
                eaSize = oh.CachedEaSize;
                return;
            }
            observedVer = oh.XattrVersion;
        }

        var target = oh.Target;
        _fs.ReadInodeXattrSummaryByIno(target.SubvolId, target.Ino, target.IsEmptySubvolStub, out dosAttrib, out eaSize, _opts.AdsLayout);
        lock (oh.XattrLock)
        {
            if (oh.XattrVersion == observedVer)
            {
                oh.CachedDosAttrib = dosAttrib;
                oh.CachedEaSize = eaSize;
                oh.XattrSummaryLoaded = true;
            }
        }
    }

    private void InvalidateXattrSummary(OpenHandle oh)
    {
        InvalidateSingleHandleXattrSummary(oh);
        var target = oh.Target;
        if (target.IsEmptySubvolStub)
            return;
        // Propagate shared inode DOSATTRIB/EA/ACL invalidation to sibling handles (e.g. open ADS streams on the same inode).
        foreach (var kv in _handles)
        {
            var other = kv.Value;
            if (ReferenceEquals(other, oh))
                continue;
            var ot = other.Target;
            if (ot.SubvolId == target.SubvolId && ot.Ino == target.Ino)
                InvalidateSingleHandleXattrSummary(other);
        }
    }

    private static void InvalidateSingleHandleXattrSummary(OpenHandle oh)
    {
        lock (oh.XattrLock)
        {
            oh.XattrVersion++;
            oh.XattrSummaryLoaded = false;
            oh.SdLoaded = false;
        }
    }

    private void FillFileInfoForHandle(OpenHandle oh, BtrfsFileInfo fi, ref FspFileInfo dst)
    {
        GetOrLoadXattrSummary(oh, out uint? dosAttrib, out uint eaSize);
        WinFspAbi.FillFileInfo(ref dst, fi, _sectorSize, dosAttrib, eaSize, _opts.HideDotFiles);
        if (oh.IsStream && oh.StreamXattrKey is not null)
        {
            ulong streamSize = _fs.TryGetXattrByIno(oh.SubvolId, oh.Ino, oh.StreamXattrKey, out var val, oh.IsEmptySubvolStub)
                ? (ulong)val.Length
                : 0UL;
            ulong ss = _sectorSize == 0 ? 4096UL : _sectorSize;
            dst.FileAttributes &= ~WinFspAbi.FileAttributeDirectory;
            if (dst.FileAttributes == 0) dst.FileAttributes = WinFspAbi.FileAttributeArchive;
            dst.FileSize = streamSize;
            dst.AllocationSize = streamSize > 0 ? ((streamSize + ss - 1) / ss) * ss : 0;
            dst.EaSize = 0;
        }
    }

    private void FillFileInfoDirect(BtrfsFileInfo fi, ref FspFileInfo dst)
    {
        _fs.ReadInodeXattrSummaryByIno(
            fi.SubvolId,
            fi.Ino,
            fi.Ino == BtrfsConstants.EmptySubvolDirObjectId,
            out uint? dosAttrib,
            out uint eaSize,
            _opts.AdsLayout);
        WinFspAbi.FillFileInfo(ref dst, fi, _sectorSize, dosAttrib, eaSize, _opts.HideDotFiles);
    }

    private void FillOpenFileInfo(FspOpenFileInfo* ofi, OpenHandle oh, string resolvedBtrfsPath, BtrfsFileInfo fi)
    {
        if (ofi == null) return;
        FillFileInfoForHandle(oh, fi, ref ofi->FileInfo);
        if (ofi->NormalizedName != 0 && ofi->NormalizedNameSize > 0)
        {
            string winPath = FromBtrfsPathToWin(resolvedBtrfsPath);
            if (oh.IsStream && !string.IsNullOrEmpty(oh.StreamName))
                winPath += ":" + oh.StreamName;
            int byteLen = winPath.Length * 2;
            if (byteLen <= ofi->NormalizedNameSize)
            {
                winPath.AsSpan().CopyTo(new Span<char>((void*)ofi->NormalizedName, winPath.Length));
                ofi->NormalizedNameSize = (ushort)byteLen;
            }
        }
    }

    private static string ReadWideString(char* ptr) => ptr == null ? string.Empty : new string(ptr);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static WinFspHost? LookupHost(nint fsPtr) =>
        ActiveHosts.TryGetValue(fsPtr, out var host) ? host : null;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static int DirOrderRank(string name) => name switch
    {
        "." => 0,
        ".." => 1,
        _ => 2,
    };

    private static int CompareDirOrder(string a, string b)
    {
        int ra = DirOrderRank(a);
        int rb = DirOrderRank(b);
        return ra != rb ? ra.CompareTo(rb) : string.CompareOrdinal(a, b);
    }

    private List<(string Name, BtrfsFileInfo Fi)> BuildDirSnapshot(OpenHandle oh)
    {
        var children = _fs.ReadDirWithStatByIno(oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
        if (IsMountRoot(oh.Path))
            return children;

        var rows = new List<(string Name, BtrfsFileInfo Fi)>(children.Count + 2);
        try { rows.Add((".", _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub))); } catch { }
        try { rows.Add(("..", _fs.Stat(PosixParentWithinRoot(oh.Path)))); } catch { }
        rows.AddRange(children);
        return rows;
    }

    /// <summary>
    /// Shared O(1) cursor / O(log N) marker pagination helper (also testable offline without winfsp-x64.dll).
    /// </summary>
    internal List<string> ReadDirectoryPageForTest(nint fileCtx, string? marker, int maxItemsPerPage, out bool reachedEnd)
    {
        if (!TryGetHandle(fileCtx, out var oh) || !oh.IsDir)
            throw new InvalidOperationException("Invalid directory handle");

        var output = new List<string>(maxItemsPerPage);
        lock (oh.GetDirLock())
        {
            if (string.IsNullOrEmpty(marker) || oh.DirSnapshot is null)
            {
                oh.DirSnapshot = BuildDirSnapshot(oh);
                oh.LastDirIndex = 0;
                oh.LastDirMarker = null;
            }

            var rows = oh.DirSnapshot;
            int startIdx = FindDirStartIndex(oh, rows, marker ?? string.Empty);

            int i = startIdx;
            for (; i < rows.Count && output.Count < maxItemsPerPage; i++)
                output.Add(rows[i].Name);

            if (i < rows.Count)
            {
                oh.LastDirIndex = i;
                oh.LastDirMarker = i > 0 ? rows[i - 1].Name : null;
                reachedEnd = false;
            }
            else
            {
                oh.DirSnapshot = null;
                oh.LastDirIndex = 0;
                oh.LastDirMarker = null;
                reachedEnd = true;
            }
        }
        return output;
    }

    private static int FindDirStartIndex(OpenHandle oh, List<(string Name, BtrfsFileInfo Fi)> rows, string markerStr)
    {
        if (string.IsNullOrEmpty(markerStr))
            return 0;

        // O(1) sequential pagination fast path!
        if (oh.LastDirMarker == markerStr && oh.LastDirIndex <= rows.Count)
            return oh.LastDirIndex;

        // O(log N) binary search fallback for arbitrary/repositioned marker.
        int lo = 0, hi = rows.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (CompareDirOrder(rows[mid].Name, markerStr) <= 0) lo = mid + 1;
            else hi = mid;
        }
        return lo;
    }

    // --- UnmanagedCallersOnly WinFsp Callbacks ---

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetVolumeInfo(nint fsPtr, FspVolumeInfo* volInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || volInfo == null) return WinFspAbi.StatusInvalidParameter;
            h.FillVolumeInfo(volInfo);
            return WinFspAbi.StatusSuccess;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    private void FillVolumeInfo(FspVolumeInfo* volInfo)
    {
        var st = _fs.StatFS();
        *volInfo = default;
        volInfo->TotalSize = st.TotalBytes;
        volInfo->FreeSize = st.FreeBytes;
        volInfo->VolumeLabelLength = WinFspAbi.CopyUtf16Fixed(volInfo->VolumeLabel, 32, Volatile.Read(ref _volLabel));
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetSecurityByName(nint fsPtr, char* fileName, uint* pFileAttrs, void* secDesc, nuint* pSecDescSize)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                if (fileName != null &&
                    MemoryMarshal.CreateReadOnlySpanFromNullTerminated(fileName).StartsWith(@"\__btrfs_win_drain_".AsSpan(), StringComparison.Ordinal))
                {
                    return WinFspAbi.StatusObjectNameNotFound;
                }
                string name = ReadWideString(fileName);
                return h.HandleGetSecurityByName(fsPtr, fileName, name, pFileAttrs, secDesc, pSecDescSize);
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.GetSecByNameCalls);
                Interlocked.Add(ref h.Metrics.GetSecByNameTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbOpen(nint fsPtr, char* fileName, uint createOptions, uint grantedAccess, nint* pFileContext, FspOpenFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                uint st = h.HandleOpen(ReadWideString(fileName), createOptions, out nint ctx, fileInfo, grantedAccess);
                if (st == WinFspAbi.StatusSuccess && pFileContext != null)
                    *pFileContext = ctx;
                return st;
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.OpenCalls);
                Interlocked.Add(ref h.Metrics.OpenTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    private static uint CreateCore(
        nint fsPtr,
        char* fileName,
        uint createOptions,
        uint grantedAccess,
        uint fileAttrs,
        void* secDesc,
        void* extraBuffer,
        uint extraLength,
        byte extraBufferIsReparsePoint,
        nint* pFileContext,
        FspOpenFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                ReadOnlySpan<byte> extraSpan = extraBuffer != null && extraLength > 0
                    ? new ReadOnlySpan<byte>(extraBuffer, checked((int)extraLength))
                    : ReadOnlySpan<byte>.Empty;
                byte[]? initialSd = null;
                if ((h._opts.EnableAcl || h._uidMap is not null) && secDesc != null && WinFspApi.TryCopySelfRelativeSecurityDescriptor(secDesc, out var sdBytes))
                    initialSd = sdBytes;

                return h.HandleCreateExCore(
                    ReadWideString(fileName),
                    createOptions,
                    fileAttrs,
                    initialSd,
                    extraSpan,
                    extraBufferIsReparsePoint != 0,
                    out nint ctx,
                    fileInfo,
                    grantedAccess) switch
                {
                    WinFspAbi.StatusSuccess => SetCtxAndReturnSuccess(pFileContext, ctx),
                    uint err => err,
                };
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.CreateCalls);
                Interlocked.Add(ref h.Metrics.CreateTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbCreate(nint fsPtr, char* fileName, uint createOptions, uint grantedAccess, uint fileAttrs, void* secDesc, ulong allocSize, nint* pFileContext, FspOpenFileInfo* fileInfo) =>
        CreateCore(fsPtr, fileName, createOptions, grantedAccess, fileAttrs, secDesc, null, 0, 0, pFileContext, fileInfo);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbCreateEx(
        nint fsPtr,
        char* fileName,
        uint createOptions,
        uint grantedAccess,
        uint fileAttrs,
        void* secDesc,
        ulong allocSize,
        void* extraBuffer,
        uint extraLength,
        byte extraBufferIsReparsePoint,
        nint* pFileContext,
        FspOpenFileInfo* fileInfo) =>
        CreateCore(fsPtr, fileName, createOptions, grantedAccess, fileAttrs, secDesc, extraBuffer, extraLength, extraBufferIsReparsePoint, pFileContext, fileInfo);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static uint SetCtxAndReturnSuccess(nint* pFileContext, nint ctx)
    {
        if (pFileContext != null) *pFileContext = ctx;
        return WinFspAbi.StatusSuccess;
    }

    internal uint HandleCreateEx(
        string rawWinPath,
        uint createOptions,
        uint fileAttrs,
        ReadOnlySpan<byte> eaBuffer,
        out nint fileCtx,
        FspOpenFileInfo* openFileInfo = null) =>
        HandleCreateExCore(rawWinPath, createOptions, fileAttrs, null, eaBuffer, extraIsReparsePoint: false, out fileCtx, openFileInfo);

    internal uint HandleCreateExCore(
        string rawWinPath,
        uint createOptions,
        uint fileAttrs,
        byte[]? initialSd,
        ReadOnlySpan<byte> extraBuffer,
        bool extraIsReparsePoint,
        out nint fileCtx,
        FspOpenFileInfo* openFileInfo = null,
        uint grantedAccess = WinFspAbi.GenericAll)
    {
        fileCtx = 0;
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;

        uint createUid = 0;
        uint createGid = 0;
        if (_uidMap is not null)
        {
            WindowsSid? ownerSid = null;
            WindowsSid? groupSid = null;
            if (initialSd is { Length: >= 20 })
                WinFspSecurityDescriptorCodec.TryExtractParties(initialSd, out ownerSid, out groupSid);
            (createUid, createGid) = _uidMap.ResolveForCreate(ownerSid, groupSid);
        }

        // Check for NTFS Alternate Data Stream create (e.g. \dir\a.txt:stream) when streams are enabled.
        if (!WinFspAbi.TrySplitStreamPath(rawWinPath, out string baseWinPath, out string? streamName))
            return WinFspAbi.StatusObjectNameInvalid;
        if (streamName is not null)
        {
            if (!_opts.EnableStreams)
                return WinFspAbi.StatusObjectNameInvalid;
            return HandleCreateNamedStream(baseWinPath, createOptions, streamName, out fileCtx, openFileInfo, grantedAccess, createUid, createGid);
        }

        var (targetPath, status) = ResolveParentCaseInsensitive(baseWinPath);
        if (status != WinFspAbi.StatusSuccess) return status;

        // Validate EA or reparse buffer BEFORE creating the inode so invalid buffers never leave stray files.
        List<(string Name, byte[]? Value)>? eaChanges = null;
        string? initialSymlinkTarget = null;
        if (!extraBuffer.IsEmpty)
        {
            if (extraIsReparsePoint)
            {
                uint rpSt = WinFspAbi.TryParseSymlinkReparseData(extraBuffer, _mountDriveLetter, out string parsedTarget);
                if (rpSt != WinFspAbi.StatusSuccess)
                    return rpSt;
                initialSymlinkTarget = parsedTarget;
            }
            else
            {
                uint eaSt = ParseEaBufferToXattrChanges([], extraBuffer, _opts.AdsLayout, replaceExisting: true, out eaChanges);
                if (eaSt != WinFspAbi.StatusSuccess)
                    return eaSt;
            }
        }

        bool isDir = (createOptions & WinFspAbi.FileDirectoryFile) != 0;
        List<(string Name, byte[]? Value)>? combinedChanges = eaChanges;
        if (initialSymlinkTarget is not null && isDir)
        {
            combinedChanges ??= new List<(string, byte[]?)>(1);
            combinedChanges.Add((WinFspAbi.DosAttribXattrName, System.Text.Encoding.ASCII.GetBytes($"0x{WinFspAbi.FileAttributeDirectory:x}")));
        }
        else if (fileAttrs != 0 && fileAttrs != WinFspAbi.InvalidFileAttributes)
        {
            uint persisted = fileAttrs & WinFspAbi.DosAttribPersistMask;
            if (!isDir && persisted == 0)
                persisted = WinFspAbi.FileAttributeArchive;
            uint defaultPersisted = isDir ? 0u : WinFspAbi.FileAttributeArchive;
            if (persisted != defaultPersisted)
            {
                combinedChanges ??= new List<(string, byte[]?)>(1);
                combinedChanges.Add((WinFspAbi.DosAttribXattrName, WinFspAbi.FormatDosAttrib(persisted)));
            }
        }

        if (_opts.EnableAcl && initialSd is { Length: > 0 })
        {
            combinedChanges ??= new List<(string, byte[]?)>(1);
            combinedChanges.Add((WinFspAbi.NtAclXattrName, initialSd));
        }

        // Pre-validate Btrfs xattr/ACL leaf capacity BEFORE creating anything!
        if (combinedChanges is { Count: > 0 } && !_fs.ValidateXattrChangesCapacity(combinedChanges))
            return WinFspAbi.StatusEaTooLarge;

        uint mode = isDir
            ? 0x1EDu
            : ((fileAttrs & WinFspAbi.FileAttributeReadOnly) != 0 ? 0x124u : 0x1A4u);

        // winfsp-compound-mutations & WFS-05: create inode + dir entry + all EA/DOSATTRIB/NTACL in ONE atomic tx!
        BtrfsFileInfo fi = _fs.CreateEntryWithXattrsAtomicInSubvol(
            _fs.DefaultSubvolId,
            targetPath,
            mode,
            isDir,
            initialSymlinkTarget,
            combinedChanges,
            out var parentMut,
            createUid,
            createGid);

        if (!_opts.CaseSensitive)
            _caseCache.OnEntryAdded(parentMut, fi.Name);

        fileCtx = AllocHandle(targetPath, fi, grantedAccess: grantedAccess, winPath: baseWinPath);
        if (TryGetHandle(fileCtx, out var oh))
        {
            InvalidateXattrSummary(oh);
            if (openFileInfo != null)
                FillOpenFileInfo(openFileInfo, oh, targetPath, fi);
        }
        return WinFspAbi.StatusSuccess;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbOverwrite(nint fsPtr, nint fileCtx, uint fileAttrs, byte replaceAttrs, ulong allocSize, FspFileInfo* fileInfo) =>
        OverwriteCore(fsPtr, fileCtx, fileAttrs, replaceAttrs, allocSize, null, 0, fileInfo);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbOverwriteEx(nint fsPtr, nint fileCtx, uint fileAttrs, byte replaceAttrs, ulong allocSize, void* eaBuf, uint eaLength, FspFileInfo* fileInfo) =>
        OverwriteCore(fsPtr, fileCtx, fileAttrs, replaceAttrs, allocSize, eaBuf, eaLength, fileInfo);

    private static uint OverwriteCore(nint fsPtr, nint fileCtx, uint fileAttrs, byte replaceAttrs, ulong allocSize, void* eaBuf, uint eaLength, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            ReadOnlySpan<byte> eaSpan = eaBuf != null && eaLength > 0
                ? new ReadOnlySpan<byte>(eaBuf, checked((int)eaLength))
                : ReadOnlySpan<byte>.Empty;
            return h.HandleOverwriteEx(fileCtx, fileAttrs, replaceAttrs != 0, allocSize, eaSpan, fileInfo);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static void CbCleanup(nint fsPtr, nint fileCtx, char* fileName, uint flags)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                if (h._opts.ReadOnly) return;
                if ((flags & WinFspAbi.FspCleanupDelete) != 0)
                {
                    string? cbWinName = fileName != null && fileName[0] != '\0' ? ReadWideString(fileName) : null;
                    h.HandleCleanupDelete(fileCtx, cbWinName);
                }
                else if ((flags & WinFspAbi.FspCleanupSetArchiveBit) != 0 && h.TryGetHandle(fileCtx, out var oh) && !oh.IsDir && !oh.IsStream)
                {
                    h.GetOrLoadXattrSummary(oh, out uint? existingDos, out _);
                    if (existingDos.HasValue && (existingDos.Value & WinFspAbi.FileAttributeArchive) == 0)
                        h.ApplyBasicInfoUpdate(oh, existingDos.Value | WinFspAbi.FileAttributeArchive, replaceAttrs: true, null, null, null);
                }
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.CleanupCalls);
                Interlocked.Add(ref h.Metrics.CleanupTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch
        {
        }
    }

    /// <summary>
    /// Resolves the exact directory-entry path for a Cleanup/Rename callback using WinFsp's supplied FileName
    /// (preventing hard-link alias confusion across concurrent opens of the same inode).
    /// </summary>
    private string ResolveCallbackEntryPath(OpenHandle oh, string? callbackWinFileName)
    {
        if (!string.IsNullOrEmpty(callbackWinFileName))
        {
            if (WinFspAbi.TrySplitStreamPath(callbackWinFileName, out string baseWin, out _))
            {
                var (resolved, fi, st) = ResolveCaseInsensitive(baseWin);
                if (st == WinFspAbi.StatusSuccess && fi.SubvolId == oh.SubvolId && fi.Ino == oh.Ino)
                    return resolved;
            }
        }
        return oh.Path;
    }

    internal void HandleCleanupDelete(nint fileCtx, string? callbackWinFileName = null)
    {
        if (!TryGetHandle(fileCtx, out var oh))
            return;
        if (oh.IsStream && oh.StreamXattrKey is not null)
        {
            _fs.ApplyXattrChangesByIno(oh.SubvolId, oh.Ino, [(oh.StreamXattrKey, null)]);
            DetachDeletedNode(oh);
            return;
        }

        string unlinkPath = ResolveCallbackEntryPath(oh, callbackWinFileName);
        // winfsp-unlink-lifetime: keep last-link inode alive as a Btrfs orphan until the final CbClose so
        // open handles (including POSIX unlink) never get premature EOF or collide with a reused inode number!
        _fs.UnlinkEntryKeepingOrphanIfLastLink(
            unlinkPath,
            keepOrphanIfLastLink: true,
            out _,
            out _,
            out bool becameOrphan,
            out var parentMut,
            out string unlinkedName);

        if (!_opts.CaseSensitive)
        {
            _caseCache.OnEntryRemoved(parentMut, unlinkedName);
            if (oh.IsDir)
                _caseCache.InvalidateDir(oh.SubvolId, oh.Ino);
        }

        if (becameOrphan)
        {
            lock (_nodeLock)
                oh.IsOrphaned = true;
            DetachDeletedNode(oh);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static void CbClose(nint fsPtr, nint fileCtx)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                h.FreeHandle(fileCtx);
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.CloseCalls);
                Interlocked.Add(ref h.Metrics.CloseTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch { }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbRead(nint fsPtr, nint fileCtx, byte* buf, ulong offset, uint length, uint* pBytesTransferred)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || pBytesTransferred == null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            int transferred = 0;
            try
            {
                if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
                var target = oh.Target;
                if (target.IsDir) return WinFspAbi.StatusFileIsADirectory;

                *pBytesTransferred = 0;
                if (length == 0) return WinFspAbi.StatusSuccess;

                if (oh.IsStream)
                {
                    uint st = h.HandleStreamRead(oh, new Span<byte>(buf, checked((int)length)), offset, pBytesTransferred);
                    transferred = (int)*pBytesTransferred;
                    return st;
                }

                // Zero-copy Span<byte> directly wrapping WinFsp's native buffer + direct inode lookup!
                int n = h._fs.ReadAtByIno(target.SubvolId, target.Ino, new Span<byte>(buf, checked((int)length)), checked((long)offset), out bool eof);
                if (n == 0 && eof)
                    return WinFspAbi.StatusEndOfFile;
                *pBytesTransferred = (uint)n;
                transferred = n;
                return WinFspAbi.StatusSuccess;
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.ReadCalls);
                if (transferred > 0) Interlocked.Add(ref h.Metrics.ReadBytes, transferred);
                Interlocked.Add(ref h.Metrics.ReadTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbWrite(nint fsPtr, nint fileCtx, byte* buf, ulong offset, uint length, byte writeToEof, byte constrainedIo, uint* pBytesTransferred, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || pBytesTransferred == null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            int transferred = 0;
            try
            {
                if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
                if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
                var target = oh.Target;
                if (target.IsDir) return WinFspAbi.StatusFileIsADirectory;

                *pBytesTransferred = 0;
                if (oh.IsStream)
                {
                    uint st = h.HandleStreamWrite(oh, new ReadOnlySpan<byte>(buf, checked((int)length)), offset, writeToEof != 0, constrainedIo != 0, pBytesTransferred, fileInfo);
                    transferred = (int)*pBytesTransferred;
                    return st;
                }

                string curName = oh.Name;
                ulong writeOff = offset;
                ulong reqLen = length;

                if (writeToEof != 0 || constrainedIo != 0)
                {
                    var curFi = h._fs.StatByIno(target.SubvolId, target.Ino, curName, target.IsEmptySubvolStub);
                    if (writeToEof != 0)
                        writeOff = curFi.Size;
                    if (constrainedIo != 0)
                    {
                        if (writeOff >= curFi.Size)
                        {
                            if (fileInfo != null) h.FillFileInfoForHandle(oh, curFi, ref *fileInfo);
                            return WinFspAbi.StatusSuccess;
                        }
                        if (writeOff + reqLen > curFi.Size)
                            reqLen = curFi.Size - writeOff;
                    }
                    if (reqLen == 0)
                    {
                        if (fileInfo != null) h.FillFileInfoForHandle(oh, curFi, ref *fileInfo);
                        return WinFspAbi.StatusSuccess;
                    }
                }
                else if (reqLen == 0)
                {
                    if (fileInfo != null)
                    {
                        var curFi = h._fs.StatByIno(target.SubvolId, target.Ino, curName, target.IsEmptySubvolStub);
                        h.FillFileInfoForHandle(oh, curFi, ref *fileInfo);
                    }
                    return WinFspAbi.StatusSuccess;
                }

                // Zero-copy ReadOnlySpan<byte> straight from WinFsp native buffer into writeback/COW engine!
                // When fileInfo != null, return updated BtrfsFileInfo under the same _wbLock to avoid a redundant StatByIno B-tree walk.
                int n;
                if (fileInfo != null)
                {
                    n = h._fs.WriteAtByInoWithStat(target.SubvolId, target.Ino, curName, new ReadOnlySpan<byte>(buf, checked((int)reqLen)), checked((long)writeOff), out var fi);
                    *pBytesTransferred = (uint)n;
                    transferred = n;
                    h.FillFileInfoForHandle(oh, fi, ref *fileInfo);
                }
                else
                {
                    n = h._fs.WriteAtByIno(target.SubvolId, target.Ino, new ReadOnlySpan<byte>(buf, checked((int)reqLen)), checked((long)writeOff));
                    *pBytesTransferred = (uint)n;
                    transferred = n;
                }
                return WinFspAbi.StatusSuccess;
            }
            finally
            {
                long dt = Stopwatch.GetTimestamp() - t0;
                Interlocked.Increment(ref h.Metrics.WriteCalls);
                if (transferred > 0)
                {
                    Interlocked.Add(ref h.Metrics.WriteBytes, transferred);
                    h.Metrics.RecordWriteSizeBucket(transferred);
                }
                Interlocked.Add(ref h.Metrics.WriteTicks, dt);
                h.Metrics.WriteLatency.RecordTicks(dt);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleFlush(nint fileCtx, FspFileInfo* fileInfo)
    {
        long t0 = Stopwatch.GetTimestamp();
        try
        {
            if (!_opts.ReadOnly)
                _fs.FlushInternal(WritebackTrigger.WinFspFlush);
            if (fileCtx != 0 && fileInfo != null && TryGetHandle(fileCtx, out var oh))
            {
                var target = oh.Target;
                var fi = _fs.StatByIno(target.SubvolId, target.Ino, oh.Name, target.IsEmptySubvolStub);
                FillFileInfoForHandle(oh, fi, ref *fileInfo);
            }
            return WinFspAbi.StatusSuccess;
        }
        finally
        {
            Interlocked.Increment(ref Metrics.FlushCalls);
            Interlocked.Add(ref Metrics.FlushTicks, Stopwatch.GetTimestamp() - t0);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbFlush(nint fsPtr, nint fileCtx, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleFlush(fileCtx, fileInfo);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleGetFileInfo(nint fileCtx, FspFileInfo* fileInfo)
    {
        long t0 = Stopwatch.GetTimestamp();
        try
        {
            if (fileInfo == null) return WinFspAbi.StatusInvalidParameter;
            if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
            var target = oh.Target;
            var fi = _fs.StatByIno(target.SubvolId, target.Ino, oh.Name, target.IsEmptySubvolStub);
            FillFileInfoForHandle(oh, fi, ref *fileInfo);
            return WinFspAbi.StatusSuccess;
        }
        finally
        {
            Interlocked.Increment(ref Metrics.GetFileInfoCalls);
            Interlocked.Add(ref Metrics.GetFileInfoTicks, Stopwatch.GetTimestamp() - t0);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetFileInfo(nint fsPtr, nint fileCtx, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || fileInfo == null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleGetFileInfo(fileCtx, fileInfo);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbSetBasicInfo(nint fsPtr, nint fileCtx, uint fileAttrs, ulong creationTime, ulong lastAccessTime, ulong lastWriteTime, ulong changeTime, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
                if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;

                DateTime? atime = WinFspAbi.FileTimeToDateTime(lastAccessTime);
                DateTime? mtime = WinFspAbi.FileTimeToDateTime(lastWriteTime);
                DateTime? ctime = WinFspAbi.FileTimeToDateTime(changeTime);

                h.ApplyBasicInfoUpdate(oh, fileAttrs, replaceAttrs: true, atime, mtime, ctime);

                if (fileInfo != null)
                {
                    var fi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                    h.FillFileInfoForHandle(oh, fi, ref *fileInfo);
                }
                return WinFspAbi.StatusSuccess;
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.SetBasicInfoCalls);
                Interlocked.Add(ref h.Metrics.SetBasicInfoTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    private void ApplyBasicInfoUpdate(
        OpenHandle oh,
        uint fileAttrs,
        bool replaceAttrs,
        DateTime? atime,
        DateTime? mtime,
        DateTime? ctime)
    {
        // Named streams do not own independent DOS attributes or POSIX permissions; avoid corrupting
        // the host file or host directory metadata when SetBasicInfo is called on an ADS handle.
        if (oh.IsStream)
        {
            if (atime.HasValue || mtime.HasValue || ctime.HasValue)
                _fs.SetTimesByIno(oh.SubvolId, oh.Ino, atime, mtime, ctime);
            return;
        }

        bool hasAttrs = fileAttrs != WinFspAbi.InvalidFileAttributes && fileAttrs != 0;
        uint? newPerm = null;
        byte[]? dosAttribBytes = null;

        if (hasAttrs)
        {
            GetOrLoadXattrSummary(oh, out uint? existingDos, out _);
            uint targetDos = replaceAttrs
                ? (fileAttrs & WinFspAbi.DosAttribPersistMask)
                : (((existingDos ?? (oh.IsDir ? 0u : WinFspAbi.FileAttributeArchive)) | fileAttrs) & WinFspAbi.DosAttribPersistMask);

            if (!oh.IsDir)
            {
                var curFi = _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                uint curPerm = curFi.Mode & 0x0FFFu;
                uint desiredPerm = (targetDos & WinFspAbi.FileAttributeReadOnly) != 0
                    ? (curPerm & ~0x92u) // clear 0222
                    : (curPerm | 0x80u); // set 0200
                if (desiredPerm != curPerm)
                    newPerm = desiredPerm;
            }

            uint defaultPersisted = oh.IsDir ? 0u : WinFspAbi.FileAttributeArchive;
            if (existingDos.HasValue)
            {
                if ((existingDos.Value & WinFspAbi.DosAttribPersistMask) != targetDos)
                    dosAttribBytes = WinFspAbi.FormatDosAttrib(targetDos);
            }
            else if (targetDos != defaultPersisted)
            {
                dosAttribBytes = WinFspAbi.FormatDosAttrib(targetDos);
            }
        }

        if (dosAttribBytes is not null || newPerm.HasValue)
        {
            _fs.SetBasicAttributesAndDosAttribByIno(oh.SubvolId, oh.Ino, atime, mtime, ctime, newPerm, dosAttribBytes);
            if (dosAttribBytes is not null)
                InvalidateXattrSummary(oh);
        }
        else if (atime.HasValue || mtime.HasValue || ctime.HasValue)
        {
            _fs.SetTimesByIno(oh.SubvolId, oh.Ino, atime, mtime, ctime);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbSetFileSize(nint fsPtr, nint fileCtx, ulong newSize, byte setAllocSize, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
                if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
                if (oh.IsDir) return WinFspAbi.StatusFileIsADirectory;

                if (oh.IsStream)
                    return h.HandleStreamSetFileSize(oh, newSize, setAllocSize != 0, fileInfo);

                if (setAllocSize != 0)
                {
                    var curFi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                    if (newSize < curFi.Size)
                        h._fs.TruncateByIno(oh.SubvolId, oh.Ino, newSize);
                }
                else
                {
                    h._fs.TruncateByIno(oh.SubvolId, oh.Ino, newSize);
                }

                if (fileInfo != null)
                {
                    var fi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                    h.FillFileInfoForHandle(oh, fi, ref *fileInfo);
                }
                return WinFspAbi.StatusSuccess;
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.SetFileSizeCalls);
                Interlocked.Add(ref h.Metrics.SetFileSizeTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbCanDelete(nint fsPtr, nint fileCtx, char* fileName)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                return h.HandleSetDelete(fileCtx, deleteFile: true);
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.CanDeleteOrSetDeleteCalls);
                Interlocked.Add(ref h.Metrics.CanDeleteOrSetDeleteTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbRename(nint fsPtr, nint fileCtx, char* fileName, char* newFileName, byte replaceIfExists)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                string? cbOldWin = fileName != null && fileName[0] != '\0' ? ReadWideString(fileName) : null;
                return h.HandleRename(fileCtx, cbOldWin, ReadWideString(newFileName), replaceIfExists != 0);
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.RenameCalls);
                Interlocked.Add(ref h.Metrics.RenameTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleRename(nint fileCtx, string? callbackOldWinFileName, string newRawWinFileName, bool replaceIfExists)
    {
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        if (oh.IsStream) return WinFspAbi.StatusNotSupported;

        // winfsp-unlink-lifetime: honor callback FileName so renaming one hard link never moves another alias!
        string oldPath = ResolveCallbackEntryPath(oh, callbackOldWinFileName);
        var (newPath, status) = ResolveParentCaseInsensitive(newRawWinFileName);
        if (status != WinFspAbi.StatusSuccess) return status;

        var (existingPath, _, existStatus) = ResolveCaseInsensitive(newRawWinFileName);
        if (existStatus == WinFspAbi.StatusSuccess && existingPath != oldPath)
        {
            if (!replaceIfExists)
                return WinFspAbi.StatusObjectNameCollision;
            newPath = existingPath;
        }

        _fs.RenameInSubvolWithMutation(
            _fs.DefaultSubvolId,
            oldPath,
            newPath,
            out var oldParentMut,
            out var newParentMut,
            out string oldName,
            out string newName);

        if (!_opts.CaseSensitive && oldParentMut.HasValue)
        {
            if (newParentMut.HasValue)
            {
                _caseCache.OnEntryRemoved(oldParentMut.Value, oldName);
                _caseCache.OnEntryAdded(newParentMut.Value, newName);
            }
            else
            {
                _caseCache.OnEntryRenamedSameDir(oldParentMut.Value, oldName, newName);
            }
        }

        UpdateHandlesOnRename(oldPath, newPath, oh);
        return WinFspAbi.StatusSuccess;
    }

    internal uint HandleGetSecurity(nint fileCtx, void* secDesc, nuint* pSecDescSize)
    {
        long t0 = Stopwatch.GetTimestamp();
        try
        {
            if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
            var target = oh.Target;
            return CopySdForInode(oh, target.SubvolId, target.Ino, target.IsEmptySubvolStub, secDesc, pSecDescSize);
        }
        finally
        {
            Interlocked.Increment(ref Metrics.GetSecurityCalls);
            Interlocked.Add(ref Metrics.GetSecurityTicks, Stopwatch.GetTimestamp() - t0);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetSecurity(nint fsPtr, nint fileCtx, void* secDesc, nuint* pSecDescSize)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleGetSecurity(fileCtx, secDesc, pSecDescSize);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbSetSecurity(nint fsPtr, nint fileCtx, uint secInfo, void* modDesc)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleSetSecurity(fileCtx, secInfo, modDesc);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbReadDirectory(nint fsPtr, nint fileCtx, char* pattern, char* marker, void* buf, uint length, uint* pBytesTransferred)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || h._api is null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
                if (!oh.IsDir) return WinFspAbi.StatusNotADirectory;

                string markerStr = ReadWideString(marker);

                lock (oh.GetDirLock())
                {
                    if (string.IsNullOrEmpty(markerStr) || oh.DirSnapshot is null)
                    {
                        oh.DirSnapshot = h.BuildDirSnapshot(oh);
                        oh.LastDirIndex = 0;
                        oh.LastDirMarker = null;
                    }

                    var rows = oh.DirSnapshot;
                    int startIdx = FindDirStartIndex(oh, rows, markerStr);

                    int hdrSize = sizeof(FspDirInfoHeader);
                    Span<byte> scratch = stackalloc byte[hdrSize + 512 * 2];

                    fixed (byte* pScratch = scratch)
                    {
                        for (int i = startIdx; i < rows.Count; i++)
                        {
                            var (name, fi) = rows[i];
                            int nameBytes = name.Length * 2;
                            int totalSize = hdrSize + nameBytes;
                            if (totalSize > scratch.Length)
                                continue;

                            scratch[..totalSize].Clear();
                            var hdr = (FspDirInfoHeader*)pScratch;
                            hdr->Size = (ushort)totalSize;
                            h.FillFileInfoDirect(fi, ref hdr->FileInfo);
                            name.AsSpan().CopyTo(new Span<char>(pScratch + hdrSize, name.Length));

                            byte ok = h._api.FsAddDirInfo(pScratch, buf, length, pBytesTransferred);
                            if (ok == 0)
                            {
                                oh.LastDirIndex = i;
                                oh.LastDirMarker = i > 0 ? rows[i - 1].Name : null;
                                return WinFspAbi.StatusSuccess;
                            }
                        }
                    }

                    oh.DirSnapshot = null;
                    oh.LastDirIndex = 0;
                    oh.LastDirMarker = null;
                }

                h._api.FsAddDirInfo(null, buf, length, pBytesTransferred);
                return WinFspAbi.StatusSuccess;
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.ReadDirCalls);
                Interlocked.Add(ref h.Metrics.ReadDirTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    // --- Extended Attributes (WinFsp GetEa / SetEa <-> Btrfs user.* Xattrs) ---

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetEa(nint fsPtr, nint fileCtx, void* eaBuf, uint eaLength, uint* pBytesTransferred)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || pBytesTransferred == null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleGetEa(fileCtx, eaBuf, eaLength, pBytesTransferred);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbSetEa(nint fsPtr, nint fileCtx, void* eaBuf, uint eaLength, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            ReadOnlySpan<byte> eaSpan = eaBuf != null && eaLength > 0
                ? new ReadOnlySpan<byte>(eaBuf, checked((int)eaLength))
                : ReadOnlySpan<byte>.Empty;
            return h.HandleSetEa(fileCtx, eaSpan, fileInfo);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleGetEa(nint fileCtx, void* eaBuf, uint eaLength, uint* pBytesTransferred)
    {
        *pBytesTransferred = 0;
        if (!TryGetHandle(fileCtx, out var oh))
            return WinFspAbi.StatusInvalidParameter;

        var xattrs = _fs.ListXattrsWithValuesByIno(oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
        if (_opts.AdsLayout == AdsLayout.WinBtrfs)
        {
            foreach (var (name, val) in xattrs)
            {
                if (!name.Equals(AdsLayoutHelpers.XattrWinBtrfsEa, StringComparison.OrdinalIgnoreCase) || val.Length == 0)
                    continue;
                if (!WinFspAbi.TryParseFullEaBuffer(val, out var parsed))
                    break;
                foreach (var (eaName, eaVal, eaFlags) in parsed)
                {
                    byte[] nameBytes = System.Text.Encoding.UTF8.GetBytes(eaName);
                    if (nameBytes.Length == 0 || nameBytes.Length > 255 || eaVal.Length > 65535)
                        continue;
                    int entryLen = sizeof(FspFullEaInfoHeader) + nameBytes.Length + 1 + eaVal.Length;
                    byte[] singleBuf = new byte[entryLen];
                    fixed (byte* pSingle = singleBuf)
                    {
                        var hdr = (FspFullEaInfoHeader*)pSingle;
                        hdr->NextEntryOffset = 0;
                        hdr->Flags = eaFlags;
                        hdr->EaNameLength = (byte)nameBytes.Length;
                        hdr->EaValueLength = (ushort)eaVal.Length;
                        nameBytes.CopyTo(singleBuf.AsSpan(sizeof(FspFullEaInfoHeader)));
                        singleBuf[sizeof(FspFullEaInfoHeader) + nameBytes.Length] = 0;
                        eaVal.CopyTo(singleBuf.AsSpan(sizeof(FspFullEaInfoHeader) + nameBytes.Length + 1));

                        byte added = _api is not null && _api.FsAddEa != null
                            ? _api.FsAddEa(pSingle, eaBuf, eaLength, pBytesTransferred)
                            : AppendEaEntryOffline(pSingle, eaBuf, eaLength, pBytesTransferred);
                        if (added == 0)
                            return WinFspAbi.StatusBufferOverflow;
                    }
                }
                break;
            }
        }
        else
        {
            foreach (var (name, val) in xattrs)
            {
                if (!name.StartsWith("user.", StringComparison.Ordinal) || name.Length <= 5)
                    continue;
                string suffix = name[5..];
                if (suffix.Equals("DOSATTRIB", StringComparison.OrdinalIgnoreCase) ||
                    suffix.Equals("casesensitive", StringComparison.OrdinalIgnoreCase) ||
                    suffix.StartsWith("ads.", StringComparison.OrdinalIgnoreCase))
                    continue;

                byte[] nameBytes = System.Text.Encoding.UTF8.GetBytes(suffix);
                if (nameBytes.Length == 0 || nameBytes.Length > 255 || val.Length > 65535)
                    continue;

                int entryLen = sizeof(FspFullEaInfoHeader) + nameBytes.Length + 1 + val.Length;
                byte[] singleBuf = new byte[entryLen];
                fixed (byte* pSingle = singleBuf)
                {
                    var hdr = (FspFullEaInfoHeader*)pSingle;
                    hdr->NextEntryOffset = 0;
                    hdr->Flags = 0;
                    hdr->EaNameLength = (byte)nameBytes.Length;
                    hdr->EaValueLength = (ushort)val.Length;
                    nameBytes.CopyTo(singleBuf.AsSpan(sizeof(FspFullEaInfoHeader)));
                    singleBuf[sizeof(FspFullEaInfoHeader) + nameBytes.Length] = 0;
                    val.CopyTo(singleBuf.AsSpan(sizeof(FspFullEaInfoHeader) + nameBytes.Length + 1));

                    byte added = _api is not null && _api.FsAddEa != null
                        ? _api.FsAddEa(pSingle, eaBuf, eaLength, pBytesTransferred)
                        : AppendEaEntryOffline(pSingle, eaBuf, eaLength, pBytesTransferred);
                    if (added == 0)
                        return WinFspAbi.StatusBufferOverflow;
                }
            }
        }

        if (_api is not null && _api.FsAddEa != null)
            _api.FsAddEa(null, eaBuf, eaLength, pBytesTransferred);
        else
            AppendEaEntryOffline(null, eaBuf, eaLength, pBytesTransferred);

        return WinFspAbi.StatusSuccess;
    }

    internal uint HandleSetEa(nint fileCtx, ReadOnlySpan<byte> eaBuf, FspFileInfo* fileInfo = null)
    {
        if (_opts.ReadOnly)
            return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var oh))
            return WinFspAbi.StatusInvalidParameter;

        var existing = _fs.ListXattrsWithValuesByIno(oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
        uint status = ParseEaBufferToXattrChanges(existing, eaBuf, _opts.AdsLayout, replaceExisting: false, out var changes);
        if (status != WinFspAbi.StatusSuccess)
            return status;

        if (changes.Count > 0)
        {
            if (!_fs.ValidateXattrChangesCapacity(changes))
                return WinFspAbi.StatusEaTooLarge;
            _fs.ApplyXattrChangesByIno(oh.SubvolId, oh.Ino, changes);
            InvalidateXattrSummary(oh);
        }

        if (fileInfo != null)
        {
            var fi = _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
            FillFileInfoForHandle(oh, fi, ref *fileInfo);
        }
        return WinFspAbi.StatusSuccess;
    }

    private static uint ParseEaBufferToXattrChanges(
        List<(string Name, byte[] Value)> existingXattrs,
        ReadOnlySpan<byte> eaBuf,
        AdsLayout adsLayout,
        bool replaceExisting,
        out List<(string Name, byte[]? Value)> changes)
    {
        changes = [];
        if (eaBuf.IsEmpty)
            return WinFspAbi.StatusSuccess;

        if (adsLayout == AdsLayout.WinBtrfs)
        {
            var merged = new List<(string Name, byte[] Value, byte Flags)>();
            string? existingEaKey = null;
            foreach (var (name, val) in existingXattrs)
            {
                if (name.Equals(AdsLayoutHelpers.XattrWinBtrfsEa, StringComparison.OrdinalIgnoreCase))
                {
                    existingEaKey = name;
                    if (!replaceExisting && val.Length > 0 && WinFspAbi.TryParseFullEaBuffer(val, out var prev))
                        merged.AddRange(prev);
                    break;
                }
            }

            int wbOff = 0;
            while (wbOff < eaBuf.Length)
            {
                if (wbOff + sizeof(FspFullEaInfoHeader) > eaBuf.Length)
                    return WinFspAbi.StatusEaListInconsistent;

                uint nextOff = BinaryPrimitives.ReadUInt32LittleEndian(eaBuf.Slice(wbOff, 4));
                byte flags = eaBuf[wbOff + 4];
                byte nameLen = eaBuf[wbOff + 5];
                ushort valLen = BinaryPrimitives.ReadUInt16LittleEndian(eaBuf.Slice(wbOff + 6, 2));

                if (flags != 0)
                    return WinFspAbi.StatusNotSupported;
                if (nameLen == 0)
                    return WinFspAbi.StatusInvalidEaName;

                int minEntryLen = sizeof(FspFullEaInfoHeader) + nameLen + 1 + valLen;
                if (wbOff + minEntryLen > eaBuf.Length)
                    return WinFspAbi.StatusEaListInconsistent;
                if (eaBuf[wbOff + sizeof(FspFullEaInfoHeader) + nameLen] != 0)
                    return WinFspAbi.StatusInvalidEaName;

                string eaName = System.Text.Encoding.ASCII.GetString(eaBuf.Slice(wbOff + sizeof(FspFullEaInfoHeader), nameLen));
                if (eaName.Length > 250 || eaName.IndexOfAny(['\0', '\\', '/']) >= 0)
                    return WinFspAbi.StatusInvalidEaName;

                ReadOnlySpan<byte> eaVal = eaBuf.Slice(wbOff + sizeof(FspFullEaInfoHeader) + nameLen + 1, valLen);
                int idx = -1;
                for (int i = 0; i < merged.Count; i++)
                {
                    if (merged[i].Name.Equals(eaName, StringComparison.OrdinalIgnoreCase))
                    {
                        idx = i;
                        break;
                    }
                }
                if (valLen == 0)
                {
                    if (idx >= 0) merged.RemoveAt(idx);
                }
                else if (idx >= 0)
                {
                    merged[idx] = (merged[idx].Name, eaVal.ToArray(), 0);
                }
                else
                {
                    merged.Add((eaName.ToUpperInvariant(), eaVal.ToArray(), 0));
                }

                if (nextOff == 0)
                    break;
                if (nextOff < (uint)minEntryLen || (nextOff & 3u) != 0 || (ulong)wbOff + nextOff > (ulong)eaBuf.Length)
                    return WinFspAbi.StatusEaListInconsistent;
                wbOff += (int)nextOff;
            }

            if (merged.Count == 0)
            {
                if (existingEaKey is not null)
                    changes.Add((existingEaKey, null));
            }
            else
            {
                if (existingEaKey is not null && !existingEaKey.Equals(AdsLayoutHelpers.XattrWinBtrfsEa, StringComparison.Ordinal))
                    changes.Add((existingEaKey, null));
                changes.Add((AdsLayoutHelpers.XattrWinBtrfsEa, WinFspAbi.SerializeFullEaBuffer(merged)));
            }
            return WinFspAbi.StatusSuccess;
        }

        // Track current user.* keys case-insensitively (suffix -> full Btrfs xattr name).
        var liveKeys = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var (name, _) in existingXattrs)
        {
            if (name.StartsWith("user.", StringComparison.Ordinal) && name.Length > 5)
            {
                string suffix = name[5..];
                if (!suffix.Equals("DOSATTRIB", StringComparison.OrdinalIgnoreCase) &&
                    !suffix.Equals("casesensitive", StringComparison.OrdinalIgnoreCase) &&
                    !suffix.StartsWith("ads.", StringComparison.OrdinalIgnoreCase))
                    liveKeys[suffix] = name;
            }
        }

        int off = 0;
        while (off < eaBuf.Length)
        {
            if (off + sizeof(FspFullEaInfoHeader) > eaBuf.Length)
                return WinFspAbi.StatusEaListInconsistent;

            uint nextOff = BinaryPrimitives.ReadUInt32LittleEndian(eaBuf.Slice(off, 4));
            byte nameLen = eaBuf[off + 5];
            ushort valLen = BinaryPrimitives.ReadUInt16LittleEndian(eaBuf.Slice(off + 6, 2));

            if (nameLen == 0)
                return WinFspAbi.StatusInvalidEaName;

            int minEntryLen = sizeof(FspFullEaInfoHeader) + nameLen + 1 + valLen;
            if (off + minEntryLen > eaBuf.Length)
                return WinFspAbi.StatusEaListInconsistent;
            if (eaBuf[off + sizeof(FspFullEaInfoHeader) + nameLen] != 0)
                return WinFspAbi.StatusInvalidEaName;

            string eaName = System.Text.Encoding.ASCII.GetString(eaBuf.Slice(off + sizeof(FspFullEaInfoHeader), nameLen));
            if (eaName.Equals("DOSATTRIB", StringComparison.OrdinalIgnoreCase) ||
                eaName.Equals("casesensitive", StringComparison.OrdinalIgnoreCase) ||
                eaName.StartsWith("ads.", StringComparison.OrdinalIgnoreCase))
                return WinFspAbi.StatusInvalidEaName;

            ReadOnlySpan<byte> eaVal = eaBuf.Slice(off + sizeof(FspFullEaInfoHeader) + nameLen + 1, valLen);

            if (valLen == 0)
            {
                if (liveKeys.TryGetValue(eaName, out string? existingFullName))
                {
                    changes.Add((existingFullName, null));
                    liveKeys.Remove(eaName);
                }
            }
            else
            {
                string targetFullName = liveKeys.TryGetValue(eaName, out string? existingFullName)
                    ? existingFullName
                    : "user." + eaName.ToUpperInvariant();
                changes.Add((targetFullName, eaVal.ToArray()));
                liveKeys[eaName] = targetFullName;
            }

            if (nextOff == 0)
                break;
            if (nextOff < (uint)minEntryLen || (nextOff & 3u) != 0 || (ulong)off + nextOff > (ulong)eaBuf.Length)
                return WinFspAbi.StatusEaListInconsistent;
            off += (int)nextOff;
        }

        return WinFspAbi.StatusSuccess;
    }

    /// <summary>
    /// Pure-managed mirror of WinFsp's FspFileSystemAddEa used during offline unit testing (when winfsp DLL is absent).
    /// </summary>
    internal static byte AppendEaEntryOffline(void* singleEa, void* eaBuf, uint eaLength, uint* pBytesTransferred)
    {
        if (singleEa != null)
        {
            uint alignedPos = (*pBytesTransferred + 3u) & ~3u;
            var srcHdr = (FspFullEaInfoHeader*)singleEa;
            uint eaLen = (uint)(sizeof(FspFullEaInfoHeader) + srcHdr->EaNameLength + 1 + srcHdr->EaValueLength);
            if ((ulong)alignedPos + eaLen > eaLength)
                return 0;

            byte* dstPtr = (byte*)eaBuf + alignedPos;
            if (alignedPos > *pBytesTransferred)
                new Span<byte>((byte*)eaBuf + *pBytesTransferred, (int)(alignedPos - *pBytesTransferred)).Clear();
            Buffer.MemoryCopy(singleEa, dstPtr, eaLen, eaLen);
            ((FspFullEaInfoHeader*)dstPtr)->NextEntryOffset = (eaLen + 3u) & ~3u;
            *pBytesTransferred = alignedPos + eaLen;
        }
        else if (*pBytesTransferred >= (uint)sizeof(FspFullEaInfoHeader))
        {
            byte* start = (byte*)eaBuf;
            byte* end = start + *pBytesTransferred;
            byte* cur = start;
            while (true)
            {
                var hdr = (FspFullEaInfoHeader*)cur;
                if (hdr->NextEntryOffset == 0 || cur + hdr->NextEntryOffset >= end)
                {
                    hdr->NextEntryOffset = 0;
                    break;
                }
                cur += hdr->NextEntryOffset;
            }
        }
        return 1;
    }

    // --- Offline unit-test helpers for GetEa / SetEa / CreateEx / SetBasicInfo / GetFileInfo ---

    internal uint GetFileInfoForTest(nint fileCtx, out FspFileInfo fileInfo)
    {
        FspFileInfo fiOut = default;
        uint st = HandleGetFileInfo(fileCtx, &fiOut);
        fileInfo = fiOut;
        return st;
    }

    internal uint FlushForTest(nint fileCtx, out FspFileInfo fileInfo)
    {
        FspFileInfo fiOut = default;
        uint st = HandleFlush(fileCtx, &fiOut);
        fileInfo = fiOut;
        return st;
    }

    internal uint SetBasicInfoForTest(nint fileCtx, uint fileAttrs, out FspFileInfo fileInfo)
    {
        fileInfo = default;
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        ApplyBasicInfoUpdate(oh, fileAttrs, replaceAttrs: true, null, null, null);
        var fi = _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
        FillFileInfoForHandle(oh, fi, ref fileInfo);
        return WinFspAbi.StatusSuccess;
    }

    internal uint GetEaForTest(nint fileCtx, Span<byte> buffer, out uint bytesTransferred)
    {
        uint transferred = 0;
        fixed (byte* pBuf = buffer)
        {
            uint st = HandleGetEa(fileCtx, pBuf, (uint)buffer.Length, &transferred);
            bytesTransferred = transferred;
            return st;
        }
    }

    internal uint SetEaForTest(nint fileCtx, ReadOnlySpan<byte> eaBuf, out FspFileInfo fileInfo)
    {
        FspFileInfo fi = default;
        uint st = HandleSetEa(fileCtx, eaBuf, &fi);
        fileInfo = fi;
        return st;
    }

    /// <summary>
    /// Handles WinFsp DeviceControl / FSCTL requests:
    /// - IOCTL_BTRFS_CLONE_RANGE (0x80422004): [u64 srcOff][u64 dstOff][u64 byteCount][u32 srcPathByteLen][UTF-16LE srcRelWinPath]
    /// - IOCTL_BTRFS_DUPLICATE_EXTENTS (0x80098344) / FSCTL_DUPLICATE_EXTENTS_TO_FILE (0x00098344):
    ///   32-byte DUPLICATE_EXTENTS_DATA + optional 4-byte CallerPid (u32 LE).
    /// Also directly testable offline without winfsp-x64.dll.
    /// </summary>
    internal uint HandleControl(nint fileCtx, uint controlCode, ReadOnlySpan<byte> inputBuf, out uint bytesTransferred) =>
        HandleControl(fileCtx, controlCode, inputBuf, Span<byte>.Empty, out bytesTransferred);

    internal uint HandleControl(nint fileCtx, uint controlCode, ReadOnlySpan<byte> inputBuf, Span<byte> outputBuf, out uint bytesTransferred)
    {
        bytesTransferred = 0;
        if (WinBtrfsIoctl.IsMaintenanceIoctl(controlCode))
        {
            if (!TryGetHandle(fileCtx, out var maintOh))
                return WinFspAbi.StatusInvalidParameter;
            return HandleMaintenanceIoctl(maintOh, controlCode, inputBuf, outputBuf, out bytesTransferred);
        }

        if (controlCode == WinFspAbi.IoctlBtrfsGetCaseSensitive)
        {
            if (!TryGetHandle(fileCtx, out var csOh))
                return WinFspAbi.StatusInvalidParameter;
            if (!csOh.IsDir || csOh.IsStream)
                return WinFspAbi.StatusNotADirectory;
            if (outputBuf.Length < 4)
                return WinFspAbi.StatusBufferTooSmall;
            bool dirCs = _fs.GetDirCaseSensitiveByIno(csOh.SubvolId, csOh.Ino, csOh.IsEmptySubvolStub);
            uint flags = (_opts.CaseSensitive || dirCs) ? WinFspAbi.FileCsFlagCaseSensitiveDir : 0u;
            BinaryPrimitives.WriteUInt32LittleEndian(outputBuf, flags);
            bytesTransferred = 4;
            return WinFspAbi.StatusSuccess;
        }

        if (controlCode == WinFspAbi.IoctlBtrfsSetCaseSensitive)
        {
            if (_opts.ReadOnly)
                return WinFspAbi.StatusMediaWriteProtected;
            if (!TryGetHandle(fileCtx, out var csOh))
                return WinFspAbi.StatusInvalidParameter;
            if (!csOh.IsDir || csOh.IsStream)
                return WinFspAbi.StatusNotADirectory;
            uint access;
            lock (_nodeLock) access = csOh.GrantedAccess;
            if ((access & (WinFspAbi.FileWriteAttributes | WinFspAbi.AccessWriteMask)) == 0)
                return WinFspAbi.StatusAccessDenied;
            if (inputBuf.Length < 4)
                return WinFspAbi.StatusInvalidParameter;
            uint flags = BinaryPrimitives.ReadUInt32LittleEndian(inputBuf);
            if ((flags & ~WinFspAbi.FileCsFlagCaseSensitiveDir) != 0)
                return WinFspAbi.StatusInvalidParameter;
            bool enable = (flags & WinFspAbi.FileCsFlagCaseSensitiveDir) != 0;
            _fs.SetDirCaseSensitiveByIno(csOh.SubvolId, csOh.Ino, enable, csOh.IsEmptySubvolStub);
            _caseCache.InvalidateDir(csOh.SubvolId, csOh.Ino);
            return WinFspAbi.StatusSuccess;
        }

        bool isCloneRange = controlCode == WinFspAbi.IoctlBtrfsCloneRange;
        bool isDupExtents = controlCode == WinFspAbi.FsctlDuplicateExtentsToFile ||
                            controlCode == WinFspAbi.IoctlBtrfsDuplicateExtents;
        if (!isCloneRange && !isDupExtents)
            return WinFspAbi.StatusInvalidDeviceRequest;
        if (_opts.ReadOnly)
            return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var dstOh))
            return WinFspAbi.StatusInvalidParameter;
        if (dstOh.IsDir)
            return WinFspAbi.StatusFileIsADirectory;
        // WFS-06: Enforce target handle write access before mutating destination extents.
        uint targetAccess;
        lock (_nodeLock) targetAccess = dstOh.GrantedAccess;
        if ((targetAccess & WinFspAbi.AccessWriteMask) == 0)
            return WinFspAbi.StatusAccessDenied;
        if (isCloneRange && _opts.EnableAcl)
            return WinFspAbi.StatusAccessDenied;

        if (isCloneRange)
        {
            if (inputBuf.Length < 28)
                return WinFspAbi.StatusInvalidParameter;
            ulong srcOff = BinaryPrimitives.ReadUInt64LittleEndian(inputBuf.Slice(0, 8));
            ulong dstOff = BinaryPrimitives.ReadUInt64LittleEndian(inputBuf.Slice(8, 8));
            ulong byteCount = BinaryPrimitives.ReadUInt64LittleEndian(inputBuf.Slice(16, 8));
            uint pathByteLen = BinaryPrimitives.ReadUInt32LittleEndian(inputBuf.Slice(24, 4));
            if (pathByteLen == 0 || (pathByteLen & 1) != 0 || 28L + pathByteLen > inputBuf.Length)
                return WinFspAbi.StatusInvalidParameter;

            string srcRelWinPath = System.Text.Encoding.Unicode.GetString(inputBuf.Slice(28, checked((int)pathByteLen))).TrimEnd('\0');
            var (_, srcFi, status) = ResolveCaseInsensitive(srcRelWinPath);
            if (status != WinFspAbi.StatusSuccess)
                return status;
            if (srcFi.IsDir)
                return WinFspAbi.StatusFileIsADirectory;

            _fs.CloneRangeByIno(srcFi.SubvolId, srcFi.Ino, dstOh.SubvolId, dstOh.Ino, srcOff, dstOff, byteCount);
            return WinFspAbi.StatusSuccess;
        }

        if (inputBuf.Length < sizeof(DuplicateExtentsData))
            return WinFspAbi.StatusInvalidParameter;

        var req = MemoryMarshal.Read<DuplicateExtentsData>(inputBuf);
        if (req.SourceFileOffset < 0 || req.TargetFileOffset < 0 || req.ByteCount < 0)
            return WinFspAbi.StatusInvalidParameter;

        uint explicitPid = inputBuf.Length >= sizeof(DuplicateExtentsData) + 4
            ? BinaryPrimitives.ReadUInt32LittleEndian(inputBuf.Slice(sizeof(DuplicateExtentsData), 4))
            : 0u;

        if (!TryResolveSourceForClone(req.FileHandle, explicitPid, out ulong srcSubvol, out ulong srcIno))
            return WinFspAbi.StatusInvalidParameter;

        _fs.CloneRangeByIno(
            srcSubvol,
            srcIno,
            dstOh.SubvolId,
            dstOh.Ino,
            (ulong)req.SourceFileOffset,
            (ulong)req.TargetFileOffset,
            (ulong)req.ByteCount);
        return WinFspAbi.StatusSuccess;
    }

    private bool TryResolveSourceForClone(nint fileHandle, uint explicitPid, out ulong srcSubvol, out ulong srcIno)
    {
        srcSubvol = 0;
        srcIno = 0;
        if (fileHandle == 0 || fileHandle == new nint(-1))
            return false;

        // 1. Direct OpenHandle context match (fast path for in-process callers and unit tests).
        if (TryGetHandle(fileHandle, out var directOh) && !directOh.IsDir)
        {
            srcSubvol = directOh.SubvolId;
            srcIno = directOh.Ino;
            return true;
        }

        // 2. Win32 handle resolution from caller process (via CallerPid / FspFileSystemOperationProcessIdF + DuplicateHandle + GetFinalPathNameByHandleW).
        nint dupHandle = 0;
        try
        {
            uint callerPid = explicitPid != 0
                ? explicitPid
                : (_api is not null && _api.FsOperationProcessIdF != null ? _api.FsOperationProcessIdF() : 0u);
            nint queryHandle = fileHandle;

            if (callerPid != 0 && callerPid != (uint)Environment.ProcessId)
            {
                const uint processDupHandle = 0x0040u;
                nint hProc = OpenProcess(processDupHandle, false, callerPid);
                if (hProc == 0)
                    return false;
                try
                {
                    const uint duplicateSameAccess = 0x00000002u;
                    if (!DuplicateHandle(hProc, fileHandle, GetCurrentProcess(), &dupHandle, 0, false, duplicateSameAccess) || dupHandle == 0)
                        return false;
                    queryHandle = dupHandle;
                }
                finally
                {
                    CloseHandle(hProc);
                }
            }

            char* pathBuf = stackalloc char[1024];
            const uint fileNameNormalized = 0x0u;
            uint len = GetFinalPathNameByHandleW(queryHandle, pathBuf, 1024, fileNameNormalized);
            if (len == 0 || len >= 1024)
                return false;

            string finalPath = new(pathBuf, 0, (int)len);
            string relWinPath = ExtractVolumeRelativePath(finalPath);
            var (_, fi, status) = ResolveCaseInsensitive(relWinPath);
            if (status != WinFspAbi.StatusSuccess || fi.IsDir)
                return false;

            srcSubvol = fi.SubvolId;
            srcIno = fi.Ino;
            return true;
        }
        finally
        {
            if (dupHandle != 0)
                CloseHandle(dupHandle);
        }
    }

    private string ExtractVolumeRelativePath(string finalPath)
    {
        string p = finalPath;
        if (p.StartsWith(@"\\?\", StringComparison.Ordinal))
            p = p[4..];

        string mp = _opts.MountPoint.TrimEnd('\\', '/');
        if (!string.IsNullOrEmpty(mp) && p.StartsWith(mp, StringComparison.OrdinalIgnoreCase))
        {
            string rem = p[mp.Length..];
            return string.IsNullOrEmpty(rem) ? @"\" : rem;
        }
        if (p.Length >= 2 && p[1] == ':')
        {
            string rem = p[2..];
            return string.IsNullOrEmpty(rem) ? @"\" : rem;
        }
        return p;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbControl(
        nint fsPtr,
        nint fileCtx,
        uint controlCode,
        void* inputBuf,
        uint inputLen,
        void* outputBuf,
        uint outputLen,
        uint* pBytesTransferred)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || pBytesTransferred == null) return WinFspAbi.StatusInvalidParameter;
            *pBytesTransferred = 0;
            ReadOnlySpan<byte> inputSpan = inputBuf != null && inputLen > 0
                ? new ReadOnlySpan<byte>(inputBuf, checked((int)inputLen))
                : ReadOnlySpan<byte>.Empty;
            Span<byte> outputSpan = outputBuf != null && outputLen > 0
                ? new Span<byte>(outputBuf, checked((int)outputLen))
                : Span<byte>.Empty;
            uint status = h.HandleControl(fileCtx, controlCode, inputSpan, outputSpan, out uint transferred);
            *pBytesTransferred = transferred;
            return status;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    private uint HandleMaintenanceIoctl(
        OpenHandle oh,
        uint controlCode,
        ReadOnlySpan<byte> inputBuf,
        Span<byte> outputBuf,
        out uint bytesTransferred)
    {
        bytesTransferred = 0;
        Interlocked.Increment(ref _fs.Metrics.MaintIoctlCalls);

        uint access;
        lock (_nodeLock) access = oh.GrantedAccess;
        bool hasWriteAccess = (access & WinFspAbi.AccessWriteMask) != 0;

        uint DenyWrite(string taskType)
        {
            if (_opts.ReadOnly || _fs.IsReadOnly)
            {
                Interlocked.Increment(ref _fs.Metrics.MaintIoctlDenied);
                _fs.Options.EventLog?.LogMaintenanceRejected(taskType, "ioctl", "read_only");
                return WinFspAbi.StatusMediaWriteProtected;
            }
            if (!hasWriteAccess)
            {
                Interlocked.Increment(ref _fs.Metrics.MaintIoctlDenied);
                _fs.Options.EventLog?.LogMaintenanceRejected(taskType, "ioctl", "access_denied");
                return WinFspAbi.StatusAccessDenied;
            }
            return WinFspAbi.StatusSuccess;
        }

        var maint = _fs.Maintenance;
        switch (controlCode)
        {
            case WinBtrfsIoctl.FsctlBtrfsPauseBalance:
            case WinBtrfsIoctl.IoctlBtrfsPauseBalance:
            case WinBtrfsIoctl.FsctlBtrfsResumeBalance:
            case WinBtrfsIoctl.IoctlBtrfsResumeBalance:
            case WinBtrfsIoctl.FsctlBtrfsPauseScrub:
            case WinBtrfsIoctl.IoctlBtrfsPauseScrub:
            case WinBtrfsIoctl.FsctlBtrfsResumeScrub:
            case WinBtrfsIoctl.IoctlBtrfsResumeScrub:
                return WinFspAbi.StatusNotSupported;

            case WinBtrfsIoctl.FsctlBtrfsStartBalance:
            case WinBtrfsIoctl.IoctlBtrfsStartBalance:
            {
                uint dst = DenyWrite(OnlineMaintenanceManager.TypeBalance);
                if (dst != WinFspAbi.StatusSuccess) return dst;
                uint pst = WinBtrfsIoctl.ParseStartBalance(inputBuf, out var req, out bool noop);
                if (pst != WinFspAbi.StatusSuccess) return pst;
                if (noop || req is null) return WinFspAbi.StatusSuccess;
                try
                {
                    _ = maint.Start(req, "ioctl");
                    return WinFspAbi.StatusSuccess;
                }
                catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
            }

            case WinBtrfsIoctl.FsctlBtrfsQueryBalance:
            case WinBtrfsIoctl.IoctlBtrfsQueryBalance:
                return WinBtrfsIoctl.MarshalQueryBalance(outputBuf, maint.BalanceQuerySnapshot(), out bytesTransferred);

            case WinBtrfsIoctl.FsctlBtrfsStopBalance:
            case WinBtrfsIoctl.IoctlBtrfsStopBalance:
            {
                uint dst = DenyWrite(OnlineMaintenanceManager.TypeBalance);
                if (dst != WinFspAbi.StatusSuccess) return dst;
                try
                {
                    _ = maint.Cancel(OnlineMaintenanceManager.TypeBalance);
                    return WinFspAbi.StatusSuccess;
                }
                catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
            }

            case WinBtrfsIoctl.FsctlBtrfsStartScrub:
            case WinBtrfsIoctl.IoctlBtrfsStartScrub:
            {
                bool repair = true;
                if (!inputBuf.IsEmpty)
                {
                    if (inputBuf.Length < 4)
                        return WinFspAbi.StatusInvalidParameter;
                    uint flags = BinaryPrimitives.ReadUInt32LittleEndian(inputBuf.Slice(0, 4));
                    if ((flags & ~WinBtrfsIoctl.BtrfsScrubFlagReadOnly) != 0)
                        return WinFspAbi.StatusInvalidParameter;
                    if ((flags & WinBtrfsIoctl.BtrfsScrubFlagReadOnly) != 0)
                        repair = false;
                }
                if (repair)
                {
                    uint dst = DenyWrite(OnlineMaintenanceManager.TypeScrub);
                    if (dst != WinFspAbi.StatusSuccess) return dst;
                }
                try
                {
                    _ = maint.Start(new MaintenanceStartRequest
                    {
                        Type = OnlineMaintenanceManager.TypeScrub,
                        Repair = repair,
                    }, "ioctl");
                    return WinFspAbi.StatusSuccess;
                }
                catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
            }

            case WinBtrfsIoctl.FsctlBtrfsQueryScrub:
            case WinBtrfsIoctl.IoctlBtrfsQueryScrub:
                return WinBtrfsIoctl.MarshalQueryScrub(outputBuf, maint.ScrubQuerySnapshot(), out bytesTransferred);

            case WinBtrfsIoctl.FsctlBtrfsStopScrub:
            case WinBtrfsIoctl.IoctlBtrfsStopScrub:
            {
                try
                {
                    _ = maint.CancelAuthorized(OnlineMaintenanceManager.TypeScrub, hasWriteAccess, _opts.ReadOnly);
                    return WinFspAbi.StatusSuccess;
                }
                catch (BtrfsException be) when (be.Kind is BtrfsErrorKind.ReadOnlyFs or BtrfsErrorKind.AccessDenied)
                {
                    Interlocked.Increment(ref _fs.Metrics.MaintIoctlDenied);
                    _fs.Options.EventLog?.LogMaintenanceRejected(
                        OnlineMaintenanceManager.TypeScrub,
                        "ioctl",
                        be.Kind == BtrfsErrorKind.ReadOnlyFs ? "read_only" : "access_denied");
                    return WinFspAbi.MapErrorKindToNtStatus(be.Kind);
                }
                catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
            }

            case WinBtrfsIoctl.FsctlFileLevelTrim:
            case WinBtrfsIoctl.IoctlBtrfsDiscard:
            {
                uint dst = DenyWrite(OnlineMaintenanceManager.TypeDiscard);
                if (dst != WinFspAbi.StatusSuccess) return dst;
                uint pst = WinBtrfsIoctl.ParseFileLevelTrim(inputBuf, out uint numRanges, out bool fullVol);
                if (pst != WinFspAbi.StatusSuccess) return pst;
                if (outputBuf.Length > 0 && outputBuf.Length < WinBtrfsIoctl.SizeofFileLevelTrimOutput)
                    return WinFspAbi.StatusBufferTooSmall;
                if (!fullVol && numRanges == 0)
                {
                    if (outputBuf.Length >= WinBtrfsIoctl.SizeofFileLevelTrimOutput)
                    {
                        BinaryPrimitives.WriteUInt32LittleEndian(outputBuf.Slice(0, 4), 0);
                        bytesTransferred = WinBtrfsIoctl.SizeofFileLevelTrimOutput;
                    }
                    return WinFspAbi.StatusSuccess;
                }
                try
                {
                    var rep = maint.RunDiscardSync("ioctl");
                    if (outputBuf.Length >= WinBtrfsIoctl.SizeofFileLevelTrimOutput)
                    {
                        uint processed = fullVol ? (uint)Math.Max(0, rep.RangesDiscarded) : numRanges;
                        BinaryPrimitives.WriteUInt32LittleEndian(outputBuf.Slice(0, 4), processed);
                        bytesTransferred = WinBtrfsIoctl.SizeofFileLevelTrimOutput;
                    }
                    return WinFspAbi.StatusSuccess;
                }
                catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
            }

            default:
                return WinFspAbi.StatusInvalidDeviceRequest;
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static void CbDispatcherStopped(nint fsPtr, byte normally)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is not null)
            {
                if (normally == 0)
                    Volatile.Write(ref h._dispatcherStoppedExternally, 1);
                h._stoppedEvent.Set();
            }
        }
        catch { }
    }

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    private static extern nint OpenProcess(uint dwDesiredAccess, [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle, uint dwProcessId);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern nint GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DuplicateHandle(
        nint hSourceProcessHandle,
        nint hSourceHandle,
        nint hTargetProcessHandle,
        nint* lpTargetHandle,
        uint dwDesiredAccess,
        [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle,
        uint dwOptions);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    private static extern uint GetFinalPathNameByHandleW(nint hFile, char* lpszFilePath, uint cchFilePath, uint dwFlags);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    private static extern nint CreateFileW(
        char* lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        void* lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        nint hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool FlushFileBuffers(nint hFile);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(nint hObject);
}
