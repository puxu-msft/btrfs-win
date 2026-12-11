//go:build !windows

package blockdev

import "fmt"

// OpenWindowsZbc is only supported on Windows.
func OpenWindowsZbc(path string, readOnly bool) (ZonedDevice, error) {
	return nil, fmt.Errorf("blockdev zbc: Windows SCSI ZBC passthrough (%q) is only supported on Windows", path)
}
