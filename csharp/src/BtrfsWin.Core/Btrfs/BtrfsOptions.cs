namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Deployment/instance tuning preset (Layer 2) kept cleanly separated from general engine algorithms (Layer 1).
/// Explicit CLI/option overrides always take precedence over profile presets, which in turn override general defaults.
/// </summary>
public enum BtrfsTuningProfile
{
    Default,
    Hdd,
    Ssd,
    LowMem,
}

/// <summary>
/// Controls whether intermediate writeback commits (threshold / backpressure / timer / staged-meta)
/// execute a post-superblock device sync barrier immediately after writing superblocks:
/// - <see cref="Always"/> (default): executes post_sb_sync on every commit, including intermediate background/threshold commits.
/// - <see cref="OnFlush"/>: explicit throughput optimization mode; always runs pre_sb_sync (preserving 100% COW crash consistency),
///   defers post_sb_sync until the next commit's pre_sb_sync or an explicit Flush/WinFspFlush/Unmount/LiveUpgrade,
///   while keeping freed blocks in pinned_awaiting_sync and gating Discard until synced.
/// </summary>
public enum PostSbSyncMode
{
    OnFlush,
    Always,
}

public readonly record struct BtrfsTuningPreset(
    BtrfsTuningProfile Profile,
    long DirtyFlushThresholdBytes,
    long DirtyBackpressureBytes,
    TimeSpan BackgroundFlushInterval,
    int NodeCacheCapacity,
    long CompressedExtentCacheBytes,
    int StagedMetaMaxOps,
    int StagedMetaMaxDirtyNodes,
    int StagedMetaMaxDelayedRefs,
    uint? FileInfoTimeoutMs,
    int DirCaseCacheMaxDirs,
    int DirCaseCacheMaxEntries);

public sealed class BtrfsOptions
{
    public static BtrfsOptions Default { get; } = new();

    /// <summary>
    /// Instance tuning profile that seeded this options instance (for observability and A/B attribution).
    /// </summary>
    public BtrfsTuningProfile Profile { get; init; } = BtrfsTuningProfile.Default;

    /// <summary>
    /// When false (default), file writes are coalesced in per-file writeback buffers into large extents
    /// and atomically committed on Flush, dirty threshold, background timer, or unmount/dispose.
    /// When true (-sync), every write/truncate commits an atomic COW transaction immediately.
    /// </summary>
    public bool SyncMode { get; init; }

    /// <summary>
    /// Total dirty writeback buffer bytes that trigger an atomic COW commit (default 64 MiB).
    /// When asynchronous writeback is enabled, crossing this threshold kicks off a background commit
    /// while new writes continue buffering concurrently up to <see cref="DirtyBackpressureBytes"/>.
    /// </summary>
    public long DirtyFlushThresholdBytes { get; init; } = 64L * 1024 * 1024;

    /// <summary>
    /// High-watermark for total un-committed (dirty + in-flight flushing) writeback bytes before writers
    /// apply backpressure and wait for the in-flight commit to finish (default 192 MiB; 0 = auto 3x threshold, min 192 MiB).
    /// </summary>
    public long DirtyBackpressureBytes { get; init; } = 192L * 1024 * 1024;

    /// <summary>
    /// Controls asynchronous double-buffered threshold writeback:
    /// null (default) enables async pipelined writeback whenever BackgroundFlushInterval is active (not Infinite);
    /// true forces async pipelined writeback; false forces synchronous threshold flushes.
    /// </summary>
    public bool? AsyncWriteback { get; init; }

    /// <summary>
    /// Periodic background writeback flush interval (default 5000 ms; Timeout.InfiniteTimeSpan disables timer).
    /// </summary>
    public TimeSpan BackgroundFlushInterval { get; init; } = TimeSpan.FromMilliseconds(5000);

    /// <summary>
    /// Maximum staged metadata operations buffered before triggering a COW batch commit (default 4096).
    /// </summary>
    public int StagedMetaMaxOps { get; init; } = 4096;

    /// <summary>
    /// Maximum staged dirty B-tree nodes buffered before triggering a COW batch commit (default 512).
    /// </summary>
    public int StagedMetaMaxDirtyNodes { get; init; } = 512;

    /// <summary>
    /// Maximum staged delayed extent refs buffered before triggering a COW batch commit (default 2048).
    /// </summary>
    public int StagedMetaMaxDelayedRefs { get; init; } = 2048;

    /// <summary>
    /// Maximum contiguous uncompressed data extent size allocated during writeback flush (default 8 MiB).
    /// </summary>
    public ulong MaxDataExtentBytes { get; init; } = 8UL * 1024 * 1024;

    /// <summary>
    /// Maximum number of parsed B-tree nodes cached in the sharded LRU cache (default 16384 nodes).
    /// </summary>
    public int NodeCacheCapacity { get; init; } = 16384;

    /// <summary>
    /// Maximum decompressed compressed-extent cache budget in bytes (default 64 MiB).
    /// </summary>
    public long CompressedExtentCacheBytes { get; init; } = 64L * 1024 * 1024;

    /// <summary>
    /// Transparent write compression algorithm (CompressNone / CompressZlib / CompressLzo / CompressZstd).
    /// </summary>
    public byte Compression { get; init; } = BtrfsConstants.CompressNone;

    /// <summary>
    /// When true (-discard), automatically issues Discard/TRIM on freed physical data ranges after commit.
    /// </summary>
    public bool DiscardOnFree { get; init; }

    /// <summary>
    /// Controls post-superblock sync behavior on intermediate writeback commits (default: <see cref="PostSbSyncMode.Always"/>).
    /// Explicit Flush / WinFsp Flush / Unmount / LiveUpgrade / SyncMode always execute post_sb_sync regardless of this setting.
    /// </summary>
    public PostSbSyncMode PostSbSync { get; init; } = PostSbSyncMode.Always;

    /// <summary>
    /// Allows opening a multi-device volume with missing RAID member devices (forces read-only unless <see cref="DegradedRW"/> is also true).
    /// </summary>
    public bool Degraded { get; init; }

    /// <summary>
    /// Explicitly allows degraded read-write access when all chunks satisfy per-profile redundancy tolerance.
    /// </summary>
    public bool DegradedRW { get; init; }

    /// <summary>
    /// Optional low-frequency JSONL structured event log sink (null = zero overhead, zero file I/O).
    /// </summary>
    public BtrfsEventLog? EventLog { get; init; }

    public static PostSbSyncMode ParsePostSbSyncMode(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
            return PostSbSyncMode.Always;
        return ParsePostSbSyncModeStrict(value);
    }

    public static PostSbSyncMode ParsePostSbSyncModeStrict(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
            throw new BtrfsException(
                BtrfsErrorKind.InvalidPath,
                "btrfs: unsupported post-sb-sync mode '' (expected on-flush|always)");
        return value.Trim().ToLowerInvariant() switch
        {
            "on-flush" => PostSbSyncMode.OnFlush,
            "always" => PostSbSyncMode.Always,
            _ => throw new BtrfsException(
                BtrfsErrorKind.InvalidPath,
                $"btrfs: unsupported post-sb-sync mode '{value}' (expected on-flush|always)"),
        };
    }

    public static string PostSbSyncModeName(PostSbSyncMode mode) => mode switch
    {
        PostSbSyncMode.OnFlush => "on-flush",
        PostSbSyncMode.Always => "always",
        _ => "on-flush",
    };

    public static BtrfsTuningProfile ParseTuningProfile(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
            return BtrfsTuningProfile.Default;
        return value.Trim().ToLowerInvariant() switch
        {
            "default" or "balanced" => BtrfsTuningProfile.Default,
            "hdd" => BtrfsTuningProfile.Hdd,
            "ssd" or "nvme" => BtrfsTuningProfile.Ssd,
            "low-mem" or "lowmem" or "low_mem" => BtrfsTuningProfile.LowMem,
            _ => throw new BtrfsException(
                BtrfsErrorKind.InvalidPath,
                $"btrfs: unsupported tuning profile '{value}' (expected default|hdd|ssd|low-mem)"),
        };
    }

    public static string TuningProfileName(BtrfsTuningProfile profile) => profile switch
    {
        BtrfsTuningProfile.Default => "default",
        BtrfsTuningProfile.Hdd => "hdd",
        BtrfsTuningProfile.Ssd => "ssd",
        BtrfsTuningProfile.LowMem => "low-mem",
        _ => "default",
    };

    public static BtrfsTuningPreset GetTuningPreset(BtrfsTuningProfile profile) => profile switch
    {
        BtrfsTuningProfile.Hdd => new BtrfsTuningPreset(
            Profile: BtrfsTuningProfile.Hdd,
            DirtyFlushThresholdBytes: 128L * 1024 * 1024,
            DirtyBackpressureBytes: 384L * 1024 * 1024,
            BackgroundFlushInterval: TimeSpan.FromMilliseconds(15000),
            NodeCacheCapacity: 32768,
            CompressedExtentCacheBytes: 128L * 1024 * 1024,
            StagedMetaMaxOps: 8192,
            StagedMetaMaxDirtyNodes: 1024,
            StagedMetaMaxDelayedRefs: 4096,
            FileInfoTimeoutMs: null,
            DirCaseCacheMaxDirs: 2048,
            DirCaseCacheMaxEntries: 524_288),
        BtrfsTuningProfile.Ssd => new BtrfsTuningPreset(
            Profile: BtrfsTuningProfile.Ssd,
            DirtyFlushThresholdBytes: 32L * 1024 * 1024,
            DirtyBackpressureBytes: 128L * 1024 * 1024,
            BackgroundFlushInterval: TimeSpan.FromMilliseconds(2000),
            NodeCacheCapacity: 16384,
            CompressedExtentCacheBytes: 64L * 1024 * 1024,
            StagedMetaMaxOps: 4096,
            StagedMetaMaxDirtyNodes: 512,
            StagedMetaMaxDelayedRefs: 2048,
            FileInfoTimeoutMs: null,
            DirCaseCacheMaxDirs: 1024,
            DirCaseCacheMaxEntries: 262_144),
        BtrfsTuningProfile.LowMem => new BtrfsTuningPreset(
            Profile: BtrfsTuningProfile.LowMem,
            DirtyFlushThresholdBytes: 16L * 1024 * 1024,
            DirtyBackpressureBytes: 48L * 1024 * 1024,
            BackgroundFlushInterval: TimeSpan.FromMilliseconds(3000),
            NodeCacheCapacity: 4096,
            CompressedExtentCacheBytes: 16L * 1024 * 1024,
            StagedMetaMaxOps: 1024,
            StagedMetaMaxDirtyNodes: 128,
            StagedMetaMaxDelayedRefs: 512,
            FileInfoTimeoutMs: 5000u,
            DirCaseCacheMaxDirs: 256,
            DirCaseCacheMaxEntries: 32_768),
        _ => new BtrfsTuningPreset(
            Profile: BtrfsTuningProfile.Default,
            DirtyFlushThresholdBytes: 64L * 1024 * 1024,
            DirtyBackpressureBytes: 192L * 1024 * 1024,
            BackgroundFlushInterval: TimeSpan.FromMilliseconds(5000),
            NodeCacheCapacity: 16384,
            CompressedExtentCacheBytes: 64L * 1024 * 1024,
            StagedMetaMaxOps: 4096,
            StagedMetaMaxDirtyNodes: 512,
            StagedMetaMaxDelayedRefs: 2048,
            FileInfoTimeoutMs: null,
            DirCaseCacheMaxDirs: 1024,
            DirCaseCacheMaxEntries: 262_144),
    };

    /// <summary>
    /// Resolves effective <see cref="BtrfsOptions"/> following strict precedence:
    /// explicit override &gt; profile preset &gt; general safe default.
    /// Binary-compatible overload preserving the original 14-parameter signature.
    /// </summary>
    public static BtrfsOptions Resolve(
        BtrfsTuningProfile profile,
        bool readOnly = false,
        bool syncMode = false,
        byte compression = BtrfsConstants.CompressNone,
        bool discard = false,
        int dirtyMb = 0,
        int backpressureMb = 0,
        int flushIntervalMs = 0,
        int nodeCacheNodes = 0,
        int compCacheMb = 0,
        int stagedMaxOps = 0,
        int stagedMaxDirtyNodes = 0,
        int stagedMaxDelayedRefs = 0,
        BtrfsEventLog? eventLog = null) =>
        Resolve(
            profile,
            readOnly,
            syncMode,
            compression,
            discard,
            dirtyMb,
            backpressureMb,
            flushIntervalMs,
            nodeCacheNodes,
            compCacheMb,
            stagedMaxOps,
            stagedMaxDirtyNodes,
            stagedMaxDelayedRefs,
            eventLog,
            PostSbSyncMode.Always);

    /// <summary>
    /// Resolves effective <see cref="BtrfsOptions"/> with explicit <see cref="PostSbSyncMode"/> selection.
    /// </summary>
    public static BtrfsOptions Resolve(
        BtrfsTuningProfile profile,
        bool readOnly,
        bool syncMode,
        byte compression,
        bool discard,
        int dirtyMb,
        int backpressureMb,
        int flushIntervalMs,
        int nodeCacheNodes,
        int compCacheMb,
        int stagedMaxOps,
        int stagedMaxDirtyNodes,
        int stagedMaxDelayedRefs,
        BtrfsEventLog? eventLog,
        PostSbSyncMode postSbSync,
        bool degraded = false,
        bool degradedRw = false)
    {
        var preset = GetTuningPreset(profile);
        long dirtyBytes = dirtyMb > 0 ? (long)dirtyMb * 1024L * 1024L : preset.DirtyFlushThresholdBytes;
        long bpBytes;
        if (backpressureMb > 0)
            bpBytes = (long)backpressureMb * 1024L * 1024L;
        else if (dirtyMb > 0)
            bpBytes = Math.Max(dirtyBytes * 3, preset.DirtyBackpressureBytes);
        else
            bpBytes = preset.DirtyBackpressureBytes;

        bool effDegraded = degraded || degradedRw;
        bool effReadOnly = readOnly || (effDegraded && !degradedRw);

        return new BtrfsOptions
        {
            Profile = preset.Profile,
            SyncMode = syncMode,
            Compression = compression,
            DiscardOnFree = !effReadOnly && discard,
            PostSbSync = postSbSync,
            Degraded = effDegraded,
            DegradedRW = !effReadOnly && degradedRw,
            DirtyFlushThresholdBytes = dirtyBytes,
            DirtyBackpressureBytes = bpBytes,
            BackgroundFlushInterval = flushIntervalMs > 0 ? TimeSpan.FromMilliseconds(flushIntervalMs) : preset.BackgroundFlushInterval,
            NodeCacheCapacity = nodeCacheNodes > 0 ? nodeCacheNodes : preset.NodeCacheCapacity,
            CompressedExtentCacheBytes = compCacheMb > 0 ? (long)compCacheMb * 1024L * 1024L : preset.CompressedExtentCacheBytes,
            StagedMetaMaxOps = stagedMaxOps > 0 ? stagedMaxOps : preset.StagedMetaMaxOps,
            StagedMetaMaxDirtyNodes = stagedMaxDirtyNodes > 0 ? stagedMaxDirtyNodes : preset.StagedMetaMaxDirtyNodes,
            StagedMetaMaxDelayedRefs = stagedMaxDelayedRefs > 0 ? stagedMaxDelayedRefs : preset.StagedMetaMaxDelayedRefs,
            EventLog = eventLog,
        };
    }

    public static byte ParseCompression(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
            return BtrfsConstants.CompressNone;
        return value.Trim().ToLowerInvariant() switch
        {
            "none" or "no" or "off" => BtrfsConstants.CompressNone,
            "zlib" => BtrfsConstants.CompressZlib,
            "lzo" => BtrfsConstants.CompressLzo,
            "zstd" => BtrfsConstants.CompressZstd,
            _ => throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: unsupported compression algorithm '{value}' (expected none|zlib|zstd|lzo)"),
        };
    }

    public static string CompressionName(byte algo) => algo switch
    {
        BtrfsConstants.CompressNone => "none",
        BtrfsConstants.CompressZlib => "zlib",
        BtrfsConstants.CompressLzo => "lzo",
        BtrfsConstants.CompressZstd => "zstd",
        _ => $"unknown({algo})",
    };

    public static ulong ParseProfile(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs: empty RAID profile");
        return value.Trim().ToLowerInvariant() switch
        {
            "single" => 0UL,
            "dup" => BtrfsConstants.BlockGroupDup,
            "raid0" => BtrfsConstants.BlockGroupRaid0,
            "raid1" => BtrfsConstants.BlockGroupRaid1,
            "raid10" => BtrfsConstants.BlockGroupRaid10,
            "raid1c3" => BtrfsConstants.BlockGroupRaid1C3,
            "raid1c4" => BtrfsConstants.BlockGroupRaid1C4,
            "raid5" => BtrfsConstants.BlockGroupRaid5,
            "raid6" => BtrfsConstants.BlockGroupRaid6,
            _ => throw new BtrfsException(
                BtrfsErrorKind.UnsupportedProfile,
                $"btrfs: unsupported RAID profile '{value}' (supported: single, dup, raid0, raid1, raid10, raid1c3, raid1c4, raid5, raid6)"),
        };
    }

    public static string ProfileName(ulong profile) => (profile & BtrfsConstants.BlockGroupProfileMask) switch
    {
        0 => "single",
        BtrfsConstants.BlockGroupDup => "dup",
        BtrfsConstants.BlockGroupRaid0 => "raid0",
        BtrfsConstants.BlockGroupRaid1 => "raid1",
        BtrfsConstants.BlockGroupRaid10 => "raid10",
        BtrfsConstants.BlockGroupRaid1C3 => "raid1c3",
        BtrfsConstants.BlockGroupRaid1C4 => "raid1c4",
        BtrfsConstants.BlockGroupRaid5 => "raid5",
        BtrfsConstants.BlockGroupRaid6 => "raid6",
        _ => $"0x{profile:x}",
    };

    public static byte ProfileToStripeEncoding(ulong profile) => (profile & BtrfsConstants.BlockGroupProfileMask) switch
    {
        BtrfsConstants.BlockGroupRaid0 => BtrfsConstants.StripeRaid0,
        BtrfsConstants.BlockGroupRaid1 => BtrfsConstants.StripeRaid1,
        BtrfsConstants.BlockGroupDup => BtrfsConstants.StripeDup,
        BtrfsConstants.BlockGroupRaid10 => BtrfsConstants.StripeRaid10,
        BtrfsConstants.BlockGroupRaid5 => BtrfsConstants.StripeRaid5,
        BtrfsConstants.BlockGroupRaid6 => BtrfsConstants.StripeRaid6,
        BtrfsConstants.BlockGroupRaid1C3 => BtrfsConstants.StripeRaid1C3,
        BtrfsConstants.BlockGroupRaid1C4 => BtrfsConstants.StripeRaid1C4,
        _ => 0,
    };
}
