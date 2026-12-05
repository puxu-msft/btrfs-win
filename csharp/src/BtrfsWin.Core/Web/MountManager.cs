using System.Diagnostics;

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
        public required string MountPoint { get; set; }
        public bool ReadOnly { get; init; }
        public bool Sync { get; init; }
        public bool Discard { get; init; }
        public string Compress { get; init; } = "none";
        public string VolumeName { get; init; } = string.Empty;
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
            Sync = Sync,
            Discard = Discard,
            Compress = Compress,
            VolName = VolumeName,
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
    internal string RegisterSimulatedMountForTest(string volumeId, IReadOnlyList<string> devices, string mountPoint, bool readOnly = false)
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
            Status = "mounted",
            Pid = Environment.ProcessId,
            StartedAt = DateTime.UtcNow,
        };
        m.AppendLog($"[simulated] mounted at {mountPoint}");
        lock (_lock)
            _mounts.Add(m);
        return id;
    }

    public MountDto MountVolume(VolumeRecord vol, CreateMountRequest req)
    {
        if (IsVolumeMounted(vol.Id, vol.Devices))
            throw new HttpBadRequestException(409, $"Volume '{vol.Name}' is already mounted", "VOLUME_MOUNTED");

        string engine = string.IsNullOrWhiteSpace(req.Engine) ? "csharp" : req.Engine.Trim().ToLowerInvariant();
        string? exePath = _discovery.FindEngineExecutable(engine);
        if (string.IsNullOrEmpty(exePath) || !File.Exists(exePath))
            throw new HttpBadRequestException(400, $"Engine '{engine}' executable not found on this machine", "ENGINE_UNAVAILABLE");

        string mountPoint = string.IsNullOrWhiteSpace(req.MountPoint)
            ? (SystemDiscovery.GetFreeDriveLetters().FirstOrDefault() ?? throw new HttpBadRequestException(400, "No free drive letters available"))
            : req.MountPoint.Trim();

        string id = Guid.NewGuid().ToString("N")[..12];
        string readyFile = Path.Combine(_ipcDir, $"{id}.ready");
        string stopFile = Path.Combine(_ipcDir, $"{id}.stop");
        TryDeleteFile(readyFile);
        TryDeleteFile(stopFile);

        string compress = string.IsNullOrWhiteSpace(req.Compress) ? "none" : req.Compress.Trim().ToLowerInvariant();
        string volName = !string.IsNullOrWhiteSpace(req.VolName)
            ? req.VolName.Trim()
            : (!string.IsNullOrWhiteSpace(req.VolumeName) ? req.VolumeName.Trim() : vol.Name);

        var psi = new ProcessStartInfo
        {
            FileName = exePath,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        psi.ArgumentList.Add("mount");
        if (req.ReadOnly) psi.ArgumentList.Add("-ro");
        if (req.Sync) psi.ArgumentList.Add("-sync");
        if (req.Discard) psi.ArgumentList.Add("-discard");
        if (compress != "none")
        {
            psi.ArgumentList.Add("-compress");
            psi.ArgumentList.Add(compress);
        }
        if (!string.IsNullOrEmpty(volName))
        {
            psi.ArgumentList.Add("-volname");
            psi.ArgumentList.Add(volName);
        }
        psi.ArgumentList.Add("-ready-file");
        psi.ArgumentList.Add(readyFile);
        psi.ArgumentList.Add("-stop-file");
        psi.ArgumentList.Add(stopFile);
        psi.ArgumentList.Add(string.Join(',', vol.Devices));
        psi.ArgumentList.Add(mountPoint);

        var active = new ActiveMount
        {
            Id = id,
            VolumeId = vol.Id,
            Engine = engine,
            Devices = [.. vol.Devices],
            NormalizedDevices = new HashSet<string>(vol.Devices.Select(StateAndJobStore.NormalizeDevicePath), StringComparer.Ordinal),
            MountPoint = mountPoint,
            ReadOnly = req.ReadOnly,
            Sync = req.Sync,
            Discard = req.Discard,
            Compress = compress,
            VolumeName = volName,
            Status = "starting",
            StartedAt = DateTime.UtcNow,
            ReadyFile = readyFile,
            StopFile = stopFile,
        };

        var proc = Process.Start(psi)
            ?? throw new InvalidOperationException($"Failed to start mount process '{exePath}'");
        active.Process = proc;
        active.Pid = proc.Id;

        proc.OutputDataReceived += (_, e) => { if (e.Data is not null) active.AppendLog(e.Data); };
        proc.ErrorDataReceived += (_, e) => { if (e.Data is not null) active.AppendLog("[stderr] " + e.Data); };
        proc.BeginOutputReadLine();
        proc.BeginErrorReadLine();

        lock (_lock)
            _mounts.Add(active);

        // Wait up to 15s for -ready-file or early process termination.
        var deadline = DateTime.UtcNow.AddSeconds(15);
        while (DateTime.UtcNow < deadline)
        {
            if (File.Exists(readyFile))
            {
                string effectiveMp = File.ReadAllText(readyFile).Trim();
                lock (_lock)
                {
                    if (!string.IsNullOrEmpty(effectiveMp))
                        active.MountPoint = effectiveMp;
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

        // Timed out waiting for ready file -> stop process cleanly.
        StopActiveMount(active);
        throw new TimeoutException($"Timed out waiting for '{engine}' mount at '{mountPoint}' to become ready");
    }

    public MountDto Unmount(string mountId)
    {
        ActiveMount? target;
        lock (_lock)
        {
            target = _mounts.FirstOrDefault(m => string.Equals(m.Id, mountId, StringComparison.OrdinalIgnoreCase));
        }
        if (target is null)
            throw new HttpBadRequestException(404, $"Mount '{mountId}' not found", "MOUNT_NOT_FOUND");

        StopActiveMount(target);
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
                StopActiveMount(m);
        }
    }

    private void StopActiveMount(ActiveMount m)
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

        try
        {
            if (!m.Process.HasExited)
            {
                if (!string.IsNullOrEmpty(m.StopFile))
                    File.WriteAllText(m.StopFile, "stop\n");
                if (!m.Process.WaitForExit(8000))
                {
                    try { m.Process.Kill(entireProcessTree: true); } catch { }
                    m.Process.WaitForExit(2000);
                }
            }
        }
        catch { }
        finally
        {
            TryDeleteFile(m.ReadyFile);
            TryDeleteFile(m.StopFile);
            lock (_lock)
                m.Status = "stopped";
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
