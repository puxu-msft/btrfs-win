package btrfs

import (
	"bytes"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// DefaultEventThrottleInterval is the default rate-limiting window for repeated slow/high-iter events.
const DefaultEventThrottleInterval = 5 * time.Second

// EventLog writes low-frequency structured JSONL operational events.
// When nil, callers do only a nil check with zero heap allocations and zero file I/O.
type EventLog struct {
	path                  string
	mu                    sync.Mutex
	dirEnsured            bool
	throttleNs            int64
	slowCommitTotalMs     float64
	slowCommitPreSbSyncMs float64
	highConvergenceIters  int

	lastSlowCommitNs atomic.Int64
	suppressedSlow   atomic.Int64
	lastHighIterNs   atomic.Int64
	suppressedHigh   atomic.Int64
}

// EventLogOptions customizes EventLog thresholds and throttling.
type EventLogOptions struct {
	ThrottleInterval      time.Duration
	SlowCommitTotalMs     float64
	SlowCommitPreSbSyncMs float64
	HighConvergenceIters  int
}

// NewEventLog creates a new EventLog targeting path with default thresholds.
func NewEventLog(path string) *EventLog {
	return NewEventLogWithOptions(path, EventLogOptions{
		ThrottleInterval:      DefaultEventThrottleInterval,
		SlowCommitTotalMs:     1000.0,
		SlowCommitPreSbSyncMs: 500.0,
		HighConvergenceIters:  8,
	})
}

// NewEventLogWithOptions creates an EventLog with explicit thresholds.
func NewEventLogWithOptions(path string, opts EventLogOptions) *EventLog {
	p := strings.TrimSpace(path)
	if p == "" {
		return nil
	}
	if abs, err := filepath.Abs(p); err == nil {
		p = abs
	}
	slowTotal := opts.SlowCommitTotalMs
	if slowTotal <= 0 {
		slowTotal = 1000.0
	}
	slowPreSb := opts.SlowCommitPreSbSyncMs
	if slowPreSb <= 0 {
		slowPreSb = 500.0
	}
	highIters := opts.HighConvergenceIters
	if highIters < 1 {
		highIters = 1
	}
	throttleNs := int64(0)
	if opts.ThrottleInterval > 0 {
		throttleNs = opts.ThrottleInterval.Nanoseconds()
	}
	return &EventLog{
		path:                  p,
		throttleNs:            throttleNs,
		slowCommitTotalMs:     slowTotal,
		slowCommitPreSbSyncMs: slowPreSb,
		highConvergenceIters:  highIters,
	}
}

// TryCreateEventLog returns nil if path is blank, otherwise creates a default EventLog.
func TryCreateEventLog(path string) *EventLog {
	if strings.TrimSpace(path) == "" {
		return nil
	}
	return NewEventLog(path)
}

// FilePath returns the resolved JSONL file path.
func (l *EventLog) FilePath() string {
	if l == nil {
		return ""
	}
	return l.path
}

// WriteEvent appends a single compact JSONL line with ts_utc, event, pid, and caller-supplied fields.
// Errors are swallowed so observability writes never disrupt filesystem operations.
func (l *EventLog) WriteEvent(eventName string, fields map[string]any) {
	if l == nil {
		return
	}
	rec := make(map[string]any, len(fields)+3)
	rec["ts_utc"] = time.Now().UTC().Format(time.RFC3339Nano)
	rec["event"] = eventName
	rec["pid"] = os.Getpid()
	for k, v := range fields {
		rec[k] = v
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(rec); err != nil {
		return
	}

	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.dirEnsured {
		if dir := filepath.Dir(l.path); dir != "" {
			_ = os.MkdirAll(dir, 0o755)
		}
		l.dirEnsured = true
	}
	f, err := os.OpenFile(l.path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
	if err != nil {
		return
	}
	_, _ = f.Write(buf.Bytes())
	_ = f.Close()
}

func round3(v float64) float64 {
	return math.Round(v*1000) / 1000
}

func (l *EventLog) tryAcquireThrottleSlot(lastField, suppressedField *atomic.Int64) (bool, int64) {
	if l.throttleNs <= 0 {
		return true, suppressedField.Swap(0)
	}
	now := time.Now().UnixNano()
	for {
		prev := lastField.Load()
		if prev != 0 && now-prev < l.throttleNs {
			suppressedField.Add(1)
			return false, 0
		}
		if lastField.CompareAndSwap(prev, now) {
			return true, suppressedField.Swap(0)
		}
	}
}

// LogSpaceAllocatorInitialized records how the space allocator was initialized (FST fast-path or fallback).
func (l *EventLog) LogSpaceAllocatorInitialized(source string, bgCount int, nodesRead int64, durationMs float64, fallback bool, fallbackReason string) {
	if l == nil {
		return
	}
	fields := map[string]any{
		"source":      source,
		"bg_count":    bgCount,
		"nodes_read":  nodesRead,
		"duration_ms": round3(durationMs),
		"fallback":    fallback,
	}
	if fallbackReason != "" {
		fields["fallback_reason"] = fallbackReason
	}
	l.WriteEvent("space_allocator_initialized", fields)
}

// LogSlowCommitIfExceeded records a rate-limited slow_commit event when commit latency exceeds thresholds.
func (l *EventLog) LogSlowCommitIfExceeded(
	trigger WritebackTrigger,
	dirtyBytes int64,
	files int,
	iters int,
	totalMs, convergeMs, treeWriteMs, preSbSyncMs, sbWriteMs, postSbSyncMs float64,
	dirtyNodes int,
	delayedRefs int64,
) {
	if l == nil {
		return
	}
	if totalMs < l.slowCommitTotalMs && preSbSyncMs < l.slowCommitPreSbSyncMs {
		return
	}
	ok, suppressed := l.tryAcquireThrottleSlot(&l.lastSlowCommitNs, &l.suppressedSlow)
	if !ok {
		return
	}
	fields := map[string]any{
		"trigger":        trigger.String(),
		"dirty_bytes":    dirtyBytes,
		"files":          files,
		"iters":          iters,
		"total_ms":       round3(totalMs),
		"converge_ms":    round3(convergeMs),
		"tree_write_ms":  round3(treeWriteMs),
		"pre_sb_sync_ms": round3(preSbSyncMs),
		"sb_write_ms":    round3(sbWriteMs),
		"post_sb_sync_ms": round3(postSbSyncMs),
		"dirty_nodes":    dirtyNodes,
		"delayed_refs":   delayedRefs,
	}
	if suppressed > 0 {
		fields["suppressed_since_last"] = suppressed
	}
	l.WriteEvent("slow_commit", fields)
}

// LogConvergenceHighItersIfExceeded records a rate-limited convergence_high_iters event with diagnostic trace.
func (l *EventLog) LogConvergenceHighItersIfExceeded(iters, dirtyNodes int, delayedRefs int64, bgCount int, iterTrace []string) {
	if l == nil || iters < l.highConvergenceIters {
		return
	}
	ok, suppressed := l.tryAcquireThrottleSlot(&l.lastHighIterNs, &l.suppressedHigh)
	if !ok {
		return
	}
	start := len(iterTrace) - 12
	if start < 0 {
		start = 0
	}
	tail := append([]string(nil), iterTrace[start:]...)
	fields := map[string]any{
		"iters":        iters,
		"dirty_nodes":  dirtyNodes,
		"delayed_refs": delayedRefs,
		"bg_count":     bgCount,
		"trace":        tail,
	}
	if suppressed > 0 {
		fields["suppressed_since_last"] = suppressed
	}
	l.WriteEvent("convergence_high_iters", fields)
}

// LogStickyWriteError records the first fatal writeback error.
func (l *EventLog) LogStickyWriteError(err error) {
	if l == nil || err == nil {
		return
	}
	l.WriteEvent("sticky_write_error", map[string]any{
		"error_type": "error",
		"message":    err.Error(),
	})
}

// LogForcedReadOnly records a forced read-only mount or transition.
func (l *EventLog) LogForcedReadOnly(reason string) {
	if l == nil {
		return
	}
	l.WriteEvent("forced_readonly", map[string]any{
		"reason": reason,
	})
}

// LogMaintenanceStarted records the start of an online scrub/balance/discard task.
func (l *EventLog) LogMaintenanceStarted(taskID, taskType, source string, repair bool, dconvert, mconvert string, dusage *int) {
	if l == nil {
		return
	}
	fields := map[string]any{
		"task_id": taskID,
		"type":    taskType,
		"source":  source,
	}
	if taskType == MaintTypeScrub {
		fields["repair"] = repair
	}
	if dconvert != "" {
		fields["dconvert"] = dconvert
	}
	if mconvert != "" {
		fields["mconvert"] = mconvert
	}
	if dusage != nil {
		fields["dusage"] = *dusage
	}
	l.WriteEvent("maintenance_started", fields)
}

// LogMaintenanceCompleted records the final outcome of an online scrub/balance/discard task.
func (l *EventLog) LogMaintenanceCompleted(taskID, taskType, state string, durationMs float64, bytesProcessed uint64, summary, errMsg string) {
	if l == nil {
		return
	}
	fields := map[string]any{
		"task_id":         taskID,
		"type":            taskType,
		"state":           state,
		"duration_ms":     round3(durationMs),
		"bytes_processed": bytesProcessed,
		"summary":         summary,
	}
	if errMsg != "" {
		fields["error"] = errMsg
	}
	l.WriteEvent("maintenance_completed", fields)
}

// LogMaintenanceRejected records a rejected online maintenance request (busy, read-only, or access denied).
func (l *EventLog) LogMaintenanceRejected(taskType, source, reason string) {
	if l == nil {
		return
	}
	l.WriteEvent("maintenance_rejected", map[string]any{
		"type":   taskType,
		"source": source,
		"reason": reason,
	})
}

// LogDegradedMount records a structured degraded_mount event when a volume is opened/mounted
// in degraded mode (read-only by default, or explicitly confirmed degraded-rw).
func (l *EventLog) LogDegradedMount(readOnly bool, degradedRW bool, expectedDevices uint64, presentDevices int, missingDevIDs []uint64) {
	if l == nil {
		return
	}
	missing := missingDevIDs
	if missing == nil {
		missing = []uint64{}
	}
	l.WriteEvent("degraded_mount", map[string]any{
		"degraded":         true,
		"read_only":        readOnly,
		"degraded_rw":      degradedRW,
		"expected_devices": expectedDevices,
		"present_devices":  presentDevices,
		"missing_dev_ids":  missing,
	})
}

// LogDeviceLifecycleOp records a low-frequency offline device lifecycle event
// (device_add, device_remove, device_resize).
func (l *EventLog) LogDeviceLifecycleOp(eventName string, fields map[string]any) {
	if l == nil {
		return
	}
	l.WriteEvent(eventName, fields)
}

// LogZonedZoneReset records a Zoned Btrfs physical zone write-pointer reset.
func (l *EventLog) LogZonedZoneReset(devID, zoneStart, zoneIndex uint64, reason string) {
	if l == nil {
		return
	}
	l.WriteEvent("zoned_zone_reset", map[string]any{
		"devid":      devID,
		"zone_start": zoneStart,
		"zone_index": zoneIndex,
		"reason":     reason,
	})
}

// LogZonedWpError records a Zoned Btrfs write-pointer or zone-resource violation.
func (l *EventLog) LogZonedWpError(devID, offset, expectedWP, length uint64, err error) {
	if l == nil || err == nil {
		return
	}
	l.WriteEvent("zoned_wp_error", map[string]any{
		"devid":       devID,
		"offset":      offset,
		"expected_wp": expectedWP,
		"length":      length,
		"message":     err.Error(),
	})
}
