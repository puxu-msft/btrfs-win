using System.Diagnostics;
using BtrfsWin.Core.WinFsp;

namespace BtrfsWin.Core.Web;

/// <summary>
/// Manages active WinFsp mount subprocesses across Go / C# / Zig engines using -ready-file / -stop-file,
/// maintaining a 200-line log ring buffer per mount and enforcing graceful unmount on shutdown.
/// </summary>
public sealed class MountManager : IDisposable
{
    private const int MaxLogLines = 200;

    private sealed class ActiveMount
    {
        public required string Id { get; init; }
        public required string VolumeId { get; init; }
        public required string Engine { get; init; }
        public required List<string> Devices { get; init; }
        public required HashSet<string> NormalizedDevices { get; init; }
        public string MountPoint { get; set; } = string.Empty;
        public bool ReadOnly { get; set; }
        public bool RequestedReadOnly { get; init; }
        public string? ReadOnlyReason { get; set; }
        public bool Sync { get; init; }
        public bool Discard { get; init; }
        public string Compress { get; init; } = "none";
        public string VolumeName { get; init; } = string.Empty;
        public string? UncPrefix { get; init; }
        public string? Subvol { get; init; }
        public int Part { get; init; }
        public bool HideDotFiles { get; init; }
        public bool CaseSensitive { get; init; }
        public bool EnableStreams { get; init; } = true;
        public bool EnableAcl { get; init; }
        public string? ControlPipe { get; set; }
        public string Status { get; set; } = "starting";
        public int Pid { get; set; }
        public DateTime StartedAt { get; init; }
        public string? Error { get; set; }
        public Process? Process { get; set; }
        public string? ReadyFile { get; set; }
        public string? StopFile { get; set; }
        public readonly Lock LogLock = new();
        public readonly LinkedList<string> Logs = new();

        public void AppendLog(string line)
        {
            lock (LogLock)
            {
                Logs.AddLast(line);
                while (Logs.Count > MaxLogLines)
                    Logs.RemoveFirst();
            }
        }

        public List<string> SnapshotLogs()
        {
            lock (LogLock)
                return [.. Logs];
        }

        public MountDto ToDto() => new()
        {
            Id = Id,
            VolumeId = VolumeId,
            Engine = Engine,
            Devices = [.. Devices],
            MountPoint = MountPoint,
            ReadOnly = ReadOnly,
            RequestedReadOnly = RequestedReadOnly,
            ReadOnlyReason = ReadOnlyReason,
            Sync = Sync,
            Discard = Discard,
            Compress = Compress,
            VolName = VolumeName,
            UncPrefix = UncPrefix,
            Subvol = Subvol,
            Part = Part,
            HideDotFiles = HideDotFiles,
            CaseSensitive = CaseSensitive,
            EnableStreams = EnableStreams,
            EnableAcl = EnableAcl,
            ControlPipe = string.IsNullOrWhiteSpace(ControlPipe) && !string.IsNullOrWhiteSpace(MountPoint)
                ? WinFspLiveUpgrade.DefaultControlPipeName(MountPoint)
                : ControlPipe,
            Status = Status,
            Pid = Pid,
            StartedAt = StartedAt.ToString("O"),
            Error = Error,
            Logs = SnapshotLogs(),
        };
    }

    private readonly Lock _lock = new();
    private readonly List<ActiveMount> _mounts = [];
    private readonly SystemDiscovery _discovery;
    private readonly string _ipcDir;
    private int _disposed;

    public MountManager(SystemDiscovery discovery, string? ipcDir = null)
    {
        _discovery = discovery;
        _ipcDir = ipcDir ?? Path.Combine(Path.GetTempPath(), "btrfs-win-mounts");
        Directory.CreateDirectory(_ipcDir);
    }

    public List<MountDto> ListMounts()
    {
        lock (_lock)
        {
            RefreshExitedLocked();
            return _mounts.Select(m => m.ToDto()).ToList();
        }
    }

    public MountDto? FindActiveMountForVolume(string volumeId, IReadOnlyList<string> devices)
    {
        var normSet = new HashSet<string>(devices.Select(StateAndJobStore.NormalizeDevicePath), StringComparer.Ordinal);
        lock (_lock)
        {
            RefreshExitedLocked();
            foreach (var m in _mounts)
            {
                if (m.Status is not ("starting" or "mounted" or "stopping"))
                    continue;
                if (string.Equals(m.VolumeId, volumeId, StringComparison.OrdinalIgnoreCase) ||
                    m.NormalizedDevices.Overlaps(normSet))
                {
                    return m.ToDto();
                }
            }
        }
        return null;
    }

    public bool IsVolumeMounted(string volumeId, IReadOnlyList<string> devices) =>
        FindActiveMountForVolume(volumeId, devices) is not null;

    /// <summary>
    /// Internal test hook to simulate an active mounted state for 409 VOLUME_MOUNTED tests without WinFsp driver.
    /// </summary>
    internal string RegisterSimulatedMountForTest(string volumeId, IReadOnlyList<string> devices, string mountPoint, bool readOnly = false, string? controlPipe = null)
    {
        var id = "sim-" + Guid.NewGuid().ToString("N")[..8];
        var m = new ActiveMount
        {
            Id = id,
            VolumeId = volumeId,
            Engine = "csharp",
            Devices = [.. devices],
            NormalizedDevices = new HashSet<string>(devices.Select(StateAndJobStore.NormalizeDevicePath), StringComparer.Ordinal),
            MountPoint = mountPoint,
            ReadOnly = readOnly,
            ControlPipe = controlPipe,
            Status = "mounted",
            Pid = Environment.ProcessId,
            StartedAt = DateTime.UtcNow,
        };
        m.AppendLog($"[simulated] mounted at {mountPoint}");
        lock (_lock)
            _mounts.Add(m);
        return id;
    }

    internal static List<string> BuildMountCliArgs(
        CreateMountRequest req,
        IReadOnlyList<string> devices,
        string mountPoint,
        string compress,
        string volName,
        string? uncPrefix,
        string? subvol,
        string readyFile,
        string stopFile)
    {
        var args = new List<string> { "mount" };
        if (req.ReadOnly) args.Add("-ro");
        if (req.Sync) args.Add("-sync");
        if (req.Discard) args.Add("-discard");
        if (req.HideDotFiles) args.Add("-hide-dot-files");
        if (req.CaseSensitive) args.Add("-case-sensitive");
        if (req.EnableStreams == false) args.Add("-no-streams");
        if (req.EnableAcl) args.Add("-acl");
        if (req.Part > 0)
        {
            args.Add("-part");
            args.Add(req.Part.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }
        if (!string.IsNullOrEmpty(uncPrefix))
        {
            args.Add("-unc");
            args.Add(uncPrefix);
        }
        if (!string.IsNullOrEmpty(subvol))
        {
            args.Add("-subvol");
            args.Add(subvol);
        }
        if (compress != "none")
        {
            args.Add("-compress");
            args.Add(compress);
        }
        if (!string.IsNullOrEmpty(volName))
        {
            args.Add("-volname");
            args.Add(volName);
        }
        if (!string.IsNullOrEmpty(mountPoint))
        {
            args.Add("-control-pipe");
            args.Add(WinFspLiveUpgrade.DefaultControlPipeName(mountPoint));
        }
        args.Add("-ready-file");
        args.Add(readyFile);
        args.Add("-stop-file");
        args.Add(stopFile);
        args.Add(string.Join(',', devices));
        if (!string.IsNullOrEmpty(mountPoint))
            args.Add(mountPoint);
        return args;
    }

    /// <summary>
    /// Serializes the structured mount-ready IPC payload carrying effective access mode and read-only degradation reason
    /// (mount-effective-mode).
    /// </summary>
    public static string FormatReadyFilePayload(string mountPoint, bool effectiveReadOnly, bool requestedReadOnly, string? readOnlyReason)
    {
        var payload = new MountReadyPayload
        {
            MountPoint = mountPoint,
            ReadOnly = effectiveReadOnly,
            RequestedReadOnly = requestedReadOnly,
            ReadOnlyReason = string.IsNullOrWhiteSpace(readOnlyReason) ? null : readOnlyReason,
        };
        return System.Text.Json.JsonSerializer.Serialize(payload, BtrfsWebJsonContext.Default.MountReadyPayload);
    }

    public static bool TryParseReadyFilePayload(
        string raw,
        bool requestedReadOnly,
        out string mountPoint,
        out bool effectiveReadOnly,
        out string? readOnlyReason)
    {
        mountPoint = string.Empty;
        effectiveReadOnly = requestedReadOnly;
        readOnlyReason = null;

        string trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length == 0)
            return false;

        if (trimmed.StartsWith('{'))
        {
            try
            {
                var parsed = System.Text.Json.JsonSerializer.Deserialize(trimmed, BtrfsWebJsonContext.Default.MountReadyPayload);
                if (parsed is null || string.IsNullOrWhiteSpace(parsed.MountPoint))
                    return false;
                mountPoint = parsed.MountPoint.Trim();
                effectiveReadOnly = parsed.ReadOnly;
                readOnlyReason = parsed.ReadOnlyReason;
                return true;
            }
            catch
            {
                return false;
            }
        }

        // Backward compatibility with legacy plain-text ready files from external Go/Zig engines.
        string[] lines = trimmed.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
        if (lines.Length == 0)
            return false;
        mountPoint = lines[0].Trim();
        for (int i = 1; i < lines.Length; i++)
        {
            string l = lines[i].Trim();
            if (l.StartsWith("readOnly=", StringComparison.OrdinalIgnoreCase) &&
                bool.TryParse(l["readOnly=".Length..].Trim(), out bool roVal))
            {
                effectiveReadOnly = roVal;
            }
            else if (l.StartsWith("readOnlyReason=", StringComparison.OrdinalIgnoreCase))
            {
                readOnlyReason = l["readOnlyReason=".Length..].Trim();
            }
        }
        return !string.IsNullOrEmpty(mountPoint);
    }

    public MountDto MountVolume(VolumeRecord vol, CreateMountRequest req)
    {
        string engine = string.IsNullOrWhiteSpace(req.Engine) ? "csharp" : req.Engine.Trim().ToLowerInvariant();
        string? exePath = _discovery.FindEngineExecutable(engine);
        if (string.IsNullOrEmpty(exePath) || !File.Exists(exePath))
            throw new HttpBadRequestException(400, $"Engine '{engine}' executable not found on this machine", "ENGINE_UNAVAILABLE");

        string? uncPrefix = string.IsNullOrWhiteSpace(req.UncPrefix) ? null : req.UncPrefix.Trim();
        string? subvol = string.IsNullOrWhiteSpace(req.Subvol) ? null : req.Subvol.Trim();

        string mountPoint;
        if (!string.IsNullOrWhiteSpace(req.MountPoint))
        {
            mountPoint = req.MountPoint.Trim();
        }
        else if (uncPrefix is not null)
        {
            mountPoint = string.Empty; // UNC-only mount without allocating a drive letter
        }
        else
        {
            mountPoint = SystemDiscovery.GetFreeDriveLetters().FirstOrDefault()
                ?? throw new HttpBadRequestException(400, "No free drive letters available");
        }

        string id = Guid.NewGuid().ToString("N")[..12];
        string readyFile = Path.Combine(_ipcDir, $"{id}.ready");
        string stopFile = Path.Combine(_ipcDir, $"{id}.stop");
        TryDeleteFile(readyFile);
        TryDeleteFile(stopFile);

        string compress = string.IsNullOrWhiteSpace(req.Compress) ? "none" : req.Compress.Trim().ToLowerInvariant();
        string volName = !string.IsNullOrWhiteSpace(req.VolName)
            ? req.VolName.Trim()
            : (!string.IsNullOrWhiteSpace(req.VolumeName) ? req.VolumeName.Trim() : vol.Name);

        var normSet = new HashSet<string>(vol.Devices.Select(StateAndJobStore.NormalizeDevicePath), StringComparer.Ordinal);
        var active = new ActiveMount
        {
            Id = id,
            VolumeId = vol.Id,
            Engine = engine,
            Devices = [.. vol.Devices],
            NormalizedDevices = normSet,
            MountPoint = string.IsNullOrEmpty(mountPoint) && uncPrefix is not null ? @"\\" + uncPrefix.TrimStart('\\') : mountPoint,
            ReadOnly = req.ReadOnly,
            RequestedReadOnly = req.ReadOnly,
            Sync = req.Sync,
            Discard = req.Discard,
            Compress = compress,
            VolumeName = volName,
            UncPrefix = uncPrefix,
            Subvol = subvol,
            Part = req.Part,
            HideDotFiles = req.HideDotFiles,
            CaseSensitive = req.CaseSensitive,
            EnableStreams = req.EnableStreams ?? true,
            EnableAcl = req.EnableAcl,
            Status = "starting",
            StartedAt = DateTime.UtcNow,
            ReadyFile = readyFile,
            StopFile = stopFile,
        };

        // Atomically reserve mount slot BEFORE spawning subprocess (prevents concurrent mount/offline-write races!).
        lock (_lock)
        {
            RefreshExitedLocked();
            foreach (var existing in _mounts)
            {
                if (existing.Status is not ("starting" or "mounted" or "stopping"))
                    continue;
                if (string.Equals(existing.VolumeId, vol.Id, StringComparison.OrdinalIgnoreCase) ||
                    existing.NormalizedDevices.Overlaps(normSet))
                {
                    throw new HttpBadRequestException(
                        409,
                        $"Volume '{vol.Name}' is already mounted at {existing.MountPoint} (mountId={existing.Id})",
                        "VOLUME_MOUNTED",
                        mountId: existing.Id,
                        canUnmount: existing.Status is "mounted" or "starting");
                }
            }
            _mounts.Add(active);
        }

        var psi = new ProcessStartInfo
        {
            FileName = exePath,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (string arg in BuildMountCliArgs(req, vol.Devices, mountPoint, compress, volName, uncPrefix, subvol, readyFile, stopFile))
            psi.ArgumentList.Add(arg);

        Process proc;
        try
        {
            proc = Process.Start(psi)
                ?? throw new InvalidOperationException($"Failed to start mount process '{exePath}'");
        }
        catch (Exception ex)
        {
            lock (_lock)
            {
                active.Status = "error";
                active.Error = ex.Message;
            }
            throw;
        }

        active.Process = proc;
        active.Pid = proc.Id;

        proc.OutputDataReceived += (_, e) => { if (e.Data is not null) active.AppendLog(e.Data); };
        proc.ErrorDataReceived += (_, e) => { if (e.Data is not null) active.AppendLog("[stderr] " + e.Data); };
        proc.BeginOutputReadLine();
        proc.BeginErrorReadLine();

        // Wait up to 15s for -ready-file or early process termination.
        var deadline = DateTime.UtcNow.AddSeconds(15);
        while (DateTime.UtcNow < deadline)
        {
            if (File.Exists(readyFile))
            {
                string rawReady = File.ReadAllText(readyFile);
                if (!TryParseReadyFilePayload(rawReady, req.ReadOnly, out string effectiveMp, out bool effectiveRo, out string? roReason))
                {
                    StopActiveMount(active, throwOnFailure: false, forceKillOnTimeout: true);
                    throw new InvalidOperationException($"Mount process wrote malformed ready payload: '{rawReady.Trim()}'");
                }
                lock (_lock)
                {
                    if (!string.IsNullOrEmpty(effectiveMp))
                        active.MountPoint = effectiveMp;
                    active.ReadOnly = effectiveRo;
                    active.ReadOnlyReason = roReason;
                    active.Status = "mounted";
                }
                return active.ToDto();
            }
            if (proc.HasExited)
            {
                Thread.Sleep(50);
                string logs = string.Join('\n', active.SnapshotLogs());
                lock (_lock)
                {
                    active.Status = "error";
                    active.Error = $"Mount process exited early with code {proc.ExitCode}: {logs}";
                }
                TryDeleteFile(readyFile);
                TryDeleteFile(stopFile);
                throw new InvalidOperationException(active.Error);
            }
            Thread.Sleep(40);
        }

        // Timed out waiting for ready file -> stop process and report timeout.
        StopActiveMount(active, throwOnFailure: false, forceKillOnTimeout: true);
        throw new TimeoutException($"Timed out waiting for '{engine}' mount at '{mountPoint}' to become ready");
    }

    public MountDto Unmount(string mountId, bool force = false)
    {
        ActiveMount? target;
        lock (_lock)
        {
            target = _mounts.FirstOrDefault(m => string.Equals(m.Id, mountId, StringComparison.OrdinalIgnoreCase));
        }
        if (target is null)
            throw new HttpBadRequestException(404, $"Mount '{mountId}' not found", "MOUNT_NOT_FOUND");

        StopActiveMount(target, throwOnFailure: true, forceKillOnTimeout: force);
        return target.ToDto();
    }

    public void StopAll()
    {
        List<ActiveMount> snapshot;
        lock (_lock)
            snapshot = [.. _mounts];
        foreach (var m in snapshot)
        {
            if (m.Status is "starting" or "mounted" or "stopping")
            {
                try { StopActiveMount(m, throwOnFailure: false, forceKillOnTimeout: true); }
                catch { }
            }
        }
    }

    /// <summary>
    /// Stops an active mount cleanly and verifies subprocess exit code == 0 (unmount-durability).
    /// Never marks a mount "stopped" after a flush failure, non-zero exit, or forced kill!
    /// </summary>
    private void StopActiveMount(ActiveMount m, bool throwOnFailure, bool forceKillOnTimeout)
    {
        lock (_lock)
        {
            if (m.Status == "stopped")
                return;
            m.Status = "stopping";
        }

        if (m.Process is null)
        {
            lock (_lock)
                m.Status = "stopped";
            return;
        }

        if (!m.Process.HasExited)
        {
            try
            {
                if (!string.IsNullOrEmpty(m.StopFile))
                    File.WriteAllText(m.StopFile, "stop\n");
            }
            catch (Exception ex)
            {
                lock (_lock)
                {
                    m.Status = "error";
                    m.Error = $"Failed to signal unmount stop-file: {ex.Message}";
                }
                if (throwOnFailure)
                    throw new HttpBadRequestException(500, m.Error, "UNMOUNT_SIGNAL_FAILED");
                return;
            }

            if (!m.Process.WaitForExit(15_000))
            {
                if (!forceKillOnTimeout)
                {
                    lock (_lock)
                    {
                        m.Error = "Mount process did not exit cleanly within 15s; volume lease retained. Pass force=true only for unsafe forced termination.";
                    }
                    if (throwOnFailure)
                        throw new HttpBadRequestException(504, m.Error, "UNMOUNT_TIMEOUT");
                    return;
                }

                try { m.Process.Kill(entireProcessTree: true); } catch { }
                bool exitedAfterKill = m.Process.WaitForExit(3000);
                TryDeleteFile(m.ReadyFile);
                TryDeleteFile(m.StopFile);
                lock (_lock)
                {
                    m.Status = exitedAfterKill ? "unclean" : "error";
                    m.Error = exitedAfterKill
                        ? "Mount process was forcibly terminated after unmount timeout; data durability is NOT guaranteed."
                        : "Mount process could not be terminated after unmount timeout.";
                }
                if (throwOnFailure)
                    throw new HttpBadRequestException(500, m.Error, "UNMOUNT_FORCED_UNCLEAN");
                return;
            }
        }

        int exitCode = m.Process.ExitCode;
        TryDeleteFile(m.ReadyFile);
        TryDeleteFile(m.StopFile);

        if (exitCode != 0)
        {
            string logs = string.Join('\n', m.SnapshotLogs());
            lock (_lock)
            {
                m.Status = "error";
                m.Error = $"Mount process exited uncleanly during unmount with code {exitCode}: {logs}";
            }
            if (throwOnFailure)
                throw new HttpBadRequestException(500, m.Error, "UNMOUNT_FAILED");
            return;
        }

        lock (_lock)
        {
            m.Status = "stopped";
            m.Error = null;
        }
    }

    private void RefreshExitedLocked()
    {
        foreach (var m in _mounts)
        {
            if (m.Process is not null && m.Status is "mounted" or "starting" && m.Process.HasExited)
            {
                m.Status = m.Process.ExitCode == 0 ? "stopped" : "error";
                if (m.Process.ExitCode != 0 && string.IsNullOrEmpty(m.Error))
                    m.Error = $"Mount process exited unexpectedly with code {m.Process.ExitCode}";
                TryDeleteFile(m.ReadyFile);
                TryDeleteFile(m.StopFile);
            }
        }
    }

    private static void TryDeleteFile(string? p)
    {
        if (string.IsNullOrEmpty(p)) return;
        try { if (File.Exists(p)) File.Delete(p); } catch { }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;
        StopAll();
        lock (_lock)
        {
            foreach (var m in _mounts)
            {
                try { m.Process?.Dispose(); } catch { }
            }
        }
    }
}
