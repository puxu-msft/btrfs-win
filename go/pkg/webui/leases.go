package webui

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

// LeaseConflict describes an active mount or offline RW operation holding a conflicting lease.
type LeaseConflict struct {
	IsMount    bool
	MountID    string
	CanUnmount bool
	Holder     string
}

type activeLease struct {
	id         string
	isMount    bool
	mountID    string
	canUnmount bool
	holder     string
	part       int
	paths      []string
	infos      []os.FileInfo
}

// VolumeLeaseManager provides atomic per-device/partition exclusive write mutual exclusion
// across active WinFsp mounts (from pre-spawn through clean post-flush exit) and offline RW ops
// (WEB-VOLUME-LEASE + mounted-retry-stale-id).
type VolumeLeaseManager struct {
	mu     sync.Mutex
	nextID uint64
	leases map[string]*activeLease
}

func NewVolumeLeaseManager() *VolumeLeaseManager {
	return &VolumeLeaseManager{
		leases: make(map[string]*activeLease),
	}
}

func canonicalDeviceKey(p string) string {
	s := strings.TrimSpace(p)
	if s == "" {
		return ""
	}
	if strings.HasPrefix(s, `\\.\`) || strings.HasPrefix(s, `\\?\`) {
		return strings.ToLower(s)
	}
	if abs, err := filepath.Abs(s); err == nil {
		if eval, err2 := filepath.EvalSymlinks(abs); err2 == nil {
			return strings.ToLower(eval)
		}
		return strings.ToLower(abs)
	}
	return strings.ToLower(s)
}

func statDevices(devices []string) ([]string, []os.FileInfo) {
	keys := make([]string, 0, len(devices))
	infos := make([]os.FileInfo, 0, len(devices))
	for _, d := range devices {
		if k := canonicalDeviceKey(d); k != "" {
			keys = append(keys, k)
		}
		if st, err := os.Stat(d); err == nil {
			infos = append(infos, st)
		}
	}
	return keys, infos
}

func partsOverlap(a, b int) bool {
	// part==0 represents whole disk / auto-detected partition; it overlaps any explicit partition N and vice versa.
	return a == 0 || b == 0 || a == b
}

func leasesOverlap(a *activeLease, keys []string, infos []os.FileInfo, part int) bool {
	if !partsOverlap(a.part, part) {
		return false
	}
	for _, ak := range a.paths {
		for _, bk := range keys {
			if ak == bk {
				return true
			}
		}
	}
	for _, ai := range a.infos {
		for _, bi := range infos {
			if os.SameFile(ai, bi) {
				return true
			}
		}
	}
	return false
}

// AcquireMount atomically reserves exclusive access for mountID BEFORE spawning the mount process.
func (lm *VolumeLeaseManager) AcquireMount(mountID string, devices []string, part int) (*LeaseConflict, bool) {
	keys, infos := statDevices(devices)
	lm.mu.Lock()
	defer lm.mu.Unlock()
	for _, existing := range lm.leases {
		if leasesOverlap(existing, keys, infos, part) {
			return &LeaseConflict{
				IsMount:    existing.isMount,
				MountID:    existing.mountID,
				CanUnmount: existing.canUnmount,
				Holder:     existing.holder,
			}, false
		}
	}
	lm.leases[mountID] = &activeLease{
		id:         mountID,
		isMount:    true,
		mountID:    mountID,
		canUnmount: true,
		holder:     "mount:" + mountID,
		part:       part,
		paths:      keys,
		infos:      infos,
	}
	return nil, true
}

// ReleaseMount releases the lease for mountID AFTER the mount subprocess has completely exited.
func (lm *VolumeLeaseManager) ReleaseMount(mountID string) {
	lm.mu.Lock()
	delete(lm.leases, mountID)
	lm.mu.Unlock()
}

// AcquireOp atomically reserves exclusive access for an offline RW operation on devices.
func (lm *VolumeLeaseManager) AcquireOp(opName string, devices []string, part int) (func(), *LeaseConflict, bool) {
	keys, infos := statDevices(devices)
	lm.mu.Lock()
	defer lm.mu.Unlock()
	for _, existing := range lm.leases {
		if leasesOverlap(existing, keys, infos, part) {
			return nil, &LeaseConflict{
				IsMount:    existing.isMount,
				MountID:    existing.mountID,
				CanUnmount: existing.canUnmount,
				Holder:     existing.holder,
			}, false
		}
	}
	lm.nextID++
	lid := fmt.Sprintf("op_%d", lm.nextID)
	lm.leases[lid] = &activeLease{
		id:     lid,
		holder: opName,
		part:   part,
		paths:  keys,
		infos:  infos,
	}
	released := false
	release := func() {
		lm.mu.Lock()
		if !released {
			released = true
			delete(lm.leases, lid)
		}
		lm.mu.Unlock()
	}
	return release, nil, true
}
