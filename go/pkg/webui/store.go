package webui

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

type persistedState struct {
	Volumes []VolumeRecord `json:"volumes"`
}

// Store persists registered Btrfs volumes to disk and keeps the recent 100 job records in memory.
type Store struct {
	mu        sync.RWMutex
	statePath string
	volumes   []VolumeRecord
	jobs      []JobRecord
}

func NewStore(statePath string) (*Store, error) {
	s := &Store{
		statePath: statePath,
		volumes:   []VolumeRecord{},
		jobs:      []JobRecord{},
	}
	if statePath != "" {
		if raw, err := os.ReadFile(statePath); err == nil && len(raw) > 0 {
			var ps persistedState
			if err := json.Unmarshal(raw, &ps); err == nil && ps.Volumes != nil {
				s.volumes = ps.Volumes
			}
		}
	}
	return s, nil
}

func (s *Store) saveLocked() error {
	if s.statePath == "" {
		return nil
	}
	if dir := filepath.Dir(s.statePath); dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	raw, err := json.MarshalIndent(persistedState{Volumes: s.volumes}, "", "  ")
	if err != nil {
		return err
	}
	tmp := s.statePath + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, s.statePath)
}

func (s *Store) ListVolumes() []VolumeRecord {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]VolumeRecord, len(s.volumes))
	for i, v := range s.volumes {
		cp := v
		cp.Devices = append([]string(nil), v.Devices...)
		out[i] = cp
	}
	return out
}

func (s *Store) GetVolume(id string) (VolumeRecord, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, v := range s.volumes {
		if v.ID == id {
			cp := v
			cp.Devices = append([]string(nil), v.Devices...)
			return cp, true
		}
	}
	return VolumeRecord{}, false
}

func canonicalDeviceSetKey(devs []string) string {
	norm := make([]string, len(devs))
	for i, d := range devs {
		if abs, err := filepath.Abs(d); err == nil {
			norm[i] = strings.ToLower(abs)
		} else {
			norm[i] = strings.ToLower(d)
		}
	}
	sort.Strings(norm)
	return strings.Join(norm, "|")
}

func (s *Store) UpsertVolume(rec VolumeRecord) (VolumeRecord, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	wantKey := canonicalDeviceSetKey(rec.Devices)
	for i, existing := range s.volumes {
		if (rec.ID != "" && existing.ID == rec.ID) ||
			(rec.FSID != "" && existing.FSID == rec.FSID && canonicalDeviceSetKey(existing.Devices) == wantKey) ||
			canonicalDeviceSetKey(existing.Devices) == wantKey {
			if rec.Name != "" {
				s.volumes[i].Name = rec.Name
			}
			if rec.Kind != "" {
				s.volumes[i].Kind = rec.Kind
			}
			if len(rec.Devices) > 0 {
				s.volumes[i].Devices = append([]string(nil), rec.Devices...)
			}
			if rec.FSID != "" {
				s.volumes[i].FSID = rec.FSID
			}
			if err := s.saveLocked(); err != nil {
				return VolumeRecord{}, err
			}
			return s.volumes[i], nil
		}
	}
	if rec.ID == "" {
		rec.ID = newShortID("vol")
	}
	rec.Devices = append([]string(nil), rec.Devices...)
	s.volumes = append(s.volumes, rec)
	if err := s.saveLocked(); err != nil {
		return VolumeRecord{}, err
	}
	return rec, nil
}

func (s *Store) DeleteVolume(id string) (VolumeRecord, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i, v := range s.volumes {
		if v.ID == id {
			removed := v
			s.volumes = append(s.volumes[:i], s.volumes[i+1:]...)
			if err := s.saveLocked(); err != nil {
				return VolumeRecord{}, false, err
			}
			return removed, true, nil
		}
	}
	return VolumeRecord{}, false, nil
}

const maxJobsHistory = 100

func (s *Store) StartJob(action, volumeID, engine, summary string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	id := newShortID("job")
	rec := JobRecord{
		ID:       id,
		Time:     time.Now().UTC().Format(time.RFC3339),
		Action:   action,
		VolumeID: volumeID,
		Engine:   engine,
		Status:   "running",
		Summary:  summary,
	}
	s.jobs = append([]JobRecord{rec}, s.jobs...)
	if len(s.jobs) > maxJobsHistory {
		s.jobs = s.jobs[:maxJobsHistory]
	}
	return id
}

func (s *Store) FinishJob(id string, ok bool, dur time.Duration, summary, output string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.jobs {
		if s.jobs[i].ID == id {
			if ok {
				s.jobs[i].Status = "ok"
			} else {
				s.jobs[i].Status = "error"
			}
			s.jobs[i].DurationMs = dur.Milliseconds()
			if summary != "" {
				s.jobs[i].Summary = summary
			}
			if len(output) > 16384 {
				output = output[:16384] + "\n...(truncated)"
			}
			s.jobs[i].Output = output
			return
		}
	}
}

func (s *Store) ListJobs() []JobRecord {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]JobRecord, len(s.jobs))
	copy(out, s.jobs)
	return out
}

func newShortID(prefix string) string {
	var b [6]byte
	_, _ = rand.Read(b[:])
	return fmt.Sprintf("%s_%s", prefix, hex.EncodeToString(b[:]))
}
