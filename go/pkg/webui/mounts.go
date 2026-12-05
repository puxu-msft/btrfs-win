package webui

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const maxMountLogLines = 200

type managedMount struct {
	mu       sync.Mutex
	info     MountInfo
	cmd      *exec.Cmd
	stopFile string
	tempDir  string
	doneCh   chan struct{}
}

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
	mu     sync.RWMutex
	mounts map[string]*managedMount
}

func NewMountManager() *MountManager {
	return &MountManager{
		mounts: make(map[string]*managedMount),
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
		if snap.Status != "mounted" && snap.Status != "mounting" {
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
	if _, active := mm.ActiveForVolume(req.VolumeID, req.Devices); active {
		return MountInfo{}, fmt.Errorf("volume is already mounted")
	}

	tmpDir, err := os.MkdirTemp("", "btrfs-win-mount-*")
	if err != nil {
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
	if req.Compress != "" && req.Compress != "none" {
		args = append(args, "-compress", req.Compress)
	}
	if req.VolName != "" {
		args = append(args, "-volname", req.VolName)
	}
	args = append(args, "-ready-file", readyFile, "-stop-file", stopFile)
	args = append(args, strings.Join(req.Devices, ","))
	if req.MountPoint != "" {
		args = append(args, req.MountPoint)
	}

	cmd := exec.Command(engineBin, args...)
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = os.RemoveAll(tmpDir)
		return MountInfo{}, err
	}
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		_ = os.RemoveAll(tmpDir)
		return MountInfo{}, err
	}

	if err := cmd.Start(); err != nil {
		_ = os.RemoveAll(tmpDir)
		return MountInfo{}, fmt.Errorf("start mount process %q: %w", engineBin, err)
	}

	mountID := newShortID("mnt")
	m := &managedMount{
		info: MountInfo{
			ID:         mountID,
			VolumeID:   req.VolumeID,
			Devices:    append([]string(nil), req.Devices...),
			MountPoint: req.MountPoint,
			Engine:     req.Engine,
			ReadOnly:   req.ReadOnly,
			Sync:       req.Sync,
			Compress:   req.Compress,
			Discard:    req.Discard,
			VolName:    req.VolName,
			PID:        cmd.Process.Pid,
			StartedAt:  time.Now().UTC().Format(time.RFC3339),
			Status:     "mounting",
			Logs:       []string{},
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
		if m.info.Status != "stopping" && waitErr != nil {
			m.info.Status = "error"
			m.info.Logs = append(m.info.Logs, fmt.Sprintf("[exit] %v", waitErr))
		} else {
			m.info.Status = "stopped"
		}
		m.mu.Unlock()
		_ = os.RemoveAll(tmpDir)
		close(m.doneCh)
	}()

	// Wait up to 15s for ready-file or early process exit.
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		if raw, err := os.ReadFile(readyFile); err == nil {
			mp := strings.TrimSpace(string(raw))
			m.mu.Lock()
			if mp != "" {
				m.info.MountPoint = mp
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

// Stop gracefully signals stop-file and waits for clean unmount, falling back to Kill if unresponsive.
func (mm *MountManager) Stop(mountID string) error {
	mm.mu.RLock()
	m, ok := mm.mounts[mountID]
	mm.mu.RUnlock()
	if !ok {
		return fmt.Errorf("mount %q not found", mountID)
	}

	m.mu.Lock()
	if m.info.Status == "stopped" {
		m.mu.Unlock()
		mm.mu.Lock()
		delete(mm.mounts, mountID)
		mm.mu.Unlock()
		return nil
	}
	m.info.Status = "stopping"
	stopFile := m.stopFile
	proc := m.cmd.Process
	m.mu.Unlock()

	if stopFile != "" {
		_ = os.WriteFile(stopFile, []byte("stop\n"), 0o600)
	}

	select {
	case <-m.doneCh:
	case <-time.After(10 * time.Second):
		if proc != nil {
			_ = proc.Kill()
		}
		<-m.doneCh
	}

	mm.mu.Lock()
	delete(mm.mounts, mountID)
	mm.mu.Unlock()
	return nil
}

// StopAll cleanly unmounts all active mounts during control-plane shutdown.
func (mm *MountManager) StopAll() {
	mm.mu.RLock()
	ids := make([]string, 0, len(mm.mounts))
	for id := range mm.mounts {
		ids = append(ids, id)
	}
	mm.mu.RUnlock()
	for _, id := range ids {
		_ = mm.Stop(id)
	}
}
