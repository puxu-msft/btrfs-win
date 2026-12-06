package btrfs

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"
)

var (
	wslProbeOnce  sync.Once
	wslProbeAvail bool

	nativeBtrfsOnce  sync.Once
	nativeBtrfsAvail bool

	linuxMountOnce  sync.Once
	linuxMountAvail bool
)

func skipWSLRequested() bool {
	v := strings.ToLower(strings.TrimSpace(os.Getenv("BTRFS_SKIP_WSL")))
	return v == "1" || v == "true" || v == "yes"
}

// hasWSLOracle reports whether Windows WSL2 Ubuntu-24.04 with btrfs-progs is available
// and not explicitly disabled via BTRFS_SKIP_WSL=1.
func hasWSLOracle() bool {
	if runtime.GOOS != "windows" || skipWSLRequested() {
		return false
	}
	wslProbeOnce.Do(func() {
		if _, err := exec.LookPath("wsl"); err != nil {
			wslProbeAvail = false
			return
		}
		// Cold WSL2 VM startup can take 7-10s; missing distros fail immediately (<100ms).
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, "wsl", "-d", "Ubuntu-24.04", "-u", "root", "--", "sh", "-c", "command -v btrfs >/dev/null && command -v mkfs.btrfs >/dev/null")
		wslProbeAvail = cmd.Run() == nil
	})
	return wslProbeAvail
}

// hasNativeLinuxBtrfs reports whether native Linux btrfs-progs (btrfs + mkfs.btrfs) are installed.
func hasNativeLinuxBtrfs() bool {
	if runtime.GOOS != "linux" {
		return false
	}
	nativeBtrfsOnce.Do(func() {
		_, err1 := exec.LookPath("btrfs")
		_, err2 := exec.LookPath("mkfs.btrfs")
		nativeBtrfsAvail = err1 == nil && err2 == nil
	})
	return nativeBtrfsAvail
}

// hasLinuxKernelMount reports whether native Linux root privileges + loop mount tools are available.
func hasLinuxKernelMount() bool {
	if !hasNativeLinuxBtrfs() {
		return false
	}
	linuxMountOnce.Do(func() {
		if os.Geteuid() != 0 {
			linuxMountAvail = false
			return
		}
		_, err1 := exec.LookPath("losetup")
		_, err2 := exec.LookPath("mount")
		linuxMountAvail = err1 == nil && err2 == nil
	})
	return linuxMountAvail
}

func canRunLinuxBtrfsCheck() bool {
	return hasNativeLinuxBtrfs() || hasWSLOracle()
}

// mkfsSupportsFeature reports whether the host's mkfs.btrfs (native Linux or WSL2)
// advertises feature in `mkfs.btrfs -O list-all` (e.g. experimental features like raid-stripe-tree).
func mkfsSupportsFeature(feature string) bool {
	if runtime.GOOS == "linux" {
		if !hasNativeLinuxBtrfs() {
			return false
		}
		out, err := exec.Command("mkfs.btrfs", "-O", "list-all").CombinedOutput()
		if err != nil {
			return false
		}
		return strings.Contains(string(out), feature)
	}
	if runtime.GOOS == "windows" && hasWSLOracle() {
		out, err := exec.Command("wsl", "-d", "Ubuntu-24.04", "-u", "root", "--", "mkfs.btrfs", "-O", "list-all").CombinedOutput()
		if err != nil {
			return false
		}
		return strings.Contains(string(out), feature)
	}
	return false
}

func winToWSLPath(t *testing.T, p string) string {
	t.Helper()
	abs, err := filepath.Abs(p)
	if err != nil {
		t.Fatalf("abs %q: %v", p, err)
	}
	if runtime.GOOS != "windows" {
		return abs
	}
	slashed := filepath.ToSlash(abs)
	if len(slashed) >= 2 && slashed[1] == ':' {
		drive := strings.ToLower(string(slashed[0]))
		return "/mnt/" + drive + slashed[2:]
	}
	return slashed
}

func runBtrfsCheckNative(t *testing.T, imgPath string) string {
	t.Helper()
	cmd := exec.Command("btrfs", "check", "--readonly", "--check-data-csum", imgPath)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("native Linux btrfs check FAILED for %s:\n%s\nerr=%v", imgPath, string(out), err)
	}
	return string(out)
}

func runWSLBash(t *testing.T, script string) string {
	t.Helper()
	lf := strings.ReplaceAll(script, "\r\n", "\n")

	if runtime.GOOS == "linux" {
		if !hasNativeLinuxBtrfs() {
			t.Skip("native Linux btrfs-progs not installed")
		}
		needsRoot := strings.Contains(lf, "mount ") || strings.Contains(lf, "losetup ")
		if needsRoot && !hasLinuxKernelMount() {
			t.Skip("Linux loop mount/losetup test requires root (euid=0)")
		}
		cmd := exec.Command("bash", "-c", lf)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("Linux bash oracle failed: %v\nOutput:\n%s", err, string(out))
		}
		return string(out)
	}

	if runtime.GOOS != "windows" {
		t.Skip("Linux/WSL2 btrfs oracle test only runs on Windows (WSL2) or Linux")
	}
	if !hasWSLOracle() {
		t.Skip("WSL2 Ubuntu-24.04 with btrfs-progs unavailable (or BTRFS_SKIP_WSL=1)")
	}
	b64 := base64.StdEncoding.EncodeToString([]byte(lf))
	cmd := exec.Command("wsl", "-d", "Ubuntu-24.04", "-u", "root", "bash", "-c", fmt.Sprintf("echo %s | base64 -d | bash -s", b64))
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("WSL2 bash failed: %v\nOutput:\n%s", err, string(out))
	}
	return string(out)
}

// verifyWithLinuxOracle verifies a single-device Btrfs image using native Linux btrfs-progs (on Linux)
// or WSL2 Ubuntu-24.04 tests/golden.ps1 (on Windows when WSL2 is available).
func verifyWithLinuxOracle(t *testing.T, imgPath string, manifest *verifyManifest, rwProbe bool) {
	t.Helper()
	if runtime.GOOS == "linux" {
		if !hasNativeLinuxBtrfs() {
			t.Skip("native Linux btrfs-progs not installed")
		}
		runBtrfsCheckNative(t, imgPath)
		return
	}
	if runtime.GOOS != "windows" {
		t.Skip("Linux/WSL2 oracle verification only runs on Windows (WSL2) or Linux")
	}
	if !hasWSLOracle() {
		t.Skip("WSL2 Ubuntu-24.04 with btrfs-progs unavailable (or BTRFS_SKIP_WSL=1)")
	}

	scriptPath, err := filepath.Abs(filepath.Join("..", "..", "..", "tests", "golden.ps1"))
	if err != nil {
		t.Fatal(err)
	}
	absImg, err := filepath.Abs(imgPath)
	if err != nil {
		t.Fatal(err)
	}

	args := []string{
		"-NoProfile", "-ExecutionPolicy", "Bypass",
		"-File", scriptPath,
		"-Action", "verify",
		"-ImagePath", absImg,
	}
	if manifest != nil {
		mPath := filepath.Join(t.TempDir(), "expected.json")
		raw, err := json.MarshalIndent(manifest, "", "  ")
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(mPath, raw, 0o600); err != nil {
			t.Fatal(err)
		}
		args = append(args, "-ManifestPath", mPath)
	}
	if rwProbe {
		args = append(args, "-RwProbe")
	}

	cmd := exec.Command("powershell.exe", args...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("Linux btrfs oracle verification FAILED for %s:\n%s\nerr=%v", imgPath, string(out), err)
	}
}

func verifyMultiDevWSL(t *testing.T, paths []string, expectedFiles map[string]string, mountKernel bool, rwProbe bool) string {
	t.Helper()
	if runtime.GOOS == "linux" {
		if !hasNativeLinuxBtrfs() {
			t.Skip("native Linux btrfs-progs not installed")
		}
		if !hasLinuxKernelMount() {
			if len(paths) == 1 {
				return runBtrfsCheckNative(t, paths[0])
			}
			t.Logf("skipping multi-device losetup/mount oracle without root (euid=%d)", os.Geteuid())
			return ""
		}
	} else if runtime.GOOS == "windows" {
		if !hasWSLOracle() {
			t.Skip("WSL2 Ubuntu-24.04 with btrfs-progs unavailable (or BTRFS_SKIP_WSL=1)")
		}
	} else {
		t.Skip("Linux/WSL2 btrfs oracle test only runs on Windows (WSL2) or Linux")
	}

	manifestJSON, err := json.Marshal(expectedFiles)
	if err != nil {
		t.Fatal(err)
	}
	var sb strings.Builder
	sb.WriteString("set -euo pipefail\n")
	sb.WriteString("WORK=/tmp/go-p5-verify-$$\nmkdir -p \"$WORK/mnt\"\n")
	sb.WriteString("LOOPS=()\n")
	sb.WriteString("cleanup() {\n  umount \"$WORK/mnt\" 2>/dev/null || true\n  for l in \"${LOOPS[@]}\"; do losetup -d \"$l\" 2>/dev/null || true; done\n  rm -rf \"$WORK\"\n}\n")
	sb.WriteString("trap cleanup EXIT\n")
	for i, p := range paths {
		fmt.Fprintf(&sb, "cp '%s' \"$WORK/d%d.img\"\n", winToWSLPath(t, p), i+1)
		fmt.Fprintf(&sb, "L=$(losetup -f --show \"$WORK/d%d.img\")\nLOOPS+=(\"$L\")\n", i+1)
	}
	sb.WriteString("btrfs device scan \"${LOOPS[@]}\"\n")
	sb.WriteString("btrfs check --readonly --check-data-csum \"${LOOPS[0]}\"\n")
	if mountKernel {
		sb.WriteString("mount -t btrfs -o ro \"${LOOPS[0]}\" \"$WORK/mnt\"\n")
		fmt.Fprintf(&sb, "python3 - \"$WORK/mnt\" '%s' << 'PY'\n", string(manifestJSON))
		sb.WriteString(`import hashlib, json, os, sys
root = sys.argv[1]
want = json.loads(sys.argv[2])
for rel, exp_sha in want.items():
    p = os.path.join(root, rel.lstrip('/'))
    if not os.path.isfile(p):
        raise SystemExit(f"MISSING file in Linux kernel mount: {rel}")
    got = hashlib.sha256(open(p, 'rb').read()).hexdigest()
    if got != exp_sha:
        raise SystemExit(f"SHA256 mismatch for {rel}: got={got} want={exp_sha}")
print(f"KERNEL_MOUNT_VERIFIED={len(want)}")
PY
umount "$WORK/mnt"
`)
		if rwProbe {
			sb.WriteString("mount -t btrfs -o rw \"${LOOPS[0]}\" \"$WORK/mnt\"\n")
			sb.WriteString("dd if=/dev/urandom of=\"$WORK/mnt/linux_rw_probe.bin\" bs=4096 count=32 status=none\n")
			sb.WriteString("sync\numount \"$WORK/mnt\"\n")
			sb.WriteString("btrfs check --readonly --check-data-csum \"${LOOPS[0]}\"\n")
		}
	}
	return runWSLBash(t, sb.String())
}
