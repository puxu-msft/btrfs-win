using System.Text;

namespace BtrfsWin.Core.Launcher;

public sealed class LauncherServiceRegConfig
{
    public required string ServiceName { get; init; }
    public required string Executable { get; init; }
    public required string ConfigPath { get; init; }
    public required string CommandLine { get; init; }
    public string WorkDirectory { get; init; } = string.Empty;
    public string Security { get; init; } = string.Empty;
    public uint JobControl { get; init; } = 1;
}

public sealed class LauncherServiceRecord
{
    public bool Registered { get; set; }
    public string KeyPath { get; set; } = string.Empty;
    public string Executable { get; set; } = string.Empty;
    public string CommandLine { get; set; } = string.Empty;
    public string WorkDirectory { get; set; } = string.Empty;
    public string Security { get; set; } = string.Empty;
    public uint JobControl { get; set; }
    public bool HasJobControl { get; set; }
    public uint Credentials { get; set; }
}

public sealed class LauncherWinServiceStatus
{
    public bool Installed { get; init; }
    public string State { get; init; } = "unknown";
    public string StartType { get; init; } = "unknown";
    public string Error { get; init; } = string.Empty;
}

public sealed class LauncherStatusReport
{
    public required string ServiceName { get; init; }
    public bool IsAdmin { get; init; }
    public required LauncherWinServiceStatus LauncherService { get; init; }
    public required LauncherServiceRecord Registry { get; init; }
}

public interface ILauncherBackend
{
    bool IsAdmin();
    LauncherWinServiceStatus QueryLauncherService();
    LauncherServiceRecord ReadServiceRecord(string serviceName);
    void WriteServiceRecord(LauncherServiceRegConfig cfg);
    bool DeleteServiceRecord(string serviceName);
}

public sealed class LauncherManager
{
    public const string WinFspServicesSubKey32 = @"SOFTWARE\WinFsp\Services";
    public const string WinFspServicesFullRegPath = @"HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\WinFsp\Services";
    public const string WinFspLauncherServiceName = "WinFsp.Launcher";

    private readonly ILauncherBackend _backend;

    public LauncherManager(ILauncherBackend? backend = null)
    {
        _backend = backend ?? new LauncherWindowsBackend();
    }

    public static string BuildCommandLine(string absConfigPath) =>
        $"launcher run -config \"{absConfigPath}\" %1 %2";

    public static LauncherServiceRegConfig PrepareRegConfig(
        string? serviceName,
        string? exePath,
        string? configPath,
        string? workDir,
        string? security)
    {
        string svc = string.IsNullOrWhiteSpace(serviceName)
            ? LauncherManifestParser.DefaultServiceName
            : serviceName.Trim();
        LauncherManifestParser.ValidateServiceName(svc);

        string exe = string.IsNullOrWhiteSpace(exePath)
            ? (Environment.ProcessPath ?? throw new InvalidOperationException("launcher: cannot determine current executable path"))
            : exePath.Trim();
        string absExe = Path.GetFullPath(exe);
        if (LauncherManifestParser.HasControlChars(absExe))
            throw new ArgumentException("launcher: executable path contains control characters");

        string cfg = string.IsNullOrWhiteSpace(configPath)
            ? Path.Combine(Path.GetDirectoryName(absExe) ?? ".", "btrfs-win-mounts.json")
            : configPath.Trim();
        string absCfg = Path.GetFullPath(cfg);
        if (LauncherManifestParser.HasControlChars(absCfg) || absCfg.Contains('"'))
            throw new ArgumentException($"launcher: config path '{absCfg}' contains disallowed characters");

        string wd = string.IsNullOrWhiteSpace(workDir) ? string.Empty : Path.GetFullPath(workDir.Trim());
        if (LauncherManifestParser.HasControlChars(wd))
            throw new ArgumentException("launcher: workdir contains control characters");

        string sec = (security ?? string.Empty).Trim();
        if (LauncherManifestParser.HasControlChars(sec))
            throw new ArgumentException("launcher: security SDDL contains control characters");

        return new LauncherServiceRegConfig
        {
            ServiceName = svc,
            Executable = absExe,
            ConfigPath = absCfg,
            CommandLine = BuildCommandLine(absCfg),
            WorkDirectory = wd,
            Security = sec,
            JobControl = 1,
        };
    }

    public static string EscapeRegString(string s)
    {
        var sb = new StringBuilder(s.Length + 8);
        foreach (char c in s)
        {
            if (c == '\\') sb.Append(@"\\");
            else if (c == '"') sb.Append("\\\"");
            else sb.Append(c);
        }
        return sb.ToString();
    }

    public static string ExportRegText(LauncherServiceRegConfig cfg)
    {
        LauncherManifestParser.ValidateServiceName(cfg.ServiceName);
        if (string.IsNullOrWhiteSpace(cfg.Executable) || string.IsNullOrWhiteSpace(cfg.CommandLine))
            throw new ArgumentException("launcher: Executable and CommandLine are required");
        if (LauncherManifestParser.HasControlChars(cfg.Executable) ||
            LauncherManifestParser.HasControlChars(cfg.CommandLine) ||
            LauncherManifestParser.HasControlChars(cfg.WorkDirectory) ||
            LauncherManifestParser.HasControlChars(cfg.Security))
            throw new ArgumentException("launcher: registry values cannot contain control characters");

        var sb = new StringBuilder();
        sb.Append("Windows Registry Editor Version 5.00\r\n");
        sb.Append("\r\n");
        sb.Append($"[{WinFspServicesFullRegPath}\\{cfg.ServiceName}]\r\n");
        sb.Append($"\"Executable\"=\"{EscapeRegString(cfg.Executable)}\"\r\n");
        sb.Append($"\"CommandLine\"=\"{EscapeRegString(cfg.CommandLine)}\"\r\n");
        sb.Append($"\"JobControl\"=dword:{cfg.JobControl:x8}\r\n");
        if (!string.IsNullOrEmpty(cfg.WorkDirectory))
            sb.Append($"\"WorkDirectory\"=\"{EscapeRegString(cfg.WorkDirectory)}\"\r\n");
        if (!string.IsNullOrEmpty(cfg.Security))
            sb.Append($"\"Security\"=\"{EscapeRegString(cfg.Security)}\"\r\n");
        return sb.ToString();
    }

    public static byte[] EncodeUtf16LeWithBom(string text)
    {
        byte[] payload = Encoding.Unicode.GetBytes(text);
        byte[] result = new byte[payload.Length + 2];
        result[0] = 0xFF;
        result[1] = 0xFE;
        Buffer.BlockCopy(payload, 0, result, 2, payload.Length);
        return result;
    }

    public static string WriteRegFileAtomic(string outPath, LauncherServiceRegConfig cfg)
    {
        string text = ExportRegText(cfg);
        byte[] data = EncodeUtf16LeWithBom(text);
        string absOut = Path.GetFullPath(outPath);
        string? dir = Path.GetDirectoryName(absOut);
        if (!string.IsNullOrEmpty(dir))
            Directory.CreateDirectory(dir);
        string tmp = absOut + ".tmp";
        File.WriteAllBytes(tmp, data);
        File.Move(tmp, absOut, overwrite: true);
        return text;
    }

    public LauncherStatusReport Status(string? serviceName)
    {
        string svc = string.IsNullOrWhiteSpace(serviceName)
            ? LauncherManifestParser.DefaultServiceName
            : serviceName.Trim();
        LauncherManifestParser.ValidateServiceName(svc);
        return new LauncherStatusReport
        {
            ServiceName = svc,
            IsAdmin = _backend.IsAdmin(),
            LauncherService = _backend.QueryLauncherService(),
            Registry = _backend.ReadServiceRecord(svc),
        };
    }

    public void Register(LauncherServiceRegConfig cfg, bool confirmed)
    {
        LauncherManifestParser.ValidateServiceName(cfg.ServiceName);
        if (string.IsNullOrWhiteSpace(cfg.Executable) || string.IsNullOrWhiteSpace(cfg.CommandLine))
            throw new ArgumentException("launcher: Executable and CommandLine are required");
        if (!confirmed)
            throw new InvalidOperationException(
                $"launcher: confirmation required — will write {WinFspServicesFullRegPath}\\{cfg.ServiceName} " +
                $"(Executable=\"{cfg.Executable}\", CommandLine=\"{cfg.CommandLine}\", JobControl={cfg.JobControl}); re-run with -confirm to apply");
        if (!_backend.IsAdmin())
            throw new UnauthorizedAccessException(
                $"launcher: administrator privileges required to write {WinFspServicesFullRegPath}\\{cfg.ServiceName}; " +
                "run from an elevated Administrator prompt or use 'launcher export-reg -out <file>.reg'");
        _backend.WriteServiceRecord(cfg);
    }

    public bool Unregister(string? serviceName, bool confirmed)
    {
        string svc = string.IsNullOrWhiteSpace(serviceName)
            ? LauncherManifestParser.DefaultServiceName
            : serviceName.Trim();
        LauncherManifestParser.ValidateServiceName(svc);
        if (!confirmed)
            throw new InvalidOperationException(
                $"launcher: confirmation required — will delete {WinFspServicesFullRegPath}\\{svc}; re-run with -confirm to apply");
        if (!_backend.IsAdmin())
            throw new UnauthorizedAccessException(
                $"launcher: administrator privileges required to delete {WinFspServicesFullRegPath}\\{svc}; run from an elevated Administrator prompt");
        return _backend.DeleteServiceRecord(svc);
    }
}
