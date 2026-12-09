//go:build !windows

package winfsp

import (
	"fmt"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

type MountOptions struct {
	MountPoint             string
	UncPrefix              string
	VolumeName             string
	ReadOnly               bool
	SyncMode               bool
	HideDotFiles           bool
	CaseSensitive          bool
	DisableStreams         bool
	EnableACL              bool
	DebugLog               bool
	FileInfoTimeoutMs      *uint32
	DirCaseCacheMaxDirs    int
	DirCaseCacheMaxEntries int
	EnableLiveUpgrade      bool
}

type Host struct {
	metrics btrfs.WinFspMetrics
}

func Mount(_ *btrfs.FS, _ blockdev.Device, _ MountOptions) (*Host, error) {
	return nil, fmt.Errorf("winfsp: mounting is only supported on Windows")
}

func (h *Host) MountPoint() string { return "" }
func (h *Host) Wait()              {}
func (h *Host) Stop() error { return nil }
