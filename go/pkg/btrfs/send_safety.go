package btrfs

import (
	"fmt"
	"io"
	"os"
	"path/filepath"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
)

// collectSourceFilePaths expands explicit source paths and any opened block devices
// (including VHDX differencing parent chains) into all underlying host file paths.
func collectSourceFilePaths(sourcePaths []string, devs []blockdev.Device) []string {
	seen := make(map[string]struct{})
	var out []string
	add := func(p string) {
		if p == "" {
			return
		}
		if _, ok := seen[p]; ok {
			return
		}
		seen[p] = struct{}{}
		out = append(out, p)
	}
	for _, p := range sourcePaths {
		add(p)
	}
	type unwrapper interface {
		Unwrap() blockdev.Device
	}
	for _, d := range devs {
		cur := d
		for cur != nil {
			if vd, ok := cur.(*vhdx.Device); ok {
				for _, cp := range vd.ChainPaths() {
					add(cp)
				}
			}
			if u, ok := cur.(unwrapper); ok {
				next := u.Unwrap()
				if next == cur {
					break
				}
				cur = next
				continue
			}
			break
		}
	}
	return out
}

// CheckSendOutputPath verifies that outPath does not alias any source member device or VHDX
// differencing parent (by OS file identity via os.SameFile), and enforces overwrite protection
// unless forceOverwrite is true.
func CheckSendOutputPath(outPath string, sourcePaths []string, devs []blockdev.Device, forceOverwrite bool) error {
	if outPath == "" || outPath == "-" {
		return nil
	}
	outInfo, outErr := os.Stat(outPath)
	if outErr == nil {
		if outInfo.IsDir() {
			return fmt.Errorf("btrfs send: output path %q is a directory", outPath)
		}
		allSources := collectSourceFilePaths(sourcePaths, devs)
		for _, sp := range allSources {
			if sInfo, err := os.Stat(sp); err == nil && os.SameFile(outInfo, sInfo) {
				return fmt.Errorf("btrfs send: refusing to overwrite source volume/parent %q via output %q", sp, outPath)
			}
		}
		if !forceOverwrite {
			return fmt.Errorf("btrfs send: output file %q already exists (pass -force to overwrite)", outPath)
		}
	} else if !os.IsNotExist(outErr) {
		return fmt.Errorf("btrfs send: stat output %q: %w", outPath, outErr)
	}
	return nil
}

// WriteSendToFileAtomically streams a send payload into a same-directory temporary file,
// syncs and closes it, and atomically renames it to outPath only on complete success.
func WriteSendToFileAtomically(outPath string, sourcePaths []string, devs []blockdev.Device, forceOverwrite bool, writeFn func(io.Writer) error) error {
	if err := CheckSendOutputPath(outPath, sourcePaths, devs, forceOverwrite); err != nil {
		return err
	}
	dir := filepath.Dir(outPath)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return fmt.Errorf("btrfs send: create output dir %q: %w", dir, err)
		}
	}
	tmp, err := os.CreateTemp(dir, ".btrfs-send-*.tmp")
	if err != nil {
		return fmt.Errorf("btrfs send: create staging output file: %w", err)
	}
	tmpName := tmp.Name()
	cleanup := func() {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
	}
	if err := writeFn(tmp); err != nil {
		cleanup()
		return err
	}
	if err := tmp.Sync(); err != nil {
		cleanup()
		return fmt.Errorf("btrfs send: sync staging output: %w", err)
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return fmt.Errorf("btrfs send: close staging output: %w", err)
	}
	// Re-check alias immediately before atomic publish to guard against races.
	if err := CheckSendOutputPath(outPath, sourcePaths, devs, forceOverwrite); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, outPath); err != nil {
		_ = os.Remove(tmpName)
		return fmt.Errorf("btrfs send: publish output %q: %w", outPath, err)
	}
	return nil
}
