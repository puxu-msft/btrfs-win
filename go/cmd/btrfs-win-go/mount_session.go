package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
	"github.com/puxu/btrfs-win/go/pkg/winfsp"
)

type mountSessionState uint8

const (
	mountSessionActive mountSessionState = iota
	mountSessionDraining
	mountSessionHandedOff
	mountSessionClosed
)

// mountSessionOps holds optional seam functions for deterministic unit testing of mountSession
// state transitions. Zero-valued fields use the real activeHost/activeFS/activeDS implementations.
type mountSessionOps struct {
	liveUpgradeActive    func() bool
	fallbackReason       func() string
	duplicateHandles     func(targetPid uint32) (int64, int64, error)
	drainHost            func() error
	exportHandles        func() ([]winfsp.OpenHandleState, int64)
	kernelVolumeName     func() string
	currentVolumeLabel   func() string
	completeDetach       func()
	resumeAfterRollback  func(fs *btrfs.FS) error
	stopHost             func() error
	wasHostHandedOff     func() bool
	openHandleCount      func() int
	winfspServiceVersion func() uint32
	openHandlesPeak      func() int64
	writeMetrics         func(fs *btrfs.FS, ds *btrfs.DeviceSet)

	syncFS       func(fs *btrfs.FS) error
	closeFS      func(fs *btrfs.FS) error
	closeDS      func(ds *btrfs.DeviceSet) error
	openEngine   func(cfg winfsp.LiveUpgradeMountConfig, evLog *btrfs.EventLog) (*btrfs.DeviceSet, *btrfs.FS, error)
	quitStandby  func(pipeName string)
	sendTakeover func(pipeName string, payloadUTF8 []byte) (reply string, pipeSendMs float64, err error)
}

// mountSession owns the replaceable active engine handles (activeFS, activeDS, activeHost, cfg)
// and serializes metrics snapshots, Option D live-handoff/rollback state transitions, and final unmount.
type mountSession struct {
	mu         sync.Mutex
	state      mountSessionState
	activeHost *winfsp.Host
	activeDS   *btrfs.DeviceSet
	activeFS   *btrfs.FS
	cfg        winfsp.LiveUpgradeMountConfig
	evLog      *btrfs.EventLog
	mountPoint string
	readOnly   bool

	metricsPaused  atomic.Bool
	metricsWriting atomic.Bool
	ops            mountSessionOps
}

func newMountSession(
	host *winfsp.Host,
	ds *btrfs.DeviceSet,
	fs *btrfs.FS,
	cfg winfsp.LiveUpgradeMountConfig,
	evLog *btrfs.EventLog,
) *mountSession {
	mp := ""
	if host != nil {
		mp = host.MountPoint()
	}
	if mp == "" {
		mp = cfg.MountPoint
	}
	ro := cfg.ReadOnly || (fs != nil && fs.ReadOnly())
	return &mountSession{
		state:      mountSessionActive,
		activeHost: host,
		activeDS:   ds,
		activeFS:   fs,
		cfg:        cfg,
		evLog:      evLog,
		mountPoint: mp,
		readOnly:   ro,
	}
}

func (s *mountSession) State() mountSessionState {
	s.mu.Lock()
	st := s.state
	s.mu.Unlock()
	return st
}

func (s *mountSession) WasHandedOff() bool {
	if s.ops.wasHostHandedOff != nil {
		if s.ops.wasHostHandedOff() {
			return true
		}
	} else if s.activeHost != nil && s.activeHost.WasHandedOff() {
		return true
	}
	return s.State() == mountSessionHandedOff
}

func (s *mountSession) MountPoint() string { return s.mountPoint }
func (s *mountSession) ReadOnly() bool     { return s.readOnly }

func (s *mountSession) ActiveFS() *btrfs.FS {
	s.mu.Lock()
	fs := s.activeFS
	s.mu.Unlock()
	return fs
}

func (s *mountSession) ActiveHost() *winfsp.Host {
	s.mu.Lock()
	host := s.activeHost
	s.mu.Unlock()
	return host
}

func (s *mountSession) WriteReadyFile() {
	if s.cfg.ReadyFile == "" {
		return
	}
	s.mu.Lock()
	fs := s.activeFS
	s.mu.Unlock()
	var roForced bool
	var roReason string
	if fs != nil {
		roForced = fs.ReadOnlyForced()
		roReason = fs.ReadOnlyReason()
	}
	metaBytes, _ := json.Marshal(struct {
		MountPoint     string `json:"mountPoint"`
		ReadOnly       bool   `json:"readOnly"`
		ReadOnlyForced bool   `json:"readOnlyForced"`
		ReadOnlyReason string `json:"readOnlyReason,omitempty"`
	}{
		MountPoint:     s.mountPoint,
		ReadOnly:       s.readOnly,
		ReadOnlyForced: roForced,
		ReadOnlyReason: roReason,
	})
	content := s.mountPoint + "\nMETA=" + string(metaBytes) + "\n"
	tmpReady := s.cfg.ReadyFile + ".tmp"
	if err := os.WriteFile(tmpReady, []byte(content), 0o600); err == nil {
		_ = os.Rename(tmpReady, s.cfg.ReadyFile)
	}
}

func (s *mountSession) LogStartupEvent(waitPrevPid int, takeoverTimings *winfsp.StandbyTakeoverTimings) {
	if s.evLog == nil {
		return
	}
	s.mu.Lock()
	fs := s.activeFS
	host := s.activeHost
	s.mu.Unlock()
	if fs == nil {
		return
	}
	fields := configSummaryFields(fs, host)
	fields["mount_point"] = s.mountPoint
	fields["device_spec"] = s.cfg.DeviceSpec
	if takeoverTimings != nil {
		fields["old_pid"] = waitPrevPid
		fields["handles_transferred"] = takeoverTimings.HandlesTransferred
		fields["payload_bytes"] = takeoverTimings.PayloadBytes
		fields["standby_recv_ms"] = round3f(takeoverTimings.StandbyRecvMs)
		fields["standby_decode_ms"] = round3f(takeoverTimings.StandbyDecodeMs)
		fields["standby_vhdx_open_ms"] = round3f(takeoverTimings.StandbyVhdxOpenMs)
		fields["standby_fs_open_ms"] = round3f(takeoverTimings.StandbyFsOpenMs)
		fields["standby_import_handles_ms"] = round3f(takeoverTimings.StandbyImportHandlesMs)
		fields["standby_start_threads_ms"] = round3f(takeoverTimings.StandbyStartThreadsMs)
		s.evLog.WriteEvent("takeover_completed", fields)
		return
	}
	fields["read_only"] = s.readOnly
	fields["vhdx_open_us"] = fs.Metrics().VhdxOpenNs.Load() / 1000
	fields["chunk_tree_load_us"] = fs.Metrics().ChunkTreeLoadNs.Load() / 1000
	fields["root_tree_load_us"] = fs.Metrics().RootTreeLoadNs.Load() / 1000
	s.evLog.WriteEvent("mount_started", fields)
}

func (s *mountSession) BuildStatus(takeoverTimings *winfsp.StandbyTakeoverTimings) *winfsp.LiveUpgradeStatusResponse {
	return &winfsp.LiveUpgradeStatusResponse{
		Pid:                  os.Getpid(),
		MountPoint:           s.mountPoint,
		ControlPipe:          s.cfg.ControlPipe,
		LiveUpgradeActive:    s.callLiveUpgradeActive(),
		FallbackReason:       s.callFallbackReason(),
		OpenHandles:          s.callOpenHandleCount(),
		WinFspServiceVersion: s.callWinFspServiceVersion(),
		DeviceSpec:           s.cfg.DeviceSpec,
		PostSbSync:           btrfs.PostSbSyncModeName(s.cfg.EffectivePostSbSync()),
		AdsLayout:            btrfs.AdsLayoutName(s.cfg.EffectiveAdsLayout()),
		LastTakeover:         takeoverTimings,
	}
}

func (s *mountSession) WriteMetricsSnapshot() {
	if s.cfg.MetricsFile == "" && s.ops.writeMetrics == nil {
		return
	}
	if s.metricsPaused.Load() {
		return
	}
	if !s.metricsWriting.CompareAndSwap(false, true) {
		return
	}
	defer s.metricsWriting.Store(false)

	s.mu.Lock()
	fSnap := s.activeFS
	dSnap := s.activeDS
	host := s.activeHost
	s.mu.Unlock()
	if s.metricsPaused.Load() || fSnap == nil || dSnap == nil {
		return
	}
	if s.ops.writeMetrics != nil {
		s.ops.writeMetrics(fSnap, dSnap)
		return
	}
	_ = btrfs.WriteMetricsSnapshotAtomic(s.cfg.MetricsFile, fSnap, dSnap, host.Metrics(), host.BuildMetricsConfigSnapshot())
}

func (s *mountSession) pauseMetrics() {
	s.metricsPaused.Store(true)
	for s.metricsWriting.Load() {
		time.Sleep(time.Millisecond)
	}
}

func (s *mountSession) resumeMetrics() {
	s.metricsPaused.Store(false)
}

// ExecuteLiveHandoff performs Option D live handoff with atomic state transitions:
//   Active -> Draining -> HandedOff (success)
//   Active -> Draining -> Active    (rollback on drain/flush/takeover failure with live engine restored)
//   Active -> Draining -> Closed    (unrecoverable rollback failure)
func (s *mountSession) ExecuteLiveHandoff(req *winfsp.LiveUpgradeHandoffRequest) *winfsp.LiveUpgradeHandoffResponse {
	totalT0 := time.Now()
	if !s.callLiveUpgradeActive() {
		return &winfsp.LiveUpgradeHandoffResponse{
			Succeeded: false,
			OldPid:    os.Getpid(),
			Error:     fmt.Sprintf("live upgrade not active (%s)", s.callFallbackReason()),
		}
	}

	s.mu.Lock()
	if s.state != mountSessionActive {
		cur := s.state
		s.mu.Unlock()
		return &winfsp.LiveUpgradeHandoffResponse{
			Succeeded: false,
			OldPid:    os.Getpid(),
			Error:     fmt.Sprintf("live upgrade rejected: mount session is not active (state=%d)", cur),
		}
	}
	if s.activeFS != nil && s.activeFS.Maintenance().IsRunning() {
		s.mu.Unlock()
		return &winfsp.LiveUpgradeHandoffResponse{
			Succeeded: false,
			OldPid:    os.Getpid(),
			Error:     "live upgrade rejected: online maintenance task is currently running on this volume",
		}
	}
	s.state = mountSessionDraining
	s.mu.Unlock()

	dupVol, dupMount, err := s.callDuplicateHandles(req.TargetPid)
	if err != nil {
		s.setState(mountSessionActive)
		return &winfsp.LiveUpgradeHandoffResponse{
			Succeeded: false,
			OldPid:    os.Getpid(),
			Error:     err.Error(),
		}
	}

	s.pauseMetrics()

	drainT0 := time.Now()
	if derr := s.callDrainHost(); derr != nil {
		s.resumeMetrics()
		s.setState(mountSessionActive)
		return &winfsp.LiveUpgradeHandoffResponse{
			Succeeded: false,
			OldPid:    os.Getpid(),
			Error:     fmt.Sprintf("drain failed: %v", derr),
		}
	}
	drainMs := float64(time.Since(drainT0).Nanoseconds()) / 1e6

	// Re-check maintenance AFTER dispatcher drain (eliminates TOCTOU window where a WinFsp IOCTL
	// spawned a maintenance worker before DrainHost completed).
	s.mu.Lock()
	maintStartedDuringDrain := s.activeFS != nil && s.activeFS.Maintenance().IsRunning()
	fsForResume := s.activeFS
	s.mu.Unlock()
	if maintStartedDuringDrain {
		s.callQuitStandby(req.TakeoverPipe)
		rolledBack := false
		if fsForResume != nil {
			if resErr := s.callResumeAfterRollback(fsForResume); resErr == nil {
				rolledBack = true
			}
		}
		if rolledBack {
			s.setState(mountSessionActive)
			s.resumeMetrics()
		} else {
			s.setState(mountSessionClosed)
		}
		return &winfsp.LiveUpgradeHandoffResponse{
			Succeeded:  false,
			RolledBack: rolledBack,
			OldPid:     os.Getpid(),
			DrainMs:    drainMs,
			TotalMs:    float64(time.Since(totalT0).Nanoseconds()) / 1e6,
			Error:      "live upgrade rejected: online maintenance task started during handoff drain",
		}
	}

	flushT0 := time.Now()
	flushCloseErr, fsStillOpen := s.flushAndCloseActiveEngine()
	flushCloseMs := float64(time.Since(flushT0).Nanoseconds()) / 1e6

	if flushCloseErr != nil {
		s.callQuitStandby(req.TakeoverPipe)
		rolledBack := false
		if fsStillOpen != nil {
			if resErr := s.callResumeAfterRollback(fsStillOpen); resErr == nil {
				rolledBack = true
			}
		}
		if rolledBack {
			s.setState(mountSessionActive)
			s.resumeMetrics()
		} else {
			s.setState(mountSessionClosed)
		}
		totalMs := float64(time.Since(totalT0).Nanoseconds()) / 1e6
		rbResp := &winfsp.LiveUpgradeHandoffResponse{
			Succeeded:          false,
			RolledBack:         rolledBack,
			OldPid:             os.Getpid(),
			NewPid:             int(req.TargetPid),
			HasDetailedTimings: true,
			DrainMs:            drainMs,
			FlushCloseMs:       flushCloseMs,
			TotalMs:            totalMs,
			Error:              fmt.Sprintf("handoff aborted due to flush/close failure: %v", flushCloseErr),
		}
		s.evLog.WriteEvent("live_upgrade_rollback", map[string]any{
			"mount_point":    s.mountPoint,
			"old_pid":        rbResp.OldPid,
			"target_pid":     rbResp.NewPid,
			"drain_ms":       round3f(rbResp.DrainMs),
			"flush_close_ms": round3f(rbResp.FlushCloseMs),
			"total_ms":       round3f(rbResp.TotalMs),
			"error":          rbResp.Error,
		})
		return rbResp
	}

	takeoverT0 := time.Now()
	expT0 := time.Now()
	handles, nextHandleID := s.callExportHandles()
	exportMs := float64(time.Since(expT0).Nanoseconds()) / 1e6

	nextCfg := s.cfg.ApplyOverrides(req, s.mountPoint)
	volLabel := s.callCurrentVolumeLabel()
	if req.OverrideVolumeName != nil && *req.OverrideVolumeName != "" {
		volLabel = *req.OverrideVolumeName
	}
	payload := &winfsp.LiveUpgradeHandoffPayload{
		ProtocolVersion:         winfsp.LiveUpgradeProtocolVersion,
		OldPid:                  os.Getpid(),
		VolumeHandle:            dupVol,
		MountHandle:             dupMount,
		VolumeName:              s.callKernelVolumeName(),
		MountPoint:              s.mountPoint,
		VolumeLabel:             volLabel,
		NextHandleID:            nextHandleID,
		Handles:                 handles,
		Config:                  nextCfg,
		SimulateTakeoverFailure: req.SimulateFailure,
		RequestDetailedTiming:   true,
	}

	serT0 := time.Now()
	payloadUTF8, serErr := winfsp.MarshalHandoffPayload(payload)
	serializeMs := float64(time.Since(serT0).Nanoseconds()) / 1e6
	payloadBytes := int64(len(payloadUTF8) + 9)

	var pipeSendMs float64
	var takeoverReply string
	var takeoverErr error
	if serErr != nil {
		takeoverErr = serErr
	} else {
		takeoverReply, pipeSendMs, takeoverErr = s.callSendTakeover(req.TakeoverPipe, payloadUTF8)
	}
	takeoverMs := float64(time.Since(takeoverT0).Nanoseconds()) / 1e6

	if takeoverErr == nil && strings.HasPrefix(takeoverReply, "OK\t") {
		rest := takeoverReply[3:]
		secondTab := strings.IndexByte(rest, '\t')
		pidPart := rest
		if secondTab >= 0 {
			pidPart = rest[:secondTab]
		}
		newPid, perr := strconv.Atoi(pidPart)
		if perr != nil {
			newPid = int(req.TargetPid)
		}
		var stTimings *winfsp.StandbyTakeoverTimings
		if secondTab >= 0 && secondTab+1 < len(rest) {
			if parsed, uerr := winfsp.UnmarshalStandbyTimings([]byte(rest[secondTab+1:])); uerr == nil {
				stTimings = parsed
			}
		}

		detachT0 := time.Now()
		s.callCompleteDetach()
		s.setState(mountSessionHandedOff)
		detachMs := float64(time.Since(detachT0).Nanoseconds()) / 1e6
		totalMs := float64(time.Since(totalT0).Nanoseconds()) / 1e6

		resp := &winfsp.LiveUpgradeHandoffResponse{
			Succeeded:          true,
			RolledBack:         false,
			OldPid:             os.Getpid(),
			NewPid:             newPid,
			HandlesTransferred: len(handles),
			PayloadBytes:       payloadBytes,
			HasDetailedTimings: true,
			DrainMs:            drainMs,
			FlushCloseMs:       flushCloseMs,
			ExportHandlesMs:    exportMs,
			SerializeMs:        serializeMs,
			PipeSendMs:         pipeSendMs,
			TakeoverMs:         takeoverMs,
			DetachMs:           detachMs,
			TotalMs:            totalMs,
		}
		if stTimings != nil {
			if stTimings.PayloadBytes > 0 {
				resp.PayloadBytes = stTimings.PayloadBytes
			}
			resp.StandbyRecvMs = stTimings.StandbyRecvMs
			resp.StandbyDecodeMs = stTimings.StandbyDecodeMs
			resp.StandbyVhdxOpenMs = stTimings.StandbyVhdxOpenMs
			resp.StandbyFsOpenMs = stTimings.StandbyFsOpenMs
			resp.StandbyImportHandlesMs = stTimings.StandbyImportHandlesMs
			resp.StandbyStartThreadsMs = stTimings.StandbyStartThreadsMs
		}

		s.evLog.WriteEvent("live_upgrade_handoff", map[string]any{
			"mount_point":               s.mountPoint,
			"old_pid":                   resp.OldPid,
			"new_pid":                   resp.NewPid,
			"handles_transferred":       resp.HandlesTransferred,
			"payload_bytes":             resp.PayloadBytes,
			"drain_ms":                  round3f(resp.DrainMs),
			"flush_close_ms":            round3f(resp.FlushCloseMs),
			"export_handles_ms":         round3f(resp.ExportHandlesMs),
			"serialize_ms":              round3f(resp.SerializeMs),
			"pipe_send_ms":              round3f(resp.PipeSendMs),
			"standby_recv_ms":           round3f(resp.StandbyRecvMs),
			"standby_decode_ms":         round3f(resp.StandbyDecodeMs),
			"standby_vhdx_open_ms":      round3f(resp.StandbyVhdxOpenMs),
			"standby_fs_open_ms":        round3f(resp.StandbyFsOpenMs),
			"standby_import_handles_ms": round3f(resp.StandbyImportHandlesMs),
			"standby_start_threads_ms":  round3f(resp.StandbyStartThreadsMs),
			"takeover_ms":               round3f(resp.TakeoverMs),
			"detach_ms":                 round3f(resp.DetachMs),
			"total_ms":                  round3f(resp.TotalMs),
		})
		return resp
	}

	// Rollback: reopen VHDX + Btrfs engine and resume our own dispatcher.
	reason := takeoverReply
	if takeoverErr != nil {
		reason = takeoverErr.Error()
	} else if reason == "" {
		reason = "standby process closed without reply"
	}
	rolledBack := false
	if reopenedDS, reopenedFS, rerr := s.callOpenEngine(); rerr != nil {
		reason += fmt.Sprintf(" | rollback reopen failed: %v", rerr)
		s.setState(mountSessionClosed)
	} else {
		s.mu.Lock()
		s.activeDS = reopenedDS
		s.activeFS = reopenedFS
		s.mu.Unlock()
		if resErr := s.callResumeAfterRollback(reopenedFS); resErr != nil {
			reason += fmt.Sprintf(" | rollback resume failed: %v", resErr)
			s.setState(mountSessionClosed)
		} else {
			s.setState(mountSessionActive)
			s.resumeMetrics()
			rolledBack = true
		}
	}

	totalMs := float64(time.Since(totalT0).Nanoseconds()) / 1e6
	rbResp := &winfsp.LiveUpgradeHandoffResponse{
		Succeeded:          false,
		RolledBack:         rolledBack,
		OldPid:             os.Getpid(),
		NewPid:             int(req.TargetPid),
		HandlesTransferred: len(handles),
		PayloadBytes:       payloadBytes,
		HasDetailedTimings: true,
		DrainMs:            drainMs,
		FlushCloseMs:       flushCloseMs,
		ExportHandlesMs:    exportMs,
		SerializeMs:        serializeMs,
		PipeSendMs:         pipeSendMs,
		TakeoverMs:         takeoverMs,
		TotalMs:            totalMs,
		Error:              reason,
	}
	s.evLog.WriteEvent("live_upgrade_rollback", map[string]any{
		"mount_point":         s.mountPoint,
		"old_pid":             rbResp.OldPid,
		"target_pid":          rbResp.NewPid,
		"handles_transferred": rbResp.HandlesTransferred,
		"payload_bytes":       rbResp.PayloadBytes,
		"drain_ms":            round3f(rbResp.DrainMs),
		"flush_close_ms":      round3f(rbResp.FlushCloseMs),
		"export_handles_ms":   round3f(rbResp.ExportHandlesMs),
		"serialize_ms":        round3f(rbResp.SerializeMs),
		"pipe_send_ms":        round3f(rbResp.PipeSendMs),
		"takeover_ms":         round3f(rbResp.TakeoverMs),
		"total_ms":            round3f(rbResp.TotalMs),
		"error":               rbResp.Error,
	})
	return rbResp
}

// ShutdownOnUnmount first waits for the control-pipe worker to drain via waitCtrl (so an
// in-flight live handoff can finish or roll back without Host.Stop racing on a drained dispatcher),
// then—only if the mount was not handed off—stops the WinFsp host, writes final metrics,
// emits unmount_completed, and closes any remaining owned engine handles.
func (s *mountSession) ShutdownOnUnmount(waitCtrl func()) error {
	if waitCtrl != nil {
		waitCtrl()
	}
	if s.WasHandedOff() {
		return nil
	}

	stopErr := s.callStopHost()
	s.WriteMetricsSnapshot()

	s.mu.Lock()
	finalFS := s.activeFS
	finalDS := s.activeDS
	s.activeFS = nil
	s.activeDS = nil
	s.state = mountSessionClosed
	s.mu.Unlock()

	if s.evLog != nil && finalFS != nil {
		fields := map[string]any{
			"mount_point":       s.mountPoint,
			"uptime_sec":        round3f(time.Since(finalFS.Metrics().StartTime).Seconds()),
			"commits_total":     finalFS.Metrics().CommitsTotal.Load(),
			"batch_bytes_total": finalFS.Metrics().BatchBytesTotal.Load(),
			"open_handles_peak": s.callOpenHandlesPeak(),
		}
		if stopErr != nil {
			fields["error"] = stopErr.Error()
		}
		s.evLog.WriteEvent("unmount_completed", fields)
	}
	if finalFS != nil {
		if closeErr := s.callCloseFS(finalFS); closeErr != nil && stopErr == nil {
			stopErr = closeErr
		}
	}
	if finalDS != nil {
		if closeErr := s.callCloseDS(finalDS); closeErr != nil && stopErr == nil {
			stopErr = closeErr
		}
	}
	return stopErr
}

func (s *mountSession) setState(st mountSessionState) {
	s.mu.Lock()
	s.state = st
	s.mu.Unlock()
}

func (s *mountSession) flushAndCloseActiveEngine() (error, *btrfs.FS) {
	var flushCloseErr error
	s.mu.Lock()
	defer s.mu.Unlock()

	if !s.readOnly && s.activeFS != nil {
		if serr := s.callSyncFS(s.activeFS); serr != nil {
			flushCloseErr = fmt.Errorf("fs.Sync: %w", serr)
		}
	}
	if flushCloseErr == nil && s.activeFS != nil {
		if cerr := s.callCloseFS(s.activeFS); cerr != nil {
			flushCloseErr = fmt.Errorf("fs.Close: %w", cerr)
		}
		s.activeFS = nil
	}
	if flushCloseErr == nil && s.activeDS != nil {
		if cerr := s.callCloseDS(s.activeDS); cerr != nil {
			flushCloseErr = fmt.Errorf("devices.Close: %w", cerr)
		}
		s.activeDS = nil
	}
	return flushCloseErr, s.activeFS
}

func (s *mountSession) callLiveUpgradeActive() bool {
	if s.ops.liveUpgradeActive != nil {
		return s.ops.liveUpgradeActive()
	}
	return s.activeHost != nil && s.activeHost.LiveUpgradeActive()
}

func (s *mountSession) callFallbackReason() string {
	if s.ops.fallbackReason != nil {
		return s.ops.fallbackReason()
	}
	if s.activeHost == nil {
		return ""
	}
	return s.activeHost.LiveUpgradeFallbackReason()
}

func (s *mountSession) callDuplicateHandles(targetPid uint32) (int64, int64, error) {
	if s.ops.duplicateHandles != nil {
		return s.ops.duplicateHandles(targetPid)
	}
	return s.activeHost.DuplicateKernelHandlesToProcess(targetPid)
}

func (s *mountSession) callDrainHost() error {
	if s.ops.drainHost != nil {
		return s.ops.drainHost()
	}
	return s.activeHost.DrainForLiveHandoff()
}

func (s *mountSession) callExportHandles() ([]winfsp.OpenHandleState, int64) {
	if s.ops.exportHandles != nil {
		return s.ops.exportHandles()
	}
	return s.activeHost.ExportOpenHandles()
}

func (s *mountSession) callKernelVolumeName() string {
	if s.ops.kernelVolumeName != nil {
		return s.ops.kernelVolumeName()
	}
	return s.activeHost.KernelVolumeName()
}

func (s *mountSession) callCurrentVolumeLabel() string {
	if s.ops.currentVolumeLabel != nil {
		return s.ops.currentVolumeLabel()
	}
	return s.activeHost.CurrentVolumeLabel()
}

func (s *mountSession) callCompleteDetach() {
	if s.ops.completeDetach != nil {
		s.ops.completeDetach()
		return
	}
	s.activeHost.CompleteHandoffAndDetach()
}

func (s *mountSession) callResumeAfterRollback(fs *btrfs.FS) error {
	if s.ops.resumeAfterRollback != nil {
		return s.ops.resumeAfterRollback(fs)
	}
	return s.activeHost.ResumeAfterHandoffRollback(fs)
}

func (s *mountSession) callStopHost() error {
	if s.ops.stopHost != nil {
		return s.ops.stopHost()
	}
	if s.activeHost == nil {
		return nil
	}
	return s.activeHost.Stop()
}

func (s *mountSession) callOpenHandleCount() int {
	if s.ops.openHandleCount != nil {
		return s.ops.openHandleCount()
	}
	if s.activeHost == nil {
		return 0
	}
	return s.activeHost.OpenHandleCount()
}

func (s *mountSession) callWinFspServiceVersion() uint32 {
	if s.ops.winfspServiceVersion != nil {
		return s.ops.winfspServiceVersion()
	}
	if s.activeHost == nil {
		return 0
	}
	return s.activeHost.WinFspServiceVersion()
}

func (s *mountSession) callOpenHandlesPeak() int64 {
	if s.ops.openHandlesPeak != nil {
		return s.ops.openHandlesPeak()
	}
	if s.activeHost == nil {
		return 0
	}
	return s.activeHost.Metrics().OpenHandlesPeak.Load()
}

func (s *mountSession) callSyncFS(fs *btrfs.FS) error {
	if s.ops.syncFS != nil {
		return s.ops.syncFS(fs)
	}
	return fs.Sync()
}

func (s *mountSession) callCloseFS(fs *btrfs.FS) error {
	if s.ops.closeFS != nil {
		return s.ops.closeFS(fs)
	}
	return fs.Close()
}

func (s *mountSession) callCloseDS(ds *btrfs.DeviceSet) error {
	if s.ops.closeDS != nil {
		return s.ops.closeDS(ds)
	}
	return ds.Close()
}

func (s *mountSession) callOpenEngine() (*btrfs.DeviceSet, *btrfs.FS, error) {
	if s.ops.openEngine != nil {
		return s.ops.openEngine(s.cfg, s.evLog)
	}
	ds, fs, _, _, err := openEngineFromConfig(s.cfg, s.evLog)
	return ds, fs, err
}

func (s *mountSession) callQuitStandby(pipeName string) {
	if s.ops.quitStandby != nil {
		s.ops.quitStandby(pipeName)
		return
	}
	if qPipe, qerr := winfsp.ConnectControlPipeClient(pipeName, 2*time.Second); qerr == nil {
		qPipe.SetDeadline(time.Now().Add(2 * time.Second))
		_ = winfsp.WriteControlFrame(qPipe, "QUIT")
		_, _, _ = winfsp.ReadControlFrame(qPipe)
		_ = qPipe.Close()
	}
}

func (s *mountSession) callSendTakeover(pipeName string, payloadUTF8 []byte) (string, float64, error) {
	if s.ops.sendTakeover != nil {
		return s.ops.sendTakeover(pipeName, payloadUTF8)
	}
	sPipe, cerr := winfsp.ConnectControlPipeClient(pipeName, 15*time.Second)
	if cerr != nil {
		return "", 0, cerr
	}
	defer sPipe.Close()
	// Use an independent deadline (not the main exit ctx) while waiting for standby TAKEOVER
	// completion so an incidental exit signal cannot abort an in-flight handoff mid-transfer.
	sPipe.SetContext(context.Background())
	sPipe.SetDeadline(time.Now().Add(30 * time.Second))
	psT0 := time.Now()
	if werr := winfsp.WriteTakeoverRawFrame(sPipe, payloadUTF8); werr != nil {
		return "", float64(time.Since(psT0).Nanoseconds()) / 1e6, werr
	}
	pipeSendMs := float64(time.Since(psT0).Nanoseconds()) / 1e6
	reply, ok, rerr := winfsp.ReadControlFrame(sPipe)
	if rerr != nil {
		return "", pipeSendMs, rerr
	}
	if !ok {
		return "", pipeSendMs, nil
	}
	return reply, pipeSendMs, nil
}
