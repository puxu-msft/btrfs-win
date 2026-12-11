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
	AdsLayout              btrfs.AdsLayout
	EnableACL              bool
	DefaultUid             *uint32
	DefaultGid             *uint32
	UidMapPath             string
	UidMap                 *UidMap
	DebugLog               bool
	FileInfoTimeoutMs      *uint32
	DirCaseCacheMaxDirs    int
	DirCaseCacheMaxEntries int
	EnableLiveUpgrade      bool
}

func (o MountOptions) EffectiveAdsLayout() btrfs.AdsLayout {
	if o.AdsLayout == btrfs.AdsLayoutWinBtrfs {
		return btrfs.AdsLayoutWinBtrfs
	}
	return btrfs.AdsLayoutDefault
}

type Host struct {
	metrics btrfs.WinFspMetrics
}

func Mount(_ *btrfs.FS, _ blockdev.Device, _ MountOptions) (*Host, error) {
	return nil, fmt.Errorf("winfsp: mounting is only supported on Windows")
}

func (h *Host) MountPoint() string                                     { return "" }
func (h *Host) EffectiveAdsLayout() btrfs.AdsLayout                      { return btrfs.AdsLayoutDefault }
func (h *Host) UidMap() *UidMap                                          { return nil }
func (h *Host) VolumeCaseSensitive() bool                                { return false }
func (h *Host) GetDirCaseSensitiveByPath(_ string) (bool, error)         { return false, fmt.Errorf("winfsp: unsupported platform") }
func (h *Host) SetDirCaseSensitiveByPath(_ string, _ bool) error         { return fmt.Errorf("winfsp: unsupported platform") }
func (h *Host) Wait()                                                    {}
func (h *Host) Stop() error                                              { return nil }
