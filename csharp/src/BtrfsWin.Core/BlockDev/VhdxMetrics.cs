using System.Diagnostics;
using System.Runtime.CompilerServices;

namespace BtrfsWin.Core.BlockDev;

/// <summary>
/// Zero-allocation, lock-free fixed-bucket latency histogram using Interlocked counters + CAS max tracking.
/// Buckets: &lt;=1ms, &lt;=10ms, &lt;=50ms, &lt;=250ms, &lt;=1s, &gt;1s, plus MaxTicks.
/// </summary>
public sealed class LatencyHistogram
{
    private static readonly long Ticks1Ms = Math.Max(1L, Stopwatch.Frequency / 1000L);
    private static readonly long Ticks10Ms = Math.Max(1L, Stopwatch.Frequency / 100L);
    private static readonly long Ticks50Ms = Math.Max(1L, Stopwatch.Frequency / 20L);
    private static readonly long Ticks250Ms = Math.Max(1L, Stopwatch.Frequency / 4L);
    private static readonly long Ticks1S = Math.Max(1L, Stopwatch.Frequency);
    private static readonly double TicksToUs = 1_000_000.0 / Stopwatch.Frequency;

    public long Le1Ms;
    public long Le10Ms;
    public long Le50Ms;
    public long Le250Ms;
    public long Le1S;
    public long Gt1S;
    public long MaxTicks;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void RecordTicks(long ticks)
    {
        if (ticks < 0) ticks = 0;

        if (ticks <= Ticks1Ms) Interlocked.Increment(ref Le1Ms);
        else if (ticks <= Ticks10Ms) Interlocked.Increment(ref Le10Ms);
        else if (ticks <= Ticks50Ms) Interlocked.Increment(ref Le50Ms);
        else if (ticks <= Ticks250Ms) Interlocked.Increment(ref Le250Ms);
        else if (ticks <= Ticks1S) Interlocked.Increment(ref Le1S);
        else Interlocked.Increment(ref Gt1S);

        long curMax = Volatile.Read(ref MaxTicks);
        while (ticks > curMax)
        {
            long prev = Interlocked.CompareExchange(ref MaxTicks, ticks, curMax);
            if (prev == curMax)
                break;
            curMax = prev;
        }
    }

    public LatencyHistogramSnapshot Snapshot() => new(
        Volatile.Read(ref Le1Ms),
        Volatile.Read(ref Le10Ms),
        Volatile.Read(ref Le50Ms),
        Volatile.Read(ref Le250Ms),
        Volatile.Read(ref Le1S),
        Volatile.Read(ref Gt1S),
        (long)(Volatile.Read(ref MaxTicks) * TicksToUs));
}

public readonly record struct LatencyHistogramSnapshot(
    long Le1Ms,
    long Le10Ms,
    long Le50Ms,
    long Le250Ms,
    long Le1S,
    long Gt1S,
    long MaxUs)
{
    public long TotalCount => Le1Ms + Le10Ms + Le50Ms + Le250Ms + Le1S + Gt1S;

    public static LatencyHistogramSnapshot Merge(in LatencyHistogramSnapshot a, in LatencyHistogramSnapshot b) => new(
        a.Le1Ms + b.Le1Ms,
        a.Le10Ms + b.Le10Ms,
        a.Le50Ms + b.Le50Ms,
        a.Le250Ms + b.Le250Ms,
        a.Le1S + b.Le1S,
        a.Gt1S + b.Gt1S,
        Math.Max(a.MaxUs, b.MaxUs));
}

/// <summary>
/// Zero-allocation atomic metrics for VhdxBlockDevice I/O, block allocation, BAT flushing, sync barriers, and locking.
/// </summary>
public sealed class VhdxMetrics
{
    public long WriteCalls;
    public long WriteBytes;
    public long ReadCalls;
    public long ReadBytes;
    public long BlocksAllocated;
    public long SetLengthTicks;
    public long AllocFlushTicks;
    public long BatFlushTicks;
    public long BatEntriesPublished;
    public long BatBatchFlushes;
    public long SyncCalls;
    public long SyncTicks;
    public long RwLockWaitTicks;
    public LatencyHistogram SyncLatency { get; } = new();
}
