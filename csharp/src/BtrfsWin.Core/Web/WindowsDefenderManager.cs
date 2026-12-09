using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace BtrfsWin.Core.Web;

public sealed class DefenderOperationException : Exception
{
    public int StatusCode { get; }
    public string Code { get; }

    public DefenderOperationException(int statusCode, string code, string message)
        : base(message)
    {
        StatusCode = statusCode;
        Code = code;
    }
}

public interface IDefenderExecutor
{
    bool IsWindows { get; }
    bool IsAdministrator();
    DefenderStatusDto QueryStatus(bool isAdmin);
    void AddExclusion(string kind, string target);
    void RemoveExclusion(string kind, string target);
}

/// <summary>
/// On-demand Windows Defender performance exclusion manager.
/// NEVER invoked automatically by mkfs, mount, ui startup, or volume registration/creation.
/// Every mutation requires explicit user opt-in (confirmed=true / -confirm for add),
/// administrator privileges (403 ELEVATION_REQUIRED), safe target validation (400 UNSAFE_TARGET),
/// and executes strictly via PowerShell -NoProfile -NonInteractive -EncodedCommand with single-quote escaping.
/// </summary>
public sealed class WindowsDefenderManager
{
    public static WindowsDefenderManager Default { get; } = new(WindowsDefenderExecutor.Instance);

    private static readonly HashSet<string> BlockedSystemProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "cmd.exe",
        "powershell.exe",
        "pwsh.exe",
        "explorer.exe",
        "svchost.exe",
        "lsass.exe",
        "csrss.exe",
        "smss.exe",
        "services.exe",
        "wininit.exe",
        "winlogon.exe",
        "rundll32.exe",
        "regsvr32.exe",
        "mshta.exe",
        "wscript.exe",
        "cscript.exe",
        "conhost.exe",
        "msiexec.exe",
        "msmpeng.exe",
        "nissrv.exe",
        "ntoskrnl.exe",
        "system",
    };

    private readonly IDefenderExecutor _executor;

    public WindowsDefenderManager(IDefenderExecutor executor)
    {
        _executor = executor ?? throw new ArgumentNullException(nameof(executor));
    }

    public DefenderStatusDto GetStatus()
    {
        if (!_executor.IsWindows)
        {
            return new DefenderStatusDto
            {
                Available = false,
                IsAdmin = false,
                CanManage = false,
                ExclusionPaths = [],
                ExclusionProcesses = [],
                Error = "Windows Defender management is only available on Windows.",
            };
        }

        bool isAdmin = _executor.IsAdministrator();
        return _executor.QueryStatus(isAdmin);
    }

    public DefenderExclusionResponse ApplyExclusion(string? rawAction, string? rawKind, string? rawTarget, bool confirmed)
    {
        string action = (rawAction ?? string.Empty).Trim().ToLowerInvariant();
        if (action is not ("add" or "remove"))
            throw new DefenderOperationException(400, "INVALID_REQUEST", $"Invalid action '{rawAction}'. Expected 'add' or 'remove'.");

        // probe-defender-contract: require explicit 'kind' (aligned with Go control plane returning INVALID_REQUEST).
        string kind = (rawKind ?? string.Empty).Trim().ToLowerInvariant();
        if (kind is not ("path" or "process"))
            throw new DefenderOperationException(400, "INVALID_REQUEST", $"Invalid or missing kind '{rawKind}'. Expected 'path' or 'process'.");

        string normalizedTarget = ValidateAndNormalizeTarget(action, kind, rawTarget);

        if (action == "add" && !confirmed)
        {
            throw new DefenderOperationException(
                400,
                "CONFIRMATION_REQUIRED",
                $"Adding a Windows Defender {kind} exclusion for '{normalizedTarget}' disables real-time malware scanning on that target. " +
                "Pass confirmed=true (API) or -confirm (CLI) to explicitly acknowledge this security trade-off.");
        }

        if (!_executor.IsWindows)
            throw new DefenderOperationException(400, "UNSUPPORTED_PLATFORM", "Windows Defender management is only available on Windows.");

        if (!_executor.IsAdministrator())
        {
            throw new DefenderOperationException(
                403,
                "ELEVATION_REQUIRED",
                "Administrator privileges are required to modify Windows Defender exclusions. Re-run elevated as Administrator.");
        }

        if (action == "add")
            _executor.AddExclusion(kind, normalizedTarget);
        else
            _executor.RemoveExclusion(kind, normalizedTarget);

        var updated = _executor.QueryStatus(isAdmin: true);
        return new DefenderExclusionResponse
        {
            Ok = true,
            Action = action,
            Kind = kind,
            Target = normalizedTarget,
            Status = updated,
        };
    }

    /// <summary>
    /// Validates and canonicalizes a Defender exclusion target, rejecting system roots, high-risk OS directories,
    /// wildcards, control characters, UNC/device bypass prefixes, and critical system processes.
    /// </summary>
    public static string ValidateAndNormalizeTarget(string action, string kind, string? rawTarget)
    {
        if (string.IsNullOrWhiteSpace(rawTarget))
            throw new DefenderOperationException(400, "UNSAFE_TARGET", "Exclusion target must not be empty.");

        string trimmed = rawTarget.Trim();
        foreach (char c in trimmed)
        {
            if (char.IsControl(c))
                throw new DefenderOperationException(400, "UNSAFE_TARGET", "Exclusion target must not contain control characters.");
        }

        // Revoking an existing exclusion is permitted after basic control-char sanitization.
        if (action == "remove")
            return trimmed;

        if (trimmed.Contains('*') || trimmed.Contains('?'))
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Wildcard characters ('*', '?') are not permitted in Defender exclusions: '{trimmed}'.");

        if (kind == "process")
            return ValidateSafeProcessTarget(trimmed);

        return ValidateSafePathTarget(trimmed);
    }

    private static string ValidateSafePathTarget(string raw)
    {
        string slashNorm = raw.Replace('/', '\\');
        if (slashNorm is "\\" or "." or ".." || slashNorm.StartsWith(@"\\", StringComparison.Ordinal))
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Refusing unsafe root, relative, or UNC/device path: '{raw}'.");

        // Reject common system env-var roots even before/after expansion.
        string expanded = Environment.ExpandEnvironmentVariables(slashNorm).Replace('/', '\\').Trim();
        if (expanded.Contains('%'))
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Refusing unexpanded environment variable in exclusion path: '{raw}'.");

        if (expanded.Length < 2 || !char.IsAsciiLetter(expanded[0]) || expanded[1] != ':')
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Exclusion path must be an absolute Windows drive path (e.g. Z:\\ or D:\\btrfs): '{raw}'.");

        if (expanded.Length == 2)
            expanded += "\\";
        else if (expanded[2] != '\\')
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Drive-relative paths are not allowed in Defender exclusions: '{raw}'.");

        string canonical;
        try
        {
            canonical = Path.GetFullPath(expanded);
        }
        catch (Exception ex)
        {
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Invalid exclusion path '{raw}': {ex.Message}");
        }

        canonical = NormalizeCanonicalPath(canonical);

        string sysDriveRoot = GetSystemDriveRoot();
        string sysDrivePrefix = sysDriveRoot[..2]; // e.g. "C:"

        // Block system drive root (e.g. C:\, C:, %SystemDrive%\). Non-system mounted drive roots like Z:\ are allowed.
        if (canonical.Equals(sysDriveRoot, StringComparison.OrdinalIgnoreCase))
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Refusing to exclude system drive root '{canonical}'.");

        // Block high-risk OS / program / Defender trees (exact match or any descendant).
        foreach (string protectedDir in GetProtectedTreePrefixes(sysDrivePrefix))
        {
            if (IsSameOrDescendant(canonical, protectedDir))
                throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Refusing to exclude protected system directory '{canonical}'.");
        }

        // Block bare top-level container directories on the system drive (specific user subdirectories remain allowed).
        string[] exactOnlyBlocked =
        [
            $@"{sysDrivePrefix}\Users",
            $@"{sysDrivePrefix}\ProgramData",
        ];
        foreach (string exactDir in exactOnlyBlocked)
        {
            if (canonical.Equals(exactDir, StringComparison.OrdinalIgnoreCase))
                throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Refusing to exclude broad system directory '{canonical}'.");
        }

        return canonical;
    }

    private static string ValidateSafeProcessTarget(string raw)
    {
        if (raw.Contains('%'))
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Environment variables are not permitted in process exclusion targets: '{raw}'.");

        bool looksLikePath = raw.Contains('\\') || raw.Contains('/') || raw.Contains(':');
        string result;
        string fileName;
        if (looksLikePath)
        {
            result = ValidateSafePathTarget(raw);
            fileName = Path.GetFileName(result);
        }
        else
        {
            if (raw is "." or ".." || raw.Contains("..", StringComparison.Ordinal))
                throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Invalid process exclusion target: '{raw}'.");
            result = raw;
            fileName = raw;
        }

        if (string.IsNullOrWhiteSpace(fileName))
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Process exclusion target must specify an executable name: '{raw}'.");

        if (BlockedSystemProcesses.Contains(fileName))
            throw new DefenderOperationException(400, "UNSAFE_TARGET", $"Refusing to exclude critical Windows system/shell process '{fileName}'.");

        return result;
    }

    private static string GetSystemDriveRoot()
    {
        string? sysDir = Environment.SystemDirectory;
        if (!string.IsNullOrWhiteSpace(sysDir))
        {
            string? root = Path.GetPathRoot(sysDir);
            if (!string.IsNullOrWhiteSpace(root) && root.Length >= 2 && char.IsAsciiLetter(root[0]) && root[1] == ':')
                return char.ToUpperInvariant(root[0]) + ":\\";
        }
        string? envDrive = Environment.GetEnvironmentVariable("SystemDrive");
        if (!string.IsNullOrWhiteSpace(envDrive) && envDrive.Length >= 2 && char.IsAsciiLetter(envDrive[0]) && envDrive[1] == ':')
            return char.ToUpperInvariant(envDrive[0]) + ":\\";
        return @"C:\";
    }

    private static IEnumerable<string> GetProtectedTreePrefixes(string sysDrivePrefix)
    {
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            $@"{sysDrivePrefix}\Windows",
            $@"{sysDrivePrefix}\Program Files",
            $@"{sysDrivePrefix}\Program Files (x86)",
            $@"{sysDrivePrefix}\ProgramData\Microsoft\Windows Defender",
            $@"{sysDrivePrefix}\System Volume Information",
            $@"{sysDrivePrefix}\Recovery",
            $@"{sysDrivePrefix}\Boot",
            $@"{sysDrivePrefix}\$Recycle.Bin",
        };

        void TryAdd(string? p)
        {
            if (!string.IsNullOrWhiteSpace(p))
                set.Add(NormalizeCanonicalPath(p));
        }

        TryAdd(Environment.GetEnvironmentVariable("SystemRoot"));
        TryAdd(Environment.GetEnvironmentVariable("WINDIR"));
        TryAdd(Environment.GetEnvironmentVariable("ProgramFiles"));
        TryAdd(Environment.GetEnvironmentVariable("ProgramFiles(x86)"));
        TryAdd(Environment.GetEnvironmentVariable("ProgramW6432"));
        return set;
    }

    private static string NormalizeCanonicalPath(string path)
    {
        string norm = path.Replace('/', '\\');
        while (norm.Length > 3 && norm.EndsWith('\\'))
            norm = norm[..^1];
        if (norm.Length == 2 && char.IsAsciiLetter(norm[0]) && norm[1] == ':')
            norm += "\\";
        return norm;
    }

    private static bool IsSameOrDescendant(string candidate, string protectedDir)
    {
        string p = NormalizeCanonicalPath(protectedDir);
        if (candidate.Equals(p, StringComparison.OrdinalIgnoreCase))
            return true;
        string prefix = p.EndsWith('\\') ? p : p + "\\";
        return candidate.StartsWith(prefix, StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>
    /// Strict PowerShell single-quoted literal escaping covering BOTH ASCII apostrophe (U+0027) AND all Unicode
    /// typographic single quotes that PowerShell treats as string delimiters (U+2018, U+2019, U+201A, U+201B).
    /// Note: production Defender mutations do NOT interpolate user input into PowerShell scripts at all —
    /// they pass targets via the BTRFS_DEFENDER_TARGET environment variable to fixed constant scripts!
    /// </summary>
    public static string EscapePsSingleQuoted(string value)
    {
        ArgumentNullException.ThrowIfNull(value);
        var sb = new StringBuilder(value.Length + 4);
        sb.Append('\'');
        foreach (char c in value)
        {
            if (char.IsControl(c))
                throw new DefenderOperationException(400, "UNSAFE_TARGET", "PowerShell literal must not contain control characters.");
            if (c is '\'' or '\u2018' or '\u2019' or '\u201A' or '\u201B')
            {
                // Double every PowerShell single-quote delimiter character (ASCII or Unicode typographic).
                sb.Append(c);
                sb.Append(c);
            }
            else
            {
                sb.Append(c);
            }
        }
        sb.Append('\'');
        return sb.ToString();
    }

    /// <summary>
    /// Encodes a PowerShell script into UTF-16LE Base64 for `-NoProfile -NonInteractive -EncodedCommand`.
    /// </summary>
    public static string EncodePowerShellCommand(string script) =>
        Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
}

/// <summary>
/// Production Windows Defender backend using native Win32 CheckTokenMembership (AOT-safe)
/// and `-NoProfile -NonInteractive -EncodedCommand` PowerShell cmdlets.
/// </summary>
public sealed class WindowsDefenderExecutor : IDefenderExecutor
{
    public static WindowsDefenderExecutor Instance { get; } = new();

    private const uint SecurityBuiltinDomainRid = 0x00000020;
    private const uint DomainAliasRidAdmins = 0x00000220;

    [StructLayout(LayoutKind.Sequential)]
    private struct SidIdentifierAuthority
    {
        public byte Value0;
        public byte Value1;
        public byte Value2;
        public byte Value3;
        public byte Value4;
        public byte Value5;
    }

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AllocateAndInitializeSid(
        ref SidIdentifierAuthority pIdentifierAuthority,
        byte nSubAuthorityCount,
        uint nSubAuthority0,
        uint nSubAuthority1,
        uint nSubAuthority2,
        uint nSubAuthority3,
        uint nSubAuthority4,
        uint nSubAuthority5,
        uint nSubAuthority6,
        uint nSubAuthority7,
        out nint pSid);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CheckTokenMembership(
        nint tokenHandle,
        nint sidToCheck,
        out int isMember);

    [DllImport("advapi32.dll")]
    private static extern nint FreeSid(nint pSid);

    public bool IsWindows => RuntimeInformation.IsOSPlatform(OSPlatform.Windows);

    public bool IsAdministrator()
    {
        if (!IsWindows)
            return false;

        var ntAuthority = new SidIdentifierAuthority { Value5 = 5 };
        nint adminSid = 0;
        try
        {
            if (!AllocateAndInitializeSid(
                ref ntAuthority,
                2,
                SecurityBuiltinDomainRid,
                DomainAliasRidAdmins,
                0, 0, 0, 0, 0, 0,
                out adminSid))
            {
                return false;
            }
            return CheckTokenMembership(0, adminSid, out int isMember) && isMember != 0;
        }
        catch
        {
            return false;
        }
        finally
        {
            if (adminSid != 0)
                FreeSid(adminSid);
        }
    }

    public DefenderStatusDto QueryStatus(bool isAdmin)
    {
        const string script = """
            $ProgressPreference = 'SilentlyContinue'
            $ErrorActionPreference = 'Stop'
            $st = Get-MpComputerStatus
            $paths = New-Object System.Collections.Generic.List[string]
            $procs = New-Object System.Collections.Generic.List[string]
            try {
                $pref = Get-MpPreference
                if ($null -ne $pref.ExclusionPath) {
                    foreach ($p in @($pref.ExclusionPath)) {
                        if ($p -is [string] -and $p.Length -gt 0 -and -not $p.StartsWith('N/A:')) {
                            [void]$paths.Add($p)
                        }
                    }
                }
                if ($null -ne $pref.ExclusionProcess) {
                    foreach ($p in @($pref.ExclusionProcess)) {
                        if ($p -is [string] -and $p.Length -gt 0 -and -not $p.StartsWith('N/A:')) {
                            [void]$procs.Add($p)
                        }
                    }
                }
            } catch {}
            [PSCustomObject]@{
                antivirusEnabled = [bool]$st.AntivirusEnabled
                realTimeProtectionEnabled = [bool]$st.RealTimeProtectionEnabled
                tamperProtected = [bool]$st.IsTamperProtected
                exclusionPaths = @($paths.ToArray())
                exclusionProcesses = @($procs.ToArray())
            } | ConvertTo-Json -Depth 3 -Compress
            """;

        var (exitCode, stdout, stderr) = RunEncodedPowerShell(script, timeoutMs: 60_000, swallowTimeoutAsError: true);
        if (exitCode != 0 || string.IsNullOrWhiteSpace(stdout))
        {
            string err = !string.IsNullOrWhiteSpace(stderr) ? stderr : $"Get-MpComputerStatus exited with code {exitCode}";
            return new DefenderStatusDto
            {
                Available = false,
                IsAdmin = isAdmin,
                CanManage = false,
                ExclusionPaths = [],
                ExclusionProcesses = [],
                Error = err,
            };
        }

        try
        {
            using var doc = JsonDocument.Parse(stdout);
            var root = doc.RootElement;
            bool av = root.TryGetProperty("antivirusEnabled", out var avEl) && avEl.ValueKind == JsonValueKind.True;
            bool rtp = root.TryGetProperty("realTimeProtectionEnabled", out var rtpEl) && rtpEl.ValueKind == JsonValueKind.True;
            bool tamper = root.TryGetProperty("tamperProtected", out var tEl) && tEl.ValueKind == JsonValueKind.True;
            var paths = ReadStringList(root, "exclusionPaths");
            var procs = ReadStringList(root, "exclusionProcesses");

            return new DefenderStatusDto
            {
                Available = true,
                IsAdmin = isAdmin,
                AntivirusEnabled = av,
                RealTimeProtectionEnabled = rtp,
                TamperProtected = tamper,
                CanManage = isAdmin,
                ExclusionPaths = paths,
                ExclusionProcesses = procs,
            };
        }
        catch (Exception ex)
        {
            return new DefenderStatusDto
            {
                Available = false,
                IsAdmin = isAdmin,
                CanManage = false,
                ExclusionPaths = [],
                ExclusionProcesses = [],
                Error = $"Failed to parse Defender status JSON: {ex.Message}",
            };
        }
    }

    internal const string TargetEnvVarName = "BTRFS_DEFENDER_TARGET";

    // defender-literal: 100% fixed compile-time constant PowerShell scripts — ZERO user input interpolation!
    // Targets are passed out-of-band via the BTRFS_DEFENDER_TARGET process environment variable and never parsed as code.
    internal const string AddPathFixedScript =
        "$ProgressPreference = 'SilentlyContinue'\n" +
        "$ErrorActionPreference = 'Stop'\n" +
        "$t = [System.Environment]::GetEnvironmentVariable('BTRFS_DEFENDER_TARGET')\n" +
        "if ([string]::IsNullOrEmpty($t)) { throw 'Missing BTRFS_DEFENDER_TARGET' }\n" +
        "Add-MpPreference -ExclusionPath $t\n";

    internal const string AddProcessFixedScript =
        "$ProgressPreference = 'SilentlyContinue'\n" +
        "$ErrorActionPreference = 'Stop'\n" +
        "$t = [System.Environment]::GetEnvironmentVariable('BTRFS_DEFENDER_TARGET')\n" +
        "if ([string]::IsNullOrEmpty($t)) { throw 'Missing BTRFS_DEFENDER_TARGET' }\n" +
        "Add-MpPreference -ExclusionProcess $t\n";

    internal const string RemovePathFixedScript =
        "$ProgressPreference = 'SilentlyContinue'\n" +
        "$ErrorActionPreference = 'Stop'\n" +
        "$t = [System.Environment]::GetEnvironmentVariable('BTRFS_DEFENDER_TARGET')\n" +
        "if ([string]::IsNullOrEmpty($t)) { throw 'Missing BTRFS_DEFENDER_TARGET' }\n" +
        "Remove-MpPreference -ExclusionPath $t\n";

    internal const string RemoveProcessFixedScript =
        "$ProgressPreference = 'SilentlyContinue'\n" +
        "$ErrorActionPreference = 'Stop'\n" +
        "$t = [System.Environment]::GetEnvironmentVariable('BTRFS_DEFENDER_TARGET')\n" +
        "if ([string]::IsNullOrEmpty($t)) { throw 'Missing BTRFS_DEFENDER_TARGET' }\n" +
        "Remove-MpPreference -ExclusionProcess $t\n";

    internal static string SelectFixedMutationScript(string action, string kind) =>
        (action, kind) switch
        {
            ("add", "path") => AddPathFixedScript,
            ("add", "process") => AddProcessFixedScript,
            ("remove", "path") => RemovePathFixedScript,
            ("remove", "process") => RemoveProcessFixedScript,
            _ => throw new DefenderOperationException(400, "INVALID_REQUEST", $"Unsupported mutation ({action}, {kind})."),
        };

    public void AddExclusion(string kind, string target) =>
        RunExclusionMutation("add", kind, target);

    public void RemoveExclusion(string kind, string target) =>
        RunExclusionMutation("remove", kind, target);

    private static void RunExclusionMutation(string action, string kind, string target)
    {
        foreach (char c in target)
        {
            if (char.IsControl(c))
                throw new DefenderOperationException(400, "UNSAFE_TARGET", "Exclusion target must not contain control characters.");
        }

        string script = SelectFixedMutationScript(action, kind);
        var (exitCode, stdout, stderr) = RunEncodedPowerShell(script, timeoutMs: 45_000, targetEnvValue: target);
        if (exitCode != 0)
        {
            string msg = !string.IsNullOrWhiteSpace(stderr) ? stderr : (!string.IsNullOrWhiteSpace(stdout) ? stdout : $"Defender {action} failed with exit code {exitCode}");
            if (msg.Contains("Access is denied", StringComparison.OrdinalIgnoreCase) ||
                msg.Contains("0x80070005", StringComparison.OrdinalIgnoreCase) ||
                msg.Contains("not have permission", StringComparison.OrdinalIgnoreCase))
            {
                throw new DefenderOperationException(403, "ELEVATION_REQUIRED", msg);
            }
            throw new DefenderOperationException(500, "DEFENDER_COMMAND_FAILED", msg);
        }
    }

    private static (int ExitCode, string Stdout, string Stderr) RunEncodedPowerShell(
        string script,
        int timeoutMs,
        string? targetEnvValue = null,
        bool swallowTimeoutAsError = false)
    {
        string encoded = WindowsDefenderManager.EncodePowerShellCommand(script);
        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        if (targetEnvValue is not null)
            psi.Environment[TargetEnvVarName] = targetEnvValue;
        psi.ArgumentList.Add("-NoLogo");
        psi.ArgumentList.Add("-NoProfile");
        psi.ArgumentList.Add("-NonInteractive");
        psi.ArgumentList.Add("-EncodedCommand");
        psi.ArgumentList.Add(encoded);

        using var proc = Process.Start(psi)
            ?? throw new DefenderOperationException(500, "POWERSHELL_LAUNCH_FAILED", "Failed to start powershell.exe.");
        var outTask = proc.StandardOutput.ReadToEndAsync();
        var errTask = proc.StandardError.ReadToEndAsync();
        if (!proc.WaitForExit(timeoutMs))
        {
            try { proc.Kill(entireProcessTree: true); } catch { }
            string msg = $"Windows Defender PowerShell command timed out after {timeoutMs}ms.";
            if (swallowTimeoutAsError)
                return (-1, string.Empty, msg);
            throw new DefenderOperationException(504, "DEFENDER_TIMEOUT", msg);
        }
        return (proc.ExitCode, outTask.GetAwaiter().GetResult().Trim(), errTask.GetAwaiter().GetResult().Trim());
    }

    private static List<string> ReadStringList(JsonElement root, string propName)
    {
        var list = new List<string>();
        if (!root.TryGetProperty(propName, out var el))
            return list;
        if (el.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in el.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String)
                {
                    string? s = item.GetString();
                    if (!string.IsNullOrWhiteSpace(s) && !s.StartsWith("N/A:", StringComparison.OrdinalIgnoreCase))
                        list.Add(s);
                }
            }
        }
        else if (el.ValueKind == JsonValueKind.String)
        {
            string? s = el.GetString();
            if (!string.IsNullOrWhiteSpace(s) && !s.StartsWith("N/A:", StringComparison.OrdinalIgnoreCase))
                list.Add(s);
        }
        return list;
    }
}
