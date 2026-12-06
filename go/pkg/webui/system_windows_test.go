//go:build windows

package webui

import (
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestNativeWin32DiskEnumerationFastAndIdentifiesSystemDisk(t *testing.T) {
	start := time.Now()
	disks, err := queryPhysicalDisks()
	elapsed := time.Since(start)
	if err != nil {
		t.Fatalf("queryPhysicalDisks() error: %v", err)
	}
	if elapsed >= time.Second {
		t.Fatalf("queryPhysicalDisks() took %v, expected < 1s via native Win32 IOCTLs", elapsed)
	}
	if len(disks) == 0 {
		t.Fatalf("queryPhysicalDisks() returned 0 disks")
	}

	sysDrive := systemDriveLetter()
	var sysDisk *PhysicalDisk
	for i := range disks {
		d := &disks[i]
		for _, pt := range d.Partitions {
			if strings.EqualFold(pt.DriveLetter, sysDrive) {
				sysDisk = d
				break
			}
		}
		if sysDisk != nil {
			break
		}
	}
	if sysDisk == nil {
		t.Fatalf("expected to find disk carrying system drive %s, got %+v", sysDrive, disks)
	}
	if !sysDisk.IsSystem || !sysDisk.IsBoot {
		t.Fatalf("system disk %s (%s) must have IsSystem=true and IsBoot=true, got %+v", sysDisk.DevicePath, sysDisk.FriendlyName, *sysDisk)
	}
	t.Logf("Enumerated %d physical disk(s) via native Win32 IOCTLs in %v (system disk: %s %q bus=%s size=%d)",
		len(disks), elapsed, sysDisk.DevicePath, sysDisk.FriendlyName, sysDisk.BusType, sysDisk.SizeBytes)

	// Fail-closed guard must reject the discovered system physical disk under both admin and non-admin runs.
	status, code, _ := validatePathsNotSystemDisk("physical", []string{sysDisk.DevicePath})
	if status != http.StatusForbidden || (code != "SYSTEM_DISK_PROTECTED" && code != "SYSTEM_DISK_CHECK_FAILED") {
		t.Fatalf("expected 403 SYSTEM_DISK_PROTECTED/CHECK_FAILED for %s, got status=%d code=%q", sysDisk.DevicePath, status, code)
	}

	// Native version.dll queryFileVersion must resolve kernel32.dll version without spawning PowerShell.
	if windir := os.Getenv("SystemRoot"); windir != "" {
		k32 := filepath.Join(windir, "System32", "kernel32.dll")
		if _, err := os.Stat(k32); err == nil {
			ver := queryFileVersion(k32)
			if ver == "" || !strings.Contains(ver, ".") {
				t.Fatalf("queryFileVersion(%s) = %q, expected dotted version string", k32, ver)
			}
		}
	}
}
