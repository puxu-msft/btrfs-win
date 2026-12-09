package blockdev

import (
	"sync/atomic"
	"time"
)

const (
	ns1Ms   = int64(time.Millisecond)
	ns10Ms  = int64(10 * time.Millisecond)
	ns50Ms  = int64(50 * time.Millisecond)
	ns250Ms = int64(250 * time.Millisecond)
	ns1S    = int64(time.Second)
)

// LatencyHistogram is a zero-allocation, lock-free fixed-bucket latency histogram
// using atomic counters and CAS max tracking.
// Buckets: <=1ms, <=10ms, <=50ms, <=250ms, <=1s, >1s, plus MaxNs.
type LatencyHistogram struct {
	Le1Ms   atomic.Int64
	Le10Ms  atomic.Int64
	Le50Ms  atomic.Int64
	Le250Ms atomic.Int64
	Le1S    atomic.Int64
	Gt1S    atomic.Int64
	MaxNs   atomic.Int64
}

// Record records a duration in nanoseconds without heap allocations.
func (h *LatencyHistogram) Record(d time.Duration) {
	h.RecordNs(d.Nanoseconds())
}

// RecordNs records a duration in nanoseconds without heap allocations.
func (h *LatencyHistogram) RecordNs(ns int64) {
	if ns < 0 {
		ns = 0
	}
	switch {
	case ns <= ns1Ms:
		h.Le1Ms.Add(1)
	case ns <= ns10Ms:
		h.Le10Ms.Add(1)
	case ns <= ns50Ms:
		h.Le50Ms.Add(1)
	case ns <= ns250Ms:
		h.Le250Ms.Add(1)
	case ns <= ns1S:
		h.Le1S.Add(1)
	default:
		h.Gt1S.Add(1)
	}
	for {
		cur := h.MaxNs.Load()
		if ns <= cur {
			break
		}
		if h.MaxNs.CompareAndSwap(cur, ns) {
			break
		}
	}
}

// LatencyHistogramSnapshot holds a point-in-time copy of a LatencyHistogram.
type LatencyHistogramSnapshot struct {
	Le1Ms   int64 `json:"le_1ms"`
	Le10Ms  int64 `json:"le_10ms"`
	Le50Ms  int64 `json:"le_50ms"`
	Le250Ms int64 `json:"le_250ms"`
	Le1S    int64 `json:"le_1s"`
	Gt1S    int64 `json:"gt_1s"`
	MaxUs   int64 `json:"max_us"`
}

// TotalCount returns the total number of samples recorded in the snapshot.
func (s LatencyHistogramSnapshot) TotalCount() int64 {
	return s.Le1Ms + s.Le10Ms + s.Le50Ms + s.Le250Ms + s.Le1S + s.Gt1S
}

// Snapshot captures an atomic point-in-time snapshot of the histogram.
func (h *LatencyHistogram) Snapshot() LatencyHistogramSnapshot {
	return LatencyHistogramSnapshot{
		Le1Ms:   h.Le1Ms.Load(),
		Le10Ms:  h.Le10Ms.Load(),
		Le50Ms:  h.Le50Ms.Load(),
		Le250Ms: h.Le250Ms.Load(),
		Le1S:    h.Le1S.Load(),
		Gt1S:    h.Gt1S.Load(),
		MaxUs:   h.MaxNs.Load() / 1000,
	}
}

// MergeLatencyHistograms combines two LatencyHistogramSnapshots.
func MergeLatencyHistograms(a, b LatencyHistogramSnapshot) LatencyHistogramSnapshot {
	maxUs := a.MaxUs
	if b.MaxUs > maxUs {
		maxUs = b.MaxUs
	}
	return LatencyHistogramSnapshot{
		Le1Ms:   a.Le1Ms + b.Le1Ms,
		Le10Ms:  a.Le10Ms + b.Le10Ms,
		Le50Ms:  a.Le50Ms + b.Le50Ms,
		Le250Ms: a.Le250Ms + b.Le250Ms,
		Le1S:    a.Le1S + b.Le1S,
		Gt1S:    a.Gt1S + b.Gt1S,
		MaxUs:   maxUs,
	}
}

// VhdxMetrics holds zero-allocation atomic metrics for VHDX I/O, block allocation,
// delayed BAT batching, sync barriers, and RW lock wait time.
type VhdxMetrics struct {
	WriteCalls          atomic.Int64
	WriteBytes          atomic.Int64
	ReadCalls           atomic.Int64
	ReadBytes           atomic.Int64
	BlocksAllocated     atomic.Int64
	SetLengthNs         atomic.Int64
	AllocFlushNs        atomic.Int64
	BatFlushNs          atomic.Int64
	BatEntriesPublished atomic.Int64
	BatBatchFlushes     atomic.Int64
	SyncCalls           atomic.Int64
	SyncNs              atomic.Int64
	RwLockWaitNs        atomic.Int64
	EffectiveWriteLog   atomic.Bool
	SyncLatency         LatencyHistogram
}

// VhdxMetricsProvider is implemented by VHDX block devices so higher layers can aggregate VHDX metrics
// without introducing import cycles.
type VhdxMetricsProvider interface {
	VhdxMetrics() *VhdxMetrics
}
