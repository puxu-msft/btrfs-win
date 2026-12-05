//go:build !windows

package blockdev

import "fmt"

// OpenRaw is only supported on Windows; non-Windows hosts open block devices via OpenFile.
func OpenRaw(path string, readOnly bool) (Device, error) {
	return nil, fmt.Errorf("blockdev: Windows raw device path %q is not supported on this OS", path)
}
