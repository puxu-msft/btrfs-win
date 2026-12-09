//go:build windows

package vhdx

import (
	"fmt"
	"os"

	"golang.org/x/sys/windows"
)

// openVhdxFile opens a VHDX file with strict single-writer sharing on Windows:
// RW opens allow only FILE_SHARE_READ (forbidding FILE_SHARE_WRITE and FILE_SHARE_DELETE)
// so two processes can never concurrently open the same VHDX read-write (preventing split-brain
// during live upgrade handoff ACK loss). RO opens permit FILE_SHARE_READ|FILE_SHARE_WRITE.
func openVhdxFile(path string, readOnly bool) (*os.File, error) {
	p16, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, fmt.Errorf("vhdx: open %q: %w", path, err)
	}
	var access uint32
	var share uint32
	if readOnly {
		access = windows.GENERIC_READ
		share = windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE
	} else {
		access = windows.GENERIC_READ | windows.GENERIC_WRITE
		share = windows.FILE_SHARE_READ
	}
	h, err := windows.CreateFile(
		p16,
		access,
		share,
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_ATTRIBUTE_NORMAL,
		0,
	)
	if err != nil {
		return nil, fmt.Errorf("vhdx: open %q: %w", path, err)
	}
	return os.NewFile(uintptr(h), path), nil
}
