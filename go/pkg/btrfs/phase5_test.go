package btrfs

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

func winToWSLPath(t *testing.T, p string) string {
	t.Helper()
	abs, err := filepath.Abs(p)
	if err != nil {
		t.Fatalf("abs %q: %v", p, err)
	}
	slashed := filepath.ToSlash(abs)
	if len(slashed) >= 2 && slashed[1] == ':' {
		drive := strings.ToLower(string(slashed[0]))
		return "/mnt/" + drive + slashed[2:]
	}
	return slashed
}

func runWSLBash(t *testing.T, script string) string {
	t.Helper()
	if runtime.GOOS != "windows" {
		t.Skip("WSL2 Linux oracle test only runs on Windows host")
	}
	lf := strings.ReplaceAll(script, "\r\n", "\n")
	b64 := base64.StdEncoding.EncodeToString([]byte(lf))
	cmd := exec.Command("wsl", "-d", "Ubuntu-24.04", "-u", "root", "bash", "-c", fmt.Sprintf("echo %s | base64 -d | bash -s", b64))
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("WSL2 bash failed: %v\nOutput:\n%s", err, string(out))
	}
	return string(out)
}

func mkfsMultiDevWSL(t *testing.T, dir string, count int, sizeMiB int, extraArgs string) []string {
	t.Helper()
	paths := make([]string, count)
	wslPaths := make([]string, count)
	for i := 0; i < count; i++ {
		paths[i] = filepath.Join(dir, fmt.Sprintf("d%d.img", i+1))
		wslPaths[i] = winToWSLPath(t, paths[i])
	}
	var sb strings.Builder
	sb.WriteString("set -euo pipefail\n")
	sb.WriteString("WORK=/tmp/go-p5-mkfs-$$\nmkdir -p \"$WORK\"\n")
	sb.WriteString("trap 'rm -rf \"$WORK\"' EXIT\n")
	for i := 0; i < count; i++ {
		fmt.Fprintf(&sb, "truncate -s %dM \"$WORK/d%d.img\"\n", sizeMiB, i+1)
	}
	sb.WriteString("mkfs.btrfs -q -f " + extraArgs)
	for i := 0; i < count; i++ {
		fmt.Fprintf(&sb, " \"$WORK/d%d.img\"", i+1)
	}
	sb.WriteString("\n")
	for i := 0; i < count; i++ {
		fmt.Fprintf(&sb, "cp \"$WORK/d%d.img\" '%s'\n", i+1, wslPaths[i])
	}
	runWSLBash(t, sb.String())
	return paths
}

func verifyMultiDevWSL(t *testing.T, paths []string, expectedFiles map[string]string, mountKernel bool, rwProbe bool) string {
	t.Helper()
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

func openPool(t *testing.T, paths []string, readOnly bool) (*FS, []blockdev.Device) {
	t.Helper()
	devs, err := OpenDevices(strings.Join(paths, ","), "", readOnly)
	if err != nil {
		t.Fatalf("OpenDevices: %v", err)
	}
	fs, err := OpenMulti(devs)
	if err != nil {
		for _, d := range devs {
			_ = d.Close()
		}
		t.Fatalf("OpenMulti: %v", err)
	}
	return fs, devs
}

func closePool(t *testing.T, fs *FS, devs []blockdev.Device) {
	t.Helper()
	if fs != nil {
		if err := fs.Close(); err != nil {
			t.Fatalf("fs.Close: %v", err)
		}
	}
	for _, d := range devs {
		if d != nil {
			_ = d.Close()
		}
	}
}

func TestPhase5MultiDeviceRAIDProfilesAndScanDir(t *testing.T) {
	cases := []struct {
		name     string
		numDevs  int
		sizeMiB  int
		mkfsArgs string
	}{
		{"raid0_raid1_2dev", 2, 192, "-d raid0 -m raid1"},
		{"raid1_raid1_2dev", 2, 192, "-d raid1 -m raid1"},
		{"raid10_raid1c3_4dev", 4, 192, "-d raid10 -m raid1c3"},
		{"raid1c4_raid1c4_4dev", 4, 192, "-d raid1c4 -m raid1c4"},
	}

	// Cross-64KiB-stripe payload (280 KiB spans >4 stripes) + compressible payload.
	bigPayload := deterministicPayload("p5_big_stripe", 280*1024)
	var compBuf bytes.Buffer
	for i := 0; compBuf.Len() < 200*1024; i++ {
		fmt.Fprintf(&compBuf, "PHASE5_RAID_ZSTD_LINE_%05d_ZZZZZZZZZZZZZZZZZZZZZZZZZZZZ\n", i)
	}
	compPayload := compBuf.Bytes()[:200*1024]

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			paths := mkfsMultiDevWSL(t, dir, tc.numDevs, tc.sizeMiB, tc.mkfsArgs)

			// Verify -scan-dir auto-discovers all peer devices from just d1.img!
			scanDevs, err := OpenDevices(paths[0], dir, true)
			if err != nil {
				t.Fatalf("OpenDevices with scanDir: %v", err)
			}
			if len(scanDevs) != tc.numDevs {
				for _, d := range scanDevs {
					_ = d.Close()
				}
				t.Fatalf("scanDir found %d devices, want %d", len(scanDevs), tc.numDevs)
			}
			scanFS, err := OpenMulti(scanDevs)
			if err != nil {
				for _, d := range scanDevs {
					_ = d.Close()
				}
				t.Fatalf("OpenMulti from scanDir: %v", err)
			}
			closePool(t, scanFS, scanDevs)

			// Perform RW operations across multi-device RAID pool.
			fs, devs := openPool(t, paths, false)
			if err := fs.Mkdir("/dir", 0o755); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFile("/dir/big_stripe.bin", bigPayload, 0o644); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFileWithOptions("/dir/comp_zstd.bin", compPayload, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
				t.Fatal(err)
			}
			if err := fs.CloneFile("/dir/big_stripe.bin", "/dir/reflink_big.bin"); err != nil {
				t.Fatal(err)
			}
			if _, err := fs.SubvolCreate("/sv1"); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFile("/sv1/inside.bin", bigPayload[:96*1024], 0o644); err != nil {
				t.Fatal(err)
			}
			if _, err := fs.SubvolSnapshot("/sv1", "/sv1_snap", true); err != nil {
				t.Fatal(err)
			}
			// Mutate original subvol after RO snapshot.
			modPayload := deterministicPayload("p5_sv_mod", 96*1024)
			if err := fs.WriteFile("/sv1/inside.bin", modPayload, 0o644); err != nil {
				t.Fatal(err)
			}
			closePool(t, fs, devs)

			// Re-open RO and verify byte-for-byte in Go.
			fsRO, devsRO := openPool(t, paths, true)
			gotBig, err := fsRO.ReadFile("/dir/big_stripe.bin")
			if err != nil || !bytes.Equal(gotBig, bigPayload) {
				t.Fatalf("Go readback big_stripe mismatch: err=%v", err)
			}
			gotComp, err := fsRO.ReadFile("/dir/comp_zstd.bin")
			if err != nil || !bytes.Equal(gotComp, compPayload) {
				t.Fatalf("Go readback comp_zstd mismatch: err=%v", err)
			}
			if _, err := fsRO.Verify(); err != nil {
				t.Fatalf("fs.Verify failed: %v", err)
			}
			closePool(t, fsRO, devsRO)

			// Verify with WSL2 Linux 6.18 kernel mount + btrfs check --readonly --check-data-csum + RW probe!
			expected := map[string]string{
				"/dir/big_stripe.bin":  sha256Hex(bigPayload),
				"/dir/comp_zstd.bin":   sha256Hex(compPayload),
				"/dir/reflink_big.bin": sha256Hex(bigPayload),
				"/sv1/inside.bin":      sha256Hex(modPayload),
				"/sv1_snap/inside.bin": sha256Hex(bigPayload[:96*1024]),
			}
			verifyMultiDevWSL(t, paths, expected, true, true)
		})
	}
}

func TestPhase5RaidStripeTreeReadWriteAndOracle(t *testing.T) {
	dir := t.TempDir()
	paths := mkfsMultiDevWSL(t, dir, 2, 192, "-O raid-stripe-tree -d raid0 -m raid1")

	bigPayload := deterministicPayload("rst_big_256k", 256*1024)
	tmpPayload := deterministicPayload("rst_temp_128k", 128*1024)

	fs, devs := openPool(t, paths, false)
	if !fs.hasRaidStripe {
		t.Fatalf("expected hasRaidStripe=true on -O raid-stripe-tree volume")
	}
	if err := fs.WriteFile("/rst_big.bin", bigPayload, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/rst_del.bin", tmpPayload, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.CloneFile("/rst_big.bin", "/rst_clone.bin"); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	// Delete /rst_del.bin to exercise RAID_STRIPE_TREE deletion!
	if err := fs.Remove("/rst_del.bin"); err != nil {
		t.Fatal(err)
	}
	closePool(t, fs, devs)

	// Re-open RO and read back via RAID_STRIPE_TREE.
	fsRO, devsRO := openPool(t, paths, true)
	got, err := fsRO.ReadFile("/rst_big.bin")
	if err != nil || !bytes.Equal(got, bigPayload) {
		t.Fatalf("RST readback /rst_big.bin failed: err=%v", err)
	}
	gotClone, err := fsRO.ReadFile("/rst_clone.bin")
	if err != nil || !bytes.Equal(gotClone, bigPayload) {
		t.Fatalf("RST readback /rst_clone.bin failed: err=%v", err)
	}
	if _, err := fsRO.Verify(); err != nil {
		t.Fatalf("RST fs.Verify: %v", err)
	}
	closePool(t, fsRO, devsRO)

	// Verify in WSL2 with btrfs check --readonly --check-data-csum AND inspect dump-tree -t 12!
	var sb strings.Builder
	sb.WriteString("set -euo pipefail\nWORK=/tmp/go-p5-rst-$$\nmkdir -p \"$WORK\"\nLOOPS=()\n")
	sb.WriteString("cleanup() { for l in \"${LOOPS[@]}\"; do losetup -d \"$l\" 2>/dev/null || true; done; rm -rf \"$WORK\"; }\ntrap cleanup EXIT\n")
	for i, p := range paths {
		fmt.Fprintf(&sb, "cp '%s' \"$WORK/d%d.img\"\nL=$(losetup -f --show \"$WORK/d%d.img\")\nLOOPS+=(\"$L\")\n", winToWSLPath(t, p), i+1, i+1)
	}
	sb.WriteString("btrfs device scan \"${LOOPS[@]}\"\n")
	sb.WriteString("btrfs check --readonly --check-data-csum \"${LOOPS[0]}\"\n")
	sb.WriteString("btrfs inspect-internal dump-tree -t 12 \"${LOOPS[0]}\"\n")
	out := runWSLBash(t, sb.String())
	if !strings.Contains(out, "RAID_STRIPE") || !strings.Contains(out, "encoding: RAID0") {
		t.Fatalf("expected RAID_STRIPE encoding: RAID0 entries in dump-tree -t 12, got:\n%s", out)
	}
}

func TestPhase5ScrubRepairAndReadSelfHealing(t *testing.T) {
	payload := deterministicPayload("scrub_heal_192k", 192*1024)

	// Part A: 2-disk RAID1 — corrupt data & tree block on 1 disk, scrub detects -> scrub -repair fixes -> read self-heal fixes.
	t.Run("raid1_2dev_scrub_and_selfheal", func(t *testing.T) {
		dir := t.TempDir()
		paths := mkfsMultiDevWSL(t, dir, 2, 192, "-d raid1 -m raid1")

		fs, devs := openPool(t, paths, false)
		if err := fs.WriteFile("/heal.bin", payload, 0o644); err != nil {
			t.Fatal(err)
		}
		exts, err := fs.FileExtents("/heal.bin")
		if err != nil || len(exts) == 0 {
			t.Fatalf("FileExtents: %v", err)
		}
		dataSegs, err := fs.chunks.MapSegments(exts[0].DiskBytenr, 4096)
		if err != nil || len(dataSegs) == 0 || len(dataSegs[0].Targets) != 2 {
			t.Fatalf("expected 2 RAID1 targets for data, got %+v err=%v", dataSegs, err)
		}
		treeSegs, err := fs.chunks.MapSegments(fs.sb.Root, uint64(fs.sb.NodeSize))
		if err != nil || len(treeSegs) == 0 || len(treeSegs[0].Targets) != 2 {
			t.Fatalf("expected 2 RAID1 targets for root tree, got %+v err=%v", treeSegs, err)
		}
		dataTgt0 := dataSegs[0].Targets[0]
		treeTgt0 := treeSegs[0].Targets[0]
		closePool(t, fs, devs)

		corruptTarget := func(tgt PhysTarget) {
			idx := int(tgt.DevID - 1)
			d, err := blockdev.Open(paths[idx], false)
			if err != nil {
				t.Fatal(err)
			}
			defer d.Close()
			buf := make([]byte, 128)
			_, _ = d.ReadAt(buf, tgt.Offset+128)
			for i := range buf {
				buf[i] ^= 0xFF
			}
			if _, err := d.WriteAt(buf, tgt.Offset+128); err != nil {
				t.Fatal(err)
			}
			_ = d.Sync()
		}

		// Corrupt 1 data sector and 1 root tree block on replica 0.
		corruptTarget(dataTgt0)
		corruptTarget(treeTgt0)

		// 1. Read-only scrub MUST detect both errors without repairing.
		fsRO, devsRO := openPool(t, paths, true)
		repRO, err := fsRO.Scrub(false)
		if err != nil {
			t.Fatalf("Scrub(false): %v", err)
		}
		if repRO.TreeErrorsFound < 1 || repRO.DataErrorsFound < 1 {
			t.Fatalf("expected tree>=1 & data>=1 errors, got %+v", repRO)
		}
		closePool(t, fsRO, devsRO)

		// 2. Scrub(true) MUST repair both errors cleanly (open with SuppressSelfHeal so Scrub reports & repairs both).
		devsRW, err := OpenDevices(strings.Join(paths, ","), "", false)
		if err != nil {
			t.Fatal(err)
		}
		fsRW, err := OpenMultiWithOptions(devsRW, OpenOptions{SuppressSelfHeal: true})
		if err != nil {
			for _, d := range devsRW {
				_ = d.Close()
			}
			t.Fatal(err)
		}
		repFix, err := fsRW.Scrub(true)
		if err != nil {
			t.Fatalf("Scrub(true): %v", err)
		}
		if repFix.TreeErrorsRepaired < 1 || repFix.DataErrorsRepaired < 1 || repFix.TotalUnrepairable() != 0 {
			t.Fatalf("unexpected scrub repair report: %+v", repFix)
		}
		repClean, err := fsRW.Scrub(false)
		if err != nil || repClean.TotalErrors() != 0 {
			t.Fatalf("post-repair scrub expected 0 errors, got %+v err=%v", repClean, err)
		}
		closePool(t, fsRW, devsRW)

		// 3. Corrupt again and test RW read-time self-healing (without calling Scrub)!
		corruptTarget(dataTgt0)
		corruptTarget(treeTgt0)
		fsHeal, devsHeal := openPool(t, paths, false)
		got, err := fsHeal.ReadFile("/heal.bin")
		if err != nil || !bytes.Equal(got, payload) {
			t.Fatalf("RW self-healing ReadFile failed: err=%v", err)
		}
		closePool(t, fsHeal, devsHeal)

		// Re-open RO and verify scrub now finds 0 errors because RW read self-healed both!
		fsCheck, devsCheck := openPool(t, paths, true)
		repAfterHeal, err := fsCheck.Scrub(false)
		if err != nil || repAfterHeal.TotalErrors() != 0 {
			t.Fatalf("expected 0 errors after RW self-healing, got %+v err=%v", repAfterHeal, err)
		}
		closePool(t, fsCheck, devsCheck)

		verifyMultiDevWSL(t, paths, map[string]string{"/heal.bin": sha256Hex(payload)}, true, false)
	})

	// Part B: 4-disk RAID10+RAID1C3 — corrupt TWO copies of RAID1C3 tree block and ONE copy of RAID10 data!
	t.Run("raid10_raid1c3_2disk_corrupt_repair", func(t *testing.T) {
		dir := t.TempDir()
		paths := mkfsMultiDevWSL(t, dir, 4, 192, "-d raid10 -m raid1c3")

		fs, devs := openPool(t, paths, false)
		if err := fs.WriteFile("/r10.bin", payload, 0o644); err != nil {
			t.Fatal(err)
		}
		exts, err := fs.FileExtents("/r10.bin")
		if err != nil || len(exts) == 0 {
			t.Fatal(err)
		}
		dataSegs, err := fs.chunks.MapSegments(exts[0].DiskBytenr, exts[0].DiskNumBytes)
		if err != nil || len(dataSegs) < 2 {
			t.Fatalf("expected >=2 RAID10 stripe segments for 192K file, got %d", len(dataSegs))
		}
		treeSegs, err := fs.chunks.MapSegments(fs.sb.Root, uint64(fs.sb.NodeSize))
		if err != nil || len(treeSegs[0].Targets) != 3 {
			t.Fatalf("expected 3 RAID1C3 targets for root tree, got %+v", treeSegs)
		}
		// Corrupt 2 of 3 copies of root tree block AND mirror 0 of stripe 0 AND mirror 1 of stripe 1!
		targetsToCorrupt := []PhysTarget{
			treeSegs[0].Targets[0],
			treeSegs[0].Targets[1],
			dataSegs[0].Targets[0],
			dataSegs[1].Targets[1],
		}
		closePool(t, fs, devs)

		for _, tgt := range targetsToCorrupt {
			d, err := blockdev.Open(paths[tgt.DevID-1], false)
			if err != nil {
				t.Fatal(err)
			}
			buf := make([]byte, 64)
			_, _ = d.ReadAt(buf, tgt.Offset+128)
			for i := range buf {
				buf[i] ^= 0xAA
			}
			_, _ = d.WriteAt(buf, tgt.Offset+128)
			_ = d.Sync()
			_ = d.Close()
		}

		// Repair via Scrub(true) (open with SuppressSelfHeal so Scrub accounts for all 2 tree + 2 data repairs).
		devsRW, err := OpenDevices(strings.Join(paths, ","), "", false)
		if err != nil {
			t.Fatal(err)
		}
		fsRW, err := OpenMultiWithOptions(devsRW, OpenOptions{SuppressSelfHeal: true})
		if err != nil {
			for _, d := range devsRW {
				_ = d.Close()
			}
			t.Fatal(err)
		}
		rep, err := fsRW.Scrub(true)
		if err != nil {
			t.Fatalf("Scrub(true) on RAID10+RAID1C3: %v", err)
		}
		if rep.TreeErrorsFound < 2 || rep.TreeErrorsRepaired < 2 || rep.DataErrorsFound < 2 || rep.DataErrorsRepaired < 2 || rep.TotalUnrepairable() != 0 {
			t.Fatalf("unexpected RAID10+RAID1C3 repair report: %+v", rep)
		}
		rep2, err := fsRW.Scrub(false)
		if err != nil || rep2.TotalErrors() != 0 {
			t.Fatalf("expected 0 errors after repair, got %+v err=%v", rep2, err)
		}
		closePool(t, fsRW, devsRW)

		verifyMultiDevWSL(t, paths, map[string]string{"/r10.bin": sha256Hex(payload)}, true, false)
	})
}

func TestPhase5BalanceProfileConversions(t *testing.T) {
	bigPayload := deterministicPayload("bal_big_224k", 224*1024)
	var compBuf bytes.Buffer
	for i := 0; compBuf.Len() < 160*1024; i++ {
		fmt.Fprintf(&compBuf, "BALANCE_ZSTD_LINE_%05d_BBBBBBBBBBBBBBBBBBBBBBBBBBBBBB\n", i)
	}
	compPayload := compBuf.Bytes()[:160*1024]

	// 1. 2-disk RAID0 -> RAID1 -> RAID0 with compressed, reflink, and RO+RW snapshots!
	t.Run("2dev_raid0_to_raid1_to_raid0", func(t *testing.T) {
		dir := t.TempDir()
		paths := mkfsMultiDevWSL(t, dir, 2, 256, "-d raid0 -m raid1")

		fs, devs := openPool(t, paths, false)
		if err := fs.WriteFile("/big.bin", bigPayload, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFileWithOptions("/comp.bin", compPayload, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
			t.Fatal(err)
		}
		if err := fs.CloneFile("/big.bin", "/clone.bin"); err != nil {
			t.Fatal(err)
		}
		if _, err := fs.SubvolCreate("/sv"); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFile("/sv/f.bin", bigPayload[:80*1024], 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := fs.SubvolSnapshot("/sv", "/sv_ro", true); err != nil {
			t.Fatal(err)
		}

		// Convert DATA: RAID0 -> RAID1
		rep1, err := fs.Balance(BalanceOptions{HasDataConvert: true, DataProfile: BlockGroupRAID1})
		if err != nil {
			t.Fatalf("Balance raid0->raid1: %v", err)
		}
		if rep1.DataChunksRelocated < 1 || rep1.ChunksRemoved < 1 {
			t.Fatalf("unexpected balance report: %+v", rep1)
		}
		for _, c := range fs.Chunks() {
			if c.Type&BlockGroupData != 0 && (c.Type&BlockGroupProfileMask) != BlockGroupRAID1 {
				t.Fatalf("expected all DATA chunks to be RAID1, found %s", BlockGroupFlagsString(c.Type))
			}
		}
		closePool(t, fs, devs)

		expected := map[string]string{
			"/big.bin":   sha256Hex(bigPayload),
			"/comp.bin":  sha256Hex(compPayload),
			"/clone.bin": sha256Hex(bigPayload),
			"/sv/f.bin":  sha256Hex(bigPayload[:80*1024]),
			"/sv_ro/f.bin": sha256Hex(bigPayload[:80*1024]),
		}
		verifyMultiDevWSL(t, paths, expected, true, false)

		// Convert DATA back: RAID1 -> RAID0
		fs2, devs2 := openPool(t, paths, false)
		rep2, err := fs2.Balance(BalanceOptions{HasDataConvert: true, DataProfile: BlockGroupRAID0})
		if err != nil {
			t.Fatalf("Balance raid1->raid0: %v", err)
		}
		if rep2.DataChunksRelocated < 1 || rep2.ChunksRemoved < 1 {
			t.Fatalf("unexpected raid1->raid0 report: %+v", rep2)
		}
		for _, c := range fs2.Chunks() {
			if c.Type&BlockGroupData != 0 && (c.Type&BlockGroupProfileMask) != BlockGroupRAID0 {
				t.Fatalf("expected all DATA chunks to be RAID0, found %s", BlockGroupFlagsString(c.Type))
			}
		}
		closePool(t, fs2, devs2)
		verifyMultiDevWSL(t, paths, expected, true, true)
	})

	// 2. 4-disk RAID1+RAID1 -> DATA RAID10 + METADATA RAID1C3!
	t.Run("4dev_raid1_to_raid10_and_meta_raid1c3", func(t *testing.T) {
		dir := t.TempDir()
		paths := mkfsMultiDevWSL(t, dir, 4, 256, "-d raid1 -m raid1")

		fs, devs := openPool(t, paths, false)
		if err := fs.WriteFile("/big.bin", bigPayload, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFileWithOptions("/comp.bin", compPayload, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
			t.Fatal(err)
		}
		if err := fs.CloneFile("/comp.bin", "/comp_clone.bin"); err != nil {
			t.Fatal(err)
		}

		rep, err := fs.Balance(BalanceOptions{
			HasDataConvert: true, DataProfile: BlockGroupRAID10,
			HasMetaConvert: true, MetaProfile: BlockGroupRAID1C3,
		})
		if err != nil {
			t.Fatalf("Balance 4dev raid1->raid10+raid1c3: %v", err)
		}
		if rep.DataChunksRelocated < 1 || rep.MetaChunksRelocated < 1 {
			t.Fatalf("unexpected 4dev balance report: %+v", rep)
		}
		for _, c := range fs.Chunks() {
			if c.Type&BlockGroupData != 0 && (c.Type&BlockGroupProfileMask) != BlockGroupRAID10 {
				t.Fatalf("expected DATA=RAID10, got %s", BlockGroupFlagsString(c.Type))
			}
			if c.Type&BlockGroupMetadata != 0 && (c.Type&BlockGroupProfileMask) != BlockGroupRAID1C3 {
				t.Fatalf("expected METADATA=RAID1C3, got %s", BlockGroupFlagsString(c.Type))
			}
		}
		if fs.Superblock().IncompatFlags&IncompatRAID1C34 == 0 {
			t.Fatalf("expected IncompatRAID1C34 flag set after converting metadata to RAID1C3")
		}
		closePool(t, fs, devs)

		expected := map[string]string{
			"/big.bin":        sha256Hex(bigPayload),
			"/comp.bin":       sha256Hex(compPayload),
			"/comp_clone.bin": sha256Hex(compPayload),
		}
		verifyMultiDevWSL(t, paths, expected, true, true)
	})

	// 3. Verify -dusage filter: high usage threshold relocates, 0% threshold skips non-empty BG.
	t.Run("dusage_filter", func(t *testing.T) {
		dir := t.TempDir()
		paths := mkfsMultiDevWSL(t, dir, 2, 192, "-d raid1 -m raid1")
		fs, devs := openPool(t, paths, false)
		// Write ~2 MiB so DATA BG usage is > 1% (< 50%).
		if err := fs.WriteFile("/u.bin", deterministicPayload("dusage_2m", 2*1024*1024), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}
		repSkip, err := fs.Balance(BalanceOptions{HasDataUsage: true, DataUsageMax: 0})
		if err != nil {
			t.Fatal(err)
		}
		if repSkip.DataChunksRelocated != 0 {
			t.Fatalf("expected 0 DATA chunks relocated with -dusage 0 on non-empty chunk, got %+v", repSkip)
		}
		repDefrag, err := fs.Balance(BalanceOptions{HasDataUsage: true, DataUsageMax: 50})
		if err != nil {
			t.Fatal(err)
		}
		if repDefrag.DataChunksRelocated < 1 {
			t.Fatalf("expected >=1 DATA chunk relocated with -dusage 50, got %+v", repDefrag)
		}
		closePool(t, fs, devs)
		verifyMultiDevWSL(t, paths, map[string]string{"/u.bin": sha256Hex(deterministicPayload("dusage_2m", 2*1024*1024))}, true, false)
	})
}

func TestPhase5DiscardAndOnlineDiscard(t *testing.T) {
	dir := t.TempDir()
	paths := mkfsMultiDevWSL(t, dir, 2, 192, "-d raid1 -m raid1")

	keepPayload := deterministicPayload("discard_keep", 128*1024)
	dropPayload := deterministicPayload("discard_drop_2m", 2*1024*1024)

	fs, devs := openPool(t, paths, false)
	fs.SetDiscard(true) // exercises online discard on commit too
	if err := fs.WriteFile("/keep.bin", keepPayload, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/drop.bin", dropPayload, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if err := fs.Remove("/drop.bin"); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	rep, err := fs.Discard()
	if err != nil {
		t.Fatalf("fs.Discard: %v", err)
	}
	if rep.DevicesProcessed != 2 || rep.RangesDiscarded == 0 || rep.BytesDiscarded == 0 {
		t.Fatalf("unexpected discard report: %+v", rep)
	}
	closePool(t, fs, devs)

	verifyMultiDevWSL(t, paths, map[string]string{"/keep.bin": sha256Hex(keepPayload)}, true, true)
}
