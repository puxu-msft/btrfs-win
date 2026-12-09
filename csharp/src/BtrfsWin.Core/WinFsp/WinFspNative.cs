using System.ComponentModel;
using System.Runtime.InteropServices;

namespace BtrfsWin.Core.WinFsp;

internal sealed unsafe class WinFspApi
{
    private static readonly Lock LoadLock = new();
    private static WinFspApi? _instance;

    public nint DllHandle { get; }
    public delegate* unmanaged[Stdcall]<char*, FspVolumeParams*, FspFileSystemInterface*, nint*, uint> FsCreate { get; }
    public delegate* unmanaged[Stdcall]<nint, void> FsDelete { get; }
    public delegate* unmanaged[Stdcall]<nint, char*, uint> FsSetMountPoint { get; }
    public delegate* unmanaged[Stdcall]<nint, void> FsRemoveMountPoint { get; }
    public delegate* unmanaged[Stdcall]<nint, uint, uint> FsStartDispatcher { get; }
    public delegate* unmanaged[Stdcall]<nint, void> FsStopDispatcher { get; }
    public delegate* unmanaged[Stdcall]<void*, void*, uint, uint*, byte> FsAddDirInfo { get; }
    public delegate* unmanaged[Stdcall]<void*, void*, uint, uint*, byte> FsAddEa { get; }
    public delegate* unmanaged[Stdcall]<void*, void*, uint, uint*, byte> FsAddStreamInfo { get; }
    public delegate* unmanaged[Stdcall]<nint, nint, nint, char*, uint*, byte> FsFindReparsePoint { get; }
    public delegate* unmanaged[Stdcall]<nint, nint, nint, char*, uint, byte, IoStatusBlock*, void*, nuint*, uint> FsResolveReparsePoints { get; }
    public delegate* unmanaged[Stdcall]<void*, nuint, void*, nuint, uint> FsCanReplaceReparsePoint { get; }
    public delegate* unmanaged[Stdcall]<void*, uint, void*, void**, uint> FsSetSecurityDescriptor { get; }
    public nint FsSetSecurityDescriptorPtr { get; }
    public delegate* unmanaged[Stdcall]<void*, nint, void> FsDeleteSecurityDescriptor { get; }
    public delegate* unmanaged[Stdcall]<nint, char*> FsMountPointF { get; }
    public delegate* unmanaged[Stdcall]<nint, uint, void> FsSetGuardStrategyF { get; }
    public delegate* unmanaged[Stdcall]<nint, uint, void> FsSetDebugLogF { get; }
    public delegate* unmanaged[Stdcall]<uint> FsOperationProcessIdF { get; }

    // Low-level Fsctl / Mount / Op marshaller exports for WinFsp 2.x live cross-process upgrade (Option D)
    public delegate* unmanaged[Stdcall]<nint, uint> FsctlStop0 { get; }
    public delegate* unmanaged[Stdcall]<nint, uint> FsctlStop { get; }
    public delegate* unmanaged[Stdcall]<uint*, uint> FsctlServiceVersion { get; }
    public delegate* unmanaged[Stdcall]<FspMountDesc*, uint> MountRemove { get; }
    public nint OpEnter { get; }
    public nint OpLeave { get; }
    public nint[] Operations { get; }
    public uint ServiceVersion { get; }
    public uint TransactControlCode { get; }
    public bool LiveUpgradeSupported { get; }
    public string LiveUpgradeFallbackReason { get; }

    private WinFspApi(nint handle, string loadedPath)
    {
        DllHandle = handle;
        FsCreate = (delegate* unmanaged[Stdcall]<char*, FspVolumeParams*, FspFileSystemInterface*, nint*, uint>)MustExport(handle, loadedPath, "FspFileSystemCreate");
        FsDelete = (delegate* unmanaged[Stdcall]<nint, void>)MustExport(handle, loadedPath, "FspFileSystemDelete");
        FsSetMountPoint = (delegate* unmanaged[Stdcall]<nint, char*, uint>)MustExport(handle, loadedPath, "FspFileSystemSetMountPoint");
        FsRemoveMountPoint = (delegate* unmanaged[Stdcall]<nint, void>)MustExport(handle, loadedPath, "FspFileSystemRemoveMountPoint");
        FsStartDispatcher = (delegate* unmanaged[Stdcall]<nint, uint, uint>)MustExport(handle, loadedPath, "FspFileSystemStartDispatcher");
        FsStopDispatcher = (delegate* unmanaged[Stdcall]<nint, void>)MustExport(handle, loadedPath, "FspFileSystemStopDispatcher");
        FsAddDirInfo = (delegate* unmanaged[Stdcall]<void*, void*, uint, uint*, byte>)MustExport(handle, loadedPath, "FspFileSystemAddDirInfo");
        FsAddEa = (delegate* unmanaged[Stdcall]<void*, void*, uint, uint*, byte>)TryExport(handle, "FspFileSystemAddEa");
        FsAddStreamInfo = (delegate* unmanaged[Stdcall]<void*, void*, uint, uint*, byte>)TryExport(handle, "FspFileSystemAddStreamInfo");
        FsFindReparsePoint = (delegate* unmanaged[Stdcall]<nint, nint, nint, char*, uint*, byte>)TryExport(handle, "FspFileSystemFindReparsePoint");
        FsResolveReparsePoints = (delegate* unmanaged[Stdcall]<nint, nint, nint, char*, uint, byte, IoStatusBlock*, void*, nuint*, uint>)TryExport(handle, "FspFileSystemResolveReparsePoints");
        FsCanReplaceReparsePoint = (delegate* unmanaged[Stdcall]<void*, nuint, void*, nuint, uint>)TryExport(handle, "FspFileSystemCanReplaceReparsePoint");
        FsSetSecurityDescriptorPtr = TryExport(handle, "FspSetSecurityDescriptor");
        FsSetSecurityDescriptor = (delegate* unmanaged[Stdcall]<void*, uint, void*, void**, uint>)FsSetSecurityDescriptorPtr;
        FsDeleteSecurityDescriptor = (delegate* unmanaged[Stdcall]<void*, nint, void>)TryExport(handle, "FspDeleteSecurityDescriptor");

        FsMountPointF = (delegate* unmanaged[Stdcall]<nint, char*>)TryExport(handle, "FspFileSystemMountPointF");
        FsSetGuardStrategyF = (delegate* unmanaged[Stdcall]<nint, uint, void>)TryExport(handle, "FspFileSystemSetOperationGuardStrategyF");
        FsSetDebugLogF = (delegate* unmanaged[Stdcall]<nint, uint, void>)TryExport(handle, "FspFileSystemSetDebugLogF");
        FsOperationProcessIdF = (delegate* unmanaged[Stdcall]<uint>)TryExport(handle, "FspFileSystemOperationProcessIdF");

        FsctlStop0 = (delegate* unmanaged[Stdcall]<nint, uint>)TryExport(handle, "FspFsctlStop0");
        FsctlStop = (delegate* unmanaged[Stdcall]<nint, uint>)TryExport(handle, "FspFsctlStop");
        FsctlServiceVersion = (delegate* unmanaged[Stdcall]<uint*, uint>)TryExport(handle, "FspFsctlServiceVersion");
        MountRemove = (delegate* unmanaged[Stdcall]<FspMountDesc*, uint>)TryExport(handle, "FspMountRemove");
        OpEnter = TryExport(handle, "FspFileSystemOpEnter");
        OpLeave = TryExport(handle, "FspFileSystemOpLeave");

        Operations = new nint[22];
        Operations[1] = TryExport(handle, "FspFileSystemOpCreate");
        Operations[2] = TryExport(handle, "FspFileSystemOpOverwrite");
        Operations[3] = TryExport(handle, "FspFileSystemOpCleanup");
        Operations[4] = TryExport(handle, "FspFileSystemOpClose");
        Operations[5] = TryExport(handle, "FspFileSystemOpRead");
        Operations[6] = TryExport(handle, "FspFileSystemOpWrite");
        Operations[7] = TryExport(handle, "FspFileSystemOpQueryInformation");
        Operations[8] = TryExport(handle, "FspFileSystemOpSetInformation");
        Operations[9] = TryExport(handle, "FspFileSystemOpQueryEa");
        Operations[10] = TryExport(handle, "FspFileSystemOpSetEa");
        Operations[11] = TryExport(handle, "FspFileSystemOpFlushBuffers");
        Operations[12] = TryExport(handle, "FspFileSystemOpQueryVolumeInformation");
        Operations[13] = TryExport(handle, "FspFileSystemOpSetVolumeInformation");
        Operations[14] = TryExport(handle, "FspFileSystemOpQueryDirectory");
        Operations[15] = TryExport(handle, "FspFileSystemOpFileSystemControl");
        Operations[16] = TryExport(handle, "FspFileSystemOpDeviceControl");
        Operations[19] = TryExport(handle, "FspFileSystemOpQuerySecurity");
        Operations[20] = TryExport(handle, "FspFileSystemOpSetSecurity");
        Operations[21] = TryExport(handle, "FspFileSystemOpQueryStreamInformation");

        uint ver = 0;
        if (FsctlServiceVersion != null)
            FsctlServiceVersion(&ver);
        ServiceVersion = ver;
        TransactControlCode = ver >= 0x0001000Bu ? FspIoctlTransactCode : FspFsctlTransactCode;
        LiveUpgradeSupported = EvaluateLiveUpgradeAbiSupport(out string fallbackReason);
        LiveUpgradeFallbackReason = fallbackReason;
    }

    internal const uint FspFsctlTransactCode = 0x00092150u;
    internal const uint FspIoctlTransactCode = 0xC6572150u;
    internal const uint ErrorIoPending = 997u;
    internal const uint ErrorOperationAborted = 995u;
    internal const uint WaitObject0 = 0u;
    internal const uint WaitInfinite = 0xFFFFFFFFu;
    internal const uint DuplicateSameAccess = 0x00000002u;
    internal const uint ProcessDupHandle = 0x0040u;

    private bool EvaluateLiveUpgradeAbiSupport(out string reason)
    {
        if (sizeof(FspFileSystem) != 792)
        {
            reason = $"unexpected sizeof(FspFileSystem)={sizeof(FspFileSystem)} (expected 792)";
            return false;
        }
        // Require verified WinFsp 2.x kernel/DLL ABI (0x00020000 <= ver < 0x00030000).
        if (ServiceVersion < 0x00020000u || ServiceVersion >= 0x00030000u)
        {
            uint maj = ServiceVersion >> 16;
            uint min = ServiceVersion & 0xFFFFu;
            reason = $"WinFsp service version {maj}.{min} (0x{ServiceVersion:x8}) is outside verified 2.x ABI range";
            return false;
        }
        if (FsctlStop0 == null || FsctlStop == null || MountRemove == null || OpEnter == 0 || OpLeave == 0)
        {
            reason = "winfsp DLL missing required FspFsctlStop*/FspMountRemove/FspFileSystemOpEnter/Leave exports";
            return false;
        }
        int[] requiredOps = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 19, 20, 21];
        foreach (int opIdx in requiredOps)
        {
            if (Operations[opIdx] == 0)
            {
                reason = $"winfsp DLL missing FspFileSystemOp* export for kind {opIdx}";
                return false;
            }
        }
        reason = string.Empty;
        return true;
    }

    public static WinFspApi Load()
    {
        if (_instance is not null)
            return _instance;

        lock (LoadLock)
        {
            if (_instance is not null)
                return _instance;

            var (handle, loadedPath) = LoadWinFspLibrary();
            _instance = new WinFspApi(handle, loadedPath);
            return _instance;
        }
    }

    private static nint MustExport(nint handle, string loadedPath, string name)
    {
        if (!NativeLibrary.TryGetExport(handle, name, out nint addr) || addr == 0)
            throw new EntryPointNotFoundException($"winfsp: {loadedPath} missing export {name}");
        return addr;
    }

    private static nint TryExport(nint handle, string name)
    {
        return NativeLibrary.TryGetExport(handle, name, out nint addr) ? addr : 0;
    }

    internal static string GetDllFileName() =>
        RuntimeInformation.ProcessArchitecture switch
        {
            Architecture.Arm64 => "winfsp-a64.dll",
            Architecture.X86 => "winfsp-x86.dll",
            _ => "winfsp-x64.dll",
        };

    private static (nint Handle, string LoadedPath) LoadWinFspLibrary()
    {
        string dllName = GetDllFileName();

        // 1. Standard PATH / DLL search order (winfsp-x64.dll on x64, winfsp-a64.dll on ARM64)
        if (NativeLibrary.TryLoad(dllName, out nint handle))
            return (handle, dllName);

        // 2. Registry lookup: HKLM\SOFTWARE\WOW6432Node\WinFsp\InstallDir + \bin\<winfsp-x64|winfsp-a64>.dll
        var candidates = new List<string>();
        foreach (var (subKey, sam) in new (string, uint)[]
        {
            (@"SOFTWARE\WOW6432Node\WinFsp", KeyQueryValue),
            (@"SOFTWARE\WinFsp", KeyQueryValue | KeyWow6432Key),
            (@"SOFTWARE\WinFsp", KeyQueryValue),
        })
        {
            string? installDir = TryReadHklmString(subKey, "InstallDir", sam);
            if (!string.IsNullOrWhiteSpace(installDir))
                candidates.Add(Path.Combine(installDir, "bin", dllName));
        }

        // 3. Fallback standard installation paths
        candidates.Add(Path.Combine(@"C:\Program Files (x86)\WinFsp\bin", dllName));
        candidates.Add(Path.Combine(@"C:\Program Files\WinFsp\bin", dllName));

        foreach (string candidate in candidates.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            if (!File.Exists(candidate))
                continue;
            if (NativeLibrary.TryLoad(candidate, out handle))
                return (handle, candidate);
        }

        throw new DllNotFoundException($"winfsp: failed to load {dllName} (is WinFsp installed?)");
    }

    public static byte[] BuildSecurityDescriptorFromSddl(string sddl)
    {
        const uint sddlRevision1 = 1u;
        nint sdPtr = 0;
        uint sdLen = 0;
        fixed (char* pSddl = sddl)
        {
            if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(pSddl, sddlRevision1, &sdPtr, &sdLen) || sdPtr == 0 || sdLen == 0)
            {
                int err = Marshal.GetLastPInvokeError();
                throw new Win32Exception(err, $"winfsp: ConvertStringSecurityDescriptorToSecurityDescriptorW failed ({err})");
            }
        }
        try
        {
            var result = new byte[sdLen];
            new ReadOnlySpan<byte>((void*)sdPtr, (int)sdLen).CopyTo(result);
            return result;
        }
        finally
        {
            LocalFree(sdPtr);
        }
    }

    private static byte[]? _cachedDefaultSd;

    public static byte[] BuildDefaultSecurityDescriptor()
    {
        var cached = Volatile.Read(ref _cachedDefaultSd);
        if (cached is not null)
            return cached;
        byte[] built = BuildSecurityDescriptorFromSddl("O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD)");
        return Interlocked.CompareExchange(ref _cachedDefaultSd, built, null) ?? built;
    }

    public static bool TryCopySelfRelativeSecurityDescriptor(void* sdPtr, out byte[] bytes)
    {
        bytes = [];
        if (sdPtr == null || !IsValidSecurityDescriptor(sdPtr))
            return false;
        uint len = GetSecurityDescriptorLength(sdPtr);
        if (len == 0 || len > 65536)
            return false;
        bytes = new byte[len];
        new ReadOnlySpan<byte>(sdPtr, (int)len).CopyTo(bytes);
        return true;
    }

    /// <summary>
    /// Merges <paramref name="modSdPtr"/> into <paramref name="currentSd"/> according to <paramref name="secInfo"/>
    /// using Win32 <c>advapi32.dll</c> APIs (works on all Windows hosts even without WinFsp DLL loaded).
    /// </summary>
    public static uint ModifySecurityDescriptorWin32(byte[] currentSd, uint secInfo, void* modSdPtr, out byte[] mergedSd)
    {
        mergedSd = [];
        if (modSdPtr == null || !IsValidSecurityDescriptor(modSdPtr))
            return WinFspAbi.StatusInvalidParameter;

        const uint ownerSecurityInfo = 0x00000001u;
        const uint groupSecurityInfo = 0x00000002u;
        const uint daclSecurityInfo = 0x00000004u;
        const uint saclSecurityInfo = 0x00000008u;

        fixed (byte* pCur = currentSd)
        {
            if (!IsValidSecurityDescriptor(pCur))
                return WinFspAbi.StatusInvalidParameter;

            uint absSdSize = 0, daclSize = 0, saclSize = 0, ownerSize = 0, groupSize = 0;
            MakeAbsoluteSD(pCur, null, &absSdSize, null, &daclSize, null, &saclSize, null, &ownerSize, null, &groupSize);
            if (absSdSize == 0)
                return WinFspAbi.StatusInvalidParameter;

            byte[] absBuf = new byte[absSdSize];
            byte[] daclBuf = daclSize > 0 ? new byte[daclSize] : [0];
            byte[] saclBuf = saclSize > 0 ? new byte[saclSize] : [0];
            byte[] ownerBuf = ownerSize > 0 ? new byte[ownerSize] : [0];
            byte[] groupBuf = groupSize > 0 ? new byte[groupSize] : [0];

            fixed (byte* pAbs = absBuf)
            fixed (byte* pDacl = daclBuf)
            fixed (byte* pSacl = saclBuf)
            fixed (byte* pOwner = ownerBuf)
            fixed (byte* pGroup = groupBuf)
            {
                if (!MakeAbsoluteSD(
                        pCur,
                        pAbs, &absSdSize,
                        daclSize > 0 ? pDacl : null, &daclSize,
                        saclSize > 0 ? pSacl : null, &saclSize,
                        ownerSize > 0 ? pOwner : null, &ownerSize,
                        groupSize > 0 ? pGroup : null, &groupSize))
                {
                    return WinFspAbi.StatusInvalidParameter;
                }

                if ((secInfo & ownerSecurityInfo) != 0)
                {
                    void* newOwner = null;
                    int defaulted = 0;
                    if (!GetSecurityDescriptorOwner(modSdPtr, &newOwner, &defaulted))
                        return WinFspAbi.StatusInvalidParameter;
                    if (!SetSecurityDescriptorOwner(pAbs, newOwner, defaulted != 0))
                        return WinFspAbi.StatusInvalidParameter;
                }
                if ((secInfo & groupSecurityInfo) != 0)
                {
                    void* newGroup = null;
                    int defaulted = 0;
                    if (!GetSecurityDescriptorGroup(modSdPtr, &newGroup, &defaulted))
                        return WinFspAbi.StatusInvalidParameter;
                    if (!SetSecurityDescriptorGroup(pAbs, newGroup, defaulted != 0))
                        return WinFspAbi.StatusInvalidParameter;
                }
                if ((secInfo & daclSecurityInfo) != 0)
                {
                    int present = 0, defaulted = 0;
                    void* newDacl = null;
                    if (!GetSecurityDescriptorDacl(modSdPtr, &present, &newDacl, &defaulted))
                        return WinFspAbi.StatusInvalidParameter;
                    if (!SetSecurityDescriptorDacl(pAbs, present != 0, newDacl, defaulted != 0))
                        return WinFspAbi.StatusInvalidParameter;
                }
                if ((secInfo & saclSecurityInfo) != 0)
                {
                    int present = 0, defaulted = 0;
                    void* newSacl = null;
                    if (!GetSecurityDescriptorSacl(modSdPtr, &present, &newSacl, &defaulted))
                        return WinFspAbi.StatusInvalidParameter;
                    if (!SetSecurityDescriptorSacl(pAbs, present != 0, newSacl, defaulted != 0))
                        return WinFspAbi.StatusInvalidParameter;
                }

                uint srSize = 0;
                MakeSelfRelativeSD(pAbs, null, &srSize);
                if (srSize == 0 || srSize > 65536)
                    return WinFspAbi.StatusInvalidParameter;

                byte[] srBuf = new byte[srSize];
                fixed (byte* pSr = srBuf)
                {
                    if (!MakeSelfRelativeSD(pAbs, pSr, &srSize))
                        return WinFspAbi.StatusInvalidParameter;
                }
                mergedSd = srBuf;
                return WinFspAbi.StatusSuccess;
            }
        }
    }

    private const uint KeyQueryValue = 0x0001u;
    private const uint KeyWow6432Key = 0x0200u;
    private const uint RegSz = 1u;
    private const uint RegExpandSz = 2u;
    private static readonly nint HkeyLocalMachine = unchecked((nint)0x80000002L);

    private static string? TryReadHklmString(string subKey, string valueName, uint samDesired)
    {
        nint hKey = 0;
        fixed (char* pSubKey = subKey)
        {
            if (RegOpenKeyExW(HkeyLocalMachine, pSubKey, 0, samDesired, &hKey) != 0 || hKey == 0)
                return null;
        }
        try
        {
            uint type = 0;
            uint byteLen = 0;
            fixed (char* pValue = valueName)
            {
                if (RegQueryValueExW(hKey, pValue, null, &type, null, &byteLen) != 0 || byteLen == 0)
                    return null;
                if (type != RegSz && type != RegExpandSz)
                    return null;

                var buf = new char[(byteLen + 1) / 2];
                fixed (char* pBuf = buf)
                {
                    if (RegQueryValueExW(hKey, pValue, null, &type, (byte*)pBuf, &byteLen) != 0)
                        return null;
                    int chars = (int)(byteLen / 2);
                    while (chars > 0 && buf[chars - 1] == '\0')
                        chars--;
                    return new string(buf, 0, chars);
                }
            }
        }
        finally
        {
            RegCloseKey(hKey);
        }
    }

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(
        char* stringSecurityDescriptor,
        uint stringSDRevision,
        nint* securityDescriptor,
        uint* securityDescriptorSize);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool IsValidSecurityDescriptor(void* pSecurityDescriptor);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    internal static extern uint GetSecurityDescriptorLength(void* pSecurityDescriptor);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool MakeAbsoluteSD(
        void* pSelfRelativeSecurityDescriptor,
        void* pAbsoluteSecurityDescriptor, uint* lpdwAbsoluteSecurityDescriptorSize,
        void* pDacl, uint* lpdwDaclSize,
        void* pSacl, uint* lpdwSaclSize,
        void* pOwner, uint* lpdwOwnerSize,
        void* pPrimaryGroup, uint* lpdwPrimaryGroupSize);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool MakeSelfRelativeSD(
        void* pAbsoluteSecurityDescriptor,
        void* pSelfRelativeSecurityDescriptor,
        uint* lpdwBufferLength);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSecurityDescriptorOwner(void* pSecurityDescriptor, void** pOwner, int* lpbOwnerDefaulted);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetSecurityDescriptorOwner(void* pSecurityDescriptor, void* pOwner, [MarshalAs(UnmanagedType.Bool)] bool bOwnerDefaulted);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSecurityDescriptorGroup(void* pSecurityDescriptor, void** pGroup, int* lpbGroupDefaulted);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetSecurityDescriptorGroup(void* pSecurityDescriptor, void* pGroup, [MarshalAs(UnmanagedType.Bool)] bool bGroupDefaulted);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSecurityDescriptorDacl(void* pSecurityDescriptor, int* lpbDaclPresent, void** pDacl, int* lpbDaclDefaulted);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetSecurityDescriptorDacl(void* pSecurityDescriptor, [MarshalAs(UnmanagedType.Bool)] bool bDaclPresent, void* pDacl, [MarshalAs(UnmanagedType.Bool)] bool bDaclDefaulted);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSecurityDescriptorSacl(void* pSecurityDescriptor, int* lpbSaclPresent, void** pSacl, int* lpbSaclDefaulted);

    [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetSecurityDescriptorSacl(void* pSecurityDescriptor, [MarshalAs(UnmanagedType.Bool)] bool bSaclPresent, void* pSacl, [MarshalAs(UnmanagedType.Bool)] bool bSaclDefaulted);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    private static extern nint LocalFree(nint hMem);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern int RegOpenKeyExW(
        nint hKey,
        char* lpSubKey,
        uint ulOptions,
        uint samDesired,
        nint* phkResult);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern int RegQueryValueExW(
        nint hKey,
        char* lpValueName,
        uint* lpReserved,
        uint* lpType,
        byte* lpData,
        uint* lpcbData);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern int RegCloseKey(nint hKey);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool DeviceIoControl(
        nint hDevice,
        uint dwIoControlCode,
        void* lpInBuffer,
        uint nInBufferSize,
        void* lpOutBuffer,
        uint nOutBufferSize,
        uint* lpBytesReturned,
        WinFspNativeOverlapped* lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool GetOverlappedResult(
        nint hFile,
        WinFspNativeOverlapped* lpOverlapped,
        uint* lpNumberOfBytesTransferred,
        [MarshalAs(UnmanagedType.Bool)] bool bWait);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool CancelIoEx(nint hFile, WinFspNativeOverlapped* lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    internal static extern nint CreateEventW(void* lpEventAttributes, [MarshalAs(UnmanagedType.Bool)] bool bManualReset, [MarshalAs(UnmanagedType.Bool)] bool bInitialState, char* lpName);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool SetEvent(nint hEvent);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool ResetEvent(nint hEvent);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    internal static extern uint WaitForMultipleObjects(uint nCount, nint* lpHandles, [MarshalAs(UnmanagedType.Bool)] bool bWaitAll, uint dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    internal static extern nint OpenProcess(uint dwDesiredAccess, [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle, uint dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    internal static extern nint GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    internal static extern nint GetCurrentThread();

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool CancelSynchronousIo(nint hThread);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool DuplicateHandle(
        nint hSourceProcessHandle,
        nint hSourceHandle,
        nint hTargetProcessHandle,
        nint* lpTargetHandle,
        uint dwDesiredAccess,
        [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle,
        uint dwOptions);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool CloseHandle(nint hObject);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    internal static extern uint GetFileAttributesW(char* lpFileName);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateProcessW(
        char* lpApplicationName,
        char* lpCommandLine,
        void* lpProcessAttributes,
        void* lpThreadAttributes,
        [MarshalAs(UnmanagedType.Bool)] bool bInheritHandles,
        uint dwCreationFlags,
        void* lpEnvironment,
        char* lpCurrentDirectory,
        StartupInfoW* lpStartupInfo,
        ProcessInformation* lpProcessInformation);

    /// <summary>
    /// Spawns a detached, windowless background process with bInheritHandles=false so stdout/stderr pipes
    /// of callers invoking `btrfs-win-csharp upgrade` never hang waiting for the long-lived daemon to exit.
    /// </summary>
    public static uint SpawnDetachedProcess(string exePath, string arguments)
    {
        const uint detachedProcess = 0x00000008u;
        const uint createNewProcessGroup = 0x00000200u;
        const uint createNoWindow = 0x08000000u;

        string cmdLine = $"\"{exePath}\" {arguments}";
        char[] cmdBuf = new char[cmdLine.Length + 1];
        cmdLine.AsSpan().CopyTo(cmdBuf);

        StartupInfoW si = default;
        si.cb = (uint)sizeof(StartupInfoW);
        ProcessInformation pi = default;

        fixed (char* pApp = exePath)
        fixed (char* pCmd = cmdBuf)
        {
            if (!CreateProcessW(
                    pApp,
                    pCmd,
                    null,
                    null,
                    bInheritHandles: false,
                    detachedProcess | createNewProcessGroup | createNoWindow,
                    null,
                    null,
                    &si,
                    &pi))
            {
                int err = Marshal.GetLastPInvokeError();
                throw new Win32Exception(err, $"winfsp: CreateProcessW('{exePath}') failed (win32={err})");
            }
        }

        if (pi.hThread != 0) CloseHandle(pi.hThread);
        if (pi.hProcess != 0) CloseHandle(pi.hProcess);
        return pi.dwProcessId;
    }
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct StartupInfoW
{
    public uint cb;
    public char* lpReserved;
    public char* lpDesktop;
    public char* lpTitle;
    public uint dwX;
    public uint dwY;
    public uint dwXSize;
    public uint dwYSize;
    public uint dwXCountChars;
    public uint dwYCountChars;
    public uint dwFillAttribute;
    public uint dwFlags;
    public ushort wShowWindow;
    public ushort cbReserved2;
    public byte* lpReserved2;
    public nint hStdInput;
    public nint hStdOutput;
    public nint hStdError;
}

[StructLayout(LayoutKind.Sequential)]
internal struct ProcessInformation
{
    public nint hProcess;
    public nint hThread;
    public uint dwProcessId;
    public uint dwThreadId;
}

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct FspMountDesc
{
    public nint VolumeHandle;
    public char* VolumeName;
    public void* Security;
    public ulong Reserved;
    public char* MountPoint;
    public nint MountHandle;
}

[StructLayout(LayoutKind.Sequential)]
internal struct FspTransactReqHeader
{
    public ushort Version;
    public ushort Size;
    public uint Kind;
    public ulong Hint;
}

[StructLayout(LayoutKind.Sequential)]
internal struct FspTransactRspHeader
{
    public ushort Version;
    public ushort Size;
    public uint Kind;
    public ulong Hint;
    public uint IoStatusInformation;
    public uint IoStatusStatus;
}

[StructLayout(LayoutKind.Sequential)]
internal struct WinFspNativeOverlapped
{
    public nuint InternalLow;
    public nuint InternalHigh;
    public uint OffsetLow;
    public uint OffsetHigh;
    public nint EventHandle;
}
