//go:build !windows

package vhdx

import "fmt"

// Create is only natively supported on Windows via virtdisk.dll.
func Create(path string, sizeBytes uint64, fixed bool, overwrite bool) error {
	return fmt.Errorf("vhdx: native VHDX creation via virtdisk.dll is only supported on Windows")
}

// CreateDifferencing is only natively supported on Windows via virtdisk.dll.
func CreateDifferencing(parentPath, childPath string, overwrite bool) error {
	return fmt.Errorf("vhdx: native differencing VHDX creation via virtdisk.dll is only supported on Windows")
}

// Attach is only natively supported on Windows via virtdisk.dll.
func Attach(path string, readOnly bool) (string, func() error, error) {
	return "", nil, fmt.Errorf("vhdx: AttachVirtualDisk is only supported on Windows")
}
