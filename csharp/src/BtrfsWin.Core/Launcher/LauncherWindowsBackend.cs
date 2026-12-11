using System.Runtime.InteropServices;

namespace BtrfsWin.Core.Launcher;

internal sealed unsafe class LauncherWindowsBackend : ILauncherBackend
{
    private static readonly nint HkeyLocalMachine = unchecked((nint)0x80000002L);
    private const uint KeyQueryValue = 0x0001;
    private const uint KeySetValue = 0x0002;
    private const uint KeyWow6432Key = 0x0200;
    private const uint RegSz = 1;
    private const uint RegDword = 4;
    private const int ErrorSuccess = 0;
    private const int ErrorFileNotFound = 2;
    private const int ErrorServiceDoesNotExist = 1060;

    private const uint TokenQuery = 0x0008;
    private const uint TokenElevationInfoClass = 20;

    private const uint ScManagerConnect = 0x0001;
    private const uint ServiceQueryConfig = 0x0001;
    private const uint ServiceQueryStatus = 0x0004;

    [StructLayout(LayoutKind.Sequential)]
    private struct ServiceStatusStruct
    {
        public uint ServiceType;
        public uint CurrentState;
        public uint ControlsAccepted;
        public uint Win32ExitCode;
        public uint ServiceSpecificExitCode;
        public uint CheckPoint;
        public uint WaitHint;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct QueryServiceConfigStruct
    {
        public uint ServiceType;
        public uint StartType;
        public uint ErrorControl;
        public nint BinaryPathName;
        public nint LoadOrderGroup;
        public uint TagId;
        public nint Dependencies;
        public nint ServiceStartName;
        public nint DisplayName;
    }

    [DllImport("kernel32.dll")]
    private static extern nint GetCurrentProcess();

    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(nint hObject);

    [DllImport("advapi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool OpenProcessToken(nint processHandle, uint desiredAccess, out nint tokenHandle);

    [DllImport("advapi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetTokenInformation(nint tokenHandle, uint tokenInfoClass, void* tokenInfo, uint tokenInfoLength, out uint returnLength);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int RegOpenKeyExW(nint hKey, string lpSubKey, uint ulOptions, uint samDesired, out nint phkResult);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int RegCreateKeyExW(nint hKey, string lpSubKey, uint reserved, string? lpClass, uint dwOptions, uint samDesired, nint lpSecurityAttributes, out nint phkResult, out uint lpdwDisposition);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int RegQueryValueExW(nint hKey, string lpValueName, nint lpReserved, out uint lpType, void* lpData, ref uint lpcbData);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int RegSetValueExW(nint hKey, string lpValueName, uint reserved, uint dwType, void* lpData, uint cbData);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int RegDeleteValueW(nint hKey, string lpValueName);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int RegDeleteKeyExW(nint hKey, string lpSubKey, uint samDesired, uint reserved);

    [DllImport("advapi32.dll")]
    private static extern int RegCloseKey(nint hKey);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern nint OpenSCManagerW(string? machineName, string? databaseName, uint desiredAccess);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern nint OpenServiceW(nint hScManager, string serviceName, uint desiredAccess);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryServiceStatus(nint hService, out ServiceStatusStruct status);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryServiceConfigW(nint hService, void* lpServiceConfig, uint cbBufSize, out uint pcbBytesNeeded);

    [DllImport("advapi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseServiceHandle(nint hScObject);

    public bool IsAdmin()
    {
        if (!OperatingSystem.IsWindows())
            return false;
        if (!OpenProcessToken(GetCurrentProcess(), TokenQuery, out nint token))
            return false;
        try
        {
            uint elevated = 0;
            if (!GetTokenInformation(token, TokenElevationInfoClass, &elevated, sizeof(uint), out _))
                return false;
            return elevated != 0;
        }
        finally
        {
            CloseHandle(token);
        }
    }

    public LauncherWinServiceStatus QueryLauncherService()
    {
        if (!OperatingSystem.IsWindows())
            return new LauncherWinServiceStatus { Installed = false, State = "unsupported-os", StartType = "none" };

        nint scm = OpenSCManagerW(null, null, ScManagerConnect);
        if (scm == 0)
            return new LauncherWinServiceStatus { Installed = false, State = "unknown", Error = $"OpenSCManagerW failed (win32={Marshal.GetLastPInvokeError()})" };

        try
        {
            nint svc = OpenServiceW(scm, LauncherManager.WinFspLauncherServiceName, ServiceQueryStatus | ServiceQueryConfig);
            if (svc == 0)
            {
                int err = Marshal.GetLastPInvokeError();
                if (err == ErrorServiceDoesNotExist)
                    return new LauncherWinServiceStatus { Installed = false, State = "not-installed", StartType = "none" };
                return new LauncherWinServiceStatus { Installed = false, State = "unknown", Error = $"OpenServiceW failed (win32={err})" };
            }
            try
            {
                string state = "unknown";
                string errText = string.Empty;
                if (QueryServiceStatus(svc, out var st))
                {
                    state = st.CurrentState switch
                    {
                        1 => "Stopped",
                        2 => "StartPending",
                        3 => "StopPending",
                        4 => "Running",
                        5 => "ContinuePending",
                        6 => "PausePending",
                        7 => "Paused",
                        _ => $"State({st.CurrentState})",
                    };
                }
                else
                {
                    errText = $"QueryServiceStatus failed (win32={Marshal.GetLastPInvokeError()})";
                }

                string startType = "unknown";
                byte[] cfgBuf = new byte[4096];
                fixed (byte* pCfg = cfgBuf)
                {
                    if (QueryServiceConfigW(svc, pCfg, (uint)cfgBuf.Length, out _))
                    {
                        var cfg = (QueryServiceConfigStruct*)pCfg;
                        startType = cfg->StartType switch
                        {
                            2 => "Automatic",
                            3 => "Manual",
                            4 => "Disabled",
                            _ => $"StartType({cfg->StartType})",
                        };
                    }
                }
                return new LauncherWinServiceStatus
                {
                    Installed = true,
                    State = state,
                    StartType = startType,
                    Error = errText,
                };
            }
            finally
            {
                CloseServiceHandle(svc);
            }
        }
        finally
        {
            CloseServiceHandle(scm);
        }
    }

    public LauncherServiceRecord ReadServiceRecord(string serviceName)
    {
        var rec = new LauncherServiceRecord
        {
            KeyPath = $"{LauncherManager.WinFspServicesFullRegPath}\\{serviceName}",
        };
        if (!OperatingSystem.IsWindows())
            return rec;

        string subKey = $"{LauncherManager.WinFspServicesSubKey32}\\{serviceName}";
        int rc = RegOpenKeyExW(HkeyLocalMachine, subKey, 0, KeyQueryValue | KeyWow6432Key, out nint hKey);
        if (rc == ErrorFileNotFound)
            return rec;
        if (rc != ErrorSuccess)
            throw new IOException($"launcher: query registry {rec.KeyPath} failed (win32={rc})");

        try
        {
            rec.Registered = true;
            if (TryReadString(hKey, "Executable", out string exe)) rec.Executable = exe;
            if (TryReadString(hKey, "CommandLine", out string cmd)) rec.CommandLine = cmd;
            if (TryReadString(hKey, "WorkDirectory", out string wd)) rec.WorkDirectory = wd;
            if (TryReadString(hKey, "Security", out string sec)) rec.Security = sec;
            if (TryReadDword(hKey, "JobControl", out uint jc)) { rec.JobControl = jc; rec.HasJobControl = true; }
            if (TryReadDword(hKey, "Credentials", out uint creds)) rec.Credentials = creds;
            return rec;
        }
        finally
        {
            RegCloseKey(hKey);
        }
    }

    public void WriteServiceRecord(LauncherServiceRegConfig cfg)
    {
        if (!OperatingSystem.IsWindows())
            throw new PlatformNotSupportedException("launcher: Windows Registry registration is only supported on Windows");

        string subKey = $"{LauncherManager.WinFspServicesSubKey32}\\{cfg.ServiceName}";
        int rc = RegCreateKeyExW(HkeyLocalMachine, subKey, 0, null, 0, KeySetValue | KeyWow6432Key, 0, out nint hKey, out _);
        if (rc != ErrorSuccess)
            throw new IOException($"launcher: create registry key {LauncherManager.WinFspServicesFullRegPath}\\{cfg.ServiceName} failed (win32={rc})");

        try
        {
            SetString(hKey, "Executable", cfg.Executable);
            SetString(hKey, "CommandLine", cfg.CommandLine);
            SetDword(hKey, "JobControl", cfg.JobControl);

            if (!string.IsNullOrEmpty(cfg.WorkDirectory)) SetString(hKey, "WorkDirectory", cfg.WorkDirectory);
            else _ = RegDeleteValueW(hKey, "WorkDirectory");

            if (!string.IsNullOrEmpty(cfg.Security)) SetString(hKey, "Security", cfg.Security);
            else _ = RegDeleteValueW(hKey, "Security");
        }
        finally
        {
            RegCloseKey(hKey);
        }
    }

    public bool DeleteServiceRecord(string serviceName)
    {
        if (!OperatingSystem.IsWindows())
            throw new PlatformNotSupportedException("launcher: Windows Registry registration is only supported on Windows");

        string subKey = $"{LauncherManager.WinFspServicesSubKey32}\\{serviceName}";
        int rc = RegDeleteKeyExW(HkeyLocalMachine, subKey, KeyWow6432Key, 0);
        if (rc == ErrorFileNotFound)
            return false;
        if (rc != ErrorSuccess)
            throw new IOException($"launcher: delete registry key {LauncherManager.WinFspServicesFullRegPath}\\{serviceName} failed (win32={rc})");
        return true;
    }

    private static bool TryReadString(nint hKey, string valueName, out string value)
    {
        value = string.Empty;
        uint size = 0;
        int rc = RegQueryValueExW(hKey, valueName, 0, out uint type, null, ref size);
        if (rc != ErrorSuccess || type != RegSz || size < 2)
            return false;
        byte[] buf = new byte[size];
        fixed (byte* p = buf)
        {
            rc = RegQueryValueExW(hKey, valueName, 0, out type, p, ref size);
            if (rc != ErrorSuccess || type != RegSz)
                return false;
            int chars = (int)(size / 2);
            while (chars > 0 && ((char*)p)[chars - 1] == '\0')
                chars--;
            value = new string((char*)p, 0, chars);
            return true;
        }
    }

    private static bool TryReadDword(nint hKey, string valueName, out uint value)
    {
        value = 0;
        uint data = 0;
        uint size = sizeof(uint);
        int rc = RegQueryValueExW(hKey, valueName, 0, out uint type, &data, ref size);
        if (rc != ErrorSuccess || type != RegDword || size != sizeof(uint))
            return false;
        value = data;
        return true;
    }

    private static void SetString(nint hKey, string valueName, string value)
    {
        int charLen = value.Length + 1;
        char[] chars = new char[charLen];
        value.CopyTo(0, chars, 0, value.Length);
        chars[^1] = '\0';
        fixed (char* p = chars)
        {
            int rc = RegSetValueExW(hKey, valueName, 0, RegSz, p, (uint)(charLen * sizeof(char)));
            if (rc != ErrorSuccess)
                throw new IOException($"launcher: RegSetValueExW({valueName}) failed (win32={rc})");
        }
    }

    private static void SetDword(nint hKey, string valueName, uint value)
    {
        int rc = RegSetValueExW(hKey, valueName, 0, RegDword, &value, sizeof(uint));
        if (rc != ErrorSuccess)
            throw new IOException($"launcher: RegSetValueExW({valueName}) failed (win32={rc})");
    }
}
