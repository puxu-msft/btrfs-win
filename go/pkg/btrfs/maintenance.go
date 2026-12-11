package btrfs

import (
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"
)

var (
	// ErrMaintenanceBusy is returned when an online maintenance task is already running on the volume.
	ErrMaintenanceBusy = errors.New("btrfs: online maintenance task already running")
	// ErrMaintenanceCancelled is returned when a running online maintenance task stops due to cancellation.
	ErrMaintenanceCancelled = errors.New("btrfs: online maintenance task cancelled")
	// ErrMaintenanceNotRunning is returned when cancel is requested with no matching active task.
	ErrMaintenanceNotRunning = errors.New("btrfs: no matching online maintenance task is running")
	// ErrMaintenanceAccessDenied is returned when a read-only handle tries to cancel a write/repair maintenance task.
	ErrMaintenanceAccessDenied = errors.New("btrfs: write access required to cancel write/repair maintenance task")
)

const (
	MaintTypeScrub   = "scrub"
	MaintTypeBalance = "balance"
	MaintTypeDiscard = "discard"

	MaintStateIdle      = "idle"
	MaintStateRunning   = "running"
	MaintStateCompleted = "completed"
	MaintStateCancelled = "cancelled"
	MaintStateFailed    = "failed"
)

// MaintenanceStartRequest is the unified cross-engine request for online scrub/balance/discard.
type MaintenanceStartRequest struct {
	Type        string `json:"type"`
	Repair      bool   `json:"repair,omitempty"`
	DConvert    string `json:"dconvert,omitempty"`
	MConvert    string `json:"mconvert,omitempty"`
	DUsage      *int   `json:"dusage,omitempty"`
	BalanceData *bool  `json:"balanceData,omitempty"`
	BalanceMeta *bool  `json:"balanceMeta,omitempty"`
	// Optional WinBtrfs raw opts snapshot (data/metadata/system) preserved for FSCTL_BTRFS_QUERY_BALANCE.
	RawWinBtrfsOpts *[3]WinBtrfsBalanceOptsRecord `json:"-"`
}

// WinBtrfsBalanceOptsRecord preserves WinBtrfs v1.10 btrfs_balance_opts fields for QUERY_BALANCE fidelity.
type WinBtrfsBalanceOptsRecord struct {
	Flags        uint64
	Profiles     uint64
	DevID        uint64
	DRangeStart  uint64
	DRangeEnd    uint64
	VRangeStart  uint64
	VRangeEnd    uint64
	LimitStart   uint64
	LimitEnd     uint64
	StripesStart uint16
	StripesEnd   uint16
	UsageStart   uint8
	UsageEnd     uint8
	Convert      uint64
}

// ScrubStatusDetail holds unified scrub counters across Go/C#/Zig/Web.
type ScrubStatusDetail struct {
	Repair              bool   `json:"repair"`
	TreeBlocksChecked   int    `json:"treeBlocksChecked"`
	TreeReplicasChecked int    `json:"treeReplicasChecked"`
	DataExtentsChecked  int    `json:"dataExtentsChecked"`
	DataSectorsChecked  int    `json:"dataSectorsChecked"`
	MetadataErrors      int    `json:"metadataErrors"`
	DataErrors          int    `json:"dataErrors"`
	ParityErrors        int    `json:"parityErrors,omitempty"`
	ParityRepaired      int    `json:"parityRepaired,omitempty"`
	Repaired            int    `json:"repaired"`
	Unrepairable        int    `json:"unrepairable"`
	BytesScrubbed       uint64 `json:"bytesScrubbed"`
}

// BalanceStatusDetail holds unified balance counters across Go/C#/Zig/Web.
type BalanceStatusDetail struct {
	DConvert            string `json:"dconvert,omitempty"`
	MConvert            string `json:"mconvert,omitempty"`
	DUsage              int    `json:"dusage"`
	DataChunksRelocated int    `json:"dataChunksRelocated"`
	MetaChunksRelocated int    `json:"metaChunksRelocated"`
	ExtentsMoved        int    `json:"extentsMoved"`
	ChunksRemoved       int    `json:"chunksRemoved"`
}

// DiscardStatusDetail holds unified discard counters across Go/C#/Zig/Web.
type DiscardStatusDetail struct {
	DevicesProcessed int    `json:"devicesProcessed"`
	RangesDiscarded  int    `json:"rangesDiscarded"`
	BytesDiscarded   uint64 `json:"bytesDiscarded"`
}

// MaintenanceStatus is the unified JSON status snapshot returned by control-pipe MAINT_STATUS,
// CLI -status, and Web API /api/v1/volumes/{id}/ops/maintenance.
type MaintenanceStatus struct {
	TaskID          string               `json:"taskId,omitempty"`
	Type            string               `json:"type,omitempty"`
	State           string               `json:"state"`
	Online          bool                 `json:"online"`
	ReadOnly        bool                 `json:"readOnly"`
	Repair          bool                 `json:"repair,omitempty"`
	CancelRequested bool                 `json:"cancelRequested,omitempty"`
	StartedAt       string               `json:"startedAt,omitempty"`
	FinishedAt      string               `json:"finishedAt,omitempty"`
	DurationMs      int64                `json:"durationMs"`
	TotalChunks     uint64               `json:"totalChunks"`
	ChunksLeft      uint64               `json:"chunksLeft"`
	ProgressPct     int                  `json:"progressPct"`
	BytesProcessed  uint64               `json:"bytesProcessed"`
	Summary         string               `json:"summary,omitempty"`
	Error           string               `json:"error,omitempty"`
	ErrorCode       string               `json:"errorCode,omitempty"`
	Scrub           *ScrubStatusDetail   `json:"scrub,omitempty"`
	Balance         *BalanceStatusDetail `json:"balance,omitempty"`
	Discard         *DiscardStatusDetail `json:"discard,omitempty"`
}

// ScrubProgress is emitted during ScrubWithControl for live status & WinBtrfs QUERY_SCRUB.
type ScrubProgress struct {
	TotalChunks   uint64
	ChunksLeft    uint64
	BytesScrubbed uint64
	Report        ScrubReport
}

// BalanceProgress is emitted during BalanceWithControl for live status & WinBtrfs QUERY_BALANCE.
type BalanceProgress struct {
	TotalChunks uint64
	ChunksLeft  uint64
	Report      BalanceReport
}

// DiscardProgress is emitted during DiscardWithControl for live status.
type DiscardProgress struct {
	TotalRanges    uint64
	RangesLeft     uint64
	Report         DiscardReport
}

// WinBtrfsScrubQuerySnapshot holds the exact fields needed by FSCTL_BTRFS_QUERY_SCRUB.
type WinBtrfsScrubQuerySnapshot struct {
	Running      bool
	StartTime    time.Time
	FinishTime   time.Time
	ChunksLeft   uint64
	TotalChunks  uint64
	DataScrubbed uint64
	Duration     time.Duration
	Err          error
	NumErrors    uint32
}

// WinBtrfsBalanceQuerySnapshot holds the exact fields needed by FSCTL_BTRFS_QUERY_BALANCE.
type WinBtrfsBalanceQuerySnapshot struct {
	Running     bool
	HasError    bool
	ChunksLeft  uint64
	TotalChunks uint64
	Err         error
	Opts        [3]WinBtrfsBalanceOptsRecord
}

// OnlineMaintenanceManager coordinates at most one active online maintenance task (scrub / balance / discard)
// per mounted FS instance, providing thread-safe status queries, cooperative cancellation, metrics, and events.
type OnlineMaintenanceManager struct {
	fs *FS

	mu      sync.Mutex
	wg      sync.WaitGroup
	closing bool
	seq     uint64

	active        bool
	activeType    string
	activeRepair  bool
	activeCancel  chan struct{}
	activeStarted time.Time

	current     MaintenanceStatus
	lastScrub   *MaintenanceStatus
	lastBalance *MaintenanceStatus
	lastDiscard *MaintenanceStatus

	scrubSnap   WinBtrfsScrubQuerySnapshot
	balanceSnap WinBtrfsBalanceQuerySnapshot
}

func newOnlineMaintenanceManager(fs *FS) *OnlineMaintenanceManager {
	return &OnlineMaintenanceManager{
		fs: fs,
		current: MaintenanceStatus{
			State:    MaintStateIdle,
			Online:   true,
			ReadOnly: fs != nil && fs.ReadOnly(),
		},
	}
}

// Maintenance returns the per-FS OnlineMaintenanceManager.
func (fs *FS) Maintenance() *OnlineMaintenanceManager {
	if fs.maint != nil {
		return fs.maint
	}
	fs.maintInitOnce.Do(func() {
		if fs.maint == nil {
			fs.maint = newOnlineMaintenanceManager(fs)
		}
	})
	return fs.maint
}

// IsRunning reports whether an online maintenance task is currently executing.
func (m *OnlineMaintenanceManager) IsRunning() bool {
	if m == nil {
		return false
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.active
}

// Shutdown prevents new tasks from starting, cancels any active task, and waits for its worker to exit.
func (m *OnlineMaintenanceManager) Shutdown() {
	if m == nil {
		return
	}
	m.mu.Lock()
	m.closing = true
	if m.active && m.activeCancel != nil {
		select {
		case <-m.activeCancel:
		default:
			close(m.activeCancel)
		}
		m.current.CancelRequested = true
	}
	m.mu.Unlock()
	m.wg.Wait()
}

func cloneMaintStatus(s MaintenanceStatus) MaintenanceStatus {
	cp := s
	if s.Scrub != nil {
		v := *s.Scrub
		cp.Scrub = &v
	}
	if s.Balance != nil {
		v := *s.Balance
		cp.Balance = &v
	}
	if s.Discard != nil {
		v := *s.Discard
		cp.Discard = &v
	}
	return cp
}

func computeProgressPct(total, left uint64, state string) int {
	if state == MaintStateCompleted {
		return 100
	}
	if total == 0 {
		return 0
	}
	if left >= total {
		return 0
	}
	pct := int(((total - left) * 100) / total)
	if pct > 99 && state == MaintStateRunning {
		return 99
	}
	return pct
}

// Status returns a snapshot of the current or most recent maintenance task (optionally filtered by type).
func (m *OnlineMaintenanceManager) Status(filterType string) MaintenanceStatus {
	m.mu.Lock()
	defer m.mu.Unlock()
	ft := strings.ToLower(strings.TrimSpace(filterType))
	var snap MaintenanceStatus
	switch ft {
	case MaintTypeScrub:
		if m.active && m.activeType == MaintTypeScrub {
			snap = cloneMaintStatus(m.current)
		} else if m.lastScrub != nil {
			snap = cloneMaintStatus(*m.lastScrub)
		} else {
			snap = MaintenanceStatus{Type: MaintTypeScrub, State: MaintStateIdle, Online: true, ReadOnly: m.fs.ReadOnly()}
		}
	case MaintTypeBalance:
		if m.active && m.activeType == MaintTypeBalance {
			snap = cloneMaintStatus(m.current)
		} else if m.lastBalance != nil {
			snap = cloneMaintStatus(*m.lastBalance)
		} else {
			snap = MaintenanceStatus{Type: MaintTypeBalance, State: MaintStateIdle, Online: true, ReadOnly: m.fs.ReadOnly()}
		}
	case MaintTypeDiscard:
		if m.active && m.activeType == MaintTypeDiscard {
			snap = cloneMaintStatus(m.current)
		} else if m.lastDiscard != nil {
			snap = cloneMaintStatus(*m.lastDiscard)
		} else {
			snap = MaintenanceStatus{Type: MaintTypeDiscard, State: MaintStateIdle, Online: true, ReadOnly: m.fs.ReadOnly()}
		}
	default:
		snap = cloneMaintStatus(m.current)
	}
	if snap.State == MaintStateRunning && !m.activeStarted.IsZero() {
		snap.DurationMs = time.Since(m.activeStarted).Milliseconds()
	}
	snap.Online = true
	snap.ReadOnly = m.fs.ReadOnly()
	return snap
}

// ScrubQuerySnapshot returns WinBtrfs QUERY_SCRUB fields.
func (m *OnlineMaintenanceManager) ScrubQuerySnapshot() WinBtrfsScrubQuerySnapshot {
	m.mu.Lock()
	defer m.mu.Unlock()
	s := m.scrubSnap
	if s.Running && !s.StartTime.IsZero() {
		s.Duration = time.Since(s.StartTime)
	}
	return s
}

// BalanceQuerySnapshot returns WinBtrfs QUERY_BALANCE fields.
func (m *OnlineMaintenanceManager) BalanceQuerySnapshot() WinBtrfsBalanceQuerySnapshot {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.balanceSnap
}

// ActiveIsReadOnlyScrub reports whether the currently running task is a read-only scrub.
func (m *OnlineMaintenanceManager) ActiveIsReadOnlyScrub() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.active && m.activeType == MaintTypeScrub && !m.activeRepair
}

// Cancel requests cooperative cancellation of the currently running maintenance task.
func (m *OnlineMaintenanceManager) Cancel(filterType string) (MaintenanceStatus, error) {
	return m.CancelAuthorized(filterType, true, false)
}

// CancelAuthorized atomically checks write/read-only authorization under m.mu before cancelling,
// eliminating TOCTOU windows on FSCTL_BTRFS_STOP_SCRUB / FSCTL_BTRFS_STOP_BALANCE.
func (m *OnlineMaintenanceManager) CancelAuthorized(filterType string, hasWriteAccess bool, readOnlyMount bool) (MaintenanceStatus, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	ft := strings.ToLower(strings.TrimSpace(filterType))
	if !m.active || (ft != "" && m.activeType != ft) {
		return cloneMaintStatus(m.current), ErrMaintenanceNotRunning
	}
	requiresWrite := m.activeType != MaintTypeScrub || m.activeRepair
	if requiresWrite {
		if readOnlyMount || m.fs.ReadOnly() {
			return cloneMaintStatus(m.current), ErrReadOnlyFS
		}
		if !hasWriteAccess {
			return cloneMaintStatus(m.current), ErrMaintenanceAccessDenied
		}
	}
	if m.activeCancel != nil {
		select {
		case <-m.activeCancel:
		default:
			close(m.activeCancel)
		}
	}
	m.current.CancelRequested = true
	snap := cloneMaintStatus(m.current)
	if !m.activeStarted.IsZero() {
		snap.DurationMs = time.Since(m.activeStarted).Milliseconds()
	}
	return snap, nil
}

// Start validates req and launches an asynchronous online maintenance task on this FS.
func (m *OnlineMaintenanceManager) Start(req MaintenanceStartRequest, source string) (MaintenanceStatus, error) {
	taskType := strings.ToLower(strings.TrimSpace(req.Type))
	switch taskType {
	case MaintTypeScrub, MaintTypeBalance, MaintTypeDiscard:
	default:
		return MaintenanceStatus{}, fmt.Errorf("btrfs: invalid maintenance type %q (expected scrub|balance|discard)", req.Type)
	}

	var balOpts BalanceOptions
	if taskType == MaintTypeBalance {
		if strings.TrimSpace(req.DConvert) != "" {
			p, err := ParseBlockGroupProfile(req.DConvert)
			if err != nil {
				return MaintenanceStatus{}, err
			}
			balOpts.HasDataConvert = true
			balOpts.DataProfile = p
		}
		if strings.TrimSpace(req.MConvert) != "" {
			p, err := ParseBlockGroupProfile(req.MConvert)
			if err != nil {
				return MaintenanceStatus{}, err
			}
			balOpts.HasMetaConvert = true
			balOpts.MetaProfile = p
		}
		if req.DUsage != nil {
			if *req.DUsage < 0 || *req.DUsage > 100 {
				return MaintenanceStatus{}, fmt.Errorf("btrfs: invalid -dusage %d (must be 0..100)", *req.DUsage)
			}
			balOpts.HasDataUsage = true
			balOpts.DataUsageMax = *req.DUsage
		}
		if req.BalanceData != nil {
			balOpts.HasExplicitData = true
			balOpts.BalanceData = *req.BalanceData
		}
		if req.BalanceMeta != nil {
			balOpts.HasExplicitMeta = true
			balOpts.BalanceMeta = *req.BalanceMeta
		}
	}

	isWriteOp := (taskType == MaintTypeScrub && req.Repair) || taskType == MaintTypeBalance || taskType == MaintTypeDiscard
	if isWriteOp && m.fs.ReadOnly() {
		if m.fs.opts.EventLog != nil {
			m.fs.opts.EventLog.LogMaintenanceRejected(taskType, source, "read_only")
		}
		return MaintenanceStatus{}, ErrReadOnlyFS
	}

	m.mu.Lock()
	if m.closing || m.fs.closedAtomic.Load() {
		m.mu.Unlock()
		return MaintenanceStatus{}, ErrClosed
	}
	if m.active {
		m.mu.Unlock()
		m.fs.metrics.MaintBusyRejectedTotal.Add(1)
		if m.fs.opts.EventLog != nil {
			m.fs.opts.EventLog.LogMaintenanceRejected(taskType, source, "busy")
		}
		return MaintenanceStatus{}, ErrMaintenanceBusy
	}

	m.seq++
	taskID := fmt.Sprintf("maint-%d", m.seq)
	now := time.Now().UTC()
	cancelCh := make(chan struct{})

	st := MaintenanceStatus{
		TaskID:    taskID,
		Type:      taskType,
		State:     MaintStateRunning,
		Online:    true,
		ReadOnly:  m.fs.ReadOnly(),
		Repair:    taskType == MaintTypeScrub && req.Repair,
		StartedAt: now.Format(time.RFC3339Nano),
	}
	switch taskType {
	case MaintTypeScrub:
		st.Scrub = &ScrubStatusDetail{Repair: req.Repair}
		m.scrubSnap = WinBtrfsScrubQuerySnapshot{
			Running:   true,
			StartTime: now,
		}
	case MaintTypeBalance:
		du := 100
		if balOpts.HasDataUsage {
			du = balOpts.DataUsageMax
		}
		st.Balance = &BalanceStatusDetail{
			DConvert: req.DConvert,
			MConvert: req.MConvert,
			DUsage:   du,
		}
		var rawOpts [3]WinBtrfsBalanceOptsRecord
		if req.RawWinBtrfsOpts != nil {
			rawOpts = *req.RawWinBtrfsOpts
		} else {
			if balOpts.HasDataConvert || balOpts.HasDataUsage || (!balOpts.HasDataConvert && !balOpts.HasMetaConvert) {
				rawOpts[0].Flags = 0x001
				if balOpts.HasDataConvert {
					rawOpts[0].Flags |= 0x100
					rawOpts[0].Convert = encodeWinBtrfsConvertProfile(balOpts.DataProfile)
				}
				if balOpts.HasDataUsage {
					rawOpts[0].Flags |= 0x080
					rawOpts[0].UsageEnd = uint8(balOpts.DataUsageMax)
				}
			}
			if balOpts.HasMetaConvert {
				rawOpts[1].Flags = 0x001 | 0x100
				rawOpts[1].Convert = encodeWinBtrfsConvertProfile(balOpts.MetaProfile)
			}
		}
		m.balanceSnap = WinBtrfsBalanceQuerySnapshot{
			Running: true,
			Opts:    rawOpts,
		}
	case MaintTypeDiscard:
		st.Discard = &DiscardStatusDetail{}
	}

	m.active = true
	m.activeType = taskType
	m.activeRepair = st.Repair
	m.activeCancel = cancelCh
	m.activeStarted = now
	m.current = st
	m.wg.Add(1)
	ret := cloneMaintStatus(st)
	m.mu.Unlock()

	if m.fs.opts.EventLog != nil {
		m.fs.opts.EventLog.LogMaintenanceStarted(taskID, taskType, source, req.Repair, req.DConvert, req.MConvert, req.DUsage)
	}

	go func() {
		defer m.wg.Done()
		m.runWorker(taskID, taskType, req, balOpts, cancelCh, now)
	}()

	return ret, nil
}

// RunDiscardSync executes online discard synchronously while sharing the single-task slot, metrics,
// and event log with async maintenance (used by FSCTL_FILE_LEVEL_TRIM / IOCTL_BTRFS_DISCARD).
func (m *OnlineMaintenanceManager) RunDiscardSync(source string) (DiscardReport, error) {
	if m.fs.ReadOnly() {
		if m.fs.opts.EventLog != nil {
			m.fs.opts.EventLog.LogMaintenanceRejected(MaintTypeDiscard, source, "read_only")
		}
		return DiscardReport{}, ErrReadOnlyFS
	}

	m.mu.Lock()
	if m.closing || m.fs.closedAtomic.Load() {
		m.mu.Unlock()
		return DiscardReport{}, ErrClosed
	}
	if m.active {
		m.mu.Unlock()
		m.fs.metrics.MaintBusyRejectedTotal.Add(1)
		if m.fs.opts.EventLog != nil {
			m.fs.opts.EventLog.LogMaintenanceRejected(MaintTypeDiscard, source, "busy")
		}
		return DiscardReport{}, ErrMaintenanceBusy
	}

	m.seq++
	taskID := fmt.Sprintf("maint-%d", m.seq)
	now := time.Now().UTC()
	cancelCh := make(chan struct{})
	m.active = true
	m.activeType = MaintTypeDiscard
	m.activeRepair = false
	m.activeCancel = cancelCh
	m.activeStarted = now
	m.current = MaintenanceStatus{
		TaskID:    taskID,
		Type:      MaintTypeDiscard,
		State:     MaintStateRunning,
		Online:    true,
		ReadOnly:  m.fs.ReadOnly(),
		StartedAt: now.Format(time.RFC3339Nano),
		Discard:   &DiscardStatusDetail{},
	}
	m.wg.Add(1)
	m.mu.Unlock()
	defer m.wg.Done()

	if m.fs.opts.EventLog != nil {
		m.fs.opts.EventLog.LogMaintenanceStarted(taskID, MaintTypeDiscard, source, false, "", "", nil)
	}

	rep, err := m.fs.DiscardWithControl(cancelCh, func(p DiscardProgress) {
		m.updateDiscardProgress(p)
	})
	m.finishDiscard(taskID, now, rep, err)
	return rep, err
}

func encodeWinBtrfsConvertProfile(profile uint64) uint64 {
	if (profile & BlockGroupProfileMask) == 0 {
		return 0x1000000000000 // BTRFS_AVAIL_ALLOC_BIT_SINGLE
	}
	return profile & BlockGroupProfileMask
}

func (m *OnlineMaintenanceManager) updateScrubProgress(p ScrubProgress) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.current.TotalChunks = p.TotalChunks
	m.current.ChunksLeft = p.ChunksLeft
	m.current.ProgressPct = computeProgressPct(p.TotalChunks, p.ChunksLeft, MaintStateRunning)
	m.current.BytesProcessed = p.BytesScrubbed
	m.current.Scrub = &ScrubStatusDetail{
		Repair:              m.activeRepair,
		TreeBlocksChecked:   p.Report.TreeBlocksScanned,
		TreeReplicasChecked: p.Report.TreeCopiesChecked,
		DataExtentsChecked:  p.Report.DataExtentsScanned,
		DataSectorsChecked:  p.Report.DataSectorsChecked,
		MetadataErrors:      p.Report.TreeErrorsFound,
		DataErrors:          p.Report.DataErrorsFound,
		ParityErrors:        p.Report.ParityErrorsFound,
		ParityRepaired:      p.Report.ParityErrorsRepaired,
		Repaired:            p.Report.TotalRepaired(),
		Unrepairable:        p.Report.TotalUnrepairable(),
		BytesScrubbed:       p.BytesScrubbed,
	}
	m.scrubSnap.TotalChunks = p.TotalChunks
	m.scrubSnap.ChunksLeft = p.ChunksLeft
	m.scrubSnap.DataScrubbed = p.BytesScrubbed
	m.scrubSnap.NumErrors = uint32(p.Report.TotalErrors())
}

func (m *OnlineMaintenanceManager) updateBalanceProgress(p BalanceProgress) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.current.TotalChunks = p.TotalChunks
	m.current.ChunksLeft = p.ChunksLeft
	m.current.ProgressPct = computeProgressPct(p.TotalChunks, p.ChunksLeft, MaintStateRunning)
	if m.current.Balance != nil {
		m.current.Balance.DataChunksRelocated = p.Report.DataChunksRelocated
		m.current.Balance.MetaChunksRelocated = p.Report.MetaChunksRelocated
		m.current.Balance.ExtentsMoved = p.Report.ExtentsMoved
		m.current.Balance.ChunksRemoved = p.Report.ChunksRemoved
	}
	m.balanceSnap.TotalChunks = p.TotalChunks
	m.balanceSnap.ChunksLeft = p.ChunksLeft
}

func (m *OnlineMaintenanceManager) updateDiscardProgress(p DiscardProgress) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.current.TotalChunks = p.TotalRanges
	m.current.ChunksLeft = p.RangesLeft
	m.current.ProgressPct = computeProgressPct(p.TotalRanges, p.RangesLeft, MaintStateRunning)
	m.current.BytesProcessed = p.Report.BytesDiscarded
	m.current.Discard = &DiscardStatusDetail{
		DevicesProcessed: p.Report.DevicesProcessed,
		RangesDiscarded:  p.Report.RangesDiscarded,
		BytesDiscarded:   p.Report.BytesDiscarded,
	}
}

func (m *OnlineMaintenanceManager) finishDiscard(taskID string, startTime time.Time, rep DiscardReport, err error) {
	dur := time.Since(startTime)
	finishTime := time.Now().UTC()
	m.fs.metrics.MaintDiscardRuns.Add(1)
	m.fs.metrics.MaintDiscardDurationNs.Add(dur.Nanoseconds())
	m.fs.metrics.MaintDiscardRanges.Add(int64(rep.RangesDiscarded))
	m.fs.metrics.MaintDiscardBytes.Add(int64(rep.BytesDiscarded))

	state := MaintStateCompleted
	errStr := ""
	errCode := ""
	if err != nil {
		if errors.Is(err, ErrMaintenanceCancelled) {
			state = MaintStateCancelled
			errCode = "CANCELLED"
			m.fs.metrics.MaintCancelledTotal.Add(1)
		} else {
			state = MaintStateFailed
			errCode = "DISCARD_FAILED"
			m.fs.metrics.MaintFailedTotal.Add(1)
		}
		errStr = err.Error()
	}
	summary := fmt.Sprintf("discard: devices=%d ranges=%d bytes=%d", rep.DevicesProcessed, rep.RangesDiscarded, rep.BytesDiscarded)

	m.mu.Lock()
	m.current.State = state
	m.current.FinishedAt = finishTime.Format(time.RFC3339Nano)
	m.current.DurationMs = dur.Milliseconds()
	m.current.ChunksLeft = 0
	if state == MaintStateCompleted {
		m.current.ProgressPct = 100
	}
	m.current.BytesProcessed = rep.BytesDiscarded
	m.current.Summary = summary
	m.current.Error = errStr
	m.current.ErrorCode = errCode
	m.current.Discard = &DiscardStatusDetail{
		DevicesProcessed: rep.DevicesProcessed,
		RangesDiscarded:  rep.RangesDiscarded,
		BytesDiscarded:   rep.BytesDiscarded,
	}
	cp := cloneMaintStatus(m.current)
	m.lastDiscard = &cp
	m.active = false
	m.activeCancel = nil
	m.mu.Unlock()

	if m.fs.opts.EventLog != nil {
		m.fs.opts.EventLog.LogMaintenanceCompleted(taskID, MaintTypeDiscard, state, float64(dur.Nanoseconds())/1e6, rep.BytesDiscarded, summary, errStr)
	}
}

func (m *OnlineMaintenanceManager) runWorker(
	taskID string,
	taskType string,
	req MaintenanceStartRequest,
	balOpts BalanceOptions,
	cancelCh <-chan struct{},
	startTime time.Time,
) {
	switch taskType {
	case MaintTypeScrub:
		var lastBytes uint64
		rep, err := m.fs.ScrubWithControl(req.Repair, cancelCh, func(p ScrubProgress) {
			lastBytes = p.BytesScrubbed
			m.updateScrubProgress(p)
		})
		dur := time.Since(startTime)
		finishTime := time.Now().UTC()
		m.fs.metrics.MaintScrubRuns.Add(1)
		m.fs.metrics.MaintScrubDurationNs.Add(dur.Nanoseconds())
		m.fs.metrics.MaintScrubErrors.Add(int64(rep.TotalErrors()))
		m.fs.metrics.MaintScrubRepaired.Add(int64(rep.TotalRepaired()))

		state := MaintStateCompleted
		errStr := ""
		errCode := ""
		if err != nil {
			if errors.Is(err, ErrMaintenanceCancelled) {
				state = MaintStateCancelled
				errCode = "CANCELLED"
				m.fs.metrics.MaintCancelledTotal.Add(1)
			} else {
				state = MaintStateFailed
				errCode = "SCRUB_FAILED"
				m.fs.metrics.MaintFailedTotal.Add(1)
			}
			errStr = err.Error()
		}
		summary := fmt.Sprintf("scrub: tree_blocks=%d tree_copies=%d tree_errors=%d tree_repaired=%d data_extents=%d data_sectors=%d data_errors=%d data_repaired=%d parity_errors=%d parity_repaired=%d unrepairable=%d",
			rep.TreeBlocksScanned, rep.TreeCopiesChecked, rep.TreeErrorsFound, rep.TreeErrorsRepaired,
			rep.DataExtentsScanned, rep.DataSectorsChecked, rep.DataErrorsFound, rep.DataErrorsRepaired,
			rep.ParityErrorsFound, rep.ParityErrorsRepaired,
			rep.TotalUnrepairable())

		m.mu.Lock()
		m.current.State = state
		m.current.FinishedAt = finishTime.Format(time.RFC3339Nano)
		m.current.DurationMs = dur.Milliseconds()
		if state == MaintStateCompleted {
			m.current.ChunksLeft = 0
			m.current.ProgressPct = 100
		}
		m.current.BytesProcessed = lastBytes
		m.current.Summary = summary
		m.current.Error = errStr
		m.current.ErrorCode = errCode
		m.current.Scrub = &ScrubStatusDetail{
			Repair:              req.Repair,
			TreeBlocksChecked:   rep.TreeBlocksScanned,
			TreeReplicasChecked: rep.TreeCopiesChecked,
			DataExtentsChecked:  rep.DataExtentsScanned,
			DataSectorsChecked:  rep.DataSectorsChecked,
			MetadataErrors:      rep.TreeErrorsFound,
			DataErrors:          rep.DataErrorsFound,
			ParityErrors:        rep.ParityErrorsFound,
			ParityRepaired:      rep.ParityErrorsRepaired,
			Repaired:            rep.TotalRepaired(),
			Unrepairable:        rep.TotalUnrepairable(),
			BytesScrubbed:       lastBytes,
		}
		m.scrubSnap.Running = false
		m.scrubSnap.FinishTime = finishTime
		m.scrubSnap.Duration = dur
		m.scrubSnap.DataScrubbed = lastBytes
		m.scrubSnap.NumErrors = uint32(rep.TotalErrors())
		if state == MaintStateCompleted {
			m.scrubSnap.ChunksLeft = 0
		}
		m.scrubSnap.Err = err
		cp := cloneMaintStatus(m.current)
		m.lastScrub = &cp
		m.active = false
		m.activeCancel = nil
		m.mu.Unlock()

		if m.fs.opts.EventLog != nil {
			m.fs.opts.EventLog.LogMaintenanceCompleted(taskID, MaintTypeScrub, state, float64(dur.Nanoseconds())/1e6, lastBytes, summary, errStr)
		}

	case MaintTypeBalance:
		rep, err := m.fs.BalanceWithControl(balOpts, cancelCh, func(p BalanceProgress) {
			m.updateBalanceProgress(p)
		})
		dur := time.Since(startTime)
		finishTime := time.Now().UTC()
		m.fs.metrics.MaintBalanceRuns.Add(1)
		m.fs.metrics.MaintBalanceDurationNs.Add(dur.Nanoseconds())
		m.fs.metrics.MaintBalanceChunksRelocated.Add(int64(rep.DataChunksRelocated + rep.MetaChunksRelocated))
		m.fs.metrics.MaintBalanceExtentsMoved.Add(int64(rep.ExtentsMoved))

		state := MaintStateCompleted
		errStr := ""
		errCode := ""
		if err != nil {
			if errors.Is(err, ErrMaintenanceCancelled) {
				state = MaintStateCancelled
				errCode = "CANCELLED"
				m.fs.metrics.MaintCancelledTotal.Add(1)
			} else {
				state = MaintStateFailed
				errCode = "BALANCE_FAILED"
				m.fs.metrics.MaintFailedTotal.Add(1)
			}
			errStr = err.Error()
		}
		summary := fmt.Sprintf("balance: data_chunks=%d meta_chunks=%d extents_moved=%d chunks_removed=%d",
			rep.DataChunksRelocated, rep.MetaChunksRelocated, rep.ExtentsMoved, rep.ChunksRemoved)

		m.mu.Lock()
		m.current.State = state
		m.current.FinishedAt = finishTime.Format(time.RFC3339Nano)
		m.current.DurationMs = dur.Milliseconds()
		if state == MaintStateCompleted {
			m.current.ChunksLeft = 0
			m.current.ProgressPct = 100
		}
		m.current.Summary = summary
		m.current.Error = errStr
		m.current.ErrorCode = errCode
		if m.current.Balance != nil {
			m.current.Balance.DataChunksRelocated = rep.DataChunksRelocated
			m.current.Balance.MetaChunksRelocated = rep.MetaChunksRelocated
			m.current.Balance.ExtentsMoved = rep.ExtentsMoved
			m.current.Balance.ChunksRemoved = rep.ChunksRemoved
		}
		m.balanceSnap.Running = false
		if state == MaintStateCompleted {
			m.balanceSnap.ChunksLeft = 0
		}
		m.balanceSnap.HasError = err != nil && !errors.Is(err, ErrMaintenanceCancelled)
		m.balanceSnap.Err = err
		cp := cloneMaintStatus(m.current)
		m.lastBalance = &cp
		m.active = false
		m.activeCancel = nil
		m.mu.Unlock()

		if m.fs.opts.EventLog != nil {
			m.fs.opts.EventLog.LogMaintenanceCompleted(taskID, MaintTypeBalance, state, float64(dur.Nanoseconds())/1e6, 0, summary, errStr)
		}

	case MaintTypeDiscard:
		rep, err := m.fs.DiscardWithControl(cancelCh, func(p DiscardProgress) {
			m.updateDiscardProgress(p)
		})
		m.finishDiscard(taskID, startTime, rep, err)
	}
}
