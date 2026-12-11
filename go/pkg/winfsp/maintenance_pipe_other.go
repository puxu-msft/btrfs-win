//go:build !windows

package winfsp

import (
	"fmt"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

type MaintenancePipeError struct {
	Code    string
	Message string
}

func (e *MaintenancePipeError) Error() string {
	if e.Code != "" {
		return fmt.Sprintf("%s: %s", e.Code, e.Message)
	}
	return e.Message
}

func HandleMaintenanceControlCommand(fs *btrfs.FS, cmd, arg string) (string, bool) {
	return "", false
}

func SendMaintenanceStart(pipeName string, req btrfs.MaintenanceStartRequest, timeout time.Duration) (btrfs.MaintenanceStatus, error) {
	return btrfs.MaintenanceStatus{}, fmt.Errorf("winfsp: control pipe requires Windows")
}

func SendMaintenanceStatus(pipeName, filterType string, timeout time.Duration) (btrfs.MaintenanceStatus, error) {
	return btrfs.MaintenanceStatus{}, fmt.Errorf("winfsp: control pipe requires Windows")
}

func SendMaintenanceCancel(pipeName, filterType string, timeout time.Duration) (btrfs.MaintenanceStatus, error) {
	return btrfs.MaintenanceStatus{}, fmt.Errorf("winfsp: control pipe requires Windows")
}

func RunMaintenanceViaPipe(pipeName string, req btrfs.MaintenanceStartRequest, waitTimeout time.Duration) (btrfs.MaintenanceStatus, error) {
	return btrfs.MaintenanceStatus{}, fmt.Errorf("winfsp: control pipe requires Windows")
}
