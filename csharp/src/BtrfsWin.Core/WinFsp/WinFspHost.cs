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
    public bool DebugLog { get; init; }
}

public sealed unsafe class WinFspHost : IDisposable
{
    private sealed class OpenHandle
    {
        public string Path { get; set; }
        public bool IsDir { get; }

        public OpenHandle(string path, bool isDir)
        {
            Path = path;
            IsDir = isDir;
        }
    }

    private static readonly ConcurrentDictionary<nint, WinFspHost> ActiveHosts = new();
    private static readonly Lock InterfaceInitLock = new();
    private static FspFileSystemInterface* _sharedInterface;

    private readonly WinFspApi? _api;
    private readonly BtrfsFileSystem _fs;
    private readonly IBlockDevice _dev;
    private readonly WinFspMountOptions _opts;
    private readonly ulong _sectorSize;
    private readonly string _volLabel;
    private readonly byte[] _defaultSd;

    private nint _fsPtr;
    private readonly ReaderWriterLockSlim _handleLock = new();
    private long _nextHandle;
    private readonly Dictionary<nint, OpenHandle> _handles = [];
    private int _stopped;
    private readonly ManualResetEventSlim _stoppedEvent = new(false);

    // Internal constructor used for offline unit testing of path resolution without winfsp-x64.dll.
    internal WinFspHost(BtrfsFileSystem fs, IBlockDevice dev, ulong sectorSize)
    {
        _fs = fs;
        _dev = dev;
        _opts = new WinFspMountOptions { ReadOnly = dev.ReadOnly };
        _sectorSize = sectorSize;
        _volLabel = "Btrfs";
        _defaultSd = [];
    }

    private WinFspHost(WinFspApi api, BtrfsFileSystem fs, IBlockDevice dev, WinFspMountOptions opts, ulong sectorSize, string volLabel, byte[] defaultSd, nint fsPtr)
    {
        _api = api;
        _fs = fs;
        _dev = dev;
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
            tbl->DispatcherStopped = (nint)(delegate* unmanaged[Stdcall]<nint, byte, void>)&CbDispatcherStopped;
            _sharedInterface = tbl;
            return _sharedInterface;
        }
    }

    public static WinFspHost Mount(BtrfsFileSystem fs, IBlockDevice dev, WinFspMountOptions opts)
    {
        var api = WinFspApi.Load();
        byte[] sdBytes = WinFspApi.BuildDefaultSecurityDescriptor();

        var sb = fs.Superblock;
        bool readOnly = opts.ReadOnly || dev.ReadOnly;
        string volLabel = !string.IsNullOrEmpty(opts.VolumeName)
            ? opts.VolumeName
            : (!string.IsNullOrEmpty(sb.LabelString) ? sb.LabelString : "Btrfs");

        uint flags = WinFspAbi.VolFlagCasePreservedNames |
                     WinFspAbi.VolFlagUnicodeOnDisk |
                     WinFspAbi.VolFlagPostCleanupWhenModifiedOnly |
                     WinFspAbi.VolFlagFlushAndPurgeOnCleanup |
                     WinFspAbi.VolFlagUmFileContextIsUserContext2;
        if (readOnly)
            flags |= WinFspAbi.VolFlagReadOnlyVolume;

        var volParams = new FspVolumeParams
        {
            Version = 0,
            SectorSize = (ushort)sb.SectorSize,
            SectorsPerAllocationUnit = 1,
            MaxComponentLength = 255,
            VolumeCreationTime = WinFspAbi.DateTimeToFileTime(DateTime.UtcNow),
            VolumeSerialNumber = BinaryPrimitives.ReadUInt32LittleEndian(sb.Fsid.AsSpan(0, 4)),
            FileInfoTimeout = 1000,
            Flags = flags,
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
            DebugLog = opts.DebugLog,
        };
        var host = new WinFspHost(api, fs, dev, effectiveOpts, sb.SectorSize, volLabel, sdBytes, fsPtr);
        ActiveHosts[fsPtr] = host;

        if (api.FsSetGuardStrategyF != null)
            api.FsSetGuardStrategyF(fsPtr, WinFspAbi.OpGuardStrategyCoarse);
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
            nint ptr = _fsPtr;
            _fsPtr = 0;
            _api.FsStopDispatcher(ptr);
            _api.FsRemoveMountPoint(ptr);
            _api.FsDelete(ptr);
            ActiveHosts.TryRemove(ptr, out _);
        }
        _stoppedEvent.Set();
    }

    public void Dispose()
    {
        Stop();
        _handleLock.Dispose();
        _stoppedEvent.Dispose();
    }

    private nint AllocHandle(string path, bool isDir)
    {
        nint id = (nint)Interlocked.Increment(ref _nextHandle);
        _handleLock.EnterWriteLock();
        try { _handles[id] = new OpenHandle(path, isDir); }
        finally { _handleLock.ExitWriteLock(); }
        return id;
    }

    private bool TryGetHandle(nint id, out OpenHandle handle)
    {
        _handleLock.EnterReadLock();
        try { return _handles.TryGetValue(id, out handle!); }
        finally { _handleLock.ExitReadLock(); }
    }

    private void FreeHandle(nint id)
    {
        _handleLock.EnterWriteLock();
        try { _handles.Remove(id); }
        finally { _handleLock.ExitWriteLock(); }
    }

    private void UpdateHandlesOnRename(string oldPath, string newPath)
    {
        string prefix = oldPath + "/";
        _handleLock.EnterWriteLock();
        try
        {
            foreach (var oh in _handles.Values)
            {
                if (oh.Path == oldPath)
                    oh.Path = newPath;
                else if (oh.Path.StartsWith(prefix, StringComparison.Ordinal))
                    oh.Path = newPath + oh.Path[oldPath.Length..];
            }
        }
        finally
        {
            _handleLock.ExitWriteLock();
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
            // Fall through to case-insensitive segment resolution.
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
                // Try case-insensitive scan of cur.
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
        {
            return (string.Empty, st == WinFspAbi.StatusObjectNameNotFound ? WinFspAbi.StatusObjectPathNotFound : st);
        }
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

    private static WinFspHost? LookupHost(nint fsPtr) =>
        ActiveHosts.TryGetValue(fsPtr, out var host) ? host : null;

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

            *pFileContext = h.AllocHandle(resolved, fi.IsDir);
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
            if (isDir)
            {
                h._fs.Mkdir(targetPath, 0x1ED); // 0755
            }
            else
            {
                uint mode = (fileAttrs & WinFspAbi.FileAttributeReadOnly) != 0 ? 0x124u : 0x1A4u; // 0444 or 0644
                h._fs.CreateFile(targetPath, mode);
            }

            var fi = h._fs.Stat(targetPath);
            *pFileContext = h.AllocHandle(targetPath, fi.IsDir);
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

            h._fs.Truncate(oh.Path, 0);
            var fi = h._fs.Stat(oh.Path);
            if (fileInfo != null)
                WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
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
                    h._fs.Remove(oh.Path);
            }
        }
        catch
        {
            // Cleanup has void return in WinFsp.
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

            int n = h._fs.ReadAt(oh.Path, new Span<byte>(buf, checked((int)length)), checked((long)offset), out bool eof);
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
            var fi = h._fs.Stat(oh.Path);

            ulong writeOff = writeToEof != 0 ? fi.Size : offset;
            ulong reqLen = length;
            if (constrainedIo != 0)
            {
                if (writeOff >= fi.Size)
                {
                    if (fileInfo != null) WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
                    return WinFspAbi.StatusSuccess;
                }
                if (writeOff + reqLen > fi.Size)
                    reqLen = fi.Size - writeOff;
            }
            if (reqLen == 0)
            {
                if (fileInfo != null) WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
                return WinFspAbi.StatusSuccess;
            }

            int n = h._fs.WriteAt(oh.Path, new ReadOnlySpan<byte>(buf, checked((int)reqLen)), checked((long)writeOff));
            *pBytesTransferred = (uint)n;

            fi = h._fs.Stat(oh.Path);
            if (fileInfo != null)
                WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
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
                h._dev.Sync();
            if (fileCtx != 0 && fileInfo != null && h.TryGetHandle(fileCtx, out var oh))
            {
                var fi = h._fs.Stat(oh.Path);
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
            var fi = h._fs.Stat(oh.Path);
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
                h._fs.SetTimes(oh.Path, atime, mtime, ctime);

            if (fileAttrs != WinFspAbi.InvalidFileAttributes && fileAttrs != 0 && !oh.IsDir)
            {
                var curFi = h._fs.Stat(oh.Path);
                uint perm = curFi.Mode & 0x0FFFu;
                if ((fileAttrs & WinFspAbi.FileAttributeReadOnly) != 0)
                    perm &= ~0x92u; // clear 0222
                else
                    perm |= 0x80u;  // set 0200
                if (perm != (curFi.Mode & 0x0FFFu))
                    h._fs.Chmod(oh.Path, perm);
            }

            var fi = h._fs.Stat(oh.Path);
            if (fileInfo != null)
                WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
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

            var fi = h._fs.Stat(oh.Path);
            if (setAllocSize != 0)
            {
                if (newSize < fi.Size)
                    h._fs.Truncate(oh.Path, newSize);
            }
            else
            {
                h._fs.Truncate(oh.Path, newSize);
            }

            fi = h._fs.Stat(oh.Path);
            if (fileInfo != null)
                WinFspAbi.FillFileInfo(ref *fileInfo, fi, h._sectorSize);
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

            var fi = h._fs.Stat(oh.Path);
            if (fi.IsDir)
            {
                var entries = h._fs.ReadDir(oh.Path);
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
            h.UpdateHandlesOnRename(oldPath, newPath);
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
            var entries = h._fs.ReadDir(oh.Path);
            entries.Sort((a, b) => string.CompareOrdinal(a.Name, b.Name));

            var rows = new List<(string Name, BtrfsFileInfo Fi)>(entries.Count + 2);
            if (oh.Path != "/")
            {
                try { rows.Add((".", h._fs.Stat(oh.Path))); } catch { }
                try { rows.Add(("..", h._fs.Stat(PosixDir(oh.Path)))); } catch { }
            }
            foreach (var e in entries)
            {
                try { rows.Add((e.Name, h._fs.Stat(PosixJoin(oh.Path, e.Name)))); } catch { }
            }

            static (int Rank, string Name) DirOrder(string name) => name switch
            {
                "." => (0, string.Empty),
                ".." => (1, string.Empty),
                _ => (2, name),
            };

            int startIdx = 0;
            if (!string.IsNullOrEmpty(markerStr))
            {
                var (mRank, mName) = DirOrder(markerStr);
                startIdx = rows.Count;
                for (int i = 0; i < rows.Count; i++)
                {
                    var (rRank, rName) = DirOrder(rows[i].Name);
                    if (rRank > mRank || (rRank == mRank && string.CompareOrdinal(rName, mName) > 0))
                    {
                        startIdx = i;
                        break;
                    }
                }
            }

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
                        return WinFspAbi.StatusSuccess;
                }
            }

            h._api.FsAddDirInfo(null, buf, length, pBytesTransferred);
            return WinFspAbi.StatusSuccess;
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static void CbDispatcherStopped(nint fsPtr, byte normally)
    {
        try
        {
            LookupHost(fsPtr)?._stoppedEvent.Set();
        }
        catch { }
    }
}
