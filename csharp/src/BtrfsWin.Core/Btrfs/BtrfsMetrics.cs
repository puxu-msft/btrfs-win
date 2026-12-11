using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

public enum WritebackTrigger
{
    Threshold,
    Backpressure,
    Timer,
    WinFspFlush,
    ExplicitFlush,
    StagedMeta,
    Unmount,
}

/// <summary>
/// Zero-allocation atomic metrics for BtrfsFileSystem writeback, commit sub-stages, compression, and cache.
/// Hot paths use only Interlocked operations and Stopwatch.GetTimestamp(), with 64-byte cache-line padding
/// separating concurrent lock-wait, data-I/O, compression/csum, and commit sub-stage groups.
/// </summary>
[StructLayout(LayoutKind.Sequential)]
public sealed class BtrfsMetrics
{
    private static readonly double TicksToUs = 1_000_000.0 / Stopwatch.Frequency;
    public readonly long StartTimestamp = Stopwatch.GetTimestamp();

    private long _pad0, _pad1, _pad2, _pad3, _pad4, _pad5, _pad6, _pad7;

    // Hot concurrent writeback lock-wait counters (isolated 64B cache line)
    public long WbLockWaitTicks;
    public long MetaLockWaitTicks;
    public long FlushingWaitTicks;
    private long _padW3, _padW4, _padW5, _padW6, _padW7;

    // Hot concurrent data write counters (isolated 64B cache line)
    public long DataWriteTicks;
    public long DataWriteCalls;
    public long DataWriteBytes;
    private long _padD3, _padD4, _padD5, _padD6, _padD7;

    // Hot concurrent data read breakdown counters (isolated 64B cache line)
    public long ReadCsumLookupTicks;
    public long ReadVhdxIoTicks;
    public long ReadVerifyTicks;
    private long _padR3, _padR4, _padR5, _padR6, _padR7;

    // Hot concurrent compression & csum counters (isolated 64B cache line)
    public long CompressTicks;
    public long CompressAttempts;
    public long CompressHits;
    public long CompressInlineHits;
    public long CompressMisses;
    public long CompressHeuristicSkips;
    public long CompressInBytes;
    public long CompressOutBytes;

    public long CsumTicks;
    public long CsumBytes;
    private long _padH2, _padH3, _padH4, _padH5, _padH6, _padH7;

    // Writeback triggers & commit batch totals
    public long TriggerThreshold;
    public long TriggerBackpressure;
    public long TriggerTimer;
    public long TriggerWinFspFlush;
    public long TriggerExplicitFlush;
    public long TriggerStagedMeta;
    public long TriggerUnmount;

    public long CommitsTotal;
    public long BatchBytesTotal;
    public long BatchFilesTotal;

    // Commit sub-stage timings (raw Stopwatch ticks) & counters
    public long ListExtentsTicks;
    public long ListExtentsCalls;
    public long ListExtentsItemsScanned;
    public long AppendFastPathHits;

    public long CommitPrepTicks;
    public long CommitMetaHoldTicks;
    public long BtreeConvergeTicks;
    public long BtreeDirtyNodesTotal;
    public long BtreeDelayedRefsTotal;
    public long BtreeCsumItemsTotal;

    public long TreeWriteTicks;
    public long PreSbSyncTicks;
    public long SbWriteTicks;
    public long PostSbSyncTicks;
    public long PostSbSyncSkipped;

    // Latency histograms (zero-allocation fixed buckets + CAS max)
    public LatencyHistogram CommitTotalLatency { get; } = new();
    public LatencyHistogram PreSbSyncLatency { get; } = new();

    // Startup & SpaceAllocator initialization observability
    public long VhdxOpenTicks;
    public long ChunkTreeLoadTicks;
    public long RootTreeLoadTicks;
    public long SpaceAllocInitTicks;
    public string SpaceAllocSource = "uninitialized";
    public long SpaceAllocNodesRead;
    public int SpaceAllocBgCount;

    // Online maintenance observability (cold path only, zero hot-path overhead)
    public long MaintScrubRuns;
    public long MaintScrubRepaired;
    public long MaintScrubErrors;
    public long MaintScrubDurationTicks;
    public long MaintBalanceRuns;
    public long MaintBalanceChunksRelocated;
    public long MaintBalanceExtentsMoved;
    public long MaintBalanceDurationTicks;
    public long MaintDiscardRuns;
    public long MaintDiscardRanges;
    public long MaintDiscardBytes;
    public long MaintDiscardDurationTicks;
    public long MaintCancelledTotal;
    public long MaintFailedTotal;
    public long MaintBusyRejectedTotal;
    public long MaintIoctlCalls;
    public long MaintIoctlDenied;

    // RAID5/6 parity & recovery observability (zero overhead on non-RAID5/6 volumes)
    public long Raid56FullStripeWrites;
    public long Raid56RmwWrites;
    public long Raid56ReadRebuilds;
    public long Raid56ScrubParityErrors;
    public long Raid56ScrubParityRepaired;

    // Zoned Btrfs / HM-SMR observability
    public long ZonedResets;
    public long ZonedSbLogWrites;
    public long ZonedActiveZones;
    public long ZonedWpErrors;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static long ToMicroseconds(long ticks) => (long)(ticks * TicksToUs);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static double ToMilliseconds(long ticks) => ticks * 1000.0 / Stopwatch.Frequency;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void RecordTrigger(WritebackTrigger trigger)
    {
        switch (trigger)
        {
            case WritebackTrigger.Threshold: Interlocked.Increment(ref TriggerThreshold); break;
            case WritebackTrigger.Backpressure: Interlocked.Increment(ref TriggerBackpressure); break;
            case WritebackTrigger.Timer: Interlocked.Increment(ref TriggerTimer); break;
            case WritebackTrigger.WinFspFlush: Interlocked.Increment(ref TriggerWinFspFlush); break;
            case WritebackTrigger.ExplicitFlush: Interlocked.Increment(ref TriggerExplicitFlush); break;
            case WritebackTrigger.StagedMeta: Interlocked.Increment(ref TriggerStagedMeta); break;
            case WritebackTrigger.Unmount: Interlocked.Increment(ref TriggerUnmount); break;
        }
    }

    private static void WriteHistogram(Utf8JsonWriter w, string name, in LatencyHistogramSnapshot h)
    {
        w.WriteStartObject(name);
        w.WriteNumber("le_1ms", h.Le1Ms);
        w.WriteNumber("le_10ms", h.Le10Ms);
        w.WriteNumber("le_50ms", h.Le50Ms);
        w.WriteNumber("le_250ms", h.Le250Ms);
        w.WriteNumber("le_1s", h.Le1S);
        w.WriteNumber("gt_1s", h.Gt1S);
        w.WriteNumber("max_us", h.MaxUs);
        w.WriteEndObject();
    }

    public static byte[] SerializeSnapshotJson(
        BtrfsFileSystem fs,
        DeviceSet? devices = null,
        WinFspMetrics? winFsp = null,
        BtrfsMetricsConfigSnapshot? config = null)
    {
        var m = fs.Metrics;
        var sb = fs.Superblock;
        using var ms = new MemoryStream(8192);
        using (var w = new Utf8JsonWriter(ms, new JsonWriterOptions { Indented = true }))
        {
            w.WriteStartObject();
            w.WriteString("timestamp_utc", DateTime.UtcNow.ToString("O"));
            double uptimeSec = (Stopwatch.GetTimestamp() - m.StartTimestamp) / (double)Stopwatch.Frequency;
            w.WriteNumber("uptime_sec", Math.Round(uptimeSec, 3));
            w.WriteNumber("generation", sb.Generation);

            // Effective config / profile metadata for self-describing A/B comparisons
            bool effectiveVhdxLog = false;
            if (devices is not null)
            {
                foreach (var mem in devices.Members)
                {
                    if (UnwrapVhdx(mem.Device) is { WriteLogEnabled: true })
                    {
                        effectiveVhdxLog = true;
                        break;
                    }
                }
            }
            w.WriteStartObject("config");
            w.WriteString("profile", BtrfsOptions.TuningProfileName(fs.Options.Profile));
            w.WriteString("compression", BtrfsOptions.CompressionName(fs.Options.Compression));
            w.WriteString("csum", Checksums.CsumTypeName(sb.CsumType));
            w.WriteString("post_sb_sync", BtrfsOptions.PostSbSyncModeName(fs.Options.PostSbSync));
            w.WriteBoolean("effective_vhdx_log", effectiveVhdxLog);
            w.WriteNumber("dirty_mb", Math.Round(fs.Options.DirtyFlushThresholdBytes / (1024.0 * 1024.0), 2));
            w.WriteNumber("backpressure_mb", Math.Round(fs.EffectiveBackpressureBytes / (1024.0 * 1024.0), 2));
            long flushMs = fs.Options.BackgroundFlushInterval == Timeout.InfiniteTimeSpan
                ? -1
                : (long)fs.Options.BackgroundFlushInterval.TotalMilliseconds;
            w.WriteNumber("flush_interval_ms", flushMs);
            w.WriteNumber("node_cache_capacity", fs.Options.NodeCacheCapacity);
            w.WriteNumber("comp_cache_mb", Math.Round(fs.Options.CompressedExtentCacheBytes / (1024.0 * 1024.0), 2));
            w.WriteNumber("staged_max_ops", fs.Options.StagedMetaMaxOps);
            w.WriteNumber("staged_max_dirty_nodes", fs.Options.StagedMetaMaxDirtyNodes);
            w.WriteNumber("staged_max_delayed_refs", fs.Options.StagedMetaMaxDelayedRefs);
            if (config is not null)
            {
                if (config.FileInfoTimeoutMs.HasValue)
                {
                    if (config.FileInfoTimeoutMs.Value == uint.MaxValue)
                        w.WriteString("file_info_timeout_ms", "infinite");
                    else
                        w.WriteNumber("file_info_timeout_ms", config.FileInfoTimeoutMs.Value);
                }
                else
                {
                    w.WriteNull("file_info_timeout_ms");
                }
                w.WriteNumber("dir_case_cache_max_dirs", config.DirCaseCacheMaxDirs);
                w.WriteNumber("dir_case_cache_max_entries", config.DirCaseCacheMaxEntries);
                w.WriteBoolean("live_upgrade_active", config.LiveUpgradeActive);
                w.WriteBoolean("enable_streams", config.EnableStreams);
            }
            else
            {
                w.WriteNull("file_info_timeout_ms");
                w.WriteBoolean("live_upgrade_active", false);
                w.WriteBoolean("enable_streams", true);
            }
            w.WriteEndObject();

            // Startup & allocator initialization timings
            w.WriteStartObject("startup");
            long vhdxTicks = Volatile.Read(ref m.VhdxOpenTicks);
            if (vhdxTicks == 0 && devices is not null)
                vhdxTicks = devices.OpenDurationTicks;
            w.WriteNumber("vhdx_open_us", ToMicroseconds(vhdxTicks));
            w.WriteNumber("chunk_tree_load_us", ToMicroseconds(Volatile.Read(ref m.ChunkTreeLoadTicks)));
            w.WriteNumber("root_tree_load_us", ToMicroseconds(Volatile.Read(ref m.RootTreeLoadTicks)));
            w.WriteNumber("space_alloc_init_us", ToMicroseconds(Volatile.Read(ref m.SpaceAllocInitTicks)));
            w.WriteString("space_alloc_source", Volatile.Read(ref m.SpaceAllocSource));
            w.WriteNumber("space_alloc_nodes_read", Volatile.Read(ref m.SpaceAllocNodesRead));
            w.WriteNumber("space_alloc_bg_count", Volatile.Read(ref m.SpaceAllocBgCount));
            w.WriteEndObject();

            // WinFsp layer
            if (winFsp is not null)
            {
                w.WriteStartObject("winfsp");
                w.WriteNumber("cb_write_calls", Volatile.Read(ref winFsp.WriteCalls));
                w.WriteNumber("cb_write_bytes", Volatile.Read(ref winFsp.WriteBytes));
                w.WriteNumber("cb_write_us", ToMicroseconds(Volatile.Read(ref winFsp.WriteTicks)));
                WriteHistogram(w, "cb_write_latency", winFsp.WriteLatency.Snapshot());
                w.WriteNumber("cb_read_calls", Volatile.Read(ref winFsp.ReadCalls));
                w.WriteNumber("cb_read_bytes", Volatile.Read(ref winFsp.ReadBytes));
                w.WriteNumber("cb_read_us", ToMicroseconds(Volatile.Read(ref winFsp.ReadTicks)));
                w.WriteNumber("cb_flush_calls", Volatile.Read(ref winFsp.FlushCalls));
                w.WriteNumber("cb_flush_us", ToMicroseconds(Volatile.Read(ref winFsp.FlushTicks)));
                w.WriteNumber("cb_get_file_info_calls", Volatile.Read(ref winFsp.GetFileInfoCalls));
                w.WriteNumber("cb_get_file_info_us", ToMicroseconds(Volatile.Read(ref winFsp.GetFileInfoTicks)));
                w.WriteNumber("cb_get_security_calls", Volatile.Read(ref winFsp.GetSecurityCalls));
                w.WriteNumber("cb_get_security_us", ToMicroseconds(Volatile.Read(ref winFsp.GetSecurityTicks)));
                w.WriteNumber("cb_create_calls", Volatile.Read(ref winFsp.CreateCalls));
                w.WriteNumber("cb_create_us", ToMicroseconds(Volatile.Read(ref winFsp.CreateTicks)));
                w.WriteNumber("cb_set_file_size_calls", Volatile.Read(ref winFsp.SetFileSizeCalls));
                w.WriteNumber("cb_set_file_size_us", ToMicroseconds(Volatile.Read(ref winFsp.SetFileSizeTicks)));
                w.WriteNumber("cb_open_calls", Volatile.Read(ref winFsp.OpenCalls));
                w.WriteNumber("cb_open_us", ToMicroseconds(Volatile.Read(ref winFsp.OpenTicks)));
                w.WriteNumber("cb_close_calls", Volatile.Read(ref winFsp.CloseCalls));
                w.WriteNumber("cb_close_us", ToMicroseconds(Volatile.Read(ref winFsp.CloseTicks)));
                w.WriteNumber("cb_cleanup_calls", Volatile.Read(ref winFsp.CleanupCalls));
                w.WriteNumber("cb_cleanup_us", ToMicroseconds(Volatile.Read(ref winFsp.CleanupTicks)));
                w.WriteNumber("cb_read_dir_calls", Volatile.Read(ref winFsp.ReadDirCalls));
                w.WriteNumber("cb_read_dir_us", ToMicroseconds(Volatile.Read(ref winFsp.ReadDirTicks)));
                w.WriteNumber("cb_get_sec_by_name_calls", Volatile.Read(ref winFsp.GetSecByNameCalls));
                w.WriteNumber("cb_get_sec_by_name_us", ToMicroseconds(Volatile.Read(ref winFsp.GetSecByNameTicks)));
                w.WriteNumber("cb_set_basic_info_calls", Volatile.Read(ref winFsp.SetBasicInfoCalls));
                w.WriteNumber("cb_set_basic_info_us", ToMicroseconds(Volatile.Read(ref winFsp.SetBasicInfoTicks)));
                w.WriteNumber("cb_rename_calls", Volatile.Read(ref winFsp.RenameCalls));
                w.WriteNumber("cb_rename_us", ToMicroseconds(Volatile.Read(ref winFsp.RenameTicks)));
                w.WriteNumber("cb_can_delete_or_set_delete_calls", Volatile.Read(ref winFsp.CanDeleteOrSetDeleteCalls));
                w.WriteNumber("cb_can_delete_or_set_delete_us", ToMicroseconds(Volatile.Read(ref winFsp.CanDeleteOrSetDeleteTicks)));
                w.WriteNumber("open_handles_current", Volatile.Read(ref winFsp.OpenHandlesCurrent));
                w.WriteNumber("open_handles_peak", Volatile.Read(ref winFsp.OpenHandlesPeak));
                w.WriteNumber("case_cache_hits", Volatile.Read(ref winFsp.CaseCacheHits));
                w.WriteNumber("case_cache_misses", Volatile.Read(ref winFsp.CaseCacheMisses));
                w.WriteNumber("case_cache_dir_scans", Volatile.Read(ref winFsp.CaseCacheDirScans));
                w.WriteNumber("case_cache_entries", Volatile.Read(ref winFsp.CaseCacheEntries));
                w.WriteStartObject("write_size_buckets");
                w.WriteNumber("le_4k", Volatile.Read(ref winFsp.WriteBucketLe4K));
                w.WriteNumber("le_64k", Volatile.Read(ref winFsp.WriteBucketLe64K));
                w.WriteNumber("le_256k", Volatile.Read(ref winFsp.WriteBucketLe256K));
                w.WriteNumber("le_1m", Volatile.Read(ref winFsp.WriteBucketLe1M));
                w.WriteNumber("gt_1m", Volatile.Read(ref winFsp.WriteBucketGt1M));
                w.WriteEndObject();
                w.WriteEndObject();
            }

            // Read breakdown layer
            w.WriteStartObject("read");
            w.WriteNumber("read_csum_lookup_us", ToMicroseconds(Volatile.Read(ref m.ReadCsumLookupTicks)));
            w.WriteNumber("read_dev_io_us", ToMicroseconds(Volatile.Read(ref m.ReadVhdxIoTicks)));
            w.WriteNumber("read_verify_us", ToMicroseconds(Volatile.Read(ref m.ReadVerifyTicks)));
            w.WriteEndObject();

            // Online maintenance layer
            w.WriteStartObject("maintenance");
            w.WriteNumber("scrub_runs", Volatile.Read(ref m.MaintScrubRuns));
            w.WriteNumber("scrub_repaired", Volatile.Read(ref m.MaintScrubRepaired));
            w.WriteNumber("scrub_errors", Volatile.Read(ref m.MaintScrubErrors));
            w.WriteNumber("scrub_duration_us", ToMicroseconds(Volatile.Read(ref m.MaintScrubDurationTicks)));
            w.WriteNumber("balance_runs", Volatile.Read(ref m.MaintBalanceRuns));
            w.WriteNumber("balance_chunks_relocated", Volatile.Read(ref m.MaintBalanceChunksRelocated));
            w.WriteNumber("balance_extents_moved", Volatile.Read(ref m.MaintBalanceExtentsMoved));
            w.WriteNumber("balance_duration_us", ToMicroseconds(Volatile.Read(ref m.MaintBalanceDurationTicks)));
            w.WriteNumber("discard_runs", Volatile.Read(ref m.MaintDiscardRuns));
            w.WriteNumber("discard_ranges", Volatile.Read(ref m.MaintDiscardRanges));
            w.WriteNumber("discard_bytes", Volatile.Read(ref m.MaintDiscardBytes));
            w.WriteNumber("discard_duration_us", ToMicroseconds(Volatile.Read(ref m.MaintDiscardDurationTicks)));
            w.WriteNumber("cancelled_total", Volatile.Read(ref m.MaintCancelledTotal));
            w.WriteNumber("failed_total", Volatile.Read(ref m.MaintFailedTotal));
            w.WriteNumber("busy_rejected_total", Volatile.Read(ref m.MaintBusyRejectedTotal));
            w.WriteNumber("ioctl_calls", Volatile.Read(ref m.MaintIoctlCalls));
            w.WriteNumber("ioctl_denied", Volatile.Read(ref m.MaintIoctlDenied));
            w.WriteEndObject();

            // Zoned Btrfs / HM-SMR layer
            w.WriteStartObject("zoned");
            w.WriteBoolean("enabled", fs.IsZoned);
            w.WriteNumber("zone_size", fs.ZoneSize);
            w.WriteNumber("zoned_resets", Volatile.Read(ref m.ZonedResets));
            w.WriteNumber("zoned_sb_log_writes", Volatile.Read(ref m.ZonedSbLogWrites));
            w.WriteNumber("zoned_active_zones", Volatile.Read(ref m.ZonedActiveZones));
            w.WriteNumber("zoned_wp_errors", Volatile.Read(ref m.ZonedWpErrors));
            w.WriteEndObject();

            // Writeback layer
            w.WriteStartObject("writeback");
            w.WriteNumber("commits_total", Volatile.Read(ref m.CommitsTotal));
            w.WriteNumber("batch_bytes_total", Volatile.Read(ref m.BatchBytesTotal));
            w.WriteNumber("batch_files_total", Volatile.Read(ref m.BatchFilesTotal));
            w.WriteNumber("dirty_bytes_current", fs.CurrentDirtyBytes);
            w.WriteNumber("flushing_bytes_current", fs.CurrentFlushingBytes);
            w.WriteNumber("wb_lock_wait_us", ToMicroseconds(Volatile.Read(ref m.WbLockWaitTicks)));
            w.WriteNumber("meta_lock_wait_us", ToMicroseconds(Volatile.Read(ref m.MetaLockWaitTicks)));
            w.WriteNumber("flushing_wait_us", ToMicroseconds(Volatile.Read(ref m.FlushingWaitTicks)));
            w.WriteStartObject("triggers");
            w.WriteNumber("threshold", Volatile.Read(ref m.TriggerThreshold));
            w.WriteNumber("backpressure", Volatile.Read(ref m.TriggerBackpressure));
            w.WriteNumber("timer", Volatile.Read(ref m.TriggerTimer));
            w.WriteNumber("winfsp_flush", Volatile.Read(ref m.TriggerWinFspFlush));
            w.WriteNumber("explicit_flush", Volatile.Read(ref m.TriggerExplicitFlush));
            w.WriteNumber("staged_meta", Volatile.Read(ref m.TriggerStagedMeta));
            w.WriteNumber("unmount", Volatile.Read(ref m.TriggerUnmount));
            w.WriteEndObject();
            w.WriteEndObject();

            // Commit sub-stages
            w.WriteStartObject("commit");
            w.WriteNumber("list_extents_us", ToMicroseconds(Volatile.Read(ref m.ListExtentsTicks)));
            w.WriteNumber("list_extents_calls", Volatile.Read(ref m.ListExtentsCalls));
            w.WriteNumber("list_extents_items_scanned", Volatile.Read(ref m.ListExtentsItemsScanned));
            w.WriteNumber("append_fast_path_hits", Volatile.Read(ref m.AppendFastPathHits));
            w.WriteNumber("compress_us", ToMicroseconds(Volatile.Read(ref m.CompressTicks)));
            w.WriteNumber("compress_attempts", Volatile.Read(ref m.CompressAttempts));
            w.WriteNumber("compress_hits", Volatile.Read(ref m.CompressHits));
            w.WriteNumber("compress_inline_hits", Volatile.Read(ref m.CompressInlineHits));
            w.WriteNumber("compress_misses", Volatile.Read(ref m.CompressMisses));
            w.WriteNumber("compress_heuristic_skips", Volatile.Read(ref m.CompressHeuristicSkips));
            w.WriteNumber("compress_in_bytes", Volatile.Read(ref m.CompressInBytes));
            w.WriteNumber("compress_out_bytes", Volatile.Read(ref m.CompressOutBytes));
            w.WriteNumber("csum_us", ToMicroseconds(Volatile.Read(ref m.CsumTicks)));
            w.WriteNumber("csum_bytes", Volatile.Read(ref m.CsumBytes));
            w.WriteNumber("data_write_us", ToMicroseconds(Volatile.Read(ref m.DataWriteTicks)));
            w.WriteNumber("data_write_calls", Volatile.Read(ref m.DataWriteCalls));
            w.WriteNumber("data_write_bytes", Volatile.Read(ref m.DataWriteBytes));
            w.WriteNumber("commit_prep_us", ToMicroseconds(Volatile.Read(ref m.CommitPrepTicks)));
            w.WriteNumber("commit_meta_hold_us", ToMicroseconds(Volatile.Read(ref m.CommitMetaHoldTicks)));
            w.WriteNumber("btree_converge_us", ToMicroseconds(Volatile.Read(ref m.BtreeConvergeTicks)));
            w.WriteNumber("btree_dirty_nodes_total", Volatile.Read(ref m.BtreeDirtyNodesTotal));
            w.WriteNumber("btree_delayed_refs_total", Volatile.Read(ref m.BtreeDelayedRefsTotal));
            w.WriteNumber("btree_csum_items_total", Volatile.Read(ref m.BtreeCsumItemsTotal));
            w.WriteNumber("tree_write_us", ToMicroseconds(Volatile.Read(ref m.TreeWriteTicks)));
            w.WriteNumber("pre_sb_sync_us", ToMicroseconds(Volatile.Read(ref m.PreSbSyncTicks)));
            w.WriteNumber("sb_write_us", ToMicroseconds(Volatile.Read(ref m.SbWriteTicks)));
            w.WriteNumber("post_sb_sync_us", ToMicroseconds(Volatile.Read(ref m.PostSbSyncTicks)));
            w.WriteNumber("post_sb_sync_skipped", Volatile.Read(ref m.PostSbSyncSkipped));
            w.WriteNumber("last_written_sb_gen", fs.CommittedSuperblockGeneration);
            w.WriteNumber("last_synced_sb_gen", fs.SyncedSuperblockGeneration);
            w.WriteNumber("pending_pin_bytes", fs.TotalPinnedBytes);
            WriteHistogram(w, "commit_total_latency", m.CommitTotalLatency.Snapshot());
            WriteHistogram(w, "pre_sb_sync_latency", m.PreSbSyncLatency.Snapshot());
            w.WriteEndObject();

            // RAID5/6 observability
            w.WriteStartObject("raid56");
            w.WriteNumber("full_stripe_writes", Volatile.Read(ref m.Raid56FullStripeWrites));
            w.WriteNumber("rmw_writes", Volatile.Read(ref m.Raid56RmwWrites));
            w.WriteNumber("read_rebuilds", Volatile.Read(ref m.Raid56ReadRebuilds));
            w.WriteNumber("scrub_parity_errors", Volatile.Read(ref m.Raid56ScrubParityErrors));
            w.WriteNumber("scrub_parity_repaired", Volatile.Read(ref m.Raid56ScrubParityRepaired));
            w.WriteEndObject();

            // VHDX layer (aggregated across any VhdxBlockDevice members)
            if (devices is not null)
            {
                long vWriteCalls = 0, vWriteBytes = 0, vReadCalls = 0, vReadBytes = 0;
                long vBlocksAlloc = 0, vSetLenTicks = 0, vAllocFlushTicks = 0, vBatFlushTicks = 0;
                long vBatEntries = 0, vBatBatches = 0, vSyncCalls = 0, vSyncTicks = 0, vRwLockWaitTicks = 0;
                LatencyHistogramSnapshot vSyncHist = default;
                int vhdxCount = 0;
                foreach (var mem in devices.Members)
                {
                    if (UnwrapVhdx(mem.Device) is { } vhdx)
                    {
                        vhdxCount++;
                        var vm = vhdx.Metrics;
                        vWriteCalls += Volatile.Read(ref vm.WriteCalls);
                        vWriteBytes += Volatile.Read(ref vm.WriteBytes);
                        vReadCalls += Volatile.Read(ref vm.ReadCalls);
                        vReadBytes += Volatile.Read(ref vm.ReadBytes);
                        vBlocksAlloc += Volatile.Read(ref vm.BlocksAllocated);
                        vSetLenTicks += Volatile.Read(ref vm.SetLengthTicks);
                        vAllocFlushTicks += Volatile.Read(ref vm.AllocFlushTicks);
                        vBatFlushTicks += Volatile.Read(ref vm.BatFlushTicks);
                        vBatEntries += Volatile.Read(ref vm.BatEntriesPublished);
                        vBatBatches += Volatile.Read(ref vm.BatBatchFlushes);
                        vSyncCalls += Volatile.Read(ref vm.SyncCalls);
                        vSyncTicks += Volatile.Read(ref vm.SyncTicks);
                        vRwLockWaitTicks += Volatile.Read(ref vm.RwLockWaitTicks);
                        vSyncHist = LatencyHistogramSnapshot.Merge(vSyncHist, vm.SyncLatency.Snapshot());
                    }
                }
                if (vhdxCount > 0)
                {
                    w.WriteStartObject("vhdx");
                    w.WriteNumber("devices", vhdxCount);
                    w.WriteNumber("write_calls", vWriteCalls);
                    w.WriteNumber("write_bytes", vWriteBytes);
                    w.WriteNumber("read_calls", vReadCalls);
                    w.WriteNumber("read_bytes", vReadBytes);
                    w.WriteNumber("blocks_allocated", vBlocksAlloc);
                    w.WriteNumber("set_length_us", ToMicroseconds(vSetLenTicks));
                    w.WriteNumber("alloc_flush_us", ToMicroseconds(vAllocFlushTicks));
                    w.WriteNumber("bat_flush_us", ToMicroseconds(vBatFlushTicks));
                    w.WriteNumber("bat_entries_published", vBatEntries);
                    w.WriteNumber("bat_batch_flushes", vBatBatches);
                    w.WriteNumber("sync_calls", vSyncCalls);
                    w.WriteNumber("sync_us", ToMicroseconds(vSyncTicks));
                    w.WriteNumber("rwlock_wait_us", ToMicroseconds(vRwLockWaitTicks));
                    WriteHistogram(w, "sync_latency", vSyncHist);
                    w.WriteEndObject();
                }
            }

            // Cache & GC
            w.WriteStartObject("node_cache");
            w.WriteNumber("hits", fs.NodeCache.Hits);
            w.WriteNumber("misses", fs.NodeCache.Misses);
            w.WriteNumber("evictions", fs.NodeCache.Evictions);
            w.WriteNumber("capacity", fs.Options.NodeCacheCapacity);
            w.WriteEndObject();

            w.WriteStartObject("gc");
            w.WriteNumber("gen0", GC.CollectionCount(0));
            w.WriteNumber("gen1", GC.CollectionCount(1));
            w.WriteNumber("gen2", GC.CollectionCount(2));
            w.WriteNumber("heap_bytes", GC.GetTotalMemory(false));
            w.WriteNumber("allocated_bytes_total", GC.GetTotalAllocatedBytes(false));
            w.WriteNumber("committed_bytes", GC.GetGCMemoryInfo().TotalCommittedBytes);
            w.WriteEndObject();

            w.WriteEndObject();
        }
        return ms.ToArray();
    }

    private static VhdxBlockDevice? UnwrapVhdx(IBlockDevice dev)
    {
        if (dev is VhdxBlockDevice v) return v;
        if (dev is PartitionSliceBlockDevice slice) return UnwrapVhdx(slice.Inner);
        return null;
    }

    public static void WriteSnapshotToFileAtomic(
        string path,
        BtrfsFileSystem fs,
        DeviceSet? devices = null,
        WinFspMetrics? winFsp = null,
        BtrfsMetricsConfigSnapshot? config = null)
    {
        byte[] json = SerializeSnapshotJson(fs, devices, winFsp, config);
        string? dir = Path.GetDirectoryName(Path.GetFullPath(path));
        if (!string.IsNullOrEmpty(dir))
            Directory.CreateDirectory(dir);
        string tmp = path + ".tmp";
        File.WriteAllBytes(tmp, json);
        File.Move(tmp, path, overwrite: true);
    }
}

public sealed record BtrfsMetricsConfigSnapshot(
    uint? FileInfoTimeoutMs,
    int DirCaseCacheMaxDirs,
    int DirCaseCacheMaxEntries,
    bool LiveUpgradeActive,
    bool EnableStreams = true);

/// <summary>
/// Zero-allocation atomic metrics for the WinFsp host callback layer,
/// with 64-byte cache-line padding isolating hot concurrent read, write, metadata, handle, and case-cache groups.
/// </summary>
[StructLayout(LayoutKind.Sequential)]
public sealed class WinFspMetrics
{
    private long _pad0, _pad1, _pad2, _pad3, _pad4, _pad5, _pad6, _pad7;

    // Hot concurrent Write callback counters (isolated 64B cache line)
    public long WriteCalls;
    public long WriteBytes;
    public long WriteTicks;
    public long WriteBucketLe4K;
    public long WriteBucketLe64K;
    public long WriteBucketLe256K;
    public long WriteBucketLe1M;
    public long WriteBucketGt1M;

    public LatencyHistogram WriteLatency { get; } = new();
    private long _padW0, _padW1, _padW2, _padW3, _padW4, _padW5, _padW6, _padW7;

    // Hot concurrent Read callback counters (isolated 64B cache line)
    public long ReadCalls;
    public long ReadBytes;
    public long ReadTicks;
    private long _padR3, _padR4, _padR5, _padR6, _padR7;

    // Hot concurrent Open/Close/GetSecByName/Create counters (isolated 64B cache line)
    public long OpenCalls;
    public long OpenTicks;
    public long CloseCalls;
    public long CloseTicks;
    public long GetSecByNameCalls;
    public long GetSecByNameTicks;
    public long CreateCalls;
    public long CreateTicks;

    // Hot concurrent CaseCache & handle counters (isolated 64B cache line)
    public long CaseCacheHits;
    public long CaseCacheMisses;
    public long CaseCacheDirScans;
    public long CaseCacheEntries;
    public long OpenHandlesCurrent;
    public long OpenHandlesPeak;
    private long _padC6, _padC7;

    // Lower-frequency metadata callback counters
    public long FlushCalls;
    public long FlushTicks;
    public long GetFileInfoCalls;
    public long GetFileInfoTicks;
    public long GetSecurityCalls;
    public long GetSecurityTicks;
    public long SetFileSizeCalls;
    public long SetFileSizeTicks;
    public long CleanupCalls;
    public long CleanupTicks;
    public long ReadDirCalls;
    public long ReadDirTicks;
    public long SetBasicInfoCalls;
    public long SetBasicInfoTicks;
    public long RenameCalls;
    public long RenameTicks;
    public long CanDeleteOrSetDeleteCalls;
    public long CanDeleteOrSetDeleteTicks;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void RecordWriteSizeBucket(long bytes)
    {
        if (bytes <= 4096) Interlocked.Increment(ref WriteBucketLe4K);
        else if (bytes <= 65536) Interlocked.Increment(ref WriteBucketLe64K);
        else if (bytes <= 262144) Interlocked.Increment(ref WriteBucketLe256K);
        else if (bytes <= 1048576) Interlocked.Increment(ref WriteBucketLe1M);
        else Interlocked.Increment(ref WriteBucketGt1M);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void SetOpenHandleCount(long current)
    {
        Volatile.Write(ref OpenHandlesCurrent, current);
        long peak = Volatile.Read(ref OpenHandlesPeak);
        while (current > peak)
        {
            long prev = Interlocked.CompareExchange(ref OpenHandlesPeak, current, peak);
            if (prev == peak)
                break;
            peak = prev;
        }
    }
}
