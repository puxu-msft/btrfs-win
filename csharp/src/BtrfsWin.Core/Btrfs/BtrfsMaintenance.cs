using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BtrfsWin.Core.Btrfs;

public struct WinBtrfsBalanceOptsRecord
{
    public ulong Flags;
    public ulong Profiles;
    public ulong DevId;
    public ulong DRangeStart;
    public ulong DRangeEnd;
    public ulong VRangeStart;
    public ulong VRangeEnd;
    public ulong LimitStart;
    public ulong LimitEnd;
    public ushort StripesStart;
    public ushort StripesEnd;
    public byte UsageStart;
    public byte UsageEnd;
    public ulong Convert;
}

public sealed class MaintenanceStartRequest
{
    public string Type { get; set; } = string.Empty;
    public bool Repair { get; set; }
    public string? Dconvert { get; set; }
    public string? Mconvert { get; set; }
    public int? Dusage { get; set; }
    public bool? BalanceData { get; set; }
    public bool? BalanceMeta { get; set; }
    [JsonIgnore]
    public WinBtrfsBalanceOptsRecord[]? RawWinBtrfsOpts { get; set; }
}

public sealed class MaintenanceFilterRequest
{
    public string? Type { get; set; }
}

public sealed class ScrubStatusDetail
{
    public bool Repair { get; set; }
    public int TreeBlocksChecked { get; set; }
    public int TreeReplicasChecked { get; set; }
    public int DataExtentsChecked { get; set; }
    public long DataSectorsChecked { get; set; }
    public int MetadataErrors { get; set; }
    public int DataErrors { get; set; }
    public int ParityErrors { get; set; }
    public int ParityRepaired { get; set; }
    public int Repaired { get; set; }
    public int Unrepairable { get; set; }
    public ulong BytesScrubbed { get; set; }

    public ScrubStatusDetail Clone() => (ScrubStatusDetail)MemberwiseClone();
}

public sealed class BalanceStatusDetail
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Dconvert { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Mconvert { get; set; }
    public int Dusage { get; set; } = 100;
    public int DataChunksRelocated { get; set; }
    public int MetaChunksRelocated { get; set; }
    public int ExtentsMoved { get; set; }
    public int ChunksRemoved { get; set; }

    public BalanceStatusDetail Clone() => (BalanceStatusDetail)MemberwiseClone();
}

public sealed class DiscardStatusDetail
{
    public int DevicesProcessed { get; set; }
    public int RangesDiscarded { get; set; }
    public ulong BytesDiscarded { get; set; }

    public DiscardStatusDetail Clone() => (DiscardStatusDetail)MemberwiseClone();
}

public sealed class MaintenanceStatus
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? TaskId { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Type { get; set; }
    public string State { get; set; } = OnlineMaintenanceManager.StateIdle;
    public bool Online { get; set; } = true;
    public bool ReadOnly { get; set; }
    public bool Repair { get; set; }
    public bool CancelRequested { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? StartedAt { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? FinishedAt { get; set; }
    public long DurationMs { get; set; }
    public ulong TotalChunks { get; set; }
    public ulong ChunksLeft { get; set; }
    public int ProgressPct { get; set; }
    public ulong BytesProcessed { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Summary { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Error { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? ErrorCode { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ScrubStatusDetail? Scrub { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public BalanceStatusDetail? Balance { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public DiscardStatusDetail? Discard { get; set; }

    public MaintenanceStatus Clone() => new()
    {
        TaskId = TaskId,
        Type = Type,
        State = State,
        Online = Online,
        ReadOnly = ReadOnly,
        Repair = Repair,
        CancelRequested = CancelRequested,
        StartedAt = StartedAt,
        FinishedAt = FinishedAt,
        DurationMs = DurationMs,
        TotalChunks = TotalChunks,
        ChunksLeft = ChunksLeft,
        ProgressPct = ProgressPct,
        BytesProcessed = BytesProcessed,
        Summary = Summary,
        Error = Error,
        ErrorCode = ErrorCode,
        Scrub = Scrub?.Clone(),
        Balance = Balance?.Clone(),
        Discard = Discard?.Clone(),
    };
}

public readonly record struct ScrubProgress(ulong TotalChunks, ulong ChunksLeft, ulong BytesScrubbed, ScrubReport Report);
public readonly record struct BalanceProgress(ulong TotalChunks, ulong ChunksLeft, BalanceReport Report);
public readonly record struct DiscardProgress(ulong TotalRanges, ulong RangesLeft, DiscardReport Report);

public sealed class WinBtrfsScrubQuerySnapshot
{
    public bool Running { get; set; }
    public DateTime? StartTimeUtc { get; set; }
    public DateTime? FinishTimeUtc { get; set; }
    public ulong ChunksLeft { get; set; }
    public ulong TotalChunks { get; set; }
    public ulong DataScrubbed { get; set; }
    public TimeSpan Duration { get; set; }
    public Exception? Error { get; set; }
    public uint NumErrors { get; set; }

    public WinBtrfsScrubQuerySnapshot Clone() => (WinBtrfsScrubQuerySnapshot)MemberwiseClone();
}

public sealed class WinBtrfsBalanceQuerySnapshot
{
    public bool Running { get; set; }
    public bool HasError { get; set; }
    public ulong ChunksLeft { get; set; }
    public ulong TotalChunks { get; set; }
    public Exception? Error { get; set; }
    public WinBtrfsBalanceOptsRecord[] Opts { get; set; } = new WinBtrfsBalanceOptsRecord[3];

    public WinBtrfsBalanceQuerySnapshot Clone() => new()
    {
        Running = Running,
        HasError = HasError,
        ChunksLeft = ChunksLeft,
        TotalChunks = TotalChunks,
        Error = Error,
        Opts = (WinBtrfsBalanceOptsRecord[])Opts.Clone(),
    };
}

[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    DefaultIgnoreCondition = JsonIgnoreCondition.Never,
    PropertyNameCaseInsensitive = true)]
[JsonSerializable(typeof(MaintenanceStartRequest))]
[JsonSerializable(typeof(MaintenanceFilterRequest))]
[JsonSerializable(typeof(MaintenanceStatus))]
[JsonSerializable(typeof(ScrubStatusDetail))]
[JsonSerializable(typeof(BalanceStatusDetail))]
[JsonSerializable(typeof(DiscardStatusDetail))]
public sealed partial class BtrfsMaintenanceJsonContext : JsonSerializerContext;

/// <summary>
/// Per-volume online maintenance coordinator (at most 1 active scrub/balance/discard task per mounted FS).
/// Shared identically by WinFsp IOCTL callbacks and local control-pipe RPC.
/// </summary>
public sealed class OnlineMaintenanceManager
{
    public const string TypeScrub = "scrub";
    public const string TypeBalance = "balance";
    public const string TypeDiscard = "discard";

    public const string StateIdle = "idle";
    public const string StateRunning = "running";
    public const string StateCompleted = "completed";
    public const string StateCancelled = "cancelled";
    public const string StateFailed = "failed";

    private const ulong BtrfsAvailAllocBitSingle = 0x1000000000000UL;

    private readonly BtrfsFileSystem _fs;
    private readonly Lock _lock = new();
    private readonly ManualResetEventSlim _idleEvent = new(initialState: true);
    private bool _closing;
    private int _inFlight;
    private ulong _seq;

    private bool _active;
    private string _activeType = string.Empty;
    private bool _activeRepair;
    private CancellationTokenSource? _activeCts;
    private long _activeStartTimestamp;

    private MaintenanceStatus _current;
    private MaintenanceStatus? _lastScrub;
    private MaintenanceStatus? _lastBalance;
    private MaintenanceStatus? _lastDiscard;

    private readonly WinBtrfsScrubQuerySnapshot _scrubSnap = new();
    private readonly WinBtrfsBalanceQuerySnapshot _balanceSnap = new();

    internal OnlineMaintenanceManager(BtrfsFileSystem fs)
    {
        _fs = fs;
        _current = new MaintenanceStatus
        {
            State = StateIdle,
            Online = true,
            ReadOnly = fs.IsReadOnly,
        };
    }

    public bool IsRunning
    {
        get { lock (_lock) return _active; }
    }

    public bool ActiveIsReadOnlyScrub()
    {
        lock (_lock) return _active && _activeType == TypeScrub && !_activeRepair;
    }

    public void Shutdown()
    {
        lock (_lock)
        {
            _closing = true;
            if (_active && _activeCts is not null)
            {
                try { _activeCts.Cancel(); } catch { }
                _current.CancelRequested = true;
            }
        }
        // Wait unconditionally for all in-flight operations (both async workers AND synchronous RunDiscardSync)
        // so Dispose() / DeviceSet.Dispose() can never race with active disk I/O!
        _idleEvent.Wait();
    }

    private void EnterInFlightLocked()
    {
        _inFlight++;
        _idleEvent.Reset();
    }

    private void ExitInFlightLocked()
    {
        if (--_inFlight <= 0)
        {
            _inFlight = 0;
            _idleEvent.Set();
        }
    }

    private static int ComputeProgressPct(ulong total, ulong left, string state)
    {
        if (state == StateCompleted) return 100;
        if (total == 0 || left >= total) return 0;
        int pct = (int)(((total - left) * 100UL) / total);
        return pct > 99 && state == StateRunning ? 99 : pct;
    }

    public MaintenanceStatus Status(string? filterType = null)
    {
        lock (_lock)
        {
            string ft = (filterType ?? string.Empty).Trim().ToLowerInvariant();
            MaintenanceStatus snap = ft switch
            {
                TypeScrub => _active && _activeType == TypeScrub
                    ? _current.Clone()
                    : (_lastScrub?.Clone() ?? new MaintenanceStatus { Type = TypeScrub, State = StateIdle, Online = true, ReadOnly = _fs.IsReadOnly }),
                TypeBalance => _active && _activeType == TypeBalance
                    ? _current.Clone()
                    : (_lastBalance?.Clone() ?? new MaintenanceStatus { Type = TypeBalance, State = StateIdle, Online = true, ReadOnly = _fs.IsReadOnly }),
                TypeDiscard => _active && _activeType == TypeDiscard
                    ? _current.Clone()
                    : (_lastDiscard?.Clone() ?? new MaintenanceStatus { Type = TypeDiscard, State = StateIdle, Online = true, ReadOnly = _fs.IsReadOnly }),
                _ => _current.Clone(),
            };
            if (snap.State == StateRunning && _activeStartTimestamp != 0)
                snap.DurationMs = (long)BtrfsMetrics.ToMilliseconds(Stopwatch.GetTimestamp() - _activeStartTimestamp);
            snap.Online = true;
            snap.ReadOnly = _fs.IsReadOnly;
            return snap;
        }
    }

    public WinBtrfsScrubQuerySnapshot ScrubQuerySnapshot()
    {
        lock (_lock)
        {
            var cp = _scrubSnap.Clone();
            if (cp.Running && cp.StartTimeUtc.HasValue)
                cp.Duration = DateTime.UtcNow - cp.StartTimeUtc.Value;
            return cp;
        }
    }

    public WinBtrfsBalanceQuerySnapshot BalanceQuerySnapshot()
    {
        lock (_lock) return _balanceSnap.Clone();
    }

    public MaintenanceStatus Cancel(string? filterType = null) =>
        CancelAuthorized(filterType, hasWriteAccess: true, readOnlyMount: false);

    public MaintenanceStatus CancelAuthorized(string? filterType, bool hasWriteAccess, bool readOnlyMount)
    {
        lock (_lock)
        {
            string ft = (filterType ?? string.Empty).Trim().ToLowerInvariant();
            if (!_active || (!string.IsNullOrEmpty(ft) && _activeType != ft))
                throw new BtrfsException(BtrfsErrorKind.NotRunning, "btrfs: no matching online maintenance task is running");
            bool requiresWrite = _activeType != TypeScrub || _activeRepair;
            if (requiresWrite)
            {
                if (readOnlyMount || _fs.IsReadOnly)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot cancel write/repair maintenance on read-only mount");
                if (!hasWriteAccess)
                    throw new BtrfsException(BtrfsErrorKind.AccessDenied, "btrfs: write access required to cancel write/repair maintenance");
            }
            try { _activeCts?.Cancel(); } catch { }
            _current.CancelRequested = true;
            var snap = _current.Clone();
            if (_activeStartTimestamp != 0)
                snap.DurationMs = (long)BtrfsMetrics.ToMilliseconds(Stopwatch.GetTimestamp() - _activeStartTimestamp);
            return snap;
        }
    }

    public MaintenanceStatus Start(MaintenanceStartRequest req, string source)
    {
        string taskType = (req.Type ?? string.Empty).Trim().ToLowerInvariant();
        if (taskType is not (TypeScrub or TypeBalance or TypeDiscard))
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: invalid maintenance type '{req.Type}' (expected scrub|balance|discard)");

        ulong? dConvProf = null;
        ulong? mConvProf = null;
        int dUsage = 100;
        if (taskType == TypeBalance)
        {
            if (!string.IsNullOrWhiteSpace(req.Dconvert))
                dConvProf = BtrfsOptions.ParseProfile(req.Dconvert);
            if (!string.IsNullOrWhiteSpace(req.Mconvert))
                mConvProf = BtrfsOptions.ParseProfile(req.Mconvert);
            if (req.Dusage.HasValue)
            {
                if (req.Dusage.Value is < 0 or > 100)
                    throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: invalid -dusage {req.Dusage.Value} (must be 0..100)");
                dUsage = req.Dusage.Value;
            }
        }

        bool isWrite = (taskType == TypeScrub && req.Repair) || taskType is TypeBalance or TypeDiscard;
        if (isWrite && _fs.IsReadOnly)
        {
            _fs.Options.EventLog?.LogMaintenanceRejected(taskType, source, "read_only");
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: cannot start online {taskType} on read-only filesystem");
        }

        MaintenanceStatus ret;
        string taskId;
        CancellationTokenSource cts;
        long t0;
        DateTime nowUtc;

        lock (_lock)
        {
            if (_closing)
                throw new ObjectDisposedException(nameof(BtrfsFileSystem));
            if (_active)
            {
                Interlocked.Increment(ref _fs.Metrics.MaintBusyRejectedTotal);
                _fs.Options.EventLog?.LogMaintenanceRejected(taskType, source, "busy");
                throw new BtrfsException(BtrfsErrorKind.Busy, $"btrfs: online maintenance task already running ({_activeType})");
            }

            _seq++;
            taskId = $"maint-{_seq}";
            nowUtc = DateTime.UtcNow;
            t0 = Stopwatch.GetTimestamp();
            cts = new CancellationTokenSource();

            var st = new MaintenanceStatus
            {
                TaskId = taskId,
                Type = taskType,
                State = StateRunning,
                Online = true,
                ReadOnly = _fs.IsReadOnly,
                Repair = taskType == TypeScrub && req.Repair,
                StartedAt = nowUtc.ToString("O"),
            };

            if (taskType == TypeScrub)
            {
                st.Scrub = new ScrubStatusDetail { Repair = req.Repair };
                _scrubSnap.Running = true;
                _scrubSnap.StartTimeUtc = nowUtc;
                _scrubSnap.FinishTimeUtc = null;
                _scrubSnap.ChunksLeft = 0;
                _scrubSnap.TotalChunks = 0;
                _scrubSnap.DataScrubbed = 0;
                _scrubSnap.Duration = TimeSpan.Zero;
                _scrubSnap.Error = null;
                _scrubSnap.NumErrors = 0;
            }
            else if (taskType == TypeBalance)
            {
                st.Balance = new BalanceStatusDetail
                {
                    Dconvert = string.IsNullOrWhiteSpace(req.Dconvert) ? null : req.Dconvert,
                    Mconvert = string.IsNullOrWhiteSpace(req.Mconvert) ? null : req.Mconvert,
                    Dusage = dUsage,
                };
                var rawOpts = new WinBtrfsBalanceOptsRecord[3];
                if (req.RawWinBtrfsOpts is { Length: >= 3 })
                {
                    Array.Copy(req.RawWinBtrfsOpts, rawOpts, 3);
                }
                else
                {
                    if (dConvProf.HasValue || req.Dusage.HasValue || (!dConvProf.HasValue && !mConvProf.HasValue))
                    {
                        rawOpts[0].Flags = 0x001;
                        if (dConvProf.HasValue)
                        {
                            rawOpts[0].Flags |= 0x100;
                            rawOpts[0].Convert = EncodeWinBtrfsConvert(dConvProf.Value);
                        }
                        if (req.Dusage.HasValue)
                        {
                            rawOpts[0].Flags |= 0x080;
                            rawOpts[0].UsageEnd = (byte)dUsage;
                        }
                    }
                    if (mConvProf.HasValue)
                    {
                        rawOpts[1].Flags = 0x001 | 0x100;
                        rawOpts[1].Convert = EncodeWinBtrfsConvert(mConvProf.Value);
                    }
                }
                _balanceSnap.Running = true;
                _balanceSnap.HasError = false;
                _balanceSnap.ChunksLeft = 0;
                _balanceSnap.TotalChunks = 0;
                _balanceSnap.Error = null;
                _balanceSnap.Opts = rawOpts;
            }
            else
            {
                st.Discard = new DiscardStatusDetail();
            }

            _active = true;
            _activeType = taskType;
            _activeRepair = st.Repair;
            _activeCts = cts;
            _activeStartTimestamp = t0;
            _current = st;
            EnterInFlightLocked();
            ret = st.Clone();

            var balOpts = new BalanceOptions
            {
                DataConvertProfile = dConvProf,
                MetadataConvertProfile = mConvProf,
                DataUsageMaxPct = dUsage,
                BalanceData = req.BalanceData,
                BalanceMeta = req.BalanceMeta,
            };
            _ = Task.Run(() => RunWorker(taskId, taskType, req, balOpts, cts, t0));
        }

        _fs.Options.EventLog?.LogMaintenanceStarted(taskId, taskType, source, req.Repair, req.Dconvert, req.Mconvert, req.Dusage);
        return ret;
    }

    public DiscardReport RunDiscardSync(string source)
    {
        if (_fs.IsReadOnly)
        {
            _fs.Options.EventLog?.LogMaintenanceRejected(TypeDiscard, source, "read_only");
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot discard on read-only filesystem");
        }

        string taskId;
        long t0;
        CancellationTokenSource cts;
        lock (_lock)
        {
            if (_closing)
                throw new ObjectDisposedException(nameof(BtrfsFileSystem));
            if (_active)
            {
                Interlocked.Increment(ref _fs.Metrics.MaintBusyRejectedTotal);
                _fs.Options.EventLog?.LogMaintenanceRejected(TypeDiscard, source, "busy");
                throw new BtrfsException(BtrfsErrorKind.Busy, $"btrfs: online maintenance task already running ({_activeType})");
            }
            _seq++;
            taskId = $"maint-{_seq}";
            t0 = Stopwatch.GetTimestamp();
            cts = new CancellationTokenSource();
            _active = true;
            _activeType = TypeDiscard;
            _activeRepair = false;
            _activeCts = cts;
            _activeStartTimestamp = t0;
            EnterInFlightLocked();
            _current = new MaintenanceStatus
            {
                TaskId = taskId,
                Type = TypeDiscard,
                State = StateRunning,
                Online = true,
                ReadOnly = _fs.IsReadOnly,
                StartedAt = DateTime.UtcNow.ToString("O"),
                Discard = new DiscardStatusDetail(),
            };
        }

        _fs.Options.EventLog?.LogMaintenanceStarted(taskId, TypeDiscard, source, false, null, null, null);
        DiscardReport lastRep = new();
        Exception? err = null;
        try
        {
            lastRep = _fs.DiscardFreeSpaceWithControl(cts.Token, p =>
            {
                lastRep = p.Report;
                UpdateDiscardProgress(p);
            });
        }
        catch (Exception ex)
        {
            err = ex;
        }
        finally
        {
            FinishDiscard(taskId, t0, lastRep, err, cts);
        }
        if (err is not null)
            throw err;
        return lastRep;
    }

    private static ulong EncodeWinBtrfsConvert(ulong profile) =>
        (profile & BtrfsConstants.BlockGroupProfileMask) == 0
            ? BtrfsAvailAllocBitSingle
            : (profile & BtrfsConstants.BlockGroupProfileMask);

    private void UpdateScrubProgress(ScrubProgress p)
    {
        lock (_lock)
        {
            _current.TotalChunks = p.TotalChunks;
            _current.ChunksLeft = p.ChunksLeft;
            _current.ProgressPct = ComputeProgressPct(p.TotalChunks, p.ChunksLeft, StateRunning);
            _current.BytesProcessed = p.BytesScrubbed;
            _current.Scrub = new ScrubStatusDetail
            {
                Repair = _activeRepair,
                TreeBlocksChecked = p.Report.TreeBlocksChecked,
                TreeReplicasChecked = p.Report.TreeReplicasChecked,
                DataExtentsChecked = p.Report.DataExtentsChecked,
                DataSectorsChecked = p.Report.DataSectorsChecked,
                MetadataErrors = p.Report.MetadataErrors,
                DataErrors = p.Report.DataErrors,
                ParityErrors = p.Report.ParityErrors,
                ParityRepaired = p.Report.ParityRepaired,
                Repaired = p.Report.RepairedCount,
                Unrepairable = p.Report.UnrepairableCount,
                BytesScrubbed = p.BytesScrubbed,
            };
            _scrubSnap.TotalChunks = p.TotalChunks;
            _scrubSnap.ChunksLeft = p.ChunksLeft;
            _scrubSnap.DataScrubbed = p.BytesScrubbed;
            _scrubSnap.NumErrors = (uint)Math.Max(0, p.Report.TotalErrors);
        }
    }

    private void UpdateBalanceProgress(BalanceProgress p)
    {
        lock (_lock)
        {
            _current.TotalChunks = p.TotalChunks;
            _current.ChunksLeft = p.ChunksLeft;
            _current.ProgressPct = ComputeProgressPct(p.TotalChunks, p.ChunksLeft, StateRunning);
            if (_current.Balance is not null)
            {
                _current.Balance.DataChunksRelocated = p.Report.DataChunksRelocated;
                _current.Balance.MetaChunksRelocated = p.Report.MetadataChunksRelocated;
                _current.Balance.ExtentsMoved = p.Report.DataExtentsRelocated;
                _current.Balance.ChunksRemoved = p.Report.ChunksRemoved;
            }
            _balanceSnap.TotalChunks = p.TotalChunks;
            _balanceSnap.ChunksLeft = p.ChunksLeft;
        }
    }

    private void UpdateDiscardProgress(DiscardProgress p)
    {
        lock (_lock)
        {
            _current.TotalChunks = p.TotalRanges;
            _current.ChunksLeft = p.RangesLeft;
            _current.ProgressPct = ComputeProgressPct(p.TotalRanges, p.RangesLeft, StateRunning);
            _current.BytesProcessed = p.Report.BytesDiscarded;
            _current.Discard = new DiscardStatusDetail
            {
                DevicesProcessed = _fs.Devices.Count,
                RangesDiscarded = p.Report.RangesDiscarded,
                BytesDiscarded = p.Report.BytesDiscarded,
            };
        }
    }

    private static bool IsCancelException(Exception ex) =>
        ex is OperationCanceledException ||
        (ex is BtrfsException be && be.Kind == BtrfsErrorKind.Cancelled);

    private void FinishDiscard(string taskId, long t0, DiscardReport rep, Exception? err, CancellationTokenSource cts)
    {
        long elapsedTicks = Stopwatch.GetTimestamp() - t0;
        double durMs = BtrfsMetrics.ToMilliseconds(elapsedTicks);
        DateTime finishUtc = DateTime.UtcNow;

        Interlocked.Increment(ref _fs.Metrics.MaintDiscardRuns);
        Interlocked.Add(ref _fs.Metrics.MaintDiscardDurationTicks, elapsedTicks);
        Interlocked.Add(ref _fs.Metrics.MaintDiscardRanges, rep.RangesDiscarded);
        Interlocked.Add(ref _fs.Metrics.MaintDiscardBytes, (long)rep.BytesDiscarded);

        string state = StateCompleted;
        string? errMsg = null;
        string? errCode = null;
        if (err is not null)
        {
            if (IsCancelException(err))
            {
                state = StateCancelled;
                errCode = "CANCELLED";
                Interlocked.Increment(ref _fs.Metrics.MaintCancelledTotal);
            }
            else
            {
                state = StateFailed;
                errCode = "DISCARD_FAILED";
                Interlocked.Increment(ref _fs.Metrics.MaintFailedTotal);
            }
            errMsg = err.Message;
        }
        string prefix = state == StateCompleted ? "Discard OK" : (state == StateCancelled ? "Discard cancelled" : "Discard failed");
        string summary = $"{prefix}: ranges_discarded={rep.RangesDiscarded} bytes_discarded={rep.BytesDiscarded} ranges_skipped={rep.RangesSkipped}";

        lock (_lock)
        {
            _current.State = state;
            _current.FinishedAt = finishUtc.ToString("O");
            _current.DurationMs = (long)durMs;
            if (state == StateCompleted)
            {
                _current.ChunksLeft = 0;
                _current.ProgressPct = 100;
            }
            _current.BytesProcessed = rep.BytesDiscarded;
            _current.Summary = summary;
            _current.Error = errMsg;
            _current.ErrorCode = errCode;
            _current.Discard = new DiscardStatusDetail
            {
                DevicesProcessed = _fs.Devices.Count,
                RangesDiscarded = rep.RangesDiscarded,
                BytesDiscarded = rep.BytesDiscarded,
            };
            _lastDiscard = _current.Clone();
            _active = false;
            _activeCts = null;
        }
        cts.Dispose();
        _fs.Options.EventLog?.LogMaintenanceCompleted(taskId, TypeDiscard, state, durMs, rep.BytesDiscarded, summary, errMsg);
        lock (_lock) ExitInFlightLocked();
    }

    private void RunWorker(string taskId, string taskType, MaintenanceStartRequest req, BalanceOptions balOpts, CancellationTokenSource cts, long t0)
    {
        if (taskType == TypeScrub)
        {
            ulong lastBytes = 0;
            ScrubReport rep = new();
            Exception? err = null;
            try
            {
                rep = _fs.ScrubWithControl(req.Repair, cts.Token, p =>
                {
                    lastBytes = p.BytesScrubbed;
                    rep = p.Report;
                    UpdateScrubProgress(p);
                });
            }
            catch (Exception ex)
            {
                err = ex;
            }
            long elapsedTicks = Stopwatch.GetTimestamp() - t0;
            double durMs = BtrfsMetrics.ToMilliseconds(elapsedTicks);
            DateTime finishUtc = DateTime.UtcNow;

            Interlocked.Increment(ref _fs.Metrics.MaintScrubRuns);
            Interlocked.Add(ref _fs.Metrics.MaintScrubDurationTicks, elapsedTicks);
            Interlocked.Add(ref _fs.Metrics.MaintScrubErrors, rep.TotalErrors);
            Interlocked.Add(ref _fs.Metrics.MaintScrubRepaired, rep.RepairedCount);

            string state = StateCompleted;
            string? errMsg = null;
            string? errCode = null;
            if (err is not null)
            {
                if (IsCancelException(err))
                {
                    state = StateCancelled;
                    errCode = "CANCELLED";
                    Interlocked.Increment(ref _fs.Metrics.MaintCancelledTotal);
                }
                else
                {
                    state = StateFailed;
                    errCode = "SCRUB_FAILED";
                    Interlocked.Increment(ref _fs.Metrics.MaintFailedTotal);
                }
                errMsg = err.Message;
            }
            string summary =
                $"Scrub {(req.Repair ? "(repair)" : "(readonly)")}: tree_blocks={rep.TreeBlocksChecked} tree_replicas={rep.TreeReplicasChecked} " +
                $"data_extents={rep.DataExtentsChecked} data_sectors={rep.DataSectorsChecked} " +
                $"meta_errors={rep.MetadataErrors} data_errors={rep.DataErrors} parity_errors={rep.ParityErrors} parity_repaired={rep.ParityRepaired} repaired={rep.RepairedCount} unrepairable={rep.UnrepairableCount}";

            lock (_lock)
            {
                _current.State = state;
                _current.FinishedAt = finishUtc.ToString("O");
                _current.DurationMs = (long)durMs;
                if (state == StateCompleted)
                {
                    _current.ChunksLeft = 0;
                    _current.ProgressPct = 100;
                }
                _current.BytesProcessed = lastBytes;
                _current.Summary = summary;
                _current.Error = errMsg;
                _current.ErrorCode = errCode;
                _current.Scrub = new ScrubStatusDetail
                {
                    Repair = req.Repair,
                    TreeBlocksChecked = rep.TreeBlocksChecked,
                    TreeReplicasChecked = rep.TreeReplicasChecked,
                    DataExtentsChecked = rep.DataExtentsChecked,
                    DataSectorsChecked = rep.DataSectorsChecked,
                    MetadataErrors = rep.MetadataErrors,
                    DataErrors = rep.DataErrors,
                    ParityErrors = rep.ParityErrors,
                    ParityRepaired = rep.ParityRepaired,
                    Repaired = rep.RepairedCount,
                    Unrepairable = rep.UnrepairableCount,
                    BytesScrubbed = lastBytes,
                };
                _scrubSnap.Running = false;
                _scrubSnap.FinishTimeUtc = finishUtc;
                _scrubSnap.Duration = TimeSpan.FromMilliseconds(durMs);
                _scrubSnap.DataScrubbed = lastBytes;
                _scrubSnap.NumErrors = (uint)Math.Max(0, rep.TotalErrors);
                if (state == StateCompleted) _scrubSnap.ChunksLeft = 0;
                _scrubSnap.Error = err;
                _lastScrub = _current.Clone();
                _active = false;
                _activeCts = null;
            }
            cts.Dispose();
            _fs.Options.EventLog?.LogMaintenanceCompleted(taskId, TypeScrub, state, durMs, lastBytes, summary, errMsg);
            lock (_lock) ExitInFlightLocked();
        }
        else if (taskType == TypeBalance)
        {
            BalanceReport rep = new();
            Exception? err = null;
            try
            {
                rep = _fs.BalanceWithControl(balOpts, cts.Token, p =>
                {
                    rep = p.Report;
                    UpdateBalanceProgress(p);
                });
            }
            catch (Exception ex)
            {
                err = ex;
            }
            long elapsedTicks = Stopwatch.GetTimestamp() - t0;
            double durMs = BtrfsMetrics.ToMilliseconds(elapsedTicks);
            DateTime finishUtc = DateTime.UtcNow;

            Interlocked.Increment(ref _fs.Metrics.MaintBalanceRuns);
            Interlocked.Add(ref _fs.Metrics.MaintBalanceDurationTicks, elapsedTicks);
            Interlocked.Add(ref _fs.Metrics.MaintBalanceChunksRelocated, rep.DataChunksRelocated + rep.MetadataChunksRelocated);
            Interlocked.Add(ref _fs.Metrics.MaintBalanceExtentsMoved, rep.DataExtentsRelocated);

            string state = StateCompleted;
            string? errMsg = null;
            string? errCode = null;
            if (err is not null)
            {
                if (IsCancelException(err))
                {
                    state = StateCancelled;
                    errCode = "CANCELLED";
                    Interlocked.Increment(ref _fs.Metrics.MaintCancelledTotal);
                }
                else
                {
                    state = StateFailed;
                    errCode = "BALANCE_FAILED";
                    Interlocked.Increment(ref _fs.Metrics.MaintFailedTotal);
                }
                errMsg = err.Message;
            }
            string balPrefix = state == StateCompleted ? "Balance OK" : (state == StateCancelled ? "Balance cancelled" : "Balance failed");
            string summary =
                $"{balPrefix}: data_chunks={rep.DataChunksRelocated} data_extents={rep.DataExtentsRelocated} " +
                $"meta_chunks={rep.MetadataChunksRelocated} meta_blocks={rep.MetadataBlocksRelocated} " +
                $"sys_chunks={rep.SystemChunksRelocated} chunks_removed={rep.ChunksRemoved}";

            lock (_lock)
            {
                _current.State = state;
                _current.FinishedAt = finishUtc.ToString("O");
                _current.DurationMs = (long)durMs;
                if (state == StateCompleted)
                {
                    _current.ChunksLeft = 0;
                    _current.ProgressPct = 100;
                }
                _current.Summary = summary;
                _current.Error = errMsg;
                _current.ErrorCode = errCode;
                if (_current.Balance is not null)
                {
                    _current.Balance.DataChunksRelocated = rep.DataChunksRelocated;
                    _current.Balance.MetaChunksRelocated = rep.MetadataChunksRelocated;
                    _current.Balance.ExtentsMoved = rep.DataExtentsRelocated;
                    _current.Balance.ChunksRemoved = rep.ChunksRemoved;
                }
                _balanceSnap.Running = false;
                if (state == StateCompleted) _balanceSnap.ChunksLeft = 0;
                _balanceSnap.HasError = err is not null && !IsCancelException(err);
                _balanceSnap.Error = err;
                _lastBalance = _current.Clone();
                _active = false;
                _activeCts = null;
            }
            cts.Dispose();
            _fs.Options.EventLog?.LogMaintenanceCompleted(taskId, TypeBalance, state, durMs, 0, summary, errMsg);
            lock (_lock) ExitInFlightLocked();
        }
        else
        {
            DiscardReport rep = new();
            Exception? err = null;
            try
            {
                rep = _fs.DiscardFreeSpaceWithControl(cts.Token, p =>
                {
                    rep = p.Report;
                    UpdateDiscardProgress(p);
                });
            }
            catch (Exception ex)
            {
                err = ex;
            }
            FinishDiscard(taskId, t0, rep, err, cts);
        }
    }
}
