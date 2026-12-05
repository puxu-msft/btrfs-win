//go:build windows

package webui

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

func detectWinFsp() (bool, string) {
	dllName := "winfsp-x64.dll"
	if runtime.GOARCH == "arm64" {
		dllName = "winfsp-a64.dll"
	}
	candidates := []string{}
	for _, spec := range []struct {
		subkey string
		access uint32
	}{
		{`SOFTWARE\WOW6432Node\WinFsp`, registry.QUERY_VALUE},
		{`SOFTWARE\WinFsp`, registry.QUERY_VALUE | registry.WOW64_32KEY},
		{`SOFTWARE\WinFsp`, registry.QUERY_VALUE},
	} {
		if k, err := registry.OpenKey(registry.LOCAL_MACHINE, spec.subkey, spec.access); err == nil {
			installDir, _, err := k.GetStringValue("InstallDir")
			_ = k.Close()
			if err == nil && installDir != "" {
				candidates = append(candidates, filepath.Join(installDir, "bin", dllName))
			}
		}
	}
	candidates = append(candidates,
		filepath.Join(`C:\Program Files (x86)\WinFsp\bin`, dllName),
		filepath.Join(`C:\Program Files\WinFsp\bin`, dllName),
	)

	var dllPath string
	for _, c := range candidates {
		if _, err := os.Stat(c); err == nil {
			dllPath = c
			break
		}
	}
	if dllPath == "" {
		if d, err := windows.LoadDLL(dllName); err == nil {
			_ = d.Release()
			return true, "installed"
		}
		return false, ""
	}
	ver := queryFileVersion(dllPath)
	if ver == "" {
		ver = "installed"
	}
	return true, ver
}

func queryFileVersion(dllPath string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	script := fmt.Sprintf(`$v=(Get-Item -LiteralPath '%s').VersionInfo; if($v.FileVersion){$v.FileVersion}else{$v.ProductVersion}`, strings.ReplaceAll(dllPath, "'", "''"))
	out, err := exec.CommandContext(ctx, "powershell", "-NoProfile", "-NonInteractive", "-Command", script).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func enumerateFreeDriveLetters() []string {
	mask, err := windows.GetLogicalDrives()
	if err != nil {
		mask = 0
	}
	var free []string
	// Suggest from D:..Z: (skipping A:, B:, C:)
	for i := 3; i < 26; i++ {
		if mask&(1<<uint(i)) == 0 {
			free = append(free, fmt.Sprintf("%c:", 'A'+i))
		}
	}
	return free
}

func queryPhysicalDisks() ([]PhysicalDisk, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	psScript := `$ErrorActionPreference='SilentlyContinue'
$disks = @(Get-Disk | Sort-Object Number)
$out = @()
foreach ($d in $disks) {
  $parts = @()
  foreach ($p in @(Get-Partition -DiskNumber $d.Number | Sort-Object PartitionNumber)) {
    $vol = $null
    try { $vol = Get-Volume -Partition $p } catch {}
    $dl = if ($p.DriveLetter -and [int]$p.DriveLetter -ne 0) { "$($p.DriveLetter):" } else { "" }
    $fs = if ($vol -and $vol.FileSystem) { "$($vol.FileSystem)" } else { "" }
    $parts += [ordered]@{
      number = [int]$p.PartitionNumber
      devicePath = "\\.\Harddisk$($d.Number)Partition$($p.PartitionNumber)"
      driveLetter = $dl
      fileSystem = $fs
      sizeBytes = [uint64]$p.Size
      offset = [uint64]$p.Offset
    }
  }
  $out += [ordered]@{
    number = [int]$d.Number
    devicePath = "\\.\PhysicalDrive$($d.Number)"
    friendlyName = "$($d.FriendlyName)"
    busType = "$($d.BusType)"
    sizeBytes = [uint64]$d.Size
    isSystem = [bool]$d.IsSystem
    isBoot = [bool]$d.IsBoot
    partitions = $parts
  }
}
if ($out.Count -eq 0) { "[]" } else { ConvertTo-Json -InputObject $out -Depth 5 -Compress }`

	out, err := exec.CommandContext(ctx, "powershell", "-NoProfile", "-NonInteractive", "-Command", psScript).Output()
	if err != nil {
		// Graceful fallback when running without WMI/Storage permissions.
		return []PhysicalDisk{}, nil
	}
	raw := strings.TrimSpace(string(out))
	if raw == "" || raw == "null" {
		return []PhysicalDisk{}, nil
	}
	var disks []PhysicalDisk
	if err := json.Unmarshal([]byte(raw), &disks); err != nil {
		// Handle single-object JSON edge case
		var single PhysicalDisk
		if err2 := json.Unmarshal([]byte(raw), &single); err2 == nil {
			disks = []PhysicalDisk{single}
		} else {
			return []PhysicalDisk{}, nil
		}
	}
	for i := range disks {
		if disks[i].Partitions == nil {
			disks[i].Partitions = []DiskPartition{}
		}
	}
	return disks, nil
}
