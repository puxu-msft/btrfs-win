namespace BtrfsWin.Core.Btrfs;

public sealed class BtrfsOptions
{
    public static BtrfsOptions Default { get; } = new();

    /// <summary>
    /// When false (default), file writes are coalesced in per-file writeback buffers into large extents
    /// and atomically committed on Flush, dirty threshold, background timer, or unmount/dispose.
    /// When true (-sync), every write/truncate commits an atomic COW transaction immediately.
    /// </summary>
    public bool SyncMode { get; init; }

    /// <summary>
    /// Total dirty writeback buffer bytes that trigger an immediate atomic COW commit (default 16 MiB).
    /// </summary>
    public long DirtyFlushThresholdBytes { get; init; } = 16L * 1024 * 1024;

    /// <summary>
    /// Periodic background writeback flush interval (default 1000 ms; Timeout.InfiniteTimeSpan disables timer).
    /// </summary>
    public TimeSpan BackgroundFlushInterval { get; init; } = TimeSpan.FromMilliseconds(1000);

    /// <summary>
    /// Maximum contiguous uncompressed data extent size allocated during writeback flush (default 8 MiB).
    /// </summary>
    public ulong MaxDataExtentBytes { get; init; } = 8UL * 1024 * 1024;

    /// <summary>
    /// Maximum number of parsed B-tree nodes cached in the sharded LRU cache (default 4096 nodes).
    /// </summary>
    public int NodeCacheCapacity { get; init; } = 4096;

    /// <summary>
    /// Maximum decompressed compressed-extent cache budget in bytes (default 64 MiB).
    /// </summary>
    public long CompressedExtentCacheBytes { get; init; } = 64L * 1024 * 1024;
}
