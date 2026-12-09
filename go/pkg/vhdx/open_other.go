//go:build !windows

package vhdx

import (
	"fmt"
	"os"
)

func openVhdxFile(path string, readOnly bool) (*os.File, error) {
	flags := os.O_RDWR
	if readOnly {
		flags = os.O_RDONLY
	}
	f, err := os.OpenFile(path, flags, 0)
	if err != nil {
		return nil, fmt.Errorf("vhdx: open %q: %w", path, err)
	}
	return f, nil
}
