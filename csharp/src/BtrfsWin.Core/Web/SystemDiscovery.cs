using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.Web;

/// <summary>
/// Discovers WinFsp installation status, free Windows drive letters, available Go/C#/Zig engine binaries,
/// and physical disks/partitions (with IsSystem/IsBoot protection flags) without COM/WMI reflection.
/// </summary>
public sealed class SystemDiscovery
{
    private readonly Lock _cacheLock = new();
    private List<EngineInfoDto>? _cachedEngines;
    private DateTime _enginesCachedAt;
    private readonly string _searchRoot;

    public SystemDiscovery(string? searchRoot = null)
    {
        _searchRoot = searchRoot ?? DetectSearchRoot();
    }

    private static string DetectSearchRoot()
    {
        string? procPath = Environment.ProcessPath;
        if (!string.IsNullOrEmpty(procPath))
        {
            string? dir = Path.GetDirectoryName(procPath);
            for (int depth = 0; depth < 6 && !string.IsNullOrEmpty(dir); depth++)
            {
                if (Directory.Exists(Path.Combine(dir, "csharp")) ||
                    Directory.Exists(Path.Combine(dir, "go")) ||
                    Directory.Exists(Path.Combine(dir, "web")))
                {
                    return dir;
                }
                dir = Directory.GetParent(dir)?.FullName;
            }
        }
        return Environment.CurrentDirectory;
    }

    public static (bool Installed, string? Version, string? DllPath) ProbeWinFsp()
    {
        string dllName = WinFsp.WinFspApi.GetDllFileName();
        var candidates = new List<string>();
        foreach (var (subKey, sam) in new (string, uint)[]
        {
            (@"SOFTWARE\WOW6432Node\WinFsp", 0x0001u),
            (@"SOFTWARE\WinFsp", 0x0201u),
            (@"SOFTWARE\WinFsp", 0x0001u),
        })
        {
            string? installDir = TryReadHklmString(subKey, "InstallDir", sam);
            if (!string.IsNullOrWhiteSpace(installDir))
                candidates.Add(Path.Combine(installDir, "bin", dllName));
        }
        candidates.Add(Path.Combine(@"C:\Program Files (x86)\WinFsp\bin", dllName));
        candidates.Add(Path.Combine(@"C:\Program Files\WinFsp\bin", dllName));

        string? pathEnv = Environment.GetEnvironmentVariable("PATH");
        if (!string.IsNullOrEmpty(pathEnv))
        {
            foreach (string seg in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
                candidates.Add(Path.Combine(seg.Trim(), dllName));
        }

        foreach (string c in candidates.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            if (!File.Exists(c))
                continue;
            try
            {
                var fvi = FileVersionInfo.GetVersionInfo(c);
                string ver = !string.IsNullOrWhiteSpace(fvi.ProductVersion)
                    ? fvi.ProductVersion
                    : (fvi.FileVersion ?? "installed");
                return (true, ver, c);
            }
            catch
            {
                return (true, "installed", c);
            }
        }
        return (false, null, null);
    }

    public static List<string> GetFreeDriveLetters()
    {
        var used = new HashSet<char>();
        try
        {
            foreach (var d in DriveInfo.GetDrives())
            {
                if (d.Name.Length >= 1)
                    used.Add(char.ToUpperInvariant(d.Name[0]));
            }
        }
        catch { }

        var free = new List<string>(23);
        for (char c = 'D'; c <= 'Z'; c++)
        {
            if (!used.Contains(c))
                free.Add($"{c}:");
        }
        return free;
    }

    public List<EngineInfoDto> DiscoverEngines(bool forceRefresh = false)
    {
        lock (_cacheLock)
        {
            if (!forceRefresh && _cachedEngines is not null && (DateTime.UtcNow - _enginesCachedAt) < TimeSpan.FromSeconds(30))
                return _cachedEngines;
        }

        var list = new List<EngineInfoDto>(3)
        {
            ProbeEngine("csharp"),
            ProbeEngine("go"),
            ProbeEngine("zig"),
        };

        lock (_cacheLock)
        {
            _cachedEngines = list;
            _enginesCachedAt = DateTime.UtcNow;
        }
        return list;
    }

    public string? FindEngineExecutable(string engineName)
    {
        string norm = (engineName ?? "csharp").Trim().ToLowerInvariant();
        var engines = DiscoverEngines();
        var found = engines.FirstOrDefault(e => e.Name == norm && e.Available && !string.IsNullOrEmpty(e.Path));
        return found?.Path;
    }

    public EngineInfoDto? FindMkfsCapableEngine(string? preferredEngine)
    {
        var engines = DiscoverEngines();
        if (!string.IsNullOrWhiteSpace(preferredEngine))
        {
            string norm = preferredEngine.Trim().ToLowerInvariant();
            var pref = engines.FirstOrDefault(e => e.Name == norm && e.Available && e.SupportsMkfs);
            if (pref is not null)
                return pref;
        }
        foreach (string name in new[] { "csharp", "go", "zig" })
        {
            var e = engines.FirstOrDefault(x => x.Name == name && x.Available && x.SupportsMkfs);
            if (e is not null)
                return e;
        }
        return null;
    }

    private EngineInfoDto ProbeEngine(string name)
    {
        string? exePath = ResolveEnginePath(name);
        if (name == "csharp")
        {
            long sz = !string.IsNullOrEmpty(exePath) && File.Exists(exePath) ? new FileInfo(exePath).Length : 0;
            string isaSummary = CpuCapabilities.FormatIsaSummary();
            string backendsRaw =
                $"HashBackend: {Checksums.ActiveBackendName} ({Checksums.ActiveBackendDetails})\n" +
                $"CodecBackend: {Compression.ActiveBackendName} ({Compression.ActiveBackendDetails})\n" +
                $"ActiveISA: {isaSummary}";
            return new EngineInfoDto
            {
                Name = "csharp",
                Available = true,
                Path = exePath ?? string.Empty,
                SizeBytes = sz,
                BackendsRaw = backendsRaw,
                ActiveIsa = SplitIsaTokens(isaSummary),
                SupportsMkfs = true,
            };
        }

        if (string.IsNullOrEmpty(exePath) || !File.Exists(exePath))
        {
            return new EngineInfoDto
            {
                Name = name,
                Available = false,
                Path = string.Empty,
                BackendsRaw = string.Empty,
                ActiveIsa = [],
                SupportsMkfs = false,
            };
        }

        long sizeBytes = new FileInfo(exePath).Length;
        string backendsOut = string.Empty;
        List<string> activeIsa = [];
        if (TryRunCliQuick(exePath, ["inspect", "-backends"], out string stdout, out _))
        {
            backendsOut = stdout.Trim();
            activeIsa = ParseIsaListFromBackends(backendsOut);
        }

        bool supportsMkfs = false;
        _ = TryRunCliQuick(exePath, [], out string helpOut, out string helpErr);
        string combinedHelp = helpOut + "\n" + helpErr;
        if (combinedHelp.Contains(" mkfs", StringComparison.OrdinalIgnoreCase) ||
            combinedHelp.Contains("\nmkfs", StringComparison.OrdinalIgnoreCase))
        {
            supportsMkfs = true;
        }

        return new EngineInfoDto
        {
            Name = name,
            Available = true,
            Path = exePath,
            SizeBytes = sizeBytes,
            BackendsRaw = backendsOut,
            ActiveIsa = activeIsa,
            SupportsMkfs = supportsMkfs,
        };
    }

    /// <summary>
    /// Parses ISA feature lists from C# (`ActiveISA: A, B`), Go (`CPUFeatures: ...` / `CPU: [...]`),
    /// and Zig (`cpu_features: SSE2 SSSE3 SSE4.1 ...`) `inspect -backends` outputs.
    /// </summary>
    public static List<string> ParseIsaListFromBackends(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return [];

        foreach (string line in raw.Split('\n'))
        {
            string trim = line.Trim();
            if (trim.StartsWith("ActiveISA:", StringComparison.OrdinalIgnoreCase) ||
                trim.StartsWith("CpuISA:", StringComparison.OrdinalIgnoreCase) ||
                trim.StartsWith("ISA:", StringComparison.OrdinalIgnoreCase))
            {
                int colon = trim.IndexOf(':');
                if (colon >= 0)
                    return SplitIsaTokens(trim[(colon + 1)..]);
            }
            if (trim.StartsWith("cpu_features:", StringComparison.OrdinalIgnoreCase) ||
                trim.StartsWith("CPUFeatures:", StringComparison.OrdinalIgnoreCase) ||
                trim.StartsWith("CPU:", StringComparison.OrdinalIgnoreCase))
            {
                int l = trim.IndexOf('[');
                if (l >= 0)
                {
                    int r = trim.IndexOf(']', l + 1);
                    if (r > l)
                        return SplitIsaTokens(trim[(l + 1)..r]);
                }
                int colon = trim.IndexOf(':');
                if (colon >= 0)
                    return SplitIsaTokens(trim[(colon + 1)..]);
            }
        }
        return [];
    }

    public static List<string> SplitIsaTokens(string? s)
    {
        var list = new List<string>();
        if (string.IsNullOrWhiteSpace(s))
            return list;
        string[] parts = s.Contains(',')
            ? s.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            : s.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        foreach (string tok in parts)
        {
            if (tok.Length > 0 && !tok.Equals("none", StringComparison.OrdinalIgnoreCase))
                list.Add(tok);
        }
        return list;
    }

    private string? ResolveEnginePath(string name)
    {
        string envVar = name switch
        {
            "csharp" => "BTRFS_WIN_CSHARP_EXE",
            "go" => "BTRFS_WIN_GO_EXE",
            "zig" => "BTRFS_WIN_ZIG_EXE",
            _ => string.Empty,
        };
        if (!string.IsNullOrEmpty(envVar))
        {
            string? fromEnv = Environment.GetEnvironmentVariable(envVar);
            if (!string.IsNullOrWhiteSpace(fromEnv) && File.Exists(fromEnv))
                return Path.GetFullPath(fromEnv);
        }

        string exeName = $"btrfs-win-{name}.exe";
        var candidates = new List<string>();
        string? procPath = Environment.ProcessPath;
        if (name == "csharp" && !string.IsNullOrEmpty(procPath) &&
            Path.GetFileName(procPath).Equals(exeName, StringComparison.OrdinalIgnoreCase) &&
            File.Exists(procPath))
        {
            return Path.GetFullPath(procPath);
        }
        if (!string.IsNullOrEmpty(procPath))
        {
            string? procDir = Path.GetDirectoryName(procPath);
            if (!string.IsNullOrEmpty(procDir))
                candidates.Add(Path.Combine(procDir, exeName));
        }

        var roots = new List<string> { _searchRoot };
        if (!string.IsNullOrEmpty(procPath))
        {
            string? cur = Path.GetDirectoryName(procPath);
            for (int depth = 0; depth < 3 && !string.IsNullOrEmpty(cur); depth++)
            {
                roots.Add(cur);
                cur = Directory.GetParent(cur)?.FullName;
            }
        }

        foreach (string root in roots.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            switch (name)
            {
                case "csharp":
                    candidates.Add(Path.Combine(root, "csharp", "bin", exeName));
                    break;
                case "go":
                    candidates.Add(Path.Combine(root, "go", "bin", exeName));
                    candidates.Add(Path.Combine(root, "go", exeName));
                    break;
                case "zig":
                    candidates.Add(Path.Combine(root, "zig", "zig-out", "bin", exeName));
                    candidates.Add(Path.Combine(root, "zig", "bin", exeName));
                    break;
            }
        }

        string? pathEnv = Environment.GetEnvironmentVariable("PATH");
        if (!string.IsNullOrEmpty(pathEnv))
        {
            foreach (string dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
                candidates.Add(Path.Combine(dir.Trim(), exeName));
        }

        foreach (string c in candidates.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            if (File.Exists(c))
                return Path.GetFullPath(c);
        }
        return null;
    }

    public static bool TryRunCliQuick(string exePath, IReadOnlyList<string> args, out string stdout, out string stderr, int timeoutMs = 4000)
    {
        stdout = string.Empty;
        stderr = string.Empty;
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = exePath,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true,
            };
            foreach (string a in args)
                psi.ArgumentList.Add(a);
            using var proc = Process.Start(psi);
            if (proc is null)
                return false;
            var outTask = proc.StandardOutput.ReadToEndAsync();
            var errTask = proc.StandardError.ReadToEndAsync();
            if (!proc.WaitForExit(timeoutMs))
            {
                try { proc.Kill(entireProcessTree: true); } catch { }
                return false;
            }
            stdout = outTask.GetAwaiter().GetResult();
            stderr = errTask.GetAwaiter().GetResult();
            return proc.ExitCode == 0;
        }
        catch
        {
            return false;
        }
    }

    public static List<PhysicalDiskDto> EnumerateDisks()
    {
        if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
        {
            if (TryEnumerateDisksViaPowerShell(out var psDisks))
                return psDisks;
        }
        return EnumerateDisksFallback();
    }

    private static bool TryEnumerateDisksViaPowerShell(out List<PhysicalDiskDto> disks)
    {
        disks = [];
        const string script = """
            $ErrorActionPreference = 'SilentlyContinue'
            $disksOut = @()
            foreach ($d in (Get-Disk | Sort-Object Number)) {
                $partsOut = @()
                foreach ($p in (Get-Partition -DiskNumber $d.Number | Sort-Object PartitionNumber)) {
                    $vol = $null
                    try { $vol = Get-Volume -Partition $p } catch {}
                    $dl = if ($p.DriveLetter -and [char]$p.DriveLetter -ne [char]0) { "$($p.DriveLetter):" } else { "" }
                    $pdev = if ($dl) { "\\.\$dl" } else { "\\.\Harddisk$($d.Number)Partition$($p.PartitionNumber)" }
                    $partsOut += [PSCustomObject]@{
                        number      = [int]$p.PartitionNumber
                        devicePath  = $pdev
                        driveLetter = $dl
                        offset      = [int64]$p.Offset
                        sizeBytes   = [int64]$p.Size
                        type        = [string]$p.Type
                        fileSystem  = if ($vol -and $vol.FileSystem) { [string]$vol.FileSystem } else { "" }
                        label       = if ($vol -and $vol.FileSystemLabel) { [string]$vol.FileSystemLabel } else { "" }
                        isSystem    = [bool]$p.IsSystem
                        isBoot      = [bool]$p.IsBoot
                    }
                }
                $disksOut += [PSCustomObject]@{
                    number         = [int]$d.Number
                    devicePath     = "\\.\PhysicalDrive$($d.Number)"
                    friendlyName   = [string]$d.FriendlyName
                    sizeBytes      = [int64]$d.Size
                    busType        = [string]$d.BusType
                    partitionStyle = [string]$d.PartitionStyle
                    isSystem       = [bool]$d.IsSystem
                    isBoot         = [bool]$d.IsBoot
                    isOffline      = [bool]$d.IsOffline
                    isReadOnly     = [bool]$d.IsReadOnly
                    partitions     = $partsOut
                }
            }
            [PSCustomObject]@{ disks = $disksOut } | ConvertTo-Json -Depth 5 -Compress
            """;

        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "powershell.exe",
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true,
            };
            psi.ArgumentList.Add("-NoProfile");
            psi.ArgumentList.Add("-NonInteractive");
            psi.ArgumentList.Add("-Command");
            psi.ArgumentList.Add(script);

            using var proc = Process.Start(psi);
            if (proc is null)
                return false;
            var outTask = proc.StandardOutput.ReadToEndAsync();
            var errTask = proc.StandardError.ReadToEndAsync();
            if (!proc.WaitForExit(8000))
            {
                try { proc.Kill(entireProcessTree: true); } catch { }
                return false;
            }
            string json = outTask.GetAwaiter().GetResult().Trim();
            _ = errTask.GetAwaiter().GetResult();
            if (proc.ExitCode != 0 || string.IsNullOrEmpty(json))
                return false;

            var parsed = JsonSerializer.Deserialize(json, BtrfsWebJsonContext.Default.PsDiskProbeRoot);
            if (parsed?.Disks is not null)
            {
                disks = parsed.Disks;
                return true;
            }
        }
        catch { }
        return false;
    }

    private static List<PhysicalDiskDto> EnumerateDisksFallback()
    {
        var result = new List<PhysicalDiskDto>();
        string sysRoot = Path.GetPathRoot(Environment.SystemDirectory) ?? @"C:\";
        char sysLetter = sysRoot.Length > 0 ? char.ToUpperInvariant(sysRoot[0]) : 'C';

        var parts = new List<PartitionDto>();
        int idx = 1;
        foreach (var d in DriveInfo.GetDrives())
        {
            try
            {
                if (!d.IsReady) continue;
                char letter = char.ToUpperInvariant(d.Name[0]);
                bool isSys = letter == sysLetter;
                parts.Add(new PartitionDto
                {
                    Number = idx++,
                    DevicePath = $@"\\.\{letter}:",
                    DriveLetter = $"{letter}:",
                    SizeBytes = d.TotalSize,
                    Type = d.DriveType.ToString(),
                    FileSystem = d.DriveFormat,
                    Label = d.VolumeLabel,
                    IsSystem = isSys,
                    IsBoot = isSys,
                });
            }
            catch { }
        }
        result.Add(new PhysicalDiskDto
        {
            Number = 0,
            DevicePath = @"\\.\PhysicalDrive0",
            FriendlyName = "System Disk (Fallback)",
            SizeBytes = parts.Sum(p => p.SizeBytes),
            BusType = "Unknown",
            PartitionStyle = "Unknown",
            IsSystem = true,
            IsBoot = true,
            Partitions = parts,
        });
        return result;
    }

    /// <summary>
    /// Checks if a file has the Btrfs superblock magic "_BHRfS_M" at offset 0x10040.
    /// </summary>
    public static bool HasBtrfsMagic(string filePath)
    {
        try
        {
            if (BlockDeviceFactory.IsRawDevicePath(filePath) ||
                VhdxBlockDevice.IsVhdxPath(filePath) ||
                VhdxBlockDevice.HasVhdxSignature(filePath))
            {
                using var dev = BlockDeviceFactory.Open(filePath, readOnly: true);
                if (dev.Size < BtrfsConstants.SuperblockOffset0 + 0x48)
                    return false;
                Span<byte> vMagic = stackalloc byte[8];
                int vn = dev.ReadAt(vMagic, BtrfsConstants.SuperblockOffset0 + 0x40);
                return vn == 8 && vMagic.SequenceEqual(BtrfsConstants.SuperblockMagic);
            }
            var fi = new FileInfo(filePath);
            if (!fi.Exists || fi.Length < BtrfsConstants.SuperblockOffset0 + 0x48)
                return false;
            Span<byte> magic = stackalloc byte[8];
            using var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            fs.Position = BtrfsConstants.SuperblockOffset0 + 0x40;
            int n = fs.Read(magic);
            return n == 8 && magic.SequenceEqual(BtrfsConstants.SuperblockMagic);
        }
        catch
        {
            return false;
        }
    }

    private static readonly nint HkeyLocalMachine = unchecked((nint)0x80000002L);

    private static unsafe string? TryReadHklmString(string subKey, string valueName, uint samDesired)
    {
        if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
            return null;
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
                if (type is not (1u or 2u))
                    return null;
                var buf = new char[(byteLen + 1) / 2];
                fixed (char* pBuf = buf)
                {
                    if (RegQueryValueExW(hKey, pValue, null, &type, (byte*)pBuf, &byteLen) != 0)
                        return null;
                    int chars = (int)(byteLen / 2);
                    while (chars > 0 && buf[chars - 1] == '\0') chars--;
                    return new string(buf, 0, chars);
                }
            }
        }
        finally
        {
            RegCloseKey(hKey);
        }
    }

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern unsafe int RegOpenKeyExW(nint hKey, char* lpSubKey, uint ulOptions, uint samDesired, nint* phkResult);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern unsafe int RegQueryValueExW(nint hKey, char* lpValueName, uint* lpReserved, uint* lpType, byte* lpData, uint* lpcbData);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern int RegCloseKey(nint hKey);
}
