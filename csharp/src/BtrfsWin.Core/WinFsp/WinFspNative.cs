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

    public static byte[] BuildDefaultSecurityDescriptor()
    {
        const string sddl = "O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD)";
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
