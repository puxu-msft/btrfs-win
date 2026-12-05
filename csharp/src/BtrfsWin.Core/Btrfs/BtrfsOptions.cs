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

    /// <summary>
    /// Transparent write compression algorithm (CompressNone / CompressZlib / CompressLzo / CompressZstd).
    /// </summary>
    public byte Compression { get; init; } = BtrfsConstants.CompressNone;

    /// <summary>
    /// When true (-discard), automatically issues Discard/TRIM on freed physical data ranges after commit.
    /// </summary>
    public bool DiscardOnFree { get; init; }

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
            _ => throw new BtrfsException(
                BtrfsErrorKind.UnsupportedProfile,
                $"btrfs: unsupported RAID profile '{value}' (supported: single, dup, raid0, raid1, raid10, raid1c3, raid1c4)"),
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
        _ => $"0x{profile:x}",
    };

    public static byte ProfileToStripeEncoding(ulong profile) => (profile & BtrfsConstants.BlockGroupProfileMask) switch
    {
        BtrfsConstants.BlockGroupRaid0 => BtrfsConstants.StripeRaid0,
        BtrfsConstants.BlockGroupRaid1 => BtrfsConstants.StripeRaid1,
        BtrfsConstants.BlockGroupDup => BtrfsConstants.StripeDup,
        BtrfsConstants.BlockGroupRaid10 => BtrfsConstants.StripeRaid10,
        BtrfsConstants.BlockGroupRaid1C3 => BtrfsConstants.StripeRaid1C3,
        BtrfsConstants.BlockGroupRaid1C4 => BtrfsConstants.StripeRaid1C4,
        _ => 0,
    };
}
