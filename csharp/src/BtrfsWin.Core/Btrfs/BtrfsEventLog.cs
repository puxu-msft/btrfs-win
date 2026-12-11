using System.Buffers;
using System.Diagnostics;
using System.Text.Json;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Low-frequency, AOT-safe (zero-reflection) JSONL structured event logger.
/// When not configured (null), callers perform only a single null check with zero allocations and zero file I/O.
/// </summary>
public sealed class BtrfsEventLog
{
    public static readonly TimeSpan DefaultThrottleInterval = TimeSpan.FromSeconds(5);

    private readonly string _path;
    private readonly Lock _writeLock = new();
    private readonly long _throttleTicks;
    private readonly double _slowCommitTotalMs;
    private readonly double _slowCommitPreSbSyncMs;
    private readonly int _highConvergenceIters;

    private long _lastSlowCommitTicks;
    private long _suppressedSlowCommits;
    private long _lastHighIterTicks;
    private long _suppressedHighIters;
    private bool _dirEnsured;

    public string FilePath => _path;
    public double SlowCommitTotalMs => _slowCommitTotalMs;
    public double SlowCommitPreSbSyncMs => _slowCommitPreSbSyncMs;
    public int HighConvergenceIters => _highConvergenceIters;

    public BtrfsEventLog(
        string path,
        TimeSpan? throttleInterval = null,
        double slowCommitTotalMs = 1000.0,
        double slowCommitPreSbSyncMs = 500.0,
        int highConvergenceIters = 8)
    {
        if (string.IsNullOrWhiteSpace(path))
            throw new ArgumentException("Event log path must not be empty.", nameof(path));
        _path = Path.GetFullPath(path);
        var interval = throttleInterval ?? DefaultThrottleInterval;
        _throttleTicks = interval <= TimeSpan.Zero
            ? 0L
            : (long)(interval.TotalSeconds * Stopwatch.Frequency);
        _slowCommitTotalMs = slowCommitTotalMs;
        _slowCommitPreSbSyncMs = slowCommitPreSbSyncMs;
        _highConvergenceIters = Math.Max(1, highConvergenceIters);
    }

    public static BtrfsEventLog? TryCreate(string? path)
    {
        if (string.IsNullOrWhiteSpace(path))
            return null;
        return new BtrfsEventLog(path);
    }

    public void WriteEvent(string eventName, Action<Utf8JsonWriter> writeFields)
    {
        try
        {
            var buf = new ArrayBufferWriter<byte>(512);
            using (var w = new Utf8JsonWriter(buf, new JsonWriterOptions { Indented = false }))
            {
                w.WriteStartObject();
                w.WriteString("ts_utc", DateTime.UtcNow.ToString("O"));
                w.WriteString("event", eventName);
                w.WriteNumber("pid", Environment.ProcessId);
                writeFields(w);
                w.WriteEndObject();
            }
            buf.Write("\n"u8);

            lock (_writeLock)
            {
                if (!_dirEnsured)
                {
                    string? dir = Path.GetDirectoryName(_path);
                    if (!string.IsNullOrEmpty(dir))
                        Directory.CreateDirectory(dir);
                    _dirEnsured = true;
                }
                using var fs = new FileStream(_path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite);
                fs.Write(buf.WrittenSpan);
            }
        }
        catch
        {
            // Observability writes must never disrupt filesystem operations.
        }
    }

    public void LogSpaceAllocatorInitialized(
        string source,
        int bgCount,
        long nodesRead,
        double durationMs,
        bool fallback,
        string? fallbackReason)
    {
        WriteEvent("space_allocator_initialized", w =>
        {
            w.WriteString("source", source);
            w.WriteNumber("bg_count", bgCount);
            w.WriteNumber("nodes_read", nodesRead);
            w.WriteNumber("duration_ms", Math.Round(durationMs, 3));
            w.WriteBoolean("fallback", fallback);
            if (!string.IsNullOrEmpty(fallbackReason))
                w.WriteString("fallback_reason", fallbackReason);
        });
    }

    public void LogSlowCommitIfExceeded(
        WritebackTrigger trigger,
        long dirtyBytes,
        int files,
        int iters,
        double totalMs,
        double convergeMs,
        double treeWriteMs,
        double preSbSyncMs,
        double sbWriteMs,
        double postSbSyncMs,
        int dirtyNodes,
        long delayedRefs)
    {
        if (totalMs < _slowCommitTotalMs && preSbSyncMs < _slowCommitPreSbSyncMs)
            return;

        if (!TryAcquireThrottleSlot(ref _lastSlowCommitTicks, ref _suppressedSlowCommits, out long suppressed))
            return;

        WriteEvent("slow_commit", w =>
        {
            w.WriteString("trigger", trigger.ToString());
            w.WriteNumber("dirty_bytes", dirtyBytes);
            w.WriteNumber("files", files);
            w.WriteNumber("iters", iters);
            w.WriteNumber("total_ms", Math.Round(totalMs, 3));
            w.WriteNumber("converge_ms", Math.Round(convergeMs, 3));
            w.WriteNumber("tree_write_ms", Math.Round(treeWriteMs, 3));
            w.WriteNumber("pre_sb_sync_ms", Math.Round(preSbSyncMs, 3));
            w.WriteNumber("sb_write_ms", Math.Round(sbWriteMs, 3));
            w.WriteNumber("post_sb_sync_ms", Math.Round(postSbSyncMs, 3));
            w.WriteNumber("dirty_nodes", dirtyNodes);
            w.WriteNumber("delayed_refs", delayedRefs);
            if (suppressed > 0)
                w.WriteNumber("suppressed_since_last", suppressed);
        });
    }

    public void LogConvergenceHighItersIfExceeded(
        int iters,
        int dirtyNodes,
        long delayedRefs,
        int bgCount,
        IReadOnlyList<string> iterTrace)
    {
        if (iters < _highConvergenceIters)
            return;

        if (!TryAcquireThrottleSlot(ref _lastHighIterTicks, ref _suppressedHighIters, out long suppressed))
            return;

        WriteEvent("convergence_high_iters", w =>
        {
            w.WriteNumber("iters", iters);
            w.WriteNumber("dirty_nodes", dirtyNodes);
            w.WriteNumber("delayed_refs", delayedRefs);
            w.WriteNumber("bg_count", bgCount);
            if (suppressed > 0)
                w.WriteNumber("suppressed_since_last", suppressed);
            w.WriteStartArray("trace");
            int start = Math.Max(0, iterTrace.Count - 12);
            for (int i = start; i < iterTrace.Count; i++)
                w.WriteStringValue(iterTrace[i]);
            w.WriteEndArray();
        });
    }

    public void LogStickyWriteError(Exception ex)
    {
        WriteEvent("sticky_write_error", w =>
        {
            w.WriteString("error_type", ex.GetType().Name);
            w.WriteString("message", ex.Message);
        });
    }

    public void LogForcedReadOnly(string reason)
    {
        WriteEvent("forced_readonly", w =>
        {
            w.WriteString("reason", reason);
        });
    }

    public void LogMaintenanceStarted(string taskId, string taskType, string source, bool repair, string? dconvert, string? mconvert, int? dusage)
    {
        WriteEvent("maintenance_started", w =>
        {
            w.WriteString("task_id", taskId);
            w.WriteString("type", taskType);
            w.WriteString("source", source);
            if (taskType == OnlineMaintenanceManager.TypeScrub)
                w.WriteBoolean("repair", repair);
            if (!string.IsNullOrEmpty(dconvert))
                w.WriteString("dconvert", dconvert);
            if (!string.IsNullOrEmpty(mconvert))
                w.WriteString("mconvert", mconvert);
            if (dusage.HasValue)
                w.WriteNumber("dusage", dusage.Value);
        });
    }

    public void LogMaintenanceCompleted(string taskId, string taskType, string state, double durationMs, ulong bytesProcessed, string summary, string? errMsg)
    {
        WriteEvent("maintenance_completed", w =>
        {
            w.WriteString("task_id", taskId);
            w.WriteString("type", taskType);
            w.WriteString("state", state);
            w.WriteNumber("duration_ms", Math.Round(durationMs, 3));
            w.WriteNumber("bytes_processed", bytesProcessed);
            w.WriteString("summary", summary);
            if (!string.IsNullOrEmpty(errMsg))
                w.WriteString("error", errMsg);
        });
    }

    public void LogMaintenanceRejected(string taskType, string source, string reason)
    {
        WriteEvent("maintenance_rejected", w =>
        {
            w.WriteString("type", taskType);
            w.WriteString("source", source);
            w.WriteString("reason", reason);
        });
    }

    public void LogDegradedMount(bool readOnly, bool degradedRw, ulong expectedDevices, int presentDevices, IReadOnlyList<ulong> missingDevIds)
    {
        WriteEvent("degraded_mount", w =>
        {
            w.WriteBoolean("degraded", true);
            w.WriteBoolean("read_only", readOnly);
            w.WriteBoolean("degraded_rw", degradedRw);
            w.WriteNumber("expected_devices", expectedDevices);
            w.WriteNumber("present_devices", presentDevices);
            w.WriteStartArray("missing_dev_ids");
            for (int i = 0; i < missingDevIds.Count; i++)
                w.WriteNumberValue(missingDevIds[i]);
            w.WriteEndArray();
        });
    }

    public void LogDeviceLifecycleOp(string eventName, Action<Utf8JsonWriter> writeFields) =>
        WriteEvent(eventName, writeFields);

    public void LogZonedZoneReset(ulong devId, ulong zoneStart, ulong zoneIndex, string reason)
    {
        WriteEvent("zoned_zone_reset", w =>
        {
            w.WriteNumber("devid", devId);
            w.WriteNumber("zone_start", zoneStart);
            w.WriteNumber("zone_index", zoneIndex);
            w.WriteString("reason", reason);
        });
    }

    public void LogZonedWpError(ulong devId, ulong offset, ulong expectedWp, ulong length, string message)
    {
        WriteEvent("zoned_wp_error", w =>
        {
            w.WriteNumber("devid", devId);
            w.WriteNumber("offset", offset);
            w.WriteNumber("expected_wp", expectedWp);
            w.WriteNumber("length", length);
            w.WriteString("message", message);
        });
    }

    private bool TryAcquireThrottleSlot(ref long lastTicksField, ref long suppressedField, out long suppressed)
    {
        if (_throttleTicks <= 0)
        {
            suppressed = Interlocked.Exchange(ref suppressedField, 0);
            return true;
        }

        long now = Stopwatch.GetTimestamp();
        while (true)
        {
            long prev = Volatile.Read(ref lastTicksField);
            if (prev != 0 && (now - prev) < _throttleTicks)
            {
                Interlocked.Increment(ref suppressedField);
                suppressed = 0;
                return false;
            }
            if (Interlocked.CompareExchange(ref lastTicksField, now, prev) == prev)
            {
                suppressed = Interlocked.Exchange(ref suppressedField, 0);
                return true;
            }
        }
    }
}
