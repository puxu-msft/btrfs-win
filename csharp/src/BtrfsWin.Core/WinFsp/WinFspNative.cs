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

    public static byte[] BuildDefaultSecurityDescriptor() =>
        BuildSecurityDescriptorFromSddl("O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD)");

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
}
