//go:build !windows

package winfsp

import (
	"fmt"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func PrewarmLiveUpgrade() {}

func (h *Host) LiveUpgradeActive() bool                      { return false }
func (h *Host) LiveUpgradeFallbackReason() string            { return "not Windows" }
func (h *Host) WasHandedOff() bool                           { return false }
func (h *Host) OpenHandleCount() int                         { return 0 }
func (h *Host) WinFspServiceVersion() uint32                 { return 0 }
func (h *Host) CurrentVolumeLabel() string                   { return "" }
func (h *Host) KernelVolumeName() string                     { return "" }
func (h *Host) EffectiveFileInfoTimeoutMs() uint32           { return 0 }
func (h *Host) Metrics() *btrfs.WinFspMetrics                { return &h.metrics }
func (h *Host) BuildMetricsConfigSnapshot() *btrfs.MetricsConfigSnapshot {
	return &btrfs.MetricsConfigSnapshot{}
}
func (h *Host) ExportOpenHandles() ([]OpenHandleState, int64) { return nil, 0 }
func (h *Host) DuplicateKernelHandlesToProcess(_ uint32) (int64, int64, error) {
	return 0, 0, fmt.Errorf("winfsp: unsupported on non-Windows")
}
func (h *Host) DrainForLiveHandoff() error {
	return fmt.Errorf("winfsp: unsupported on non-Windows")
}
func (h *Host) ResumeAfterHandoffRollback(_ *btrfs.FS) error {
	return fmt.Errorf("winfsp: unsupported on non-Windows")
}
func (h *Host) CompleteHandoffAndDetach() {}

func AttachForLiveTakeover(_ *btrfs.FS, _ blockdev.Device, _ *LiveUpgradeHandoffPayload) (*Host, float64, float64, error) {
	return nil, 0, 0, fmt.Errorf("winfsp: unsupported on non-Windows")
}
