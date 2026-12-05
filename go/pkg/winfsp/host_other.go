//go:build !windows

package winfsp

import (
	"fmt"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

type MountOptions struct {
	MountPoint string
	VolumeName string
	ReadOnly   bool
	SyncMode   bool
	DebugLog   bool
}

type Host struct{}

func Mount(_ *btrfs.FS, _ blockdev.Device, _ MountOptions) (*Host, error) {
	return nil, fmt.Errorf("winfsp: mounting is only supported on Windows")
}

func (h *Host) MountPoint() string { return "" }
func (h *Host) Wait()              {}
func (h *Host) Stop()              {}
