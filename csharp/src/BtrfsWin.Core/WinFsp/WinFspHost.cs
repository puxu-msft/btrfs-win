using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.WinFsp;

public sealed class WinFspMountOptions
{
    public string MountPoint { get; init; } = string.Empty;
    public string VolumeName { get; init; } = string.Empty;
    public bool ReadOnly { get; init; }
    public bool SyncMode { get; init; }
    public bool DebugLog { get; init; }
}

[SkipLocalsInit]
public sealed unsafe class WinFspHost : IDisposable
{
    internal sealed class OpenHandle
    {
        public nint Id { get; }
        public string Path { get; set; }
        public string Name { get; set; }
        public ulong SubvolId { get; }
        public ulong Ino { get; }
        public bool IsDir { get; }
        public bool IsEmptySubvolStub { get; }
        public int RefCount;

        // Per-FileNode cached directory snapshot for O(1) multi-page ReadDirectory Marker continuation.
        public readonly Lock DirLock = new();
        public List<(string Name, BtrfsFileInfo Fi)>? DirSnapshot;
        public int LastDirIndex;
        public string? LastDirMarker;

        public OpenHandle(nint id, string path, string name, ulong subvolId, ulong ino, bool isDir, bool isEmptySubvolStub)
        {
            Id = id;
            Path = path;
            Name = name;
            SubvolId = subvolId;
            Ino = ino;
            IsDir = isDir;
            IsEmptySubvolStub = isEmptySubvolStub;
            RefCount = 1;
        }
    }

    private static readonly ConcurrentDictionary<nint, WinFspHost> ActiveHosts = new();
    private static readonly Lock InterfaceInitLock = new();
    private static FspFileSystemInterface* _sharedInterface;

    private readonly WinFspApi? _api;
    private readonly BtrfsFileSystem _fs;
    private readonly WinFspMountOptions _opts;
    private readonly ulong _sectorSize;
    private readonly string _volLabel;
    private readonly byte[] _defaultSd;

    private nint _fsPtr;
    private long _nextHandle;
    private readonly Lock _nodeLock = new();
    private readonly ConcurrentDictionary<nint, OpenHandle> _handles = new();
    private readonly Dictionary<(ulong SubvolId, ulong Ino), OpenHandle> _nodesByIno = [];
    private int _stopped;
    private int _dispatcherStoppedExternally;
    private readonly ManualResetEventSlim _stoppedEvent = new(false);

    // Internal constructor used for offline unit testing without winfsp-x64.dll.
    internal WinFspHost(BtrfsFileSystem fs, IBlockDevice dev, ulong sectorSize)
    {
        _fs = fs;
        _opts = new WinFspMountOptions { ReadOnly = dev.ReadOnly };
        _sectorSize = sectorSize;
        _volLabel = "Btrfs";
        _defaultSd = [];
    }

    private WinFspHost(WinFspApi api, BtrfsFileSystem fs, WinFspMountOptions opts, ulong sectorSize, string volLabel, byte[] defaultSd, nint fsPtr)
    {
        _api = api;
        _fs = fs;
        _opts = opts;
        _sectorSize = sectorSize;
        _volLabel = volLabel;
        _defaultSd = defaultSd;
        _fsPtr = fsPtr;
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
            tbl->Control = (nint)(delegate* unmanaged[Stdcall]<nint, nint, uint, void*, uint, void*, uint, uint*, uint>)&CbControl;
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

        var sb = fs.Superblock;
        bool readOnly = opts.ReadOnly || devReadOnly;
        bool syncMode = opts.SyncMode || fs.Options.SyncMode;
        string volLabel = !string.IsNullOrEmpty(opts.VolumeName)
            ? opts.VolumeName
            : (!string.IsNullOrEmpty(sb.LabelString) ? sb.LabelString : "Btrfs");

        // Standard FileNode model (UmFileContextIsUserContext2 = 0) + AllowOpenInKernelMode
        // + PostDispositionWhenNecessaryOnly + FileInfoTimeout = INFINITE (1000 in -sync mode)
        // + FlushAndPurgeOnCleanup = 0 enables full Windows Cache Manager (FO_CACHE_SUPPORTED,
        // kernel Read-Ahead, FspFastIoRead / FspFastIoWrite). Clean unmount flushes kernel cache
        // via FlushFileBuffers on the root handle before StopDispatcher.
        uint flags = WinFspAbi.VolFlagCasePreservedNames |
                     WinFspAbi.VolFlagUnicodeOnDisk |
                     WinFspAbi.VolFlagPostCleanupWhenModifiedOnly |
                     WinFspAbi.VolFlagDeviceControl |
                     WinFspAbi.VolFlagAllowOpenInKernelMode |
                     WinFspAbi.VolFlagPostDispositionWhenNecessaryOnly;
        if (readOnly)
            flags |= WinFspAbi.VolFlagReadOnlyVolume;

        var volParams = new FspVolumeParams
        {
            Version = (ushort)sizeof(FspVolumeParams), // V1 (504 bytes)
            SectorSize = (ushort)sb.SectorSize,
            SectorsPerAllocationUnit = 1,
            MaxComponentLength = 255,
            VolumeCreationTime = WinFspAbi.DateTimeToFileTime(DateTime.UtcNow),
            VolumeSerialNumber = BinaryPrimitives.ReadUInt32LittleEndian(sb.Fsid.AsSpan(0, 4)),
            FileInfoTimeout = syncMode ? 1000u : WinFspAbi.FileInfoTimeoutInfinite,
            Flags = flags,
            FlagsV1 = WinFspAbi.VolFlagV1VolumeInfoTimeoutValid,
            VolumeInfoTimeout = 1000,
        };
        WinFspAbi.CopyUtf16Fixed(volParams.FileSystemName, 16, "Btrfs");

        FspFileSystemInterface* iface = GetOrCreateInterface();

        nint fsPtr = 0;
        uint status;
        fixed (char* pDevName = WinFspAbi.DiskDeviceName)
        {
            status = api.FsCreate(pDevName, &volParams, iface, &fsPtr);
        }
        if (status != WinFspAbi.StatusSuccess)
            throw new IOException($"winfsp: FspFileSystemCreate failed with NTSTATUS 0x{status:x8}");

        var effectiveOpts = new WinFspMountOptions
        {
            MountPoint = opts.MountPoint,
            VolumeName = volLabel,
            ReadOnly = readOnly,
            SyncMode = syncMode,
            DebugLog = opts.DebugLog,
        };
        var host = new WinFspHost(api, fs, effectiveOpts, sb.SectorSize, volLabel, sdBytes, fsPtr);
        ActiveHosts[fsPtr] = host;

        // Fine-grained guard strategy enables full multi-threaded concurrent I/O dispatch!
        if (api.FsSetGuardStrategyF != null)
            api.FsSetGuardStrategyF(fsPtr, WinFspAbi.OpGuardStrategyFine);
        if (opts.DebugLog && api.FsSetDebugLogF != null)
            api.FsSetDebugLogF(fsPtr, 0xFFFFFFFFu);

        string mp = opts.MountPoint;
        if (mp.Length == 3 && mp[1] == ':' && (mp[2] == '\\' || mp[2] == '/'))
            mp = mp[..2];

        if (string.IsNullOrEmpty(mp))
        {
            status = api.FsSetMountPoint(fsPtr, null);
        }
        else
        {
            fixed (char* pMp = mp)
            {
                status = api.FsSetMountPoint(fsPtr, pMp);
            }
        }
        if (status != WinFspAbi.StatusSuccess)
        {
            host.CleanupOnCreateFail();
            throw new IOException($"winfsp: FspFileSystemSetMountPoint({mp}) failed with NTSTATUS 0x{status:x8}");
        }

        status = api.FsStartDispatcher(fsPtr, 0);
        if (status != WinFspAbi.StatusSuccess)
        {
            api.FsRemoveMountPoint(fsPtr);
            host.CleanupOnCreateFail();
            throw new IOException($"winfsp: FspFileSystemStartDispatcher failed with NTSTATUS 0x{status:x8}");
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
            return _opts.MountPoint;
        }
    }

    public void Wait() => _stoppedEvent.Wait();

    public void Stop()
    {
        if (Interlocked.Exchange(ref _stopped, 1) != 0)
            return;

        if (_fsPtr != 0 && _api is not null)
        {
            // Flush Windows Cache Manager dirty pages through WinFsp FspFsvolFlushBuffers BEFORE stopping dispatcher!
            if (!_opts.ReadOnly && Volatile.Read(ref _dispatcherStoppedExternally) == 0)
                FlushVolumeCacheBeforeStop(MountPoint);

            nint ptr = _fsPtr;
            _fsPtr = 0;
            _api.FsStopDispatcher(ptr);

            // Commit any remaining writeback buffers once all callbacks have drained.
            if (!_opts.ReadOnly)
            {
                try { _fs.Flush(); }
                catch { }
            }

            _api.FsRemoveMountPoint(ptr);
            _api.FsDelete(ptr);
            ActiveHosts.TryRemove(ptr, out _);
        }
        else if (!_opts.ReadOnly)
        {
            try { _fs.Flush(); }
            catch { }
        }
        _stoppedEvent.Set();
    }

    private static void FlushVolumeCacheBeforeStop(string mountPoint)
    {
        if (string.IsNullOrWhiteSpace(mountPoint))
            return;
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
            if (handle != 0 && handle != invalidHandle)
            {
                try
                {
                    FlushFileBuffers(handle);
                }
                finally
                {
                    CloseHandle(handle);
                }
            }
        }
        catch
        {
            // Best-effort kernel cache flush; Stop proceeds cleanly regardless.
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
    internal nint AllocHandle(string path, BtrfsFileInfo fi)
    {
        bool isStub = fi.Ino == BtrfsConstants.EmptySubvolDirObjectId;
        var inoKey = (fi.SubvolId, fi.Ino);
        lock (_nodeLock)
        {
            if (!isStub && _nodesByIno.TryGetValue(inoKey, out var existing))
            {
                existing.RefCount++;
                existing.Path = path;
                existing.Name = fi.Name;
                return existing.Id;
            }

            nint id = (nint)Interlocked.Increment(ref _nextHandle);
            var node = new OpenHandle(id, path, fi.Name, fi.SubvolId, fi.Ino, fi.IsDir, isStub);
            _handles[id] = node;
            if (!isStub)
                _nodesByIno[inoKey] = node;
            return id;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal bool TryGetHandle(nint id, out OpenHandle handle) => _handles.TryGetValue(id, out handle!);

    internal void FreeHandle(nint id)
    {
        lock (_nodeLock)
        {
            if (!_handles.TryGetValue(id, out var node))
                return;
            if (--node.RefCount > 0)
                return;
            _handles.TryRemove(id, out _);
            if (!node.IsEmptySubvolStub &&
                _nodesByIno.TryGetValue((node.SubvolId, node.Ino), out var mapped) &&
                ReferenceEquals(mapped, node))
            {
                _nodesByIno.Remove((node.SubvolId, node.Ino));
            }
        }
    }

    internal void DetachDeletedNode(OpenHandle node)
    {
        if (node.IsEmptySubvolStub)
            return;
        lock (_nodeLock)
        {
            if (_nodesByIno.TryGetValue((node.SubvolId, node.Ino), out var mapped) &&
                ReferenceEquals(mapped, node))
            {
                _nodesByIno.Remove((node.SubvolId, node.Ino));
            }
        }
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
                    // Destination victim was unlinked by atomic overwrite rename; detach from inode map.
                    if (!oh.IsEmptySubvolStub &&
                        _nodesByIno.TryGetValue((oh.SubvolId, oh.Ino), out var mapped) &&
                        ReferenceEquals(mapped, oh))
                    {
                        _nodesByIno.Remove((oh.SubvolId, oh.Ino));
                    }
                }
            }
        }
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
        string p = WinFspAbi.WinPathToBtrfs(rawPath);
        try
        {
            var fi = _fs.Stat(p);
            return (p, fi, WinFspAbi.StatusSuccess);
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NotFound && p != "/")
        {
        }
        catch (Exception ex)
        {
            return (p, default, WinFspAbi.MapErrorToNtStatus(ex));
        }

        string[] parts = p.TrimStart('/').Split('/', StringSplitOptions.RemoveEmptyEntries);
        string cur = "/";
        for (int i = 0; i < parts.Length; i++)
        {
            string part = parts[i];
            string candidate = PosixJoin(cur, part);
            try
            {
                _ = _fs.Stat(candidate);
                cur = candidate;
                continue;
            }
            catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NotFound)
            {
            }
            catch (Exception ex)
            {
                return (p, default, WinFspAbi.MapErrorToNtStatus(ex));
            }

            List<BtrfsDirEntry> entries;
            try
            {
                entries = _fs.ReadDir(cur);
            }
            catch (Exception ex)
            {
                return (p, default, i < parts.Length - 1 ? WinFspAbi.StatusObjectPathNotFound : WinFspAbi.MapErrorToNtStatus(ex));
            }

            string? matched = null;
            foreach (var e in entries)
            {
                if (string.Equals(e.Name, part, StringComparison.OrdinalIgnoreCase))
                {
                    matched = e.Name;
                    break;
                }
            }
            if (matched is null)
            {
                return (p, default, i < parts.Length - 1 ? WinFspAbi.StatusObjectPathNotFound : WinFspAbi.StatusObjectNameNotFound);
            }
            cur = PosixJoin(cur, matched);
        }

        try
        {
            var fi = _fs.Stat(cur);
            return (cur, fi, WinFspAbi.StatusSuccess);
        }
        catch (Exception ex)
        {
            return (cur, default, WinFspAbi.MapErrorToNtStatus(ex));
        }
    }

    internal (string TargetPath, uint Status) ResolveParentCaseInsensitive(string rawPath)
    {
        string p = WinFspAbi.WinPathToBtrfs(rawPath);
        if (p == "/")
            return ("/", WinFspAbi.StatusSuccess);

        string dir = PosixDir(p);
        string baseName = PosixBase(p);
        var (resolvedDir, _, st) = ResolveCaseInsensitive(dir);
        if (st != WinFspAbi.StatusSuccess)
            return (string.Empty, st == WinFspAbi.StatusObjectNameNotFound ? WinFspAbi.StatusObjectPathNotFound : st);
        return (PosixJoin(resolvedDir, baseName), WinFspAbi.StatusSuccess);
    }

    private uint CopySd(void* sdBuf, nuint* pSdSize)
    {
        if (pSdSize == null)
            return WinFspAbi.StatusSuccess;
        nuint need = (nuint)_defaultSd.Length;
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
        _defaultSd.AsSpan().CopyTo(new Span<byte>(sdBuf, _defaultSd.Length));
        *pSdSize = need;
        return WinFspAbi.StatusSuccess;
    }

    private static void FillOpenFileInfo(FspOpenFileInfo* ofi, string resolvedBtrfsPath, BtrfsFileInfo fi, ulong sectorSize)
    {
        if (ofi == null) return;
        WinFspAbi.FillFileInfo(ref ofi->FileInfo, fi, sectorSize);
        if (ofi->NormalizedName != 0 && ofi->NormalizedNameSize > 0)
        {
            string winPath = WinFspAbi.BtrfsPathToWin(resolvedBtrfsPath);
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
        if (oh.Path == "/")
            return children;

        var rows = new List<(string Name, BtrfsFileInfo Fi)>(children.Count + 2);
        try { rows.Add((".", _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub))); } catch { }
        try { rows.Add(("..", _fs.Stat(PosixDir(oh.Path)))); } catch { }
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
        lock (oh.DirLock)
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
            var st = h._fs.StatFS();
            *volInfo = default;
            volInfo->TotalSize = st.TotalBytes;
            volInfo->FreeSize = st.FreeBytes;
            volInfo->VolumeLabelLength = WinFspAbi.CopyUtf16Fixed(volInfo->VolumeLabel, 32, h._volLabel);
            return WinFspAbi.StatusSuccess;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetSecurityByName(nint fsPtr, char* fileName, uint* pFileAttrs, void* secDesc, nuint* pSecDescSize)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            var (_, fi, status) = h.ResolveCaseInsensitive(ReadWideString(fileName));
            if (status != WinFspAbi.StatusSuccess) return status;
            if (pFileAttrs != null)
            {
                FspFileInfo fspFi = default;
                WinFspAbi.FillFileInfo(ref fspFi, fi, h._sectorSize);
                *pFileAttrs = fspFi.FileAttributes;
            }
            return h.CopySd(secDesc, pSecDescSize);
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
            var (resolved, fi, status) = h.ResolveCaseInsensitive(ReadWideString(fileName));
            if (status != WinFspAbi.StatusSuccess) return status;

            if ((createOptions & WinFspAbi.FileDirectoryFile) != 0 && !fi.IsDir)
                return WinFspAbi.StatusNotADirectory;
            if ((createOptions & WinFspAbi.FileNonDirectoryFile) != 0 && fi.IsDir)
                return WinFspAbi.StatusFileIsADirectory;

            *pFileContext = h.AllocHandle(resolved, fi);
            FillOpenFileInfo(fileInfo, resolved, fi, h._sectorSize);
            return WinFspAbi.StatusSuccess;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbCreate(nint fsPtr, char* fileName, uint createOptions, uint grantedAccess, uint fileAttrs, void* secDesc, ulong allocSize, nint* pFileContext, FspOpenFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;

            var (targetPath, status) = h.ResolveParentCaseInsensitive(ReadWideString(fileName));
            if (status != WinFspAbi.StatusSuccess) return status;

            bool isDir = (createOptions & WinFspAbi.FileDirectoryFile) != 0;
            BtrfsFileInfo fi;
            if (isDir)
            {
                fi = h._fs.MkdirAndStat(targetPath, 0x1ED); // 0755
            }
            else
            {
                uint mode = (fileAttrs & WinFspAbi.FileAttributeReadOnly) != 0 ? 0x124u : 0x1A4u;
                fi = h._fs.CreateFileAndStat(targetPath, mode);
            }

            *pFileContext = h.AllocHandle(targetPath, fi);
            FillOpenFileInfo(fileInfo, targetPath, fi, h._sectorSize);
            return WinFspAbi.StatusSuccess;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbOverwrite(nint fsPtr, nint fileCtx, uint fileAttrs, byte replaceAttrs, ulong allocSize, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
            if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
            if (oh.IsDir) return WinFspAbi.StatusFileIsADirectory;

            h._fs.TruncateByIno(oh.SubvolId, oh.Ino, 0);
            if (fileInfo != null)
            {
                var fi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
            }
            return WinFspAbi.StatusSuccess;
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
            if ((flags & WinFspAbi.FspCleanupDelete) != 0 && !h._opts.ReadOnly)
            {
                if (h.TryGetHandle(fileCtx, out var oh))
                {
                    h._fs.Remove(oh.Path);
                    h.DetachDeletedNode(oh);
                }
            }
        }
        catch
        {
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static void CbClose(nint fsPtr, nint fileCtx)
    {
        try
        {
            LookupHost(fsPtr)?.FreeHandle(fileCtx);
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
            if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
            if (oh.IsDir) return WinFspAbi.StatusFileIsADirectory;

            *pBytesTransferred = 0;
            if (length == 0) return WinFspAbi.StatusSuccess;

            // Zero-copy Span<byte> directly wrapping WinFsp's native buffer + direct inode lookup!
            int n = h._fs.ReadAtByIno(oh.SubvolId, oh.Ino, new Span<byte>(buf, checked((int)length)), checked((long)offset), out bool eof);
            if (n == 0 && eof)
                return WinFspAbi.StatusEndOfFile;
            *pBytesTransferred = (uint)n;
            return WinFspAbi.StatusSuccess;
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
            if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
            if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
            if (oh.IsDir) return WinFspAbi.StatusFileIsADirectory;

            *pBytesTransferred = 0;
            ulong writeOff = offset;
            ulong reqLen = length;

            if (writeToEof != 0 || constrainedIo != 0)
            {
                var curFi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                if (writeToEof != 0)
                    writeOff = curFi.Size;
                if (constrainedIo != 0)
                {
                    if (writeOff >= curFi.Size)
                    {
                        if (fileInfo != null) WinFspAbi.FillFileInfo(ref *fileInfo, curFi, h._sectorSize);
                        return WinFspAbi.StatusSuccess;
                    }
                    if (writeOff + reqLen > curFi.Size)
                        reqLen = curFi.Size - writeOff;
                }
                if (reqLen == 0)
                {
                    if (fileInfo != null) WinFspAbi.FillFileInfo(ref *fileInfo, curFi, h._sectorSize);
                    return WinFspAbi.StatusSuccess;
                }
            }
            else if (reqLen == 0)
            {
                if (fileInfo != null)
                {
                    var curFi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                    WinFspAbi.FillFileInfo(ref *fileInfo, curFi, h._sectorSize);
                }
                return WinFspAbi.StatusSuccess;
            }

            // Zero-copy ReadOnlySpan<byte> straight from WinFsp native buffer into writeback/COW engine!
            int n = h._fs.WriteAtByIno(oh.SubvolId, oh.Ino, new ReadOnlySpan<byte>(buf, checked((int)reqLen)), checked((long)writeOff));
            *pBytesTransferred = (uint)n;

            if (fileInfo != null)
            {
                var fi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
            }
            return WinFspAbi.StatusSuccess;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbFlush(nint fsPtr, nint fileCtx, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            if (!h._opts.ReadOnly)
                h._fs.Flush();
            if (fileCtx != 0 && fileInfo != null && h.TryGetHandle(fileCtx, out var oh))
            {
                var fi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
            }
            return WinFspAbi.StatusSuccess;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetFileInfo(nint fsPtr, nint fileCtx, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || fileInfo == null) return WinFspAbi.StatusInvalidParameter;
            if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
            var fi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
            WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
            return WinFspAbi.StatusSuccess;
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
            if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
            if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;

            DateTime? atime = WinFspAbi.FileTimeToDateTime(lastAccessTime);
            DateTime? mtime = WinFspAbi.FileTimeToDateTime(lastWriteTime);
            DateTime? ctime = WinFspAbi.FileTimeToDateTime(changeTime);
            if (atime.HasValue || mtime.HasValue || ctime.HasValue)
                h._fs.SetTimesByIno(oh.SubvolId, oh.Ino, atime, mtime, ctime);

            if (fileAttrs != WinFspAbi.InvalidFileAttributes && fileAttrs != 0 && !oh.IsDir)
            {
                var curFi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                uint perm = curFi.Mode & 0x0FFFu;
                if ((fileAttrs & WinFspAbi.FileAttributeReadOnly) != 0)
                    perm &= ~0x92u; // clear 0222
                else
                    perm |= 0x80u;  // set 0200
                if (perm != (curFi.Mode & 0x0FFFu))
                    h._fs.ChmodByIno(oh.SubvolId, oh.Ino, perm);
            }

            if (fileInfo != null)
            {
                var fi = h._fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
            }
            return WinFspAbi.StatusSuccess;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbSetFileSize(nint fsPtr, nint fileCtx, ulong newSize, byte setAllocSize, FspFileInfo* fileInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
            if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
            if (oh.IsDir) return WinFspAbi.StatusFileIsADirectory;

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
                WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
            }
            return WinFspAbi.StatusSuccess;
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
            if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
            if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
            if (oh.Path == "/") return WinFspAbi.StatusAccessDenied;

            if (oh.IsDir)
            {
                var entries = h._fs.ReadDirByIno(oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
                if (entries.Count > 0)
                    return WinFspAbi.StatusDirectoryNotEmpty;
            }
            return WinFspAbi.StatusSuccess;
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
            if (h._opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
            if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;

            string oldPath = oh.Path;
            string newRaw = ReadWideString(newFileName);
            var (newPath, status) = h.ResolveParentCaseInsensitive(newRaw);
            if (status != WinFspAbi.StatusSuccess) return status;

            var (existingPath, _, existStatus) = h.ResolveCaseInsensitive(newRaw);
            if (existStatus == WinFspAbi.StatusSuccess && existingPath != oldPath)
            {
                if (replaceIfExists == 0)
                    return WinFspAbi.StatusObjectNameCollision;
                newPath = existingPath;
            }

            h._fs.Rename(oldPath, newPath);
            h.UpdateHandlesOnRename(oldPath, newPath, oh);
            return WinFspAbi.StatusSuccess;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetSecurity(nint fsPtr, nint fileCtx, void* secDesc, nuint* pSecDescSize)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            return h.CopySd(secDesc, pSecDescSize);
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
            return h._opts.ReadOnly ? WinFspAbi.StatusMediaWriteProtected : WinFspAbi.StatusSuccess;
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
            if (!h.TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
            if (!oh.IsDir) return WinFspAbi.StatusNotADirectory;

            string markerStr = ReadWideString(marker);

            lock (oh.DirLock)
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
                        WinFspAbi.FillFileInfo(ref hdr->FileInfo, fi, h._sectorSize);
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
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    /// <summary>
    /// Handles WinFsp DeviceControl / FSCTL requests:
    /// - IOCTL_BTRFS_CLONE_RANGE (0x80422004): [u64 srcOff][u64 dstOff][u64 byteCount][u32 srcPathByteLen][UTF-16LE srcRelWinPath]
    /// - IOCTL_BTRFS_DUPLICATE_EXTENTS (0x80098344) / FSCTL_DUPLICATE_EXTENTS_TO_FILE (0x00098344):
    ///   32-byte DUPLICATE_EXTENTS_DATA + optional 4-byte CallerPid (u32 LE).
    /// Also directly testable offline without winfsp-x64.dll.
    /// </summary>
    internal uint HandleControl(nint fileCtx, uint controlCode, ReadOnlySpan<byte> inputBuf, out uint bytesTransferred)
    {
        bytesTransferred = 0;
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
            uint status = h.HandleControl(fileCtx, controlCode, inputSpan, out uint transferred);
            *pBytesTransferred = transferred;
            return status;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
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
