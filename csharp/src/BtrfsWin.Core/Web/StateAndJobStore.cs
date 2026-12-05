using System.Text.Json;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Web;

/// <summary>
/// Thread-safe persistent JSON volume registry and bounded in-memory job log store.
/// </summary>
public sealed class StateAndJobStore
{
    private const int MaxJobs = 200;

    private readonly Lock _stateLock = new();
    private readonly Lock _jobsLock = new();
    private readonly string _stateFilePath;
    private readonly List<VolumeRecord> _volumes = [];
    private readonly LinkedList<JobRecord> _jobs = new();

    public string StateFilePath => _stateFilePath;

    public StateAndJobStore(string? stateFilePath = null)
    {
        _stateFilePath = string.IsNullOrWhiteSpace(stateFilePath)
            ? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "btrfs-win",
                "state.json")
            : Path.GetFullPath(stateFilePath);
        LoadState();
    }

    private void LoadState()
    {
        lock (_stateLock)
        {
            _volumes.Clear();
            if (!File.Exists(_stateFilePath))
                return;
            try
            {
                string json = File.ReadAllText(_stateFilePath);
                var parsed = JsonSerializer.Deserialize(json, BtrfsWebJsonContext.Default.PersistedControlPlaneState);
                if (parsed?.Volumes is not null)
                    _volumes.AddRange(parsed.Volumes);
            }
            catch
            {
                // Corrupt state file -> start cleanly without crashing server startup.
            }
        }
    }

    private void SaveStateLocked()
    {
        string? dir = Path.GetDirectoryName(_stateFilePath);
        if (!string.IsNullOrEmpty(dir))
            Directory.CreateDirectory(dir);
        var state = new PersistedControlPlaneState { Volumes = new List<VolumeRecord>(_volumes) };
        string json = JsonSerializer.Serialize(state, BtrfsWebJsonContext.Default.PersistedControlPlaneState);
        string tmp = _stateFilePath + ".tmp";
        File.WriteAllText(tmp, json);
        File.Move(tmp, _stateFilePath, overwrite: true);
    }

    public List<VolumeRecord> ListVolumes()
    {
        lock (_stateLock)
            return [.. _volumes];
    }

    public VolumeRecord? GetVolume(string id)
    {
        lock (_stateLock)
            return _volumes.FirstOrDefault(v => string.Equals(v.Id, id, StringComparison.OrdinalIgnoreCase));
    }

    public VolumeRecord UpsertVolume(VolumeRecord record)
    {
        lock (_stateLock)
        {
            string normDevs = NormalizeDeviceKey(record.Devices);
            int idx = _volumes.FindIndex(v =>
                v.Id == record.Id ||
                (!string.IsNullOrEmpty(record.Fsid) && v.Fsid == record.Fsid && NormalizeDeviceKey(v.Devices) == normDevs) ||
                NormalizeDeviceKey(v.Devices) == normDevs);

            if (idx >= 0)
            {
                var existing = _volumes[idx];
                existing.Name = string.IsNullOrWhiteSpace(record.Name) ? existing.Name : record.Name;
                existing.Kind = record.Kind;
                existing.Devices = record.Devices;
                existing.Fsid = record.Fsid;
                existing.Label = record.Label;
                existing.NumDevices = record.NumDevices;
                existing.TotalBytes = record.TotalBytes;
                existing.UpdatedAt = DateTime.UtcNow;
                SaveStateLocked();
                return existing;
            }

            _volumes.Add(record);
            SaveStateLocked();
            return record;
        }
    }

    public bool RemoveVolume(string id, out VolumeRecord? removed)
    {
        lock (_stateLock)
        {
            int idx = _volumes.FindIndex(v => string.Equals(v.Id, id, StringComparison.OrdinalIgnoreCase));
            if (idx < 0)
            {
                removed = null;
                return false;
            }
            removed = _volumes[idx];
            _volumes.RemoveAt(idx);
            SaveStateLocked();
            return true;
        }
    }

    public static string NormalizeDevicePath(string p) =>
        BlockDeviceFactory.IsRawDevicePath(p) ? p.Trim().ToUpperInvariant() : Path.GetFullPath(p.Trim()).ToUpperInvariant();

    public static string NormalizeDeviceKey(IEnumerable<string> devices) =>
        string.Join('|', devices.Select(NormalizeDevicePath).Order(StringComparer.Ordinal));

    public JobRecord StartJob(string action, string? volumeId, string engine)
    {
        var now = DateTime.UtcNow;
        var job = new JobRecord
        {
            Id = Guid.NewGuid().ToString("N")[..12],
            Time = now.ToString("O"),
            Action = action,
            VolumeId = volumeId ?? string.Empty,
            Engine = engine,
            Status = "running",
            StartedAtUtc = now,
        };
        lock (_jobsLock)
        {
            _jobs.AddFirst(job);
            while (_jobs.Count > MaxJobs)
                _jobs.RemoveLast();
        }
        return job;
    }

    public void CompleteJob(JobRecord job, string? summary, string? output = null)
    {
        lock (_jobsLock)
        {
            job.Status = "ok";
            job.DurationMs = Math.Max(0, (long)(DateTime.UtcNow - job.StartedAtUtc).TotalMilliseconds);
            job.Summary = summary ?? string.Empty;
            job.Output = TruncateLog(output) ?? string.Empty;
        }
    }

    public void FailJob(JobRecord job, string error, string? output = null)
    {
        lock (_jobsLock)
        {
            job.Status = "error";
            job.DurationMs = Math.Max(0, (long)(DateTime.UtcNow - job.StartedAtUtc).TotalMilliseconds);
            job.Summary = error;
            job.Output = TruncateLog(string.IsNullOrEmpty(output) ? error : output) ?? string.Empty;
        }
    }

    public List<JobRecord> ListJobs()
    {
        lock (_jobsLock)
        {
            var copy = new List<JobRecord>(_jobs.Count);
            foreach (var j in _jobs)
            {
                copy.Add(new JobRecord
                {
                    Id = j.Id,
                    Time = j.Time,
                    Action = j.Action,
                    VolumeId = j.VolumeId,
                    Engine = j.Engine,
                    Status = j.Status,
                    DurationMs = j.DurationMs,
                    Summary = j.Summary,
                    Output = j.Output,
                });
            }
            return copy;
        }
    }

    private static string? TruncateLog(string? s)
    {
        if (string.IsNullOrEmpty(s) || s.Length <= 8192)
            return s;
        return s[^8192..];
    }
}
