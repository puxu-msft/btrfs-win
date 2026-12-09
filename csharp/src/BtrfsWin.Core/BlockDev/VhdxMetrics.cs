using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace BtrfsWin.Core.BlockDev;

/// <summary>
/// Zero-allocation, lock-free fixed-bucket latency histogram using Interlocked counters + CAS max tracking,
/// with 64-byte cache-line isolation between hot buckets and the mostly-read MaxTicks watermark.
/// Buckets: &lt;=1ms, &lt;=10ms, &lt;=50ms, &lt;=250ms, &lt;=1s, &gt;1s, plus MaxTicks.
/// </summary>
[StructLayout(LayoutKind.Sequential)]
public sealed class LatencyHistogram
{
    private static readonly long Ticks1Ms = Math.Max(1L, Stopwatch.Frequency / 1000L);
    private static readonly long Ticks10Ms = Math.Max(1L, Stopwatch.Frequency / 100L);
    private static readonly long Ticks50Ms = Math.Max(1L, Stopwatch.Frequency / 20L);
    private static readonly long Ticks250Ms = Math.Max(1L, Stopwatch.Frequency / 4L);
    private static readonly long Ticks1S = Math.Max(1L, Stopwatch.Frequency);
    private static readonly double TicksToUs = 1_000_000.0 / Stopwatch.Frequency;

    // Cache line 0: leading padding isolates from object header / preceding heap object.
    private long _padA0, _padA1, _padA2, _padA3, _padA4, _padA5, _padA6, _padA7;

    // Cache line 1: hottest fast-path bucket (<= 1ms) isolated from slow buckets & MaxTicks.
    public long Le1Ms;
    private long _padB1, _padB2, _padB3, _padB4, _padB5, _padB6, _padB7;

    // Cache line 2: medium/tail buckets.
    public long Le10Ms;
    public long Le50Ms;
    public long Le250Ms;
    public long Le1S;
    public long Gt1S;
    private long _padC5, _padC6, _padC7;

    // Cache line 3: mostly-read MaxTicks watermark isolated from bucket increments.
    public long MaxTicks;
    private long _padD1, _padD2, _padD3, _padD4, _padD5, _padD6, _padD7;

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
/// Zero-allocation atomic metrics for VhdxBlockDevice I/O, block allocation, BAT flushing, sync barriers, and locking,
/// with 64-byte cache-line padding separating concurrent read, write, lock-wait, and sync hot groups.
/// </summary>
[StructLayout(LayoutKind.Sequential)]
public sealed class VhdxMetrics
{
    private long _pad0, _pad1, _pad2, _pad3, _pad4, _pad5, _pad6, _pad7;

    // Hot concurrent write counters (isolated cache line)
    public long WriteCalls;
    public long WriteBytes;
    private long _padW2, _padW3, _padW4, _padW5, _padW6, _padW7;

    // Hot concurrent read counters (isolated cache line)
    public long ReadCalls;
    public long ReadBytes;
    private long _padR2, _padR3, _padR4, _padR5, _padR6, _padR7;

    // Lock wait ticks (isolated cache line)
    public long RwLockWaitTicks;
    private long _padL1, _padL2, _padL3, _padL4, _padL5, _padL6, _padL7;

    // Cold allocation / BAT / sync counters
    public long BlocksAllocated;
    public long SetLengthTicks;
    public long AllocFlushTicks;
    public long BatFlushTicks;
    public long BatEntriesPublished;
    public long BatBatchFlushes;
    public long SyncCalls;
    public long SyncTicks;

    public LatencyHistogram SyncLatency { get; } = new();
}
