using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.WinFsp;

public sealed unsafe partial class WinFspHost
{
    // --- Slot 1: SetVolumeLabel ---

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbSetVolumeLabel(nint fsPtr, char* volumeLabel, FspVolumeInfo* volInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || volInfo == null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleSetVolumeLabel(ReadWideString(volumeLabel), volInfo);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleSetVolumeLabel(string newLabel, FspVolumeInfo* volInfo)
    {
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
        string trimmed = newLabel ?? string.Empty;
        if (trimmed.Length > 32)
            trimmed = trimmed[..32];
        _fs.SetVolumeLabel(trimmed);
        Volatile.Write(ref _volLabel, trimmed);
        if (volInfo != null)
            FillVolumeInfo(volInfo);
        return WinFspAbi.StatusSuccess;
    }

    // --- GetSecurityByName & Open (with Reparse Points, Named Streams, Persistent ACL) ---

    internal uint HandleGetSecurityByName(
        nint fsPtr,
        char* rawFileNamePtr,
        string rawWinPath,
        uint* pFileAttrs,
        void* secDesc,
        nuint* pSecDescSize)
    {
        if (!WinFspAbi.TrySplitStreamPath(rawWinPath, out string baseWinPath, out string? streamName))
            return WinFspAbi.StatusObjectNameInvalid;
        if (streamName is not null && (!_opts.EnableStreams || !AdsLayoutHelpers.IsValidStreamName(streamName, _opts.AdsLayout)))
            return WinFspAbi.StatusObjectNameInvalid;

        var (_, fi, status) = ResolveCaseInsensitive(baseWinPath);
        if (status != WinFspAbi.StatusSuccess)
        {
            // Check whether any prefix component along baseWinPath is a symlink reparse point.
            if (streamName is null)
            {
                uint rpIndex = 0;
                bool foundRp = false;
                if (fsPtr != 0 && _api is not null && _api.FsFindReparsePoint != null && rawFileNamePtr != null)
                {
                    foundRp = _api.FsFindReparsePoint(
                        fsPtr,
                        (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, byte, void*, nuint*, uint>)&CbGetReparsePointByName,
                        0,
                        rawFileNamePtr,
                        &rpIndex) != 0;
                }
                else
                {
                    foundRp = TryFindReparsePointOffline(baseWinPath, out rpIndex);
                }

                if (foundRp)
                {
                    if (pFileAttrs != null) *pFileAttrs = rpIndex;
                    return WinFspAbi.StatusReparse;
                }
            }
            return status;
        }

        if (streamName is not null)
        {
            if (!TryResolveStreamXattrKey(fi.SubvolId, fi.Ino, fi.Ino == BtrfsConstants.EmptySubvolDirObjectId, streamName, out _, out _))
                return WinFspAbi.StatusObjectNameNotFound;
        }

        if (pFileAttrs != null)
        {
            FspFileInfo fspFi = default;
            FillFileInfoDirect(fi, ref fspFi);
            uint attrs = fspFi.FileAttributes;
            if (streamName is not null)
            {
                attrs &= ~WinFspAbi.FileAttributeDirectory;
                if (attrs == 0) attrs = WinFspAbi.FileAttributeArchive;
            }
            *pFileAttrs = attrs;
        }

        return CopySdForInode(null, fi.SubvolId, fi.Ino, fi.Ino == BtrfsConstants.EmptySubvolDirObjectId, secDesc, pSecDescSize, fi);
    }

    internal uint HandleOpen(string rawWinPath, uint createOptions, out nint fileCtx, FspOpenFileInfo* openFileInfo = null, uint grantedAccess = WinFspAbi.GenericAll)
    {
        fileCtx = 0;
        if (!WinFspAbi.TrySplitStreamPath(rawWinPath, out string baseWinPath, out string? streamName))
            return WinFspAbi.StatusObjectNameInvalid;
        if (streamName is not null && (!_opts.EnableStreams || !AdsLayoutHelpers.IsValidStreamName(streamName, _opts.AdsLayout)))
            return WinFspAbi.StatusObjectNameInvalid;

        var (resolved, fi, status) = ResolveCaseInsensitive(baseWinPath);
        if (status != WinFspAbi.StatusSuccess)
            return status;

        if (streamName is not null)
        {
            if ((createOptions & WinFspAbi.FileDirectoryFile) != 0)
                return WinFspAbi.StatusNotADirectory;
            if (!TryResolveStreamXattrKey(fi.SubvolId, fi.Ino, fi.Ino == BtrfsConstants.EmptySubvolDirObjectId, streamName, out string actualStreamName, out string xattrKey))
                return WinFspAbi.StatusObjectNameNotFound;

            fileCtx = AllocHandle(resolved, fi, actualStreamName, xattrKey, grantedAccess);
            if (TryGetHandle(fileCtx, out var streamOh))
                FillOpenFileInfo(openFileInfo, streamOh, resolved, fi);
            return WinFspAbi.StatusSuccess;
        }

        if (!fi.IsSymlink)
        {
            if ((createOptions & WinFspAbi.FileDirectoryFile) != 0 && !fi.IsDir)
                return WinFspAbi.StatusNotADirectory;
            if ((createOptions & WinFspAbi.FileNonDirectoryFile) != 0 && fi.IsDir)
                return WinFspAbi.StatusFileIsADirectory;
        }

        if (SyncKernelAliasOnOpen(fi.SubvolId, fi.Ino, baseWinPath, fi.IsDir))
            fi = _fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name, fi.Ino == BtrfsConstants.EmptySubvolDirObjectId);

        fileCtx = AllocHandle(resolved, fi, grantedAccess: grantedAccess, winPath: baseWinPath);
        if (TryGetHandle(fileCtx, out var oh))
            FillOpenFileInfo(openFileInfo, oh, resolved, fi);
        return WinFspAbi.StatusSuccess;
    }

    // --- Slot 28: OverwriteEx ---

    internal uint HandleOverwriteEx(
        nint fileCtx,
        uint fileAttrs,
        bool replaceAttrs,
        ulong allocSize,
        ReadOnlySpan<byte> eaBuf,
        FspFileInfo* fileInfo = null)
    {
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        if (oh.IsDir) return WinFspAbi.StatusFileIsADirectory;

        if (oh.IsStream && oh.StreamXattrKey is not null)
        {
            _fs.ApplyXattrChangesByIno(oh.SubvolId, oh.Ino, [(oh.StreamXattrKey, [])]);
            if (fileInfo != null)
            {
                var sfi = _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
                FillFileInfoForHandle(oh, sfi, ref *fileInfo);
            }
            return WinFspAbi.StatusSuccess;
        }

        // winfsp-compound-mutations: validate EA & compute DOSATTRIB/permission updates BEFORE touching disk,
        // then execute EA + DOSATTRIB + perm + truncate(0) in ONE atomic transaction!
        List<(string Name, byte[]? Value)>? combinedChanges = null;
        if (!eaBuf.IsEmpty)
        {
            var existing = _fs.ListXattrsWithValuesByIno(oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
            if (_opts.AdsLayout == AdsLayout.WinBtrfs)
            {
                uint eaSt = ParseEaBufferToXattrChanges(existing, eaBuf, _opts.AdsLayout, replaceExisting: true, out var newEas);
                if (eaSt != WinFspAbi.StatusSuccess)
                    return eaSt;
                combinedChanges = newEas;
            }
            else
            {
                uint eaSt = ParseEaBufferToXattrChanges([], eaBuf, _opts.AdsLayout, replaceExisting: true, out var newEas);
                if (eaSt != WinFspAbi.StatusSuccess)
                    return eaSt;

                // NTFS FILE_OVERWRITE / FILE_SUPERSEDE with EA replaces existing user EAs while preserving
                // user.DOSATTRIB, user.ads.*, and security.NTACL.
                combinedChanges = [];
                foreach (var (name, _) in existing)
                {
                    if (!name.StartsWith("user.", StringComparison.Ordinal) || name.Length <= 5)
                        continue;
                    string suffix = name[5..];
                    if (suffix.Equals("DOSATTRIB", StringComparison.OrdinalIgnoreCase) ||
                        suffix.Equals("casesensitive", StringComparison.OrdinalIgnoreCase) ||
                        suffix.StartsWith("ads.", StringComparison.OrdinalIgnoreCase))
                        continue;
                    combinedChanges.Add((name, null));
                }
                combinedChanges.AddRange(newEas);
            }
        }

        uint? newPerm = null;
        if (fileAttrs != 0 && fileAttrs != WinFspAbi.InvalidFileAttributes)
        {
            GetOrLoadXattrSummary(oh, out uint? existingDos, out _);
            uint targetDos = replaceAttrs
                ? (fileAttrs & WinFspAbi.DosAttribPersistMask)
                : (((existingDos ?? WinFspAbi.FileAttributeArchive) | fileAttrs) & WinFspAbi.DosAttribPersistMask);

            var curFi = _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
            uint curPerm = curFi.Mode & 0x0FFFu;
            uint desiredPerm = (targetDos & WinFspAbi.FileAttributeReadOnly) != 0
                ? (curPerm & ~0x92u)
                : (curPerm | 0x80u);
            if (desiredPerm != curPerm)
                newPerm = desiredPerm;

            if (existingDos.HasValue)
            {
                if ((existingDos.Value & WinFspAbi.DosAttribPersistMask) != targetDos)
                {
                    combinedChanges ??= [];
                    combinedChanges.Add((WinFspAbi.DosAttribXattrName, WinFspAbi.FormatDosAttrib(targetDos)));
                }
            }
            else if (targetDos != WinFspAbi.FileAttributeArchive)
            {
                combinedChanges ??= [];
                combinedChanges.Add((WinFspAbi.DosAttribXattrName, WinFspAbi.FormatDosAttrib(targetDos)));
            }
        }

        if (combinedChanges is { Count: > 0 } && !_fs.ValidateXattrChangesCapacity(combinedChanges))
            return WinFspAbi.StatusEaTooLarge;

        var fi = _fs.OverwriteFileWithXattrsAtomicByIno(oh.SubvolId, oh.Ino, oh.Name, newPerm, combinedChanges);
        if (combinedChanges is { Count: > 0 })
            InvalidateXattrSummary(oh);

        if (fileInfo != null)
            FillFileInfoForHandle(oh, fi, ref *fileInfo);
        return WinFspAbi.StatusSuccess;
    }

    // --- Slot 24: GetDirInfoByName ---

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetDirInfoByName(nint fsPtr, nint fileCtx, char* fileName, FspDirInfoHeader* dirInfo)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || dirInfo == null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleGetDirInfoByName(fileCtx, ReadWideString(fileName), dirInfo);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleGetDirInfoByName(nint parentFileCtx, string childName, FspDirInfoHeader* dirInfo)
    {
        if (!TryGetHandle(parentFileCtx, out var oh))
            return WinFspAbi.StatusInvalidParameter;
        if (!oh.IsDir)
            return WinFspAbi.StatusNotADirectory;
        if (string.IsNullOrEmpty(childName))
            return WinFspAbi.StatusObjectNameNotFound;

        if (!_fs.LookupChildByInoWithCaseCache(
                oh.SubvolId,
                oh.Ino,
                childName,
                _opts.CaseSensitive,
                _opts.CaseSensitive ? null : _caseLookupDelegate,
                out string matchedName,
                out var childFi,
                oh.IsEmptySubvolStub))
            return WinFspAbi.StatusObjectNameNotFound;

        int hdrSize = sizeof(FspDirInfoHeader);
        int nameBytes = matchedName.Length * 2;
        new Span<byte>(dirInfo, hdrSize).Clear();
        dirInfo->Size = checked((ushort)(hdrSize + nameBytes));
        FillFileInfoDirect(childFi, ref dirInfo->FileInfo);
        matchedName.AsSpan().CopyTo(new Span<char>((byte*)dirInfo + hdrSize, matchedName.Length));
        return WinFspAbi.StatusSuccess;
    }

    // --- Slot 26: SetDelete ---

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbSetDelete(nint fsPtr, nint fileCtx, char* fileName, byte deleteFile)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            long t0 = Stopwatch.GetTimestamp();
            try
            {
                return h.HandleSetDelete(fileCtx, deleteFile != 0);
            }
            finally
            {
                Interlocked.Increment(ref h.Metrics.CanDeleteOrSetDeleteCalls);
                Interlocked.Add(ref h.Metrics.CanDeleteOrSetDeleteTicks, Stopwatch.GetTimestamp() - t0);
            }
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleSetDelete(nint fileCtx, bool deleteFile)
    {
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        if (!deleteFile)
            return WinFspAbi.StatusSuccess;
        if (oh.IsStream)
            return WinFspAbi.StatusSuccess;
        if (IsMountRoot(oh.Path))
            return WinFspAbi.StatusAccessDenied;

        if (oh.IsDir && !oh.IsSymlink)
        {
            var entries = _fs.ReadDirByIno(oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
            if (entries.Count > 0)
                return WinFspAbi.StatusDirectoryNotEmpty;
        }
        return WinFspAbi.StatusSuccess;
    }

    // --- Slots 19..22: Native Symlink Reparse Points (IO_REPARSE_TAG_SYMLINK) ---

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetReparsePointByName(
        nint fsPtr,
        nint context,
        char* fileName,
        byte isDirectory,
        void* buffer,
        nuint* pSize)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null) return WinFspAbi.StatusInvalidParameter;
            return h.TryGetReparsePointByName(ReadWideString(fileName), buffer, pSize);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint TryGetReparsePointByName(string rawWinPath, void* buffer, nuint* pSize)
    {
        var (_, fi, st) = ResolveCaseInsensitive(rawWinPath);
        if (st != WinFspAbi.StatusSuccess)
            return st;
        if (!fi.IsSymlink)
            return WinFspAbi.StatusNotAReparsePoint;

        if (buffer != null && pSize != null)
        {
            string target = _fs.ReadLinkByIno(fi.SubvolId, fi.Ino);
            byte[] rpBuf = WinFspAbi.BuildSymlinkReparseData(target);
            if ((nuint)rpBuf.Length > *pSize)
                return WinFspAbi.StatusBufferTooSmall;
            rpBuf.AsSpan().CopyTo(new Span<byte>(buffer, rpBuf.Length));
            *pSize = (nuint)rpBuf.Length;
        }
        return WinFspAbi.StatusSuccess;
    }

    private bool TryFindReparsePointOffline(string rawWinPath, out uint reparsePointIndex)
    {
        reparsePointIndex = 0;
        if (string.IsNullOrEmpty(rawWinPath) || rawWinPath == @"\")
            return false;

        string win = rawWinPath.Replace('/', '\\');
        if (!win.StartsWith('\\'))
            win = @"\" + win;

        int pos = 1;
        while (pos < win.Length)
        {
            int nextSlash = win.IndexOf('\\', pos);
            int compEnd = nextSlash < 0 ? win.Length : nextSlash;
            string prefix = win[..compEnd];
            var (_, fi, st) = ResolveCaseInsensitive(prefix);
            if (st == WinFspAbi.StatusSuccess && fi.IsSymlink)
            {
                reparsePointIndex = (uint)(pos - 1);
                return true;
            }
            if (st != WinFspAbi.StatusSuccess)
                return false;
            if (nextSlash < 0)
                break;
            pos = nextSlash + 1;
        }
        return false;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbResolveReparsePoints(
        nint fsPtr,
        char* fileName,
        uint reparsePointIndex,
        byte resolveLastPathComponent,
        IoStatusBlock* pIoStatus,
        void* buffer,
        nuint* pSize)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || pIoStatus == null || pSize == null) return WinFspAbi.StatusInvalidParameter;

            if (h._api is not null && h._api.FsResolveReparsePoints != null)
            {
                return h._api.FsResolveReparsePoints(
                    fsPtr,
                    (nint)(delegate* unmanaged[Stdcall]<nint, nint, char*, byte, void*, nuint*, uint>)&CbGetReparsePointByName,
                    0,
                    fileName,
                    reparsePointIndex,
                    resolveLastPathComponent,
                    pIoStatus,
                    buffer,
                    pSize);
            }

            return h.HandleResolveReparsePointsOffline(
                ReadWideString(fileName),
                reparsePointIndex,
                resolveLastPathComponent != 0,
                pIoStatus,
                buffer,
                pSize);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    /// <summary>
    /// Pure-managed mirror of WinFsp's <c>FspFileSystemResolveReparsePoints</c> for symlink resolution
    /// (used in offline tests and fallback when WinFsp DLL export is absent).
    /// </summary>
    internal uint HandleResolveReparsePointsOffline(
        string rawWinPath,
        uint reparsePointIndex,
        bool resolveLastPathComponent,
        IoStatusBlock* pIoStatus,
        void* buffer,
        nuint* pSize)
    {
        string cur = rawWinPath.Replace('/', '\\');
        if (!cur.StartsWith('\\'))
            cur = @"\" + cur;

        bool resolvedAny = false;
        for (int hops = 0; hops < 32; hops++)
        {
            string[] parts = cur.Split('\\', StringSplitOptions.RemoveEmptyEntries);
            int limit = resolveLastPathComponent ? parts.Length : Math.Max(0, parts.Length - 1);
            bool hitLink = false;

            for (int i = 0; i < limit; i++)
            {
                string prefix = @"\" + string.Join('\\', parts[..(i + 1)]);
                var (_, fi, st) = ResolveCaseInsensitive(prefix);
                if (st != WinFspAbi.StatusSuccess)
                    break;
                if (!fi.IsSymlink)
                    continue;

                string posixTarget = _fs.ReadLinkByIno(fi.SubvolId, fi.Ino);
                string remaining = i + 1 < parts.Length ? string.Join('\\', parts[(i + 1)..]) : string.Empty;

                // Cross-drive / external target: return reparse data directly with tag.
                if (posixTarget.Length >= 2 && char.IsAsciiLetter(posixTarget[0]) && posixTarget[1] == ':')
                {
                    byte[] rp = WinFspAbi.BuildSymlinkReparseData(posixTarget);
                    if ((nuint)rp.Length > *pSize)
                        return WinFspAbi.StatusBufferTooSmall;
                    if (buffer != null)
                        rp.AsSpan().CopyTo(new Span<byte>(buffer, rp.Length));
                    *pSize = (nuint)rp.Length;
                    pIoStatus->Status = WinFspAbi.StatusReparse;
                    pIoStatus->Information = WinFspAbi.IoReparseTagSymlink;
                    return WinFspAbi.StatusReparse;
                }

                // Resolve relative or intra-volume absolute POSIX symlink target cleanly.
                var segs = new List<string>();
                if (!posixTarget.StartsWith('/'))
                {
                    for (int p = 0; p < i; p++)
                        segs.Add(parts[p]);
                }
                foreach (string seg in posixTarget.Replace('\\', '/').Split('/', StringSplitOptions.RemoveEmptyEntries))
                {
                    if (seg == ".") continue;
                    if (seg == "..")
                    {
                        if (segs.Count > 0) segs.RemoveAt(segs.Count - 1);
                        continue;
                    }
                    segs.Add(seg);
                }
                if (!string.IsNullOrEmpty(remaining))
                    segs.AddRange(remaining.Split('\\', StringSplitOptions.RemoveEmptyEntries));

                cur = segs.Count == 0 ? @"\" : @"\" + string.Join('\\', segs);
                resolvedAny = true;
                hitLink = true;
                break;
            }

            if (!hitLink)
                break;
        }

        if (!resolvedAny)
            return WinFspAbi.StatusNotAReparsePoint;

        byte[] utf16 = Encoding.Unicode.GetBytes(cur);
        if ((nuint)utf16.Length > *pSize)
            return WinFspAbi.StatusBufferTooSmall;
        if (buffer != null)
            utf16.AsSpan().CopyTo(new Span<byte>(buffer, utf16.Length));
        *pSize = (nuint)utf16.Length;
        pIoStatus->Status = WinFspAbi.StatusReparse;
        pIoStatus->Information = WinFspAbi.IoReparse;
        return WinFspAbi.StatusReparse;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetReparsePoint(nint fsPtr, nint fileCtx, char* fileName, void* buffer, nuint* pSize)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || pSize == null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleGetReparsePoint(fileCtx, buffer, pSize);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleGetReparsePoint(nint fileCtx, void* buffer, nuint* pSize)
    {
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        if (!oh.IsSymlink) return WinFspAbi.StatusNotAReparsePoint;

        string target = _fs.ReadLinkByIno(oh.SubvolId, oh.Ino);
        byte[] rp = WinFspAbi.BuildSymlinkReparseData(target);
        if ((nuint)rp.Length > *pSize)
        {
            *pSize = (nuint)rp.Length;
            return WinFspAbi.StatusBufferTooSmall;
        }
        if (buffer != null)
            rp.AsSpan().CopyTo(new Span<byte>(buffer, rp.Length));
        *pSize = (nuint)rp.Length;
        return WinFspAbi.StatusSuccess;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbSetReparsePoint(nint fsPtr, nint fileCtx, char* fileName, void* buffer, nuint size)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || buffer == null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleSetReparsePoint(fileCtx, new ReadOnlySpan<byte>(buffer, checked((int)size)));
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleSetReparsePoint(nint fileCtx, ReadOnlySpan<byte> reparseBuf)
    {
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        if (oh.IsStream) return WinFspAbi.StatusNotSupported;
        if (IsMountRoot(oh.Path)) return WinFspAbi.StatusAccessDenied;

        uint parseSt = WinFspAbi.TryParseSymlinkReparseData(reparseBuf, _mountDriveLetter, out string posixTarget);
        if (parseSt != WinFspAbi.StatusSuccess)
            return parseSt;

        if (oh.IsDir && !oh.IsSymlink)
        {
            var children = _fs.ReadDirByIno(oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
            if (children.Count > 0)
                return WinFspAbi.StatusDirectoryNotEmpty;
        }
        else if (!oh.IsDir && !oh.IsSymlink)
        {
            // WFS-03 / MS-FSA: never discard existing data when setting a symlink reparse point on a non-empty file!
            var curFi = _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
            if (curFi.Size > 0)
                return WinFspAbi.StatusInvalidParameter;
        }

        // Preserve directory-symlink hint (for mklink /D) and any existing xattrs (ACL/EAs) atomically in ONE transaction!
        bool isDirSymlink = oh.IsDir;
        if (oh.IsSymlink)
        {
            GetOrLoadXattrSummary(oh, out uint? existingDos, out _);
            if (existingDos.HasValue && (existingDos.Value & WinFspAbi.FileAttributeDirectory) != 0)
                isDirSymlink = true;
        }

        var preservedXattrs = _fs.ListXattrsWithValuesByIno(oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
        var xattrChanges = new List<(string Name, byte[]? Value)>();
        bool hasDosAttrib = false;
        foreach (var (k, v) in preservedXattrs)
        {
            if (k.Equals(WinFspAbi.DosAttribXattrName, StringComparison.OrdinalIgnoreCase))
            {
                hasDosAttrib = true;
                if (isDirSymlink && WinFspAbi.TryParseDosAttrib(v, out uint curDos))
                    xattrChanges.Add((WinFspAbi.DosAttribXattrName, Encoding.ASCII.GetBytes($"0x{(curDos & WinFspAbi.DosAttribPersistMask) | WinFspAbi.FileAttributeDirectory:x}")));
                else
                    xattrChanges.Add((k, v));
            }
            else
            {
                xattrChanges.Add((k, v));
            }
        }
        if (isDirSymlink && !hasDosAttrib)
            xattrChanges.Add((WinFspAbi.DosAttribXattrName, Encoding.ASCII.GetBytes($"0x{WinFspAbi.FileAttributeDirectory:x}")));

        if (xattrChanges.Count > 0 && !_fs.ValidateXattrChangesCapacity(xattrChanges))
            return WinFspAbi.StatusEaTooLarge;

        var newFi = _fs.ReplaceEntryWithSymlinkAtomic(oh.Path, posixTarget, xattrChanges, out var parentMut);
        if (!_opts.CaseSensitive)
            _caseCache.OnEntryReplacedSameName(parentMut);
        RebindHandleInode(oh, newFi);
        return WinFspAbi.StatusSuccess;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbDeleteReparsePoint(nint fsPtr, nint fileCtx, char* fileName, void* buffer, nuint size)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || buffer == null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleDeleteReparsePoint(fileCtx, new ReadOnlySpan<byte>(buffer, checked((int)size)));
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleDeleteReparsePoint(nint fileCtx, ReadOnlySpan<byte> reparseBuf)
    {
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        if (!oh.IsSymlink) return WinFspAbi.StatusNotAReparsePoint;
        if (reparseBuf.Length < WinFspAbi.ReparseDataBufferHeaderSize)
            return WinFspAbi.StatusIoReparseDataInvalid;

        uint reqTag = BinaryPrimitives.ReadUInt32LittleEndian(reparseBuf.Slice(0, 4));
        if (reqTag != WinFspAbi.IoReparseTagSymlink)
            return WinFspAbi.StatusIoReparseTagMismatch;

        GetOrLoadXattrSummary(oh, out uint? existingDos, out _);
        bool wasDir = existingDos.HasValue && (existingDos.Value & WinFspAbi.FileAttributeDirectory) != 0;

        var newFi = _fs.ReplaceSymlinkWithEmptyEntryAtomic(oh.Path, asDir: wasDir, out var parentMut);
        if (!_opts.CaseSensitive)
            _caseCache.OnEntryReplacedSameName(parentMut);
        RebindHandleInode(oh, newFi);
        return WinFspAbi.StatusSuccess;
    }

    // --- Slot 23: NTFS Alternate Data Streams (enabled by default; disable with -no-streams, mapped to user.ads.<stream>) ---

    private bool TryResolveStreamXattrKey(
        ulong subvolId,
        ulong ino,
        bool isStub,
        string requestedStreamName,
        out string actualStreamName,
        out string xattrKey)
    {
        actualStreamName = string.Empty;
        xattrKey = string.Empty;
        if (!AdsLayoutHelpers.IsValidStreamName(requestedStreamName, _opts.AdsLayout))
            return false;

        string exactKey = AdsLayoutHelpers.XattrKey(_opts.AdsLayout, requestedStreamName);
        if (_fs.TryGetXattrByIno(subvolId, ino, exactKey, out _, isStub))
        {
            actualStreamName = requestedStreamName;
            xattrKey = exactKey;
            return true;
        }
        if (_opts.CaseSensitive)
            return false;

        foreach (var (name, _) in _fs.ListXattrsWithValuesByIno(subvolId, ino, isStub))
        {
            if (AdsLayoutHelpers.TryExtractStreamName(name, _opts.AdsLayout, out string cand) &&
                cand.Equals(requestedStreamName, StringComparison.OrdinalIgnoreCase))
            {
                actualStreamName = cand;
                xattrKey = name;
                return true;
            }
        }
        return false;
    }

    private uint HandleCreateNamedStream(string baseWinPath, uint createOptions, string streamName, out nint fileCtx, FspOpenFileInfo* openFileInfo, uint grantedAccess = WinFspAbi.GenericAll, uint createUid = 0, uint createGid = 0)
    {
        fileCtx = 0;
        if (!AdsLayoutHelpers.IsValidStreamName(streamName, _opts.AdsLayout))
            return WinFspAbi.StatusObjectNameInvalid;
        if ((createOptions & WinFspAbi.FileDirectoryFile) != 0)
            return WinFspAbi.StatusNotADirectory;

        string xattrKey = AdsLayoutHelpers.XattrKey(_opts.AdsLayout, streamName);
        if (!_fs.ValidateXattrChangesCapacity([(xattrKey, [])]))
            return WinFspAbi.StatusObjectNameInvalid;

        var (resolvedBase, fi, st) = ResolveCaseInsensitive(baseWinPath);
        if (st == WinFspAbi.StatusObjectNameNotFound)
        {
            // Match NTFS semantics: creating a named stream on a non-existent base file in an existing parent
            // creates an empty regular base file alongside the named stream atomically.
            var (targetPath, parentSt) = ResolveParentCaseInsensitive(baseWinPath);
            if (parentSt != WinFspAbi.StatusSuccess)
                return parentSt;

            fi = _fs.CreateEntryWithXattrsAtomicInSubvol(
                _fs.DefaultSubvolId,
                targetPath,
                0x1A4u,
                isDir: false,
                symlinkTarget: null,
                [(xattrKey, [])],
                out var parentMut,
                createUid,
                createGid);
            if (!_opts.CaseSensitive)
                _caseCache.OnEntryAdded(parentMut, fi.Name);

            fileCtx = AllocHandle(targetPath, fi, streamName, xattrKey, grantedAccess);
            if (TryGetHandle(fileCtx, out var newOh))
                FillOpenFileInfo(openFileInfo, newOh, targetPath, fi);
            return WinFspAbi.StatusSuccess;
        }
        if (st != WinFspAbi.StatusSuccess)
            return st;

        bool isStub = fi.Ino == BtrfsConstants.EmptySubvolDirObjectId;
        if (TryResolveStreamXattrKey(fi.SubvolId, fi.Ino, isStub, streamName, out _, out _))
            return WinFspAbi.StatusObjectNameCollision;

        _fs.ApplyXattrChangesByIno(fi.SubvolId, fi.Ino, [(xattrKey, [])]);

        fileCtx = AllocHandle(resolvedBase, fi, streamName, xattrKey, grantedAccess);
        if (TryGetHandle(fileCtx, out var oh))
            FillOpenFileInfo(openFileInfo, oh, resolvedBase, fi);
        return WinFspAbi.StatusSuccess;
    }

    private uint HandleStreamRead(OpenHandle oh, Span<byte> dst, ulong offset, uint* pBytesTransferred)
    {
        if (oh.StreamXattrKey is null) return WinFspAbi.StatusInvalidParameter;
        if (!_fs.TryGetXattrByIno(oh.SubvolId, oh.Ino, oh.StreamXattrKey, out byte[] data, oh.IsEmptySubvolStub))
            return WinFspAbi.StatusEndOfFile;
        if (offset >= (ulong)data.Length)
            return WinFspAbi.StatusEndOfFile;

        int take = (int)Math.Min((ulong)dst.Length, (ulong)data.Length - offset);
        data.AsSpan((int)offset, take).CopyTo(dst);
        *pBytesTransferred = (uint)take;
        return WinFspAbi.StatusSuccess;
    }

    private uint HandleStreamWrite(
        OpenHandle oh,
        ReadOnlySpan<byte> src,
        ulong offset,
        bool writeToEof,
        bool constrainedIo,
        uint* pBytesTransferred,
        FspFileInfo* fileInfo)
    {
        if (oh.StreamXattrKey is null) return WinFspAbi.StatusInvalidParameter;
        var target = oh.Target;
        lock (oh.XattrLock)
        {
            byte[] cur = _fs.TryGetXattrByIno(target.SubvolId, target.Ino, oh.StreamXattrKey, out var existing, target.IsEmptySubvolStub)
                ? existing
                : [];

            ulong writeOff = writeToEof ? (ulong)cur.Length : offset;
            ulong reqLen = (ulong)src.Length;
            if (constrainedIo)
            {
                if (writeOff >= (ulong)cur.Length)
                {
                    goto FillAndReturn;
                }
                if (writeOff + reqLen > (ulong)cur.Length)
                    reqLen = (ulong)cur.Length - writeOff;
            }

            ulong endOff = writeOff + reqLen;
            ulong maxAdsBytes = _fs.Superblock.NodeSize > 512 ? _fs.Superblock.NodeSize - 512 : 3584;
            if (endOff > maxAdsBytes)
                return WinFspAbi.StatusDiskFull;

            int newLen = Math.Max(cur.Length, (int)endOff);
            byte[] next = new byte[newLen];
            if (cur.Length > 0)
                Buffer.BlockCopy(cur, 0, next, 0, cur.Length);
            if (reqLen > 0)
                src[..(int)reqLen].CopyTo(next.AsSpan((int)writeOff));

            if (!_fs.ValidateXattrChangesCapacity([(oh.StreamXattrKey, next)]))
                return WinFspAbi.StatusDiskFull;

            _fs.ApplyXattrChangesByIno(target.SubvolId, target.Ino, [(oh.StreamXattrKey, next)]);
            *pBytesTransferred = (uint)reqLen;
        }

    FillAndReturn:
        if (fileInfo != null)
        {
            var fi = _fs.StatByIno(target.SubvolId, target.Ino, oh.Name, target.IsEmptySubvolStub);
            FillFileInfoForHandle(oh, fi, ref *fileInfo);
        }
        return WinFspAbi.StatusSuccess;
    }

    private uint HandleStreamSetFileSize(OpenHandle oh, ulong newSize, bool setAllocSize, FspFileInfo* fileInfo)
    {
        if (oh.StreamXattrKey is null) return WinFspAbi.StatusInvalidParameter;
        var target = oh.Target;
        lock (oh.XattrLock)
        {
            byte[] cur = _fs.TryGetXattrByIno(target.SubvolId, target.Ino, oh.StreamXattrKey, out var existing, target.IsEmptySubvolStub)
                ? existing
                : [];

            if (setAllocSize && newSize >= (ulong)cur.Length)
                goto FillAndReturn;

            ulong maxAdsBytes = _fs.Superblock.NodeSize > 512 ? _fs.Superblock.NodeSize - 512 : 3584;
            if (newSize > maxAdsBytes)
                return WinFspAbi.StatusDiskFull;

            byte[] next = new byte[(int)newSize];
            int copyLen = Math.Min(cur.Length, next.Length);
            if (copyLen > 0)
                Buffer.BlockCopy(cur, 0, next, 0, copyLen);

            if (!_fs.ValidateXattrChangesCapacity([(oh.StreamXattrKey, next)]))
                return WinFspAbi.StatusDiskFull;

            _fs.ApplyXattrChangesByIno(target.SubvolId, target.Ino, [(oh.StreamXattrKey, next)]);
        }

    FillAndReturn:
        if (fileInfo != null)
        {
            var fi = _fs.StatByIno(target.SubvolId, target.Ino, oh.Name, target.IsEmptySubvolStub);
            FillFileInfoForHandle(oh, fi, ref *fileInfo);
        }
        return WinFspAbi.StatusSuccess;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static uint CbGetStreamInfo(nint fsPtr, nint fileCtx, void* buf, uint length, uint* pBytesTransferred)
    {
        try
        {
            var h = LookupHost(fsPtr);
            if (h is null || pBytesTransferred == null) return WinFspAbi.StatusInvalidParameter;
            return h.HandleGetStreamInfo(fileCtx, buf, length, pBytesTransferred);
        }
        catch (Exception ex) { return WinFspAbi.MapErrorToNtStatus(ex); }
    }

    internal uint HandleGetStreamInfo(nint fileCtx, void* buf, uint length, uint* pBytesTransferred)
    {
        *pBytesTransferred = 0;
        if (!_opts.EnableStreams)
            return WinFspAbi.StatusInvalidDeviceRequest;
        if (!TryGetHandle(fileCtx, out var oh))
            return WinFspAbi.StatusInvalidParameter;

        var fi = _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
        ulong ss = _sectorSize == 0 ? 4096UL : _sectorSize;

        bool AddEntry(string streamName, ulong size)
        {
            int hdrSize = sizeof(FspStreamInfoHeader);
            int nameBytes = streamName.Length * 2;
            int totalSize = hdrSize + nameBytes;
            byte[] entry = new byte[totalSize];
            fixed (byte* pEntry = entry)
            {
                var hdr = (FspStreamInfoHeader*)pEntry;
                hdr->Size = checked((ushort)totalSize);
                hdr->StreamSize = size;
                hdr->StreamAllocationSize = size > 0 ? ((size + ss - 1) / ss) * ss : 0;
                if (streamName.Length > 0)
                    streamName.AsSpan().CopyTo(new Span<char>(pEntry + hdrSize, streamName.Length));

                byte added = _api is not null && _api.FsAddStreamInfo != null
                    ? _api.FsAddStreamInfo(pEntry, buf, length, pBytesTransferred)
                    : AppendStreamInfoOffline(pEntry, buf, length, pBytesTransferred);
                return added != 0;
            }
        }

        // Main unnamed $DATA stream for regular files (matches WinFsp memfs.cpp: StreamName = "").
        if (!fi.IsDir)
        {
            if (!AddEntry(string.Empty, fi.Size))
                return WinFspAbi.StatusBufferOverflow;
        }

        var xattrs = _fs.ListXattrsWithValuesByIno(oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
        foreach (var (name, val) in xattrs)
        {
            if (!AdsLayoutHelpers.TryExtractStreamName(name, _opts.AdsLayout, out string sName))
                continue;
            if (!AddEntry(sName, (ulong)val.Length))
                return WinFspAbi.StatusBufferOverflow;
        }

        if (_api is not null && _api.FsAddStreamInfo != null)
            _api.FsAddStreamInfo(null, buf, length, pBytesTransferred);
        else
            AppendStreamInfoOffline(null, buf, length, pBytesTransferred);

        return WinFspAbi.StatusSuccess;
    }

    internal static byte AppendStreamInfoOffline(void* streamInfo, void* buf, uint length, uint* pBytesTransferred)
    {
        if (streamInfo != null)
        {
            uint alignedPos = (*pBytesTransferred + 7u) & ~7u;
            var hdr = (FspStreamInfoHeader*)streamInfo;
            uint entrySize = hdr->Size;
            if ((ulong)alignedPos + entrySize > length)
                return 0;
            if (alignedPos > *pBytesTransferred)
                new Span<byte>((byte*)buf + *pBytesTransferred, (int)(alignedPos - *pBytesTransferred)).Clear();
            Buffer.MemoryCopy(streamInfo, (byte*)buf + alignedPos, entrySize, entrySize);
            *pBytesTransferred = alignedPos + entrySize;
        }
        else
        {
            uint alignedPos = (*pBytesTransferred + 7u) & ~7u;
            if ((ulong)alignedPos + 2 <= length)
            {
                if (alignedPos > *pBytesTransferred)
                    new Span<byte>((byte*)buf + *pBytesTransferred, (int)(alignedPos - *pBytesTransferred)).Clear();
                *(ushort*)((byte*)buf + alignedPos) = 0;
                *pBytesTransferred = alignedPos + 2;
            }
        }
        return 1;
    }

    // --- Opt-in Persistent NT ACL (-acl, mapped to security.NTACL) ---

    internal uint HandleSetSecurity(nint fileCtx, uint secInfo, void* modDesc)
    {
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        bool uidMapActive = _uidMap is not null;
        if (!_opts.EnableAcl && !uidMapActive) return WinFspAbi.StatusSuccess;
        if (modDesc == null) return WinFspAbi.StatusInvalidParameter;

        WindowsSid? modOwner = null;
        WindowsSid? modGroup = null;
        if (uidMapActive && (secInfo & (WinFspAbi.OwnerSecurityInformation | WinFspAbi.GroupSecurityInformation)) != 0)
        {
            if (OperatingSystem.IsWindows() && WinFspApi.TryCopySelfRelativeSecurityDescriptor(modDesc, out byte[] modSdBytes))
                WinFspSecurityDescriptorCodec.TryExtractParties(modSdBytes, out modOwner, out modGroup);
        }

        if (_opts.EnableAcl)
        {
            byte[] curSd = GetEffectiveSdForInode(oh, oh.SubvolId, oh.Ino, oh.IsEmptySubvolStub);
            byte[] mergedSd;

            if (_api is not null && _api.FsSetSecurityDescriptor != null && _api.FsDeleteSecurityDescriptor != null)
            {
                void* newSdPtr = null;
                uint st;
                fixed (byte* pCur = curSd)
                {
                    st = _api.FsSetSecurityDescriptor(pCur, secInfo, modDesc, &newSdPtr);
                }
                if (st != WinFspAbi.StatusSuccess)
                    return st;
                try
                {
                    if (!WinFspApi.TryCopySelfRelativeSecurityDescriptor(newSdPtr, out mergedSd))
                        return WinFspAbi.StatusInvalidParameter;
                }
                finally
                {
                    if (newSdPtr != null)
                        _api.FsDeleteSecurityDescriptor(newSdPtr, _api.FsSetSecurityDescriptorPtr);
                }
            }
            else
            {
                uint st = WinFspApi.ModifySecurityDescriptorWin32(curSd, secInfo, modDesc, out mergedSd);
                if (st != WinFspAbi.StatusSuccess)
                    return st;
            }

            _fs.ApplyXattrChangesByIno(oh.SubvolId, oh.Ino, [(WinFspAbi.NtAclXattrName, mergedSd)]);
            lock (oh.XattrLock)
            {
                oh.CachedSd = mergedSd;
                oh.SdLoaded = true;
            }
            if (uidMapActive && (secInfo & (WinFspAbi.OwnerSecurityInformation | WinFspAbi.GroupSecurityInformation)) != 0)
            {
                if (modOwner is null && modGroup is null)
                    WinFspSecurityDescriptorCodec.TryExtractParties(mergedSd, out modOwner, out modGroup);
                var (newUid, newGid) = _uidMap!.ResolveForSetSecurity(secInfo, modOwner, modGroup);
                if (newUid.HasValue || newGid.HasValue)
                    _fs.ChownByIno(oh.SubvolId, oh.Ino, newUid, newGid, oh.IsEmptySubvolStub);
            }
            return WinFspAbi.StatusSuccess;
        }

        // Only -uid/-gid/-uid-map is enabled (without -acl): sync Owner/Group SID updates to INODE_ITEM uid/gid.
        if (uidMapActive && (secInfo & (WinFspAbi.OwnerSecurityInformation | WinFspAbi.GroupSecurityInformation)) != 0)
        {
            var (newUid, newGid) = _uidMap!.ResolveForSetSecurity(secInfo, modOwner, modGroup);
            if (newUid.HasValue || newGid.HasValue)
            {
                _fs.ChownByIno(oh.SubvolId, oh.Ino, newUid, newGid, oh.IsEmptySubvolStub);
                InvalidateXattrSummary(oh);
            }
        }
        return WinFspAbi.StatusSuccess;
    }

    // --- Offline unit-test helpers for Phase 9 WinFsp callbacks ---

    internal uint GetVolumeInfoForTest(out FspVolumeInfo volInfo)
    {
        FspVolumeInfo vi = default;
        FillVolumeInfo(&vi);
        volInfo = vi;
        return WinFspAbi.StatusSuccess;
    }

    internal uint SetVolumeLabelForTest(string newLabel, out FspVolumeInfo volInfo)
    {
        FspVolumeInfo vi = default;
        uint st = HandleSetVolumeLabel(newLabel, &vi);
        volInfo = vi;
        return st;
    }

    internal uint GetDirInfoByNameForTest(nint parentCtx, string childName, out string matchedName, out FspFileInfo fileInfo)
    {
        matchedName = string.Empty;
        fileInfo = default;
        int hdrSize = sizeof(FspDirInfoHeader);
        byte[] buf = new byte[hdrSize + 512 * 2];
        fixed (byte* p = buf)
        {
            var hdr = (FspDirInfoHeader*)p;
            uint st = HandleGetDirInfoByName(parentCtx, childName, hdr);
            if (st != WinFspAbi.StatusSuccess)
                return st;
            fileInfo = hdr->FileInfo;
            int nameBytes = hdr->Size - hdrSize;
            matchedName = nameBytes > 0 ? Encoding.Unicode.GetString(buf, hdrSize, nameBytes) : string.Empty;
            return WinFspAbi.StatusSuccess;
        }
    }

    internal uint SetDeleteForTest(nint fileCtx, bool deleteFile) =>
        HandleSetDelete(fileCtx, deleteFile);

    internal uint OverwriteExForTest(nint fileCtx, uint fileAttrs, bool replaceAttrs, ReadOnlySpan<byte> eaBuf, out FspFileInfo fileInfo)
    {
        FspFileInfo fi = default;
        uint st = HandleOverwriteEx(fileCtx, fileAttrs, replaceAttrs, 0, eaBuf, &fi);
        fileInfo = fi;
        return st;
    }

    internal uint OpenForTest(string rawWinPath, uint createOptions, out nint fileCtx, out FspFileInfo fileInfo)
    {
        FspOpenFileInfo ofi = default;
        uint st = HandleOpen(rawWinPath, createOptions, out fileCtx, &ofi);
        fileInfo = ofi.FileInfo;
        return st;
    }

    internal uint ReadForTest(nint fileCtx, Span<byte> dst, ulong offset, out uint bytesRead)
    {
        bytesRead = 0;
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        if (oh.IsDir) return WinFspAbi.StatusFileIsADirectory;
        if (dst.IsEmpty) return WinFspAbi.StatusSuccess;
        if (oh.IsStream)
        {
            uint tr = 0;
            uint st = HandleStreamRead(oh, dst, offset, &tr);
            bytesRead = tr;
            return st;
        }
        int n = _fs.ReadAtByIno(oh.SubvolId, oh.Ino, dst, checked((long)offset), out bool eof);
        if (n == 0 && eof) return WinFspAbi.StatusEndOfFile;
        bytesRead = (uint)n;
        return WinFspAbi.StatusSuccess;
    }

    internal uint WriteForTest(nint fileCtx, ReadOnlySpan<byte> src, ulong offset, bool writeToEof, out uint bytesWritten, out FspFileInfo fileInfo)
    {
        bytesWritten = 0;
        fileInfo = default;
        if (_opts.ReadOnly) return WinFspAbi.StatusMediaWriteProtected;
        if (!TryGetHandle(fileCtx, out var oh)) return WinFspAbi.StatusInvalidParameter;
        if (oh.IsDir) return WinFspAbi.StatusFileIsADirectory;
        FspFileInfo fiOut = default;
        if (oh.IsStream)
        {
            uint tr = 0;
            uint st = HandleStreamWrite(oh, src, offset, writeToEof, false, &tr, &fiOut);
            bytesWritten = tr;
            fileInfo = fiOut;
            return st;
        }
        ulong off = writeToEof ? _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub).Size : offset;
        int n = _fs.WriteAtByIno(oh.SubvolId, oh.Ino, src, checked((long)off));
        bytesWritten = (uint)n;
        var fi = _fs.StatByIno(oh.SubvolId, oh.Ino, oh.Name, oh.IsEmptySubvolStub);
        FillFileInfoForHandle(oh, fi, ref fiOut);
        fileInfo = fiOut;
        return WinFspAbi.StatusSuccess;
    }

    internal uint GetStreamInfoForTest(nint fileCtx, out List<(string Name, ulong Size)> streams)
    {
        streams = [];
        byte[] buf = new byte[16 * 1024];
        uint transferred = 0;
        fixed (byte* pBuf = buf)
        {
            uint st = HandleGetStreamInfo(fileCtx, pBuf, (uint)buf.Length, &transferred);
            if (st != WinFspAbi.StatusSuccess)
                return st;
        }
        int off = 0;
        int hdrSize = sizeof(FspStreamInfoHeader);
        while (off + 2 <= transferred)
        {
            ushort sz = BinaryPrimitives.ReadUInt16LittleEndian(buf.AsSpan(off, 2));
            if (sz == 0) break;
            if (off + sz > transferred || sz < hdrSize) break;
            ulong sSize = BinaryPrimitives.ReadUInt64LittleEndian(buf.AsSpan(off + 8, 8));
            int nameBytes = sz - hdrSize;
            string sName = nameBytes > 0 ? Encoding.Unicode.GetString(buf, off + hdrSize, nameBytes) : string.Empty;
            streams.Add((sName, sSize));
            off = (off + sz + 7) & ~7;
        }
        return WinFspAbi.StatusSuccess;
    }

    internal uint GetReparsePointForTest(nint fileCtx, out byte[] reparseData)
    {
        reparseData = [];
        byte[] buf = new byte[4096];
        nuint sz = (nuint)buf.Length;
        fixed (byte* p = buf)
        {
            uint st = HandleGetReparsePoint(fileCtx, p, &sz);
            if (st != WinFspAbi.StatusSuccess)
                return st;
            reparseData = buf[..(int)sz];
            return WinFspAbi.StatusSuccess;
        }
    }

    internal uint SetReparsePointForTest(nint fileCtx, ReadOnlySpan<byte> reparseData) =>
        HandleSetReparsePoint(fileCtx, reparseData);

    internal uint DeleteReparsePointForTest(nint fileCtx, ReadOnlySpan<byte> reparseData) =>
        HandleDeleteReparsePoint(fileCtx, reparseData);

    internal uint ResolveReparsePointsForTest(string rawWinPath, bool resolveLast, out IoStatusBlock ioStatus, out byte[] outBytes)
    {
        ioStatus = default;
        outBytes = [];
        byte[] buf = new byte[4096];
        nuint sz = (nuint)buf.Length;
        IoStatusBlock ios = default;
        fixed (byte* p = buf)
        {
            uint st = HandleResolveReparsePointsOffline(rawWinPath, 0, resolveLast, &ios, p, &sz);
            ioStatus = ios;
            if (st == WinFspAbi.StatusReparse)
                outBytes = buf[..(int)sz];
            return st;
        }
    }

    internal uint GetSecurityByNameForTest(string rawWinPath, out uint fileAttrsOrReparseIdx, out byte[] sdBytes)
    {
        fileAttrsOrReparseIdx = 0;
        sdBytes = [];
        uint attrs = 0;
        byte[] buf = new byte[4096];
        nuint sz = (nuint)buf.Length;
        fixed (byte* p = buf)
        {
            uint st = HandleGetSecurityByName(0, null, rawWinPath, &attrs, p, &sz);
            fileAttrsOrReparseIdx = attrs;
            if (st == WinFspAbi.StatusSuccess)
                sdBytes = buf[..(int)sz];
            return st;
        }
    }

    internal uint CreateExWithSecurityForTest(string rawWinPath, uint createOptions, uint fileAttrs, byte[]? initialSd, ReadOnlySpan<byte> eaBuf, out nint fileCtx) =>
        HandleCreateExCore(rawWinPath, createOptions, fileAttrs, initialSd, eaBuf, extraIsReparsePoint: false, out fileCtx);

    internal uint GetSecurityForTest(nint fileCtx, out byte[] sdBytes)
    {
        sdBytes = [];
        byte[] buf = new byte[4096];
        nuint sz = (nuint)buf.Length;
        fixed (byte* p = buf)
        {
            uint st = HandleGetSecurity(fileCtx, p, &sz);
            if (st == WinFspAbi.StatusSuccess)
                sdBytes = buf[..(int)sz];
            return st;
        }
    }

    internal uint SetSecurityForTest(nint fileCtx, uint secInfo, ReadOnlySpan<byte> modSd)
    {
        fixed (byte* p = modSd)
        {
            return HandleSetSecurity(fileCtx, secInfo, p);
        }
    }
}
