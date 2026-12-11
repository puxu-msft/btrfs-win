package webui

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/winfsp"
)

const maxMountLogLines = 200

type managedMount struct {
	mu       sync.Mutex
	info     MountInfo
	cmd      *exec.Cmd
	stopFile string
	tempDir  string
	doneCh   chan struct{}
	exitErr  error
}

// MountConflictError is returned by MountManager.Start when a conflicting mount or offline op holds the lease.
type MountConflictError struct {
	Conflict *LeaseConflict
	Message  string
}

func (e *MountConflictError) Error() string { return e.Message }

// MountNotFoundError is returned by MountManager.Stop when mountID does not exist.
type MountNotFoundError struct {
	MountID string
}

func (e *MountNotFoundError) Error() string { return fmt.Sprintf("mount %q not found", e.MountID) }

func (m *managedMount) appendLog(line string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.info.Logs = append(m.info.Logs, line)
	if len(m.info.Logs) > maxMountLogLines {
		m.info.Logs = m.info.Logs[len(m.info.Logs)-maxMountLogLines:]
	}
}

func (m *managedMount) snapshot() MountInfo {
	m.mu.Lock()
	defer m.mu.Unlock()
	cp := m.info
	cp.Devices = append([]string(nil), m.info.Devices...)
	cp.Logs = append([]string(nil), m.info.Logs...)
	return cp
}

// MountManager supervises Go/C#/Zig WinFsp mount subprocesses and tracks active mounts.
type MountManager struct {
	mu           sync.RWMutex
	mounts       map[string]*managedMount
	leases       *VolumeLeaseManager
	shuttingDown bool
}

func NewMountManager(leases *VolumeLeaseManager) *MountManager {
	if leases == nil {
		leases = NewVolumeLeaseManager()
	}
	return &MountManager{
		mounts: make(map[string]*managedMount),
		leases: leases,
	}
}

func (mm *MountManager) List() []MountInfo {
	mm.mu.RLock()
	defer mm.mu.RUnlock()
	out := make([]MountInfo, 0, len(mm.mounts))
	for _, m := range mm.mounts {
		out = append(out, m.snapshot())
	}
	return out
}

// ActiveForVolume returns the active MountInfo if volumeID (or any of devices) currently has a live mount.
func (mm *MountManager) ActiveForVolume(volumeID string, devices []string) (*MountInfo, bool) {
	mm.mu.RLock()
	defer mm.mu.RUnlock()
	devSet := make(map[string]struct{}, len(devices))
	for _, d := range devices {
		if abs, err := filepath.Abs(d); err == nil {
			devSet[strings.ToLower(abs)] = struct{}{}
		} else {
			devSet[strings.ToLower(d)] = struct{}{}
		}
	}
	for _, m := range mm.mounts {
		snap := m.snapshot()
		// Keep treating "stopping" as active until the subprocess finishes flushing & exits (WEB-VOLUME-LEASE).
		if snap.Status != "mounted" && snap.Status != "mounting" && snap.Status != "stopping" {
			continue
		}
		if volumeID != "" && snap.VolumeID == volumeID {
			return &snap, true
		}
		for _, md := range snap.Devices {
			key := strings.ToLower(md)
			if abs, err := filepath.Abs(md); err == nil {
				key = strings.ToLower(abs)
			}
			if _, hit := devSet[key]; hit {
				return &snap, true
			}
		}
	}
	return nil, false
}

// Start launches the selected engine binary with `mount -ready-file ... -stop-file ...`
// and waits until the WinFsp mountpoint is ready (or returns stderr error).
func (mm *MountManager) Start(engineBin string, req MountRequest) (MountInfo, error) {
	if len(req.Devices) == 0 {
		return MountInfo{}, fmt.Errorf("mount: no devices specified")
	}
	mm.mu.RLock()
	shuttingDown := mm.shuttingDown
	mm.mu.RUnlock()
	if shuttingDown {
		return MountInfo{}, fmt.Errorf("mount manager is shutting down; refusing new mounts")
	}

	mountID := newShortID("mnt")
	if conflict, ok := mm.leases.AcquireMount(mountID, req.Devices, req.Part); !ok {
		if conflict != nil && conflict.IsMount {
			return MountInfo{}, &MountConflictError{
				Conflict: conflict,
				Message:  fmt.Sprintf("volume is already mounted (mountId=%s)", conflict.MountID),
			}
		}
		return MountInfo{}, &MountConflictError{
			Conflict: conflict,
			Message:  fmt.Sprintf("volume is busy with active operation (%s)", conflict.Holder),
		}
	}
	// Also check ActiveForVolume for legacy/simulated mounts inserted directly in tests.
	if existing, active := mm.ActiveForVolume(req.VolumeID, req.Devices); active {
		mm.leases.ReleaseMount(mountID)
		return MountInfo{}, &MountConflictError{
			Conflict: &LeaseConflict{IsMount: true, MountID: existing.ID, CanUnmount: existing.Status == "mounted" || existing.Status == "mounting", Holder: "mount:" + existing.ID},
			Message:  fmt.Sprintf("volume is already mounted at %s (mountId=%s)", existing.MountPoint, existing.ID),
		}
	}

	tmpDir, err := os.MkdirTemp("", "btrfs-win-mount-*")
	if err != nil {
		mm.leases.ReleaseMount(mountID)
		return MountInfo{}, err
	}
	readyFile := filepath.Join(tmpDir, "ready.txt")
	stopFile := filepath.Join(tmpDir, "stop.txt")

	args := []string{"mount"}
	if req.ReadOnly {
		args = append(args, "-ro")
	}
	if req.Sync {
		args = append(args, "-sync")
	}
	if req.Discard {
		args = append(args, "-discard")
	}
	if req.Part > 0 {
		args = append(args, "-part", fmt.Sprintf("%d", req.Part))
	}
	if strings.TrimSpace(req.UncPrefix) != "" {
		args = append(args, "-unc", strings.TrimSpace(req.UncPrefix))
	}
	if strings.TrimSpace(req.Subvol) != "" {
		args = append(args, "-subvol", strings.TrimSpace(req.Subvol))
	}
	enableStreams := req.EnableStreams == nil || *req.EnableStreams
	if req.HideDotFiles {
		args = append(args, "-hide-dot-files")
	}
	if req.CaseSensitive {
		args = append(args, "-case-sensitive")
	}
	if !enableStreams {
		args = append(args, "-no-streams")
	}
	if req.EnableAcl {
		args = append(args, "-acl")
	}
	if req.Compress != "" && req.Compress != "none" {
		args = append(args, "-compress", req.Compress)
	}
	if req.VolName != "" {
		args = append(args, "-volname", req.VolName)
	}
	ctrlPipe := ""
	if strings.TrimSpace(req.MountPoint) != "" {
		ctrlPipe = winfsp.DefaultControlPipeName(req.MountPoint)
		args = append(args, "-control-pipe", ctrlPipe)
	}
	args = append(args, "-ready-file", readyFile, "-stop-file", stopFile)
	args = append(args, strings.Join(req.Devices, ","))
	if req.MountPoint != "" {
		args = append(args, req.MountPoint)
	}

	cmd := exec.Command(engineBin, args...)
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		mm.leases.ReleaseMount(mountID)
		_ = os.RemoveAll(tmpDir)
		return MountInfo{}, err
	}
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		mm.leases.ReleaseMount(mountID)
		_ = os.RemoveAll(tmpDir)
		return MountInfo{}, err
	}

	if err := cmd.Start(); err != nil {
		mm.leases.ReleaseMount(mountID)
		_ = os.RemoveAll(tmpDir)
		return MountInfo{}, fmt.Errorf("start mount process %q: %w", engineBin, err)
	}

	m := &managedMount{
		info: MountInfo{
			ID:            mountID,
			VolumeID:      req.VolumeID,
			Devices:       append([]string(nil), req.Devices...),
			MountPoint:    req.MountPoint,
			UncPrefix:     req.UncPrefix,
			Subvol:        req.Subvol,
			Part:          req.Part,
			Engine:        req.Engine,
			ReadOnly:      req.ReadOnly,
			Sync:          req.Sync,
			Compress:      req.Compress,
			Discard:       req.Discard,
			HideDotFiles:  req.HideDotFiles,
			CaseSensitive: req.CaseSensitive,
			EnableStreams: enableStreams,
			EnableAcl:     req.EnableAcl,
			VolName:       req.VolName,
			ControlPipe:   ctrlPipe,
			PID:           cmd.Process.Pid,
			StartedAt:     time.Now().UTC().Format(time.RFC3339),
			Status:        "mounting",
			Logs:          []string{},
		},
		cmd:      cmd,
		stopFile: stopFile,
		tempDir:  tmpDir,
		doneCh:   make(chan struct{}),
	}

	mm.mu.Lock()
	mm.mounts[mountID] = m
	mm.mu.Unlock()

	pipeReader := func(prefix string, r io.Reader) {
		sc := bufio.NewScanner(r)
		for sc.Scan() {
			m.appendLog(prefix + sc.Text())
		}
	}
	go pipeReader("", stdoutPipe)
	go pipeReader("[stderr] ", stderrPipe)

	go func() {
		waitErr := cmd.Wait()
		m.mu.Lock()
		m.exitErr = waitErr
		if waitErr != nil {
			m.info.Status = "error"
			m.info.Logs = append(m.info.Logs, fmt.Sprintf("[exit] %v", waitErr))
		} else {
			m.info.Status = "stopped"
		}
		m.mu.Unlock()
		mm.leases.ReleaseMount(mountID)
		_ = os.RemoveAll(tmpDir)
		close(m.doneCh)
	}()

	// Wait up to 15s for ready-file or early process exit.
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		if raw, err := os.ReadFile(readyFile); err == nil {
			mp, ro, roForced, roReason := parseReadyFileContent(string(raw))
			m.mu.Lock()
			if mp != "" {
				m.info.MountPoint = mp
			}
			if m.info.ControlPipe == "" && m.info.MountPoint != "" {
				m.info.ControlPipe = winfsp.DefaultControlPipeName(m.info.MountPoint)
			}
			if roForced || ro {
				m.info.ReadOnly = ro
				m.info.ReadOnlyForced = roForced
				m.info.ReadOnlyReason = roReason
			}
			m.info.Status = "mounted"
			m.mu.Unlock()
			return m.snapshot(), nil
		}
		select {
		case <-m.doneCh:
			snap := m.snapshot()
			mm.mu.Lock()
			delete(mm.mounts, mountID)
			mm.mu.Unlock()
			return MountInfo{}, fmt.Errorf("mount process exited prematurely: %s", strings.Join(snap.Logs, " | "))
		case <-time.After(50 * time.Millisecond):
		}
	}

	// Timeout waiting for ready-file -> stop & clean up.
	_ = mm.Stop(mountID)
	snap := m.snapshot()
	return MountInfo{}, fmt.Errorf("timed out waiting for mountpoint ready (%s)", strings.Join(snap.Logs, " | "))
}

// parseReadyFileContent parses line 1 (mount point) and optional line 2 META={...} (mount-effective-mode).
func parseReadyFileContent(raw string) (mountPoint string, readOnly, readOnlyForced bool, readOnlyReason string) {
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	if len(lines) > 0 {
		mountPoint = strings.TrimSpace(lines[0])
	}
	for _, ln := range lines[1:] {
		ln = strings.TrimSpace(ln)
		if strings.HasPrefix(ln, "META=") {
			var meta struct {
				MountPoint     string `json:"mountPoint"`
				ReadOnly       bool   `json:"readOnly"`
				ReadOnlyForced bool   `json:"readOnlyForced"`
				ReadOnlyReason string `json:"readOnlyReason"`
			}
			if err := json.Unmarshal([]byte(strings.TrimPrefix(ln, "META=")), &meta); err == nil {
				if meta.MountPoint != "" {
					mountPoint = meta.MountPoint
				}
				readOnly = meta.ReadOnly
				readOnlyForced = meta.ReadOnlyForced
				readOnlyReason = meta.ReadOnlyReason
			}
		}
	}
	return mountPoint, readOnly, readOnlyForced, readOnlyReason
}

// Stop gracefully signals stop-file and waits for clean unmount, propagating stop-file write,
// process exit, and force-kill timeout errors instead of reporting false clean unmounts (WEB-FALSE-UNMOUNT).
func (mm *MountManager) Stop(mountID string) error {
	mm.mu.RLock()
	m, ok := mm.mounts[mountID]
	mm.mu.RUnlock()
	if !ok {
		return &MountNotFoundError{MountID: mountID}
	}

	m.mu.Lock()
	if m.info.Status == "stopped" {
		exitErr := m.exitErr
		m.mu.Unlock()
		mm.mu.Lock()
		delete(mm.mounts, mountID)
		mm.mu.Unlock()
		mm.leases.ReleaseMount(mountID)
		return exitErr
	}
	m.info.Status = "stopping"
	stopFile := m.stopFile
	var proc *os.Process
	if m.cmd != nil {
		proc = m.cmd.Process
	}
	m.mu.Unlock()

	var stopErr error
	if stopFile != "" {
		if err := os.WriteFile(stopFile, []byte("stop\n"), 0o600); err != nil {
			stopErr = fmt.Errorf("failed to signal stop-file for mount %s: %w", mountID, err)
		}
	}

	if m.doneCh != nil {
		select {
		case <-m.doneCh:
			m.mu.Lock()
			if m.exitErr != nil && stopErr == nil {
				stopErr = fmt.Errorf("mount %s exited with error during unmount: %w", mountID, m.exitErr)
			}
			m.mu.Unlock()
		case <-time.After(10 * time.Second):
			var killErr error
			if proc != nil {
				killErr = proc.Kill()
			}
			// Bounded wait after force-kill so Stop never hangs indefinitely.
			select {
			case <-m.doneCh:
				if killErr != nil {
					stopErr = fmt.Errorf("mount %s timed out unmounting and Kill failed: %w", mountID, killErr)
				} else {
					stopErr = fmt.Errorf("mount %s timed out waiting for clean unmount and was forcefully killed (dirty buffers may not have flushed)", mountID)
				}
			case <-time.After(5 * time.Second):
				stopErr = fmt.Errorf("mount %s remained unresponsive even after force-kill; lease retained until process exits", mountID)
				return stopErr
			}
		}
	}

	mm.mu.Lock()
	delete(mm.mounts, mountID)
	mm.mu.Unlock()
	mm.leases.ReleaseMount(mountID)
	return stopErr
}

// StopAll prevents new mounts from starting and cleanly unmounts all active mounts during shutdown.
func (mm *MountManager) StopAll() {
	mm.mu.Lock()
	mm.shuttingDown = true
	ids := make([]string, 0, len(mm.mounts))
	for id := range mm.mounts {
		ids = append(ids, id)
	}
	mm.mu.Unlock()
	for _, id := range ids {
		_ = mm.Stop(id)
	}
}
