using System.Text.Json;
using System.Text.Json.Serialization;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;

namespace BtrfsWin.Core.Launcher;

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed class LauncherManifest
{
    public int Version { get; set; }
    public List<LauncherMountSpec>? Mounts { get; set; }
}

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed class LauncherMountSpec
{
    public string Name { get; set; } = string.Empty;
    public string Devices { get; set; } = string.Empty;
    public string? ScanDir { get; set; }
    public int Part { get; set; }
    public string? Subvol { get; set; }
    public string? MountPoint { get; set; }
    public string? Unc { get; set; }
    public bool ReadOnly { get; set; }
    public bool Degraded { get; set; }
    public string? Compress { get; set; }
    public string? Profile { get; set; }
    public string? PostSbSync { get; set; }
    public string? AdsLayout { get; set; }
    public bool VhdxLog { get; set; }
    public bool? Streams { get; set; }
    public bool Acl { get; set; }
    public uint? Uid { get; set; }
    public uint? Gid { get; set; }
    public string? UidMap { get; set; }
    public bool CaseSensitive { get; set; }
    public bool HideDotFiles { get; set; }
    public string? Volname { get; set; }
    public bool Sync { get; set; }
    public bool Discard { get; set; }
    public string? MetricsFile { get; set; }
    public string? EventLog { get; set; }
    public string? ControlPipe { get; set; }
    public string? ReadyFile { get; set; }
    public string? StopFile { get; set; }
}

[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    PropertyNameCaseInsensitive = false,
    AllowTrailingCommas = false,
    ReadCommentHandling = JsonCommentHandling.Disallow)]
[JsonSerializable(typeof(LauncherManifest))]
[JsonSerializable(typeof(LauncherMountSpec))]
internal sealed partial class LauncherJsonContext : JsonSerializerContext;

public sealed class NormalizedLauncherMount
{
    public required string Name { get; init; }
    public required string Devices { get; init; }
    public string ScanDir { get; init; } = string.Empty;
    public int Part { get; init; }
    public string Subvol { get; init; } = string.Empty;
    public string MountPoint { get; init; } = string.Empty;
    public string Unc { get; init; } = string.Empty;
    public bool ReadOnly { get; init; }
    public bool Degraded { get; init; }
    public string Compress { get; init; } = "none";
    public byte CompressAlgo { get; init; }
    public string Profile { get; init; } = "default";
    public string PostSbSync { get; init; } = "always";
    public AdsLayout AdsLayout { get; init; } = AdsLayout.Default;
    public bool VhdxLog { get; init; }
    public bool Streams { get; init; } = true;
    public bool Acl { get; init; }
    public uint? Uid { get; init; }
    public uint? Gid { get; init; }
    public string UidMap { get; init; } = string.Empty;
    public bool CaseSensitive { get; init; }
    public bool HideDotFiles { get; init; }
    public string VolName { get; init; } = string.Empty;
    public bool Sync { get; init; }
    public bool Discard { get; init; }
    public string MetricsFile { get; init; } = string.Empty;
    public string EventLog { get; init; } = string.Empty;
    public string ControlPipe { get; init; } = string.Empty;
    public string ReadyFile { get; init; } = string.Empty;
    public string StopFile { get; init; } = string.Empty;
}

public sealed class NormalizedLauncherManifest
{
    public int Version { get; init; }
    public List<NormalizedLauncherMount> Mounts { get; } = [];
}

public sealed class ResolvedLauncherRunSpec
{
    public required NormalizedLauncherMount Mount { get; init; }
    public required string EffectiveMount { get; init; }
    public required string EffectiveUnc { get; init; }
    public required string MatchedFromSpec { get; init; }

    public WinFspLiveUpgradeMountConfig ToMountConfig() => new()
    {
        DeviceSpec = Mount.Devices,
        ScanDir = string.IsNullOrEmpty(Mount.ScanDir) ? null : Mount.ScanDir,
        Part = Mount.Part,
        MountPoint = EffectiveMount,
        VolumeName = Mount.VolName,
        UncPrefix = EffectiveUnc,
        Subvol = Mount.Subvol,
        ReadOnly = Mount.ReadOnly,
        Degraded = Mount.Degraded,
        SyncMode = Mount.Sync,
        Discard = Mount.Discard,
        VhdxLog = Mount.VhdxLog,
        HideDotFiles = Mount.HideDotFiles,
        CaseSensitive = Mount.CaseSensitive,
        EnableStreams = Mount.Streams,
        AdsLayout = AdsLayoutHelpers.Format(Mount.AdsLayout),
        EnableAcl = Mount.Acl,
        DefaultUid = Mount.Uid,
        DefaultGid = Mount.Gid,
        UidMapPath = Mount.UidMap,
        Compression = Mount.CompressAlgo,
        ControlPipe = Mount.ControlPipe,
        ReadyFile = Mount.ReadyFile,
        StopFile = Mount.StopFile,
        MetricsFile = Mount.MetricsFile,
        MetricsIntervalSec = 5,
        Profile = Mount.Profile,
        PostSbSync = Mount.PostSbSync,
        EventLog = Mount.EventLog,
    };
}

public static class LauncherManifestParser
{
    public const int ManifestVersion = 1;
    public const string DefaultServiceName = "btrfs-win";

    public static NormalizedLauncherManifest LoadAndValidate(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
            throw new ArgumentException("launcher: -config path is required");
        byte[] raw = File.ReadAllBytes(path);
        return ParseAndValidate(raw);
    }

    public static NormalizedLauncherManifest ParseAndValidate(ReadOnlySpan<byte> raw)
    {
        if (raw.Length >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF)
            raw = raw[3..];
        LauncherManifest? m;
        try
        {
            m = JsonSerializer.Deserialize(raw, LauncherJsonContext.Default.LauncherManifest);
        }
        catch (JsonException ex)
        {
            throw new ArgumentException($"launcher: invalid manifest JSON: {ex.Message}", ex);
        }
        if (m is null)
            throw new ArgumentException("launcher: manifest JSON is null");
        return Validate(m);
    }

    public static NormalizedLauncherManifest Validate(LauncherManifest m)
    {
        if (m.Version != ManifestVersion)
            throw new ArgumentException($"launcher: unsupported manifest version {m.Version} (expected {ManifestVersion})");
        if (m.Mounts is null || m.Mounts.Count == 0)
            throw new ArgumentException("launcher: manifest must declare at least one entry in 'mounts'");

        var seenNames = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        var norm = new NormalizedLauncherManifest { Version = m.Version };

        for (int idx = 0; idx < m.Mounts.Count; idx++)
        {
            var raw = m.Mounts[idx];
            if (raw is null)
                throw new ArgumentException($"launcher: mounts[{idx}] is null");

            string prefix = $"mounts[{idx}]";
            string name = (raw.Name ?? string.Empty).Trim();
            ValidateIdentifier("name", name, prefix);
            prefix = $"mounts[{idx}] ({name})";

            if (seenNames.TryGetValue(name, out int prevIdx))
                throw new ArgumentException($"launcher: {prefix}: duplicate profile name '{name}' (conflicts with mounts[{prevIdx}])");
            seenNames[name] = idx;

            string devices = (raw.Devices ?? string.Empty).Trim();
            if (devices.Length == 0)
                throw new ArgumentException($"launcher: {prefix}: 'devices' is required");
            ValidateDeviceSpec(devices, prefix);

            string scanDir = (raw.ScanDir ?? string.Empty).Trim();
            if (scanDir.Length > 0)
                ValidateSafePath("scanDir", scanDir, prefix);

            if (raw.Part < 0)
                throw new ArgumentException($"launcher: {prefix}: 'part' must be >= 0 (got {raw.Part})");

            string subvol = (raw.Subvol ?? string.Empty).Trim();
            if (subvol.Length > 0)
                ValidateSafePath("subvol", subvol, prefix);

            string mp = NormalizeAndValidateMountPoint(raw.MountPoint ?? string.Empty, $"{prefix}: mountPoint");

            string uncRaw = (raw.Unc ?? string.Empty).Trim();
            string unc = uncRaw.Length > 0 ? WinFspAbi.NormalizeUncPrefix(uncRaw) : string.Empty;
            if (unc.Length > 0 && unc.Split('\\', StringSplitOptions.RemoveEmptyEntries).Length != 2)
                throw new ArgumentException($"launcher: {prefix}: unc '{uncRaw}' must have exact form \\<server>\\<share>");

            string compRaw = string.IsNullOrWhiteSpace(raw.Compress) ? "none" : raw.Compress.Trim();
            byte compAlgo = BtrfsOptions.ParseCompression(compRaw);
            string compName = BtrfsOptions.CompressionName(compAlgo);

            var profEnum = BtrfsOptions.ParseTuningProfile(raw.Profile ?? string.Empty);
            string profName = BtrfsOptions.TuningProfileName(profEnum);

            string pssRaw = string.IsNullOrWhiteSpace(raw.PostSbSync) ? "always" : raw.PostSbSync.Trim();
            var pssEnum = BtrfsOptions.ParsePostSbSyncModeStrict(pssRaw);
            string pssName = BtrfsOptions.PostSbSyncModeName(pssEnum);

            AdsLayout adsLayout = AdsLayoutHelpers.ParseLayout(raw.AdsLayout);

            // Fail-closed parameter conflict checks.
            if (raw.Degraded && !raw.ReadOnly)
                throw new ArgumentException($"launcher: {prefix}: conflicting options: degraded=true requires readOnly=true (writable degraded mounts are forbidden)");
            if (raw.ReadOnly && compAlgo != BtrfsConstants.CompressNone)
                throw new ArgumentException($"launcher: {prefix}: conflicting options: compress='{compName}' cannot be combined with readOnly=true");
            if (raw.ReadOnly && raw.VhdxLog)
                throw new ArgumentException($"launcher: {prefix}: conflicting options: vhdxLog=true cannot be combined with readOnly=true");
            if (raw.ReadOnly && raw.Discard)
                throw new ArgumentException($"launcher: {prefix}: conflicting options: discard=true cannot be combined with readOnly=true");
            if (raw.ReadOnly && raw.Sync)
                throw new ArgumentException($"launcher: {prefix}: conflicting options: sync=true cannot be combined with readOnly=true");

            string volName = (raw.Volname ?? string.Empty).Trim();
            if (HasControlChars(volName) || volName.Length > 32)
                throw new ArgumentException($"launcher: {prefix}: invalid volname '{volName}' (max 32 printable chars)");

            string metricsFile = (raw.MetricsFile ?? string.Empty).Trim();
            if (metricsFile.Length > 0) ValidateSafePath("metricsFile", metricsFile, prefix);
            string eventLog = (raw.EventLog ?? string.Empty).Trim();
            if (eventLog.Length > 0) ValidateSafePath("eventLog", eventLog, prefix);
            string readyFile = (raw.ReadyFile ?? string.Empty).Trim();
            if (readyFile.Length > 0) ValidateSafePath("readyFile", readyFile, prefix);
            string stopFile = (raw.StopFile ?? string.Empty).Trim();
            if (stopFile.Length > 0) ValidateSafePath("stopFile", stopFile, prefix);

            string controlPipe = (raw.ControlPipe ?? string.Empty).Trim();
            if (controlPipe.Length > 0) ValidateControlPipeName(controlPipe, prefix);

            string uidMap = (raw.UidMap ?? string.Empty).Trim();
            if (uidMap.Length > 0)
            {
                ValidateSafePath("uidMap", uidMap, prefix);
                if (!uidMap.EndsWith(".json", StringComparison.OrdinalIgnoreCase) &&
                    !uidMap.EndsWith(".toml", StringComparison.OrdinalIgnoreCase))
                    throw new ArgumentException($"launcher: {prefix}: uidMap '{uidMap}' must end with .json or .toml");
            }

            norm.Mounts.Add(new NormalizedLauncherMount
            {
                Name = name,
                Devices = devices,
                ScanDir = scanDir,
                Part = raw.Part,
                Subvol = subvol,
                MountPoint = mp,
                Unc = unc,
                ReadOnly = raw.ReadOnly,
                Degraded = raw.Degraded,
                Compress = compName,
                CompressAlgo = compAlgo,
                Profile = profName,
                PostSbSync = pssName,
                AdsLayout = adsLayout,
                VhdxLog = raw.VhdxLog,
                Streams = raw.Streams ?? true,
                Acl = raw.Acl,
                Uid = raw.Uid,
                Gid = raw.Gid,
                UidMap = uidMap,
                CaseSensitive = raw.CaseSensitive,
                HideDotFiles = raw.HideDotFiles,
                VolName = volName,
                Sync = raw.Sync,
                Discard = raw.Discard,
                MetricsFile = metricsFile,
                EventLog = eventLog,
                ControlPipe = controlPipe,
                ReadyFile = readyFile,
                StopFile = stopFile,
            });
        }

        return norm;
    }

    public static ResolvedLauncherRunSpec ResolveProfileSpec(
        NormalizedLauncherManifest manifest,
        string rawSpec,
        string? rawMountPoint)
    {
        string spec = (rawSpec ?? string.Empty).Trim();
        if (spec.Length == 0)
            throw new ArgumentException("launcher: profile or UNC spec is required");
        if (HasControlChars(spec))
            throw new ArgumentException("launcher: profile spec contains control characters");

        string profileName;
        string inferredUnc = string.Empty;
        string normSlash = spec.Replace('/', '\\');

        if (normSlash.StartsWith('\\'))
        {
            string trimmed = normSlash.Trim('\\');
            string[] parts = trimmed.Split('\\');
            if (parts.Length != 2 || parts[0].Length == 0 || parts[1].Length == 0)
                throw new ArgumentException($"launcher: invalid WinFsp spec '{rawSpec}' (expected <profile> or \\<service>\\<profile>)");
            ValidateIdentifier("service", parts[0], "spec");
            ValidateIdentifier("profile", parts[1], "spec");
            inferredUnc = WinFspAbi.NormalizeUncPrefix($"\\{parts[0]}\\{parts[1]}");
            profileName = parts[1];
        }
        else
        {
            if (normSlash.Contains('\\'))
                throw new ArgumentException($"launcher: invalid profile spec '{rawSpec}' (expected <profile> or \\<service>\\<profile>)");
            ValidateIdentifier("profile", normSlash, "spec");
            profileName = normSlash;
        }

        NormalizedLauncherMount? matched = null;
        foreach (var mt in manifest.Mounts)
        {
            if (mt.Name.Equals(profileName, StringComparison.OrdinalIgnoreCase))
            {
                matched = mt;
                break;
            }
        }
        if (matched is null)
            throw new ArgumentException($"launcher: profile '{profileName}' not found in manifest");

        string effMp = matched.MountPoint;
        if (!string.IsNullOrWhiteSpace(rawMountPoint))
            effMp = NormalizeAndValidateMountPoint(rawMountPoint, "mountpoint");

        string effUnc = string.IsNullOrEmpty(matched.Unc) && !string.IsNullOrEmpty(inferredUnc)
            ? inferredUnc
            : matched.Unc;

        return new ResolvedLauncherRunSpec
        {
            Mount = matched,
            EffectiveMount = effMp,
            EffectiveUnc = effUnc,
            MatchedFromSpec = rawSpec!,
        };
    }

    public static void ValidateServiceName(string serviceName) =>
        ValidateIdentifier("service", (serviceName ?? string.Empty).Trim(), "launcher");

    public static void ValidateIdentifier(string field, string value, string context)
    {
        if (string.IsNullOrEmpty(value))
            throw new ArgumentException($"launcher: {context}: '{field}' is required");
        if (value.Length > 64)
            throw new ArgumentException($"launcher: {context}: '{field}' exceeds 64 characters");
        if (value is "." or "..")
            throw new ArgumentException($"launcher: {context}: '{field}' cannot be '.' or '..'");
        for (int i = 0; i < value.Length; i++)
        {
            char c = value[i];
            bool ok = (c is >= 'a' and <= 'z') || (c is >= 'A' and <= 'Z') || (c is >= '0' and <= '9') || c is '.' or '_' or '-';
            if (!ok)
                throw new ArgumentException($"launcher: {context}: '{field}' '{value}' contains disallowed character '{c}' (allowed: A-Z, a-z, 0-9, '.', '_', '-')");
        }
    }

    internal static bool HasControlChars(string s)
    {
        for (int i = 0; i < s.Length; i++)
        {
            if (s[i] < 0x20 || s[i] == 0x7F)
                return true;
        }
        return false;
    }

    private static bool HasParentTraversal(string p)
    {
        foreach (string seg in p.Replace('/', '\\').Split('\\'))
        {
            if (seg == "..")
                return true;
        }
        return false;
    }

    private static void ValidateSafePath(string field, string p, string prefix)
    {
        if (HasControlChars(p))
            throw new ArgumentException($"launcher: {prefix}: '{field}' contains control characters");
        if (HasParentTraversal(p))
            throw new ArgumentException($"launcher: {prefix}: '{field}' '{p}' contains disallowed '..' path traversal segment");
    }

    private static void ValidateDeviceSpec(string spec, string prefix)
    {
        if (HasControlChars(spec))
            throw new ArgumentException($"launcher: {prefix}: devices contains control characters");
        foreach (string part in spec.Split(','))
        {
            string p = part.Trim();
            if (p.Length == 0)
                throw new ArgumentException($"launcher: {prefix}: empty device entry in '{spec}'");
            if (HasParentTraversal(p))
                throw new ArgumentException($"launcher: {prefix}: device path '{p}' contains disallowed '..' path traversal segment");
        }
    }

    private static void ValidateControlPipeName(string name, string prefix)
    {
        if (HasControlChars(name) || name.Length > 128)
            throw new ArgumentException($"launcher: {prefix}: invalid controlPipe '{name}'");
        if (name.IndexOfAny(['\\', '/', ':', '*', '?', '"', '<', '>', '|', ' ']) >= 0)
            throw new ArgumentException($"launcher: {prefix}: controlPipe '{name}' must be a plain pipe name without path separators or spaces");
    }

    public static string NormalizeAndValidateMountPoint(string raw, string context)
    {
        string mp = (raw ?? string.Empty).Trim();
        if (mp.Length == 0)
            return string.Empty;
        if (HasControlChars(mp))
            throw new ArgumentException($"launcher: {context}: contains control characters");
        if (HasParentTraversal(mp))
            throw new ArgumentException($"launcher: {context}: '{mp}' contains disallowed '..' path traversal segment");
        if (mp.IndexOfAny(['*', '?', '"', '<', '>', '|']) >= 0)
            throw new ArgumentException($"launcher: {context}: '{mp}' contains invalid Windows path characters");

        mp = mp.Replace('/', '\\');
        if (mp.Length >= 2 && char.IsAsciiLetter(mp[0]) && mp[1] == ':')
        {
            if (mp.Length == 2 || (mp.Length == 3 && mp[2] == '\\'))
                return char.ToUpperInvariant(mp[0]) + ":";
            if (mp[2] != '\\')
                throw new ArgumentException($"launcher: {context}: '{raw}' must be a drive letter (e.g. M:) or absolute directory path (e.g. C:\\mnt\\btrfs)");
            string cleaned = mp.TrimEnd('\\');
            if (cleaned.Length <= 2)
                throw new ArgumentException($"launcher: {context}: '{raw}' cannot be a bare drive root");
            return char.ToUpperInvariant(cleaned[0]) + cleaned[1..];
        }
        throw new ArgumentException($"launcher: {context}: '{raw}' must be a drive letter (e.g. M:) or absolute directory path (e.g. C:\\mnt\\btrfs)");
    }
}
