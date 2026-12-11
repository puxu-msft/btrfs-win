package btrfs

import (
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"sync/atomic"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

// WritebackTrigger identifies what initiated a COW writeback commit.
type WritebackTrigger int

const (
	TriggerThreshold WritebackTrigger = iota
	TriggerBackpressure
	TriggerTimer
	TriggerWinFspFlush
	TriggerExplicitFlush
	TriggerStagedMeta
	TriggerUnmount
)

func (t WritebackTrigger) String() string {
	switch t {
	case TriggerThreshold:
		return "Threshold"
	case TriggerBackpressure:
		return "Backpressure"
	case TriggerTimer:
		return "Timer"
	case TriggerWinFspFlush:
		return "WinFspFlush"
	case TriggerExplicitFlush:
		return "ExplicitFlush"
	case TriggerStagedMeta:
		return "StagedMeta"
	case TriggerUnmount:
		return "Unmount"
	default:
		return "Unknown"
	}
}

// Metrics holds zero-allocation atomic metrics for FS writeback, commit sub-stages,
// compression, checksums, startup, and space allocator initialization.
type Metrics struct {
	StartTime time.Time

	// Writeback triggers & lock waits
	TriggerThreshold     atomic.Int64
	TriggerBackpressure  atomic.Int64
	TriggerTimer         atomic.Int64
	TriggerWinFspFlush   atomic.Int64
	TriggerExplicitFlush atomic.Int64
	TriggerStagedMeta    atomic.Int64
	TriggerUnmount       atomic.Int64

	CommitsTotal    atomic.Int64
	BatchBytesTotal atomic.Int64
	BatchFilesTotal atomic.Int64
	WbLockWaitNs    atomic.Int64
	FlushingWaitNs  atomic.Int64

	// Commit sub-stage timings (nanoseconds) & counters
	ListExtentsNs           atomic.Int64
	ListExtentsCalls        atomic.Int64
	ListExtentsItemsScanned atomic.Int64
	AppendFastPathHits      atomic.Int64

	CompressNs             atomic.Int64
	CompressAttempts       atomic.Int64
	CompressHits           atomic.Int64
	CompressInlineHits     atomic.Int64
	CompressMisses         atomic.Int64
	CompressHeuristicSkips atomic.Int64
	CompressInBytes        atomic.Int64
	CompressOutBytes       atomic.Int64

	CsumNs    atomic.Int64
	CsumBytes atomic.Int64

	DataWriteNs    atomic.Int64
	DataWriteCalls atomic.Int64
	DataWriteBytes atomic.Int64

	BtreeConvergeNs       atomic.Int64
	BtreeDirtyNodesTotal  atomic.Int64
	BtreeDelayedRefsTotal atomic.Int64
	BtreeCsumItemsTotal   atomic.Int64

	TreeWriteNs       atomic.Int64
	PreSbSyncNs       atomic.Int64
	SbWriteNs         atomic.Int64
	PostSbSyncNs      atomic.Int64
	PostSbSyncSkipped atomic.Int64

	// Read-path sub-stage timings (nanoseconds, zero-allocation)
	ReadCsumLookupNs atomic.Int64
	ReadDevIoNs      atomic.Int64
	ReadVerifyNs     atomic.Int64

	// Latency histograms (zero-allocation fixed buckets + CAS max)
	CommitTotalLatency blockdev.LatencyHistogram
	PreSbSyncLatency   blockdev.LatencyHistogram

	// Startup & SpaceAllocator initialization observability
	VhdxOpenNs          atomic.Int64
	ChunkTreeLoadNs     atomic.Int64
	RootTreeLoadNs      atomic.Int64
	SpaceAllocInitNs    atomic.Int64
	SpaceAllocSource    atomic.Value // string
	SpaceAllocNodesRead atomic.Int64
	SpaceAllocBgCount   atomic.Int64

	// Online maintenance observability (cold path only, zero hot-path overhead)
	MaintScrubRuns              atomic.Int64
	MaintScrubRepaired          atomic.Int64
	MaintScrubErrors            atomic.Int64
	MaintScrubDurationNs        atomic.Int64
	MaintBalanceRuns            atomic.Int64
	MaintBalanceChunksRelocated atomic.Int64
	MaintBalanceExtentsMoved    atomic.Int64
	MaintBalanceDurationNs      atomic.Int64
	MaintDiscardRuns            atomic.Int64
	MaintDiscardRanges          atomic.Int64
	MaintDiscardBytes           atomic.Int64
	MaintDiscardDurationNs      atomic.Int64
	MaintCancelledTotal         atomic.Int64
	MaintFailedTotal            atomic.Int64
	MaintBusyRejectedTotal      atomic.Int64
	MaintIoctlCalls             atomic.Int64
	MaintIoctlDenied            atomic.Int64

	// RAID5/6 parity & recovery observability (zero overhead on non-RAID5/6 volumes)
	Raid56FullStripeWrites    atomic.Int64
	Raid56RmwWrites           atomic.Int64
	Raid56ReadRebuilds        atomic.Int64
	Raid56ScrubParityErrors   atomic.Int64
	Raid56ScrubParityRepaired atomic.Int64

	// Zoned Btrfs / HM-SMR observability (zero hot-path overhead on non-zoned volumes)
	ZonedResets      atomic.Int64
	ZonedSbLogWrites atomic.Int64
	ZonedActiveZones atomic.Int64
	ZonedWpErrors    atomic.Int64
}

func newMetrics() *Metrics {
	m := &Metrics{StartTime: time.Now()}
	m.SpaceAllocSource.Store("uninitialized")
	return m
}

// RecordTrigger increments the counter for the specified writeback trigger.
func (m *Metrics) RecordTrigger(trigger WritebackTrigger) {
	switch trigger {
	case TriggerThreshold:
		m.TriggerThreshold.Add(1)
	case TriggerBackpressure:
		m.TriggerBackpressure.Add(1)
	case TriggerTimer:
		m.TriggerTimer.Add(1)
	case TriggerWinFspFlush:
		m.TriggerWinFspFlush.Add(1)
	case TriggerExplicitFlush:
		m.TriggerExplicitFlush.Add(1)
	case TriggerStagedMeta:
		m.TriggerStagedMeta.Add(1)
	case TriggerUnmount:
		m.TriggerUnmount.Add(1)
	}
}

// WinFspMetrics holds zero-allocation atomic metrics for the WinFsp host callback layer.
type WinFspMetrics struct {
	WriteCalls   atomic.Int64
	WriteBytes   atomic.Int64
	WriteNs      atomic.Int64
	WriteLatency blockdev.LatencyHistogram
	ReadCalls    atomic.Int64
	ReadBytes    atomic.Int64
	ReadNs       atomic.Int64
	FlushCalls   atomic.Int64
	FlushNs      atomic.Int64
	CreateCalls  atomic.Int64
	CreateNs     atomic.Int64
	SetFileSizeCalls atomic.Int64
	SetFileSizeNs    atomic.Int64

	OpenCalls                atomic.Int64
	OpenNs                   atomic.Int64
	CloseCalls               atomic.Int64
	CloseNs                  atomic.Int64
	CleanupCalls             atomic.Int64
	CleanupNs                atomic.Int64
	ReadDirCalls             atomic.Int64
	ReadDirNs                atomic.Int64
	GetSecByNameCalls         atomic.Int64
	GetSecByNameNs            atomic.Int64
	GetFileInfoCalls          atomic.Int64
	GetFileInfoNs             atomic.Int64
	GetSecurityCalls          atomic.Int64
	GetSecurityNs             atomic.Int64
	SetBasicInfoCalls         atomic.Int64
	SetBasicInfoNs           atomic.Int64
	RenameCalls              atomic.Int64
	RenameNs                 atomic.Int64
	CanDeleteOrSetDeleteCalls atomic.Int64
	CanDeleteOrSetDeleteNs    atomic.Int64

	OpenHandlesCurrent atomic.Int64
	OpenHandlesPeak    atomic.Int64

	CaseCacheHits     atomic.Int64
	CaseCacheMisses   atomic.Int64
	CaseCacheDirScans atomic.Int64
	CaseCacheEntries  atomic.Int64

	WriteBucketLe4K   atomic.Int64
	WriteBucketLe64K  atomic.Int64
	WriteBucketLe256K atomic.Int64
	WriteBucketLe1M   atomic.Int64
	WriteBucketGt1M   atomic.Int64
}

// RecordWriteSizeBucket categorizes a WinFsp write call size into fixed buckets.
func (w *WinFspMetrics) RecordWriteSizeBucket(bytes int64) {
	switch {
	case bytes <= 4096:
		w.WriteBucketLe4K.Add(1)
	case bytes <= 65536:
		w.WriteBucketLe64K.Add(1)
	case bytes <= 262144:
		w.WriteBucketLe256K.Add(1)
	case bytes <= 1048576:
		w.WriteBucketLe1M.Add(1)
	default:
		w.WriteBucketGt1M.Add(1)
	}
}

// SetOpenHandleCount updates OpenHandlesCurrent and atomically tracks OpenHandlesPeak.
func (w *WinFspMetrics) SetOpenHandleCount(current int64) {
	w.OpenHandlesCurrent.Store(current)
	for {
		peak := w.OpenHandlesPeak.Load()
		if current <= peak {
			break
		}
		if w.OpenHandlesPeak.CompareAndSwap(peak, current) {
			break
		}
	}
}

// MetricsConfigSnapshot carries WinFsp-layer config metadata for metrics.json.
type MetricsConfigSnapshot struct {
	FileInfoTimeoutMs      *uint32
	DirCaseCacheMaxDirs    int
	DirCaseCacheMaxEntries int
	LiveUpgradeActive      bool
	EnableStreams          bool
}

func unwrapVhdxMetrics(dev blockdev.Device) *blockdev.VhdxMetrics {
	for dev != nil {
		if p, ok := dev.(blockdev.VhdxMetricsProvider); ok {
			return p.VhdxMetrics()
		}
		if s, ok := dev.(*blockdev.SliceDevice); ok {
			dev = s.Unwrap()
			continue
		}
		break
	}
	return nil
}

func round2(v float64) float64 {
	return math.Round(v*100) / 100
}

// SerializeMetricsSnapshotJSON produces an indented JSON document matching the C# metrics.json schema.
func SerializeMetricsSnapshotJSON(
	fs *FS,
	devices *DeviceSet,
	winFsp *WinFspMetrics,
	cfg *MetricsConfigSnapshot,
) ([]byte, error) {
	m := fs.Metrics()
	opts := fs.Options()
	sb := fs.Superblock()

	var fileInfoTimeout any
	if cfg != nil && cfg.FileInfoTimeoutMs != nil {
		if *cfg.FileInfoTimeoutMs == FileInfoTimeoutInfinite {
			fileInfoTimeout = "infinite"
		} else {
			fileInfoTimeout = *cfg.FileInfoTimeoutMs
		}
	}

	flushMs := int64(-1)
	if opts.BackgroundFlushInterval > 0 {
		flushMs = opts.BackgroundFlushInterval.Milliseconds()
	}

	configObj := map[string]any{
		"profile":                  TuningProfileName(opts.Profile),
		"post_sb_sync":             PostSbSyncModeName(opts.PostSbSync),
		"compression":              CompressionName(opts.Compression),
		"csum":                     CsumTypeName(sb.CsumType),
		"dirty_mb":                 round2(float64(opts.DirtyFlushThresholdBytes) / (1024 * 1024)),
		"backpressure_mb":          round2(float64(opts.EffectiveBackpressureBytes()) / (1024 * 1024)),
		"flush_interval_ms":        flushMs,
		"node_cache_capacity":      opts.NodeCacheCapacity,
		"comp_cache_mb":            round2(float64(opts.CompressedExtentCache) / (1024 * 1024)),
		"staged_max_ops":           opts.StagedMetaMaxOps,
		"staged_max_dirty_nodes":   opts.StagedMetaMaxDirtyNodes,
		"staged_max_delayed_refs":  opts.StagedMetaMaxDelayedRefs,
		"file_info_timeout_ms":     fileInfoTimeout,
	}
	if cfg != nil {
		configObj["dir_case_cache_max_dirs"] = cfg.DirCaseCacheMaxDirs
		configObj["dir_case_cache_max_entries"] = cfg.DirCaseCacheMaxEntries
		configObj["live_upgrade_active"] = cfg.LiveUpgradeActive
		configObj["enable_streams"] = cfg.EnableStreams
	} else {
		configObj["live_upgrade_active"] = false
		configObj["enable_streams"] = true
	}

	vhdxOpenNs := m.VhdxOpenNs.Load()
	if vhdxOpenNs == 0 && devices != nil {
		vhdxOpenNs = devices.OpenDurationNs()
	}
	allocSrc, _ := m.SpaceAllocSource.Load().(string)
	if allocSrc == "" {
		allocSrc = "uninitialized"
	}

	root := map[string]any{
		"timestamp_utc": time.Now().UTC().Format(time.RFC3339Nano),
		"uptime_sec":    round3(time.Since(m.StartTime).Seconds()),
		"generation":    sb.Generation,
		"config":        configObj,
		"startup": map[string]any{
			"vhdx_open_us":           vhdxOpenNs / 1000,
			"chunk_tree_load_us":     m.ChunkTreeLoadNs.Load() / 1000,
			"root_tree_load_us":      m.RootTreeLoadNs.Load() / 1000,
			"space_alloc_init_us":    m.SpaceAllocInitNs.Load() / 1000,
			"space_alloc_source":     allocSrc,
			"space_alloc_nodes_read": m.SpaceAllocNodesRead.Load(),
			"space_alloc_bg_count":   m.SpaceAllocBgCount.Load(),
		},
	}

	if winFsp != nil {
		root["winfsp"] = map[string]any{
			"cb_write_calls":                      winFsp.WriteCalls.Load(),
			"cb_write_bytes":                      winFsp.WriteBytes.Load(),
			"cb_write_us":                         winFsp.WriteNs.Load() / 1000,
			"cb_write_latency":                    winFsp.WriteLatency.Snapshot(),
			"cb_read_calls":                       winFsp.ReadCalls.Load(),
			"cb_read_bytes":                       winFsp.ReadBytes.Load(),
			"cb_read_us":                          winFsp.ReadNs.Load() / 1000,
			"cb_flush_calls":                      winFsp.FlushCalls.Load(),
			"cb_flush_us":                         winFsp.FlushNs.Load() / 1000,
			"cb_create_calls":                     winFsp.CreateCalls.Load(),
			"cb_create_us":                        winFsp.CreateNs.Load() / 1000,
			"cb_set_file_size_calls":              winFsp.SetFileSizeCalls.Load(),
			"cb_set_file_size_us":                 winFsp.SetFileSizeNs.Load() / 1000,
			"cb_open_calls":                       winFsp.OpenCalls.Load(),
			"cb_open_us":                          winFsp.OpenNs.Load() / 1000,
			"cb_close_calls":                      winFsp.CloseCalls.Load(),
			"cb_close_us":                         winFsp.CloseNs.Load() / 1000,
			"cb_cleanup_calls":                    winFsp.CleanupCalls.Load(),
			"cb_cleanup_us":                       winFsp.CleanupNs.Load() / 1000,
			"cb_read_dir_calls":                   winFsp.ReadDirCalls.Load(),
			"cb_read_dir_us":                      winFsp.ReadDirNs.Load() / 1000,
			"cb_get_sec_by_name_calls":            winFsp.GetSecByNameCalls.Load(),
			"cb_get_sec_by_name_us":               winFsp.GetSecByNameNs.Load() / 1000,
			"cb_get_file_info_calls":              winFsp.GetFileInfoCalls.Load(),
			"cb_get_file_info_us":                 winFsp.GetFileInfoNs.Load() / 1000,
			"cb_get_security_calls":               winFsp.GetSecurityCalls.Load(),
			"cb_get_security_us":                  winFsp.GetSecurityNs.Load() / 1000,
			"cb_set_basic_info_calls":             winFsp.SetBasicInfoCalls.Load(),
			"cb_set_basic_info_us":                winFsp.SetBasicInfoNs.Load() / 1000,
			"cb_rename_calls":                     winFsp.RenameCalls.Load(),
			"cb_rename_us":                        winFsp.RenameNs.Load() / 1000,
			"cb_can_delete_or_set_delete_calls":   winFsp.CanDeleteOrSetDeleteCalls.Load(),
			"cb_can_delete_or_set_delete_us":      winFsp.CanDeleteOrSetDeleteNs.Load() / 1000,
			"open_handles_current":                winFsp.OpenHandlesCurrent.Load(),
			"open_handles_peak":                   winFsp.OpenHandlesPeak.Load(),
			"case_cache_hits":                     winFsp.CaseCacheHits.Load(),
			"case_cache_misses":                   winFsp.CaseCacheMisses.Load(),
			"case_cache_dir_scans":                winFsp.CaseCacheDirScans.Load(),
			"case_cache_entries":                  winFsp.CaseCacheEntries.Load(),
			"write_size_buckets": map[string]any{
				"le_4k":   winFsp.WriteBucketLe4K.Load(),
				"le_64k":  winFsp.WriteBucketLe64K.Load(),
				"le_256k": winFsp.WriteBucketLe256K.Load(),
				"le_1m":   winFsp.WriteBucketLe1M.Load(),
				"gt_1m":   winFsp.WriteBucketGt1M.Load(),
			},
		}
	}

	root["writeback"] = map[string]any{
		"commits_total":          m.CommitsTotal.Load(),
		"batch_bytes_total":      m.BatchBytesTotal.Load(),
		"batch_files_total":      m.BatchFilesTotal.Load(),
		"dirty_bytes_current":    fs.CurrentDirtyBytes(),
		"flushing_bytes_current": fs.CurrentFlushingBytes(),
		"wb_lock_wait_us":        m.WbLockWaitNs.Load() / 1000,
		"flushing_wait_us":       m.FlushingWaitNs.Load() / 1000,
		"triggers": map[string]any{
			"threshold":      m.TriggerThreshold.Load(),
			"backpressure":   m.TriggerBackpressure.Load(),
			"timer":          m.TriggerTimer.Load(),
			"winfsp_flush":   m.TriggerWinFspFlush.Load(),
			"explicit_flush": m.TriggerExplicitFlush.Load(),
			"staged_meta":    m.TriggerStagedMeta.Load(),
			"unmount":        m.TriggerUnmount.Load(),
		},
	}

	lastWrittenSbGen, lastSyncedSbGen, pendingPinBytes := fs.SbSyncStats()

	root["commit"] = map[string]any{
		"list_extents_us":            m.ListExtentsNs.Load() / 1000,
		"list_extents_calls":         m.ListExtentsCalls.Load(),
		"list_extents_items_scanned": m.ListExtentsItemsScanned.Load(),
		"append_fast_path_hits":      m.AppendFastPathHits.Load(),
		"compress_us":                m.CompressNs.Load() / 1000,
		"compress_attempts":          m.CompressAttempts.Load(),
		"compress_hits":              m.CompressHits.Load(),
		"compress_inline_hits":       m.CompressInlineHits.Load(),
		"compress_misses":            m.CompressMisses.Load(),
		"compress_heuristic_skips":   m.CompressHeuristicSkips.Load(),
		"compress_in_bytes":          m.CompressInBytes.Load(),
		"compress_out_bytes":         m.CompressOutBytes.Load(),
		"csum_us":                    m.CsumNs.Load() / 1000,
		"csum_bytes":                 m.CsumBytes.Load(),
		"data_write_us":              m.DataWriteNs.Load() / 1000,
		"data_write_calls":           m.DataWriteCalls.Load(),
		"data_write_bytes":           m.DataWriteBytes.Load(),
		"btree_converge_us":          m.BtreeConvergeNs.Load() / 1000,
		"btree_dirty_nodes_total":    m.BtreeDirtyNodesTotal.Load(),
		"btree_delayed_refs_total":   m.BtreeDelayedRefsTotal.Load(),
		"btree_csum_items_total":     m.BtreeCsumItemsTotal.Load(),
		"tree_write_us":              m.TreeWriteNs.Load() / 1000,
		"pre_sb_sync_us":             m.PreSbSyncNs.Load() / 1000,
		"sb_write_us":                m.SbWriteNs.Load() / 1000,
		"post_sb_sync_us":            m.PostSbSyncNs.Load() / 1000,
		"post_sb_sync_skipped":       m.PostSbSyncSkipped.Load(),
		"last_written_sb_gen":        lastWrittenSbGen,
		"last_synced_sb_gen":         lastSyncedSbGen,
		"pending_pin_bytes":          pendingPinBytes,
		"commit_total_latency":       m.CommitTotalLatency.Snapshot(),
		"pre_sb_sync_latency":        m.PreSbSyncLatency.Snapshot(),
	}

	root["read"] = map[string]any{
		"read_csum_lookup_us": m.ReadCsumLookupNs.Load() / 1000,
		"read_dev_io_us":      m.ReadDevIoNs.Load() / 1000,
		"read_verify_us":      m.ReadVerifyNs.Load() / 1000,
	}

	root["maintenance"] = map[string]any{
		"scrub_runs":               m.MaintScrubRuns.Load(),
		"scrub_repaired":           m.MaintScrubRepaired.Load(),
		"scrub_errors":             m.MaintScrubErrors.Load(),
		"scrub_duration_us":        m.MaintScrubDurationNs.Load() / 1000,
		"balance_runs":             m.MaintBalanceRuns.Load(),
		"balance_chunks_relocated": m.MaintBalanceChunksRelocated.Load(),
		"balance_extents_moved":    m.MaintBalanceExtentsMoved.Load(),
		"balance_duration_us":      m.MaintBalanceDurationNs.Load() / 1000,
		"discard_runs":             m.MaintDiscardRuns.Load(),
		"discard_ranges":           m.MaintDiscardRanges.Load(),
		"discard_bytes":            m.MaintDiscardBytes.Load(),
		"discard_duration_us":      m.MaintDiscardDurationNs.Load() / 1000,
		"cancelled_total":          m.MaintCancelledTotal.Load(),
		"failed_total":             m.MaintFailedTotal.Load(),
		"busy_rejected_total":      m.MaintBusyRejectedTotal.Load(),
		"ioctl_calls":              m.MaintIoctlCalls.Load(),
		"ioctl_denied":             m.MaintIoctlDenied.Load(),
	}

	root["raid56"] = map[string]any{
		"full_stripe_writes":    m.Raid56FullStripeWrites.Load(),
		"rmw_writes":            m.Raid56RmwWrites.Load(),
		"read_rebuilds":         m.Raid56ReadRebuilds.Load(),
		"scrub_parity_errors":   m.Raid56ScrubParityErrors.Load(),
		"scrub_parity_repaired": m.Raid56ScrubParityRepaired.Load(),
	}

	root["zoned"] = map[string]any{
		"enabled":              fs.IsZoned(),
		"zone_size":            fs.ZoneSize(),
		"zoned_resets":         m.ZonedResets.Load(),
		"zoned_sb_log_writes":  m.ZonedSbLogWrites.Load(),
		"zoned_active_zones":   m.ZonedActiveZones.Load(),
		"zoned_wp_errors":      m.ZonedWpErrors.Load(),
	}

	ds := devices
	if ds == nil {
		ds = fs.DeviceSet()
	}
	effectiveVhdxLog := false
	if ds != nil {
		var (
			vWriteCalls, vWriteBytes, vReadCalls, vReadBytes int64
			vBlocksAlloc, vSetLenNs, vAllocFlushNs, vBatFlushNs int64
			vBatEntries, vBatBatches, vSyncCalls, vSyncNs, vRwLockWaitNs int64
			vSyncHist blockdev.LatencyHistogramSnapshot
			vhdxCount int
		)
		for _, id := range ds.DevIDs() {
			mem, ok := ds.Member(id)
			if !ok {
				continue
			}
			vm := unwrapVhdxMetrics(mem.Dev)
			if vm == nil {
				continue
			}
			vhdxCount++
			if vm.EffectiveWriteLog.Load() {
				effectiveVhdxLog = true
			}
			vWriteCalls += vm.WriteCalls.Load()
			vWriteBytes += vm.WriteBytes.Load()
			vReadCalls += vm.ReadCalls.Load()
			vReadBytes += vm.ReadBytes.Load()
			vBlocksAlloc += vm.BlocksAllocated.Load()
			vSetLenNs += vm.SetLengthNs.Load()
			vAllocFlushNs += vm.AllocFlushNs.Load()
			vBatFlushNs += vm.BatFlushNs.Load()
			vBatEntries += vm.BatEntriesPublished.Load()
			vBatBatches += vm.BatBatchFlushes.Load()
			vSyncCalls += vm.SyncCalls.Load()
			vSyncNs += vm.SyncNs.Load()
			vRwLockWaitNs += vm.RwLockWaitNs.Load()
			vSyncHist = blockdev.MergeLatencyHistograms(vSyncHist, vm.SyncLatency.Snapshot())
		}
		if vhdxCount > 0 {
			root["vhdx"] = map[string]any{
				"devices":               vhdxCount,
				"effective_vhdx_log":    effectiveVhdxLog,
				"write_calls":           vWriteCalls,
				"write_bytes":           vWriteBytes,
				"read_calls":            vReadCalls,
				"read_bytes":            vReadBytes,
				"blocks_allocated":      vBlocksAlloc,
				"set_length_us":         vSetLenNs / 1000,
				"alloc_flush_us":        vAllocFlushNs / 1000,
				"bat_flush_us":          vBatFlushNs / 1000,
				"bat_entries_published": vBatEntries,
				"bat_batch_flushes":     vBatBatches,
				"sync_calls":            vSyncCalls,
				"sync_us":               vSyncNs / 1000,
				"rwlock_wait_us":        vRwLockWaitNs / 1000,
				"sync_latency":          vSyncHist,
			}
		}
	}
	configObj["effective_vhdx_log"] = effectiveVhdxLog

	hits, misses, evictions := fs.NodeCacheStats()
	root["node_cache"] = map[string]any{
		"hits":      hits,
		"misses":    misses,
		"evictions": evictions,
		"capacity":  opts.NodeCacheCapacity,
	}

	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	root["gc"] = map[string]any{
		"num_gc":                ms.NumGC,
		"heap_bytes":            ms.HeapAlloc,
		"allocated_bytes_total": ms.TotalAlloc,
		"committed_bytes":       ms.Sys,
		"pause_total_ns":        ms.PauseTotalNs,
	}

	return json.MarshalIndent(root, "", "  ")
}

// WriteMetricsSnapshotAtomic serializes metrics.json and atomically replaces path via a .tmp file.
func WriteMetricsSnapshotAtomic(
	path string,
	fs *FS,
	devices *DeviceSet,
	winFsp *WinFspMetrics,
	cfg *MetricsConfigSnapshot,
) error {
	data, err := SerializeMetricsSnapshotJSON(fs, devices, winFsp, cfg)
	if err != nil {
		return err
	}
	abs, err := filepath.Abs(path)
	if err != nil {
		abs = path
	}
	if dir := filepath.Dir(abs); dir != "" {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	tmp := abs + ".tmp"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, abs)
}
