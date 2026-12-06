package btrfs

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

func TestPhase6MixedBGAndDefaultSubvol(t *testing.T) {
	dir := t.TempDir()
	imgPath := filepath.Join(dir, "mixed.img")
	wslImg := winToWSLPath(t, imgPath)

	// Create real Linux mkfs.btrfs -M (mixed-bg: nodesize == sectorsize == 4096)
	runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p6-mix-$$
mkdir -p "$WORK"; trap 'rm -rf "$WORK"' EXIT
truncate -s 64M "$WORK/mix.img"
mkfs.btrfs -q -f -M "$WORK/mix.img"
cp "$WORK/mix.img" '%s'
`, wslImg))

	big := deterministicPayload("p6_mixed_big", 300*1024)
	var compBuf bytes.Buffer
	for i := 0; compBuf.Len() < 160*1024; i++ {
		fmt.Fprintf(&compBuf, "MIXED_BG_ZSTD_LINE_%05d_MMMMMMMMMMMMMMMMMMMMMMMMMMMM\n", i)
	}
	comp := compBuf.Bytes()[:160*1024]

	dev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatal(err)
	}
	fs, err := Open(dev)
	if err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	if fs.Superblock().IncompatFlags&IncompatMixedGroups == 0 {
		t.Fatalf("expected IncompatMixedGroups on mixed-bg image")
	}
	if fs.Superblock().NodeSize != 4096 {
		t.Fatalf("expected nodesize=4096 on mixed-bg, got %d", fs.Superblock().NodeSize)
	}

	// Write files + allocate dynamic mixed chunk (write > 8 MiB of data so a new mixed chunk is created!).
	big8M := deterministicPayload("p6_mixed_8m", 8*1024*1024)
	if err := fs.WriteFile("/root_big.bin", big8M, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFileWithOptions("/root_comp.bin", comp, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
		t.Fatal(err)
	}
	svID, err := fs.SubvolCreate("/def_sv")
	if err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/def_sv/hello.bin", big, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.SubvolSnapshot("/def_sv", "/def_sv_snap", true); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.SetDefaultSubvol("/def_sv"); err != nil {
		t.Fatalf("SetDefaultSubvol: %v", err)
	}
	if fs.DefaultSubvolID() != svID {
		t.Fatalf("DefaultSubvolID = %d, want %d", fs.DefaultSubvolID(), svID)
	}
	if rep, err := fs.Scrub(false); err != nil || rep.TotalErrors() != 0 {
		t.Fatalf("mixed-bg scrub failed: rep=%+v err=%v", rep, err)
	}
	if err := fs.Close(); err != nil {
		t.Fatal(err)
	}
	_ = dev.Close()

	// On non-root Linux runners, still run unprivileged native btrfs check before skipping root-only loop mount.
	if runtime.GOOS == "linux" && !hasLinuxKernelMount() {
		runBtrfsCheckNative(t, imgPath)
		return
	}

	// Verify via Linux 6.18: btrfs check (0 errors), btrfs subvolume get-default == svID,
	// default mount shows hello.bin directly at mount root!
	out := runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p6-mix-chk-$$
mkdir -p "$WORK/mnt"
cleanup() { umount "$WORK/mnt" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
cp '%s' "$WORK/mix.img"
btrfs check --readonly --check-data-csum "$WORK/mix.img"
mount -o loop,ro "$WORK/mix.img" "$WORK/mnt"
DEF=$(btrfs subvolume get-default "$WORK/mnt")
echo "DEFAULT=$DEF"
SHA=$(sha256sum "$WORK/mnt/hello.bin" | awk '{print $1}')
echo "HELLO_SHA=$SHA"
umount "$WORK/mnt"
mount -o loop,rw,subvolid=5 "$WORK/mix.img" "$WORK/mnt"
SHA8=$(sha256sum "$WORK/mnt/root_big.bin" | awk '{print $1}')
SHAC=$(sha256sum "$WORK/mnt/root_comp.bin" | awk '{print $1}')
echo "ROOT8_SHA=$SHA8"
echo "ROOTC_SHA=$SHAC"
dd if=/dev/urandom of="$WORK/mnt/linux_mix_probe.bin" bs=4096 count=16 status=none
sync
umount "$WORK/mnt"
btrfs check --readonly --check-data-csum "$WORK/mix.img"
`, wslImg))

	if !strings.Contains(out, fmt.Sprintf("ID %d ", svID)) {
		t.Fatalf("expected Linux get-default ID %d, got:\n%s", svID, out)
	}
	if !strings.Contains(out, "HELLO_SHA="+sha256Hex(big)) ||
		!strings.Contains(out, "ROOT8_SHA="+sha256Hex(big8M)) ||
		!strings.Contains(out, "ROOTC_SHA="+sha256Hex(comp)) {
		t.Fatalf("SHA256 mismatch in Linux mount of mixed-bg:\n%s", out)
	}
}

func TestPhase6FsVerityEnableMeasureAndTamperDetect(t *testing.T) {
	imgPath := copyFixture(t, "rw_base_default.img")
	dev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatal(err)
	}
	fs, err := Open(dev)
	if err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}

	// Test 3 sizes: empty (0B), single-block (2500B), multi-level Merkle tree (600 KiB = 150 blocks -> 2 levels!).
	emptyData := []byte{}
	smallData := deterministicPayload("verity_small", 2500)
	multiData := deterministicPayload("verity_multi_600k", 600*1024)

	if err := fs.WriteFile("/v_empty.bin", emptyData, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/v_small.bin", smallData, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/v_multi.bin", multiData, 0o644); err != nil {
		t.Fatal(err)
	}

	dEmpty, err := fs.EnableVerity("/v_empty.bin")
	if err != nil {
		t.Fatal(err)
	}
	dSmall, err := fs.EnableVerity("/v_small.bin")
	if err != nil {
		t.Fatal(err)
	}
	dMulti, err := fs.EnableVerity("/v_multi.bin")
	if err != nil {
		t.Fatal(err)
	}

	// Verify MeasureVerity and normal ReadFile succeed on all 3 files.
	for _, tc := range []struct {
		p      string
		digest string
		data   []byte
	}{
		{"/v_empty.bin", dEmpty, emptyData},
		{"/v_small.bin", dSmall, smallData},
		{"/v_multi.bin", dMulti, multiData},
	} {
		m, err := fs.MeasureVerity(tc.p)
		if err != nil || m != tc.digest {
			t.Fatalf("MeasureVerity(%s): got %q err=%v want %q", tc.p, m, err, tc.digest)
		}
		got, err := fs.ReadFile(tc.p)
		if err != nil || !bytes.Equal(got, tc.data) {
			t.Fatalf("ReadFile(%s) on verity file failed: err=%v", tc.p, err)
		}
	}

	// Verify writes & truncates are strictly rejected on verity files!
	if err := fs.WriteFile("/v_multi.bin", []byte("hack"), 0o644); !errors.Is(err, ErrReadOnlyFS) {
		t.Fatalf("expected ErrReadOnlyFS on WriteFile to verity file, got %v", err)
	}
	if _, err := fs.WriteAt("/v_multi.bin", []byte("hack"), 0); !errors.Is(err, ErrReadOnlyFS) {
		t.Fatalf("expected ErrReadOnlyFS on WriteAt to verity file, got %v", err)
	}
	if err := fs.Truncate("/v_multi.bin", 100); !errors.Is(err, ErrReadOnlyFS) {
		t.Fatalf("expected ErrReadOnlyFS on Truncate to verity file, got %v", err)
	}

	// Capture physical location of /v_multi.bin first data extent for tamper test after oracle check.
	exts, err := fs.FileExtents("/v_multi.bin")
	if err != nil || len(exts) == 0 {
		t.Fatal(err)
	}
	segs, err := fs.chunks.MapSegments(exts[0].DiskBytenr, 4096)
	if err != nil || len(segs) == 0 {
		t.Fatal(err)
	}
	tamperOff := segs[0].Targets[0].Offset

	if err := fs.Close(); err != nil {
		t.Fatal(err)
	}
	_ = dev.Close()

	// Cross-verify fs-verity digests against independent Python Linux fsverity reference + btrfs check (0 errors)!
	tmpMulti := filepath.Join(t.TempDir(), "multi.bin")
	if err := os.WriteFile(tmpMulti, multiData, 0o600); err != nil {
		t.Fatal(err)
	}
	out := runWSLBash(t, fmt.Sprintf(`set -euo pipefail
cp '%s' /tmp/go-p6-ver-$$.img
trap 'rm -f /tmp/go-p6-ver-$$.img' EXIT
btrfs check --readonly --check-data-csum /tmp/go-p6-ver-$$.img
python3 - '%s' << 'PY'
import hashlib, struct, sys

def fsverity_digest(data: bytes) -> str:
    bs = 4096
    n = len(data)
    if n == 0:
        root = b"\x00" * 32
    else:
        num = (n + bs - 1) // bs
        digs = []
        for i in range(num):
            blk = data[i*bs:(i+1)*bs]
            if len(blk) < bs:
                blk += b"\x00" * (bs - len(blk))
            digs.append(hashlib.sha256(blk).digest())
        if len(digs) == 1:
            root = digs[0]
        else:
            while True:
                hpb = bs // 32
                nb = (len(digs) + hpb - 1) // hpb
                next_digs = []
                for b in range(nb):
                    raw = b"".join(digs[b*hpb:(b+1)*hpb])
                    raw += b"\x00" * (bs - len(raw))
                    next_digs.append(hashlib.sha256(raw).digest())
                if nb == 1:
                    root = next_digs[0]
                    break
                digs = next_digs
    desc = struct.pack("<BBBBIQ", 1, 1, 12, 0, 0, n) + root + b"\x00"*(256 - 16 - 32)
    return "sha256:" + hashlib.sha256(desc).hexdigest()

print("PY_EMPTY=" + fsverity_digest(b""))
print("PY_MULTI=" + fsverity_digest(open(sys.argv[1], "rb").read()))
PY
`, winToWSLPath(t, imgPath), winToWSLPath(t, tmpMulti)))

	if !strings.Contains(out, "PY_EMPTY="+dEmpty) || !strings.Contains(out, "PY_MULTI="+dMulti) {
		t.Fatalf("fs-verity digest mismatch vs Python Linux reference!\nwant empty=%s multi=%s\ngot:\n%s", dEmpty, dMulti, out)
	}

	// Tamper 1 byte in /v_multi.bin data on disk -> even if CSUM were bypassed, ReadFile & MeasureVerity MUST reject!
	rawDev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatal(err)
	}
	var b1 [1]byte
	_, _ = rawDev.ReadAt(b1[:], tamperOff+17)
	b1[0] ^= 0xFF
	_, _ = rawDev.WriteAt(b1[:], tamperOff+17)
	_ = rawDev.Sync()
	_ = rawDev.Close()

	roDev, err := blockdev.Open(imgPath, true)
	if err != nil {
		t.Fatal(err)
	}
	fsRO, err := Open(roDev)
	if err != nil {
		_ = roDev.Close()
		t.Fatal(err)
	}
	if _, err := fsRO.MeasureVerity("/v_multi.bin"); err == nil {
		t.Fatalf("expected tamper error from MeasureVerity after corrupting data byte")
	}
	if _, err := fsRO.ReadFile("/v_multi.bin"); err == nil {
		t.Fatalf("expected tamper error from ReadFile after corrupting data byte")
	}
	_ = fsRO.Close()
	_ = roDev.Close()
}

func TestPhase6SimpleQuotaReadWriteEnableAndLimit(t *testing.T) {
	// Part A: Native Linux mkfs.btrfs -O squota -> Go writes + snapshot -> Linux btrfs check [7/7] 0 errors!
	t.Run("linux_mkfs_squota_interop", func(t *testing.T) {
		dir := t.TempDir()
		imgPath := filepath.Join(dir, "squota.img")
		wslImg := winToWSLPath(t, imgPath)

		runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p6-sq-$$
mkdir -p "$WORK"; trap 'rm -rf "$WORK"' EXIT
truncate -s 128M "$WORK/sq.img"
mkfs.btrfs -q -f -O squota "$WORK/sq.img"
cp "$WORK/sq.img" '%s'
`, wslImg))

		dev, err := blockdev.Open(imgPath, false)
		if err != nil {
			t.Fatal(err)
		}
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		rep0, err := fs.QuotaShow()
		if err != nil || !rep0.Enabled || !rep0.SimpleMode {
			t.Fatalf("expected simple quota enabled on -O squota image, got %+v err=%v", rep0, err)
		}

		if err := fs.WriteFile("/root_a.bin", deterministicPayload("sq_a", 64*1024), 0o644); err != nil {
			t.Fatal(err)
		}
		svID, err := fs.SubvolCreate("/sv_q")
		if err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFile("/sv_q/data.bin", deterministicPayload("sq_sv", 32*1024), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := fs.SubvolSnapshot("/sv_q", "/sv_q_snap", true); err != nil {
			t.Fatal(err)
		}
		// Set 200 KiB limit on /sv_q -> writing 256 KiB MUST fail with ErrNoSpace!
		if _, err := fs.QuotaSetLimit("/sv_q", 200*1024, false, 0); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFile("/sv_q/too_big.bin", deterministicPayload("sq_big", 256*1024), 0o644); !errors.Is(err, ErrNoSpace) {
			t.Fatalf("expected ErrNoSpace when exceeding squota limit on sv %d, got %v", svID, err)
		}
		// Writing 64 KiB within limit MUST succeed!
		if err := fs.WriteFile("/sv_q/fits.bin", deterministicPayload("sq_fits", 64*1024), 0o644); err != nil {
			t.Fatalf("expected 64 KiB write within 200 KiB limit to succeed, got %v", err)
		}
		if err := fs.Close(); err != nil {
			t.Fatal(err)
		}
		_ = dev.Close()

		// On non-root Linux runners, run unprivileged native btrfs check (step number is [7/7] in <=6.9 and [8/8] in 6.10+).
		if runtime.GOOS == "linux" && !hasLinuxKernelMount() {
			out := runBtrfsCheckNative(t, imgPath)
			if !strings.Contains(out, "checking quota groups") || strings.Contains(out, "checking quota groups skipped") {
				t.Fatalf("expected btrfs check checking quota groups to run, got:\n%s", out)
			}
			return
		}

		// Verify with Linux btrfs check checking quota groups == 0 errors + qgroup show!
		out := runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p6-sqchk-$$
mkdir -p "$WORK/mnt"
cleanup() { umount "$WORK/mnt" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
cp '%s' "$WORK/sq.img"
btrfs check --readonly --check-data-csum "$WORK/sq.img"
mount -o loop,ro "$WORK/sq.img" "$WORK/mnt"
btrfs qgroup show -re "$WORK/mnt"
umount "$WORK/mnt"
`, wslImg))
		if !strings.Contains(out, "checking quota groups") || strings.Contains(out, "checking quota groups skipped") {
			t.Fatalf("expected btrfs check checking quota groups to run, got:\n%s", out)
		}
	})

	// Part B: Enable simple quota on an existing regular volume (quota enable -simple) + limit enforcement!
	t.Run("late_quota_enable_simple", func(t *testing.T) {
		imgPath := copyFixture(t, "rw_base_default.img")
		dev, err := blockdev.Open(imgPath, false)
		if err != nil {
			t.Fatal(err)
		}
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		if err := fs.QuotaEnable(true); err != nil {
			t.Fatalf("QuotaEnable(true): %v", err)
		}
		if _, err := fs.SubvolCreate("/limited"); err != nil {
			t.Fatal(err)
		}
		if _, err := fs.QuotaSetLimit("/limited", 128*1024, true, 128*1024); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFile("/limited/ok.bin", deterministicPayload("ok", 32*1024), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFile("/limited/over.bin", deterministicPayload("over", 128*1024), 0o644); !errors.Is(err, ErrNoSpace) {
			t.Fatalf("expected ErrNoSpace over quota limit, got %v", err)
		}
		if err := fs.Close(); err != nil {
			t.Fatal(err)
		}
		_ = dev.Close()

		out := runWSLBash(t, fmt.Sprintf(`set -euo pipefail
cp '%s' /tmp/go-p6-sqlate-$$.img
trap 'rm -f /tmp/go-p6-sqlate-$$.img' EXIT
btrfs check --readonly --check-data-csum /tmp/go-p6-sqlate-$$.img
`, winToWSLPath(t, imgPath)))
		if !strings.Contains(out, "checking quota groups") || strings.Contains(out, "checking quota groups skipped") {
			t.Fatalf("expected checking quota groups on late-enabled squota image, got:\n%s", out)
		}
	})
}

func TestPhase6SendReceiveBidirectionalLinux618(t *testing.T) {
	dir := t.TempDir()

	// Part A: Linux 6.18 btrfs send (v1 full, v1 -p incremental, v2 --compressed-data) -> Go Receive -> Linux verify!
	t.Run("linux_send_to_go_receive", func(t *testing.T) {
		v1Full := filepath.Join(dir, "linux_v1_full.stream")
		v1Inc := filepath.Join(dir, "linux_v1_inc.stream")
		v2Comp := filepath.Join(dir, "linux_v2_comp.stream")
		recvImg := copyFixture(t, "rw_base_default.img")

		out := runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p6-lsend-$$
mkdir -p "$WORK/mnt"
cleanup() { umount "$WORK/mnt" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
truncate -s 128M "$WORK/src.img"
mkfs.btrfs -q -f "$WORK/src.img"
mount -o loop,compress=zstd "$WORK/src.img" "$WORK/mnt"
btrfs subvolume create "$WORK/mnt/base" >/dev/null
mkdir -p "$WORK/mnt/base/sub"
python3 -c "open('$WORK/mnt/base/comp.bin','wb').write(b'LINUX_SEND_ZSTD_BLOCK_' * 4096)"
dd if=/dev/urandom of="$WORK/mnt/base/sub/rand.bin" bs=4096 count=12 status=none
ln "$WORK/mnt/base/sub/rand.bin" "$WORK/mnt/base/sub/rand_hl.bin"
ln -s sub/rand.bin "$WORK/mnt/base/sym.lnk"
setfattr -n user.origin -v "linux-6.18" "$WORK/mnt/base/comp.bin"
btrfs subvolume snapshot -r "$WORK/mnt/base" "$WORK/mnt/snap1" >/dev/null

# Mutate base for incremental snap2
echo "added-in-snap2" > "$WORK/mnt/base/sub/added.txt"
rm -f "$WORK/mnt/base/sub/rand_hl.bin"
setfattr -n user.origin -v "linux-6.18-v2" "$WORK/mnt/base/comp.bin"
btrfs subvolume snapshot -r "$WORK/mnt/base" "$WORK/mnt/snap2" >/dev/null

btrfs send -q "$WORK/mnt/snap1" -f '%s'
btrfs send -q -p "$WORK/mnt/snap1" "$WORK/mnt/snap2" -f '%s'
btrfs send -q --proto 2 --compressed-data "$WORK/mnt/snap1" -f '%s'

echo "COMP_SHA=$(sha256sum "$WORK/mnt/snap1/comp.bin" | awk '{print $1}')"
echo "RAND_SHA=$(sha256sum "$WORK/mnt/snap1/sub/rand.bin" | awk '{print $1}')"
echo "ADDED_SHA=$(sha256sum "$WORK/mnt/snap2/sub/added.txt" | awk '{print $1}')"
umount "$WORK/mnt"
`, winToWSLPath(t, v1Full), winToWSLPath(t, v1Inc), winToWSLPath(t, v2Comp)))

		var compSha, randSha, addedSha string
		for _, line := range strings.Split(out, "\n") {
			line = strings.TrimSpace(line)
			if strings.HasPrefix(line, "COMP_SHA=") {
				compSha = strings.TrimPrefix(line, "COMP_SHA=")
			} else if strings.HasPrefix(line, "RAND_SHA=") {
				randSha = strings.TrimPrefix(line, "RAND_SHA=")
			} else if strings.HasPrefix(line, "ADDED_SHA=") {
				addedSha = strings.TrimPrefix(line, "ADDED_SHA=")
			}
		}

		dev, err := blockdev.Open(recvImg, false)
		if err != nil {
			t.Fatal(err)
		}
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		if err := fs.Mkdir("/v1_recv", 0o755); err != nil {
			t.Fatal(err)
		}
		if err := fs.Mkdir("/v2_recv", 0o755); err != nil {
			t.Fatal(err)
		}

		recvFile := func(targetDir, streamPath string) {
			f, err := os.Open(streamPath)
			if err != nil {
				t.Fatal(err)
			}
			defer f.Close()
			if _, err := fs.Receive(targetDir, f); err != nil {
				t.Fatalf("fs.Receive(%s, %s): %v", targetDir, filepath.Base(streamPath), err)
			}
		}
		recvFile("/v1_recv", v1Full)
		recvFile("/v1_recv", v1Inc)
		recvFile("/v2_recv", v2Comp)

		if err := fs.Close(); err != nil {
			t.Fatal(err)
		}
		_ = dev.Close()

		// Verify received subvolumes in WSL2 Linux 6.18!
		runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p6-lrecvchk-$$
mkdir -p "$WORK/mnt"
cleanup() { umount "$WORK/mnt" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
cp '%s' "$WORK/recv.img"
btrfs check --readonly --check-data-csum "$WORK/recv.img"
mount -o loop,ro "$WORK/recv.img" "$WORK/mnt"
test "$(sha256sum "$WORK/mnt/v1_recv/snap1/comp.bin" | awk '{print $1}')" = "%s"
test "$(sha256sum "$WORK/mnt/v1_recv/snap1/sub/rand.bin" | awk '{print $1}')" = "%s"
test "$(sha256sum "$WORK/mnt/v1_recv/snap1/sub/rand_hl.bin" | awk '{print $1}')" = "%s"
test "$(readlink "$WORK/mnt/v1_recv/snap1/sym.lnk")" = "sub/rand.bin"
test "$(getfattr --only-values -n user.origin "$WORK/mnt/v1_recv/snap1/comp.bin")" = "linux-6.18"
test "$(sha256sum "$WORK/mnt/v1_recv/snap2/sub/added.txt" | awk '{print $1}')" = "%s"
test ! -e "$WORK/mnt/v1_recv/snap2/sub/rand_hl.bin"
test "$(getfattr --only-values -n user.origin "$WORK/mnt/v1_recv/snap2/comp.bin")" = "linux-6.18-v2"
test "$(sha256sum "$WORK/mnt/v2_recv/snap1/comp.bin" | awk '{print $1}')" = "%s"
umount "$WORK/mnt"
`, winToWSLPath(t, recvImg), compSha, randSha, randSha, addedSha, compSha))
	})

	// Part B: Go Send (v1 full, v1 -p incremental, v2 -compressed) -> Linux 6.18 btrfs receive -> verify!
	t.Run("go_send_to_linux_receive", func(t *testing.T) {
		srcImg := copyFixture(t, "rw_base_default.img")
		goV1Full := filepath.Join(dir, "go_v1_full.stream")
		goV1Inc := filepath.Join(dir, "go_v1_inc.stream")
		goV2Comp := filepath.Join(dir, "go_v2_comp.stream")

		var compBuf bytes.Buffer
		for i := 0; compBuf.Len() < 160*1024; i++ {
			fmt.Fprintf(&compBuf, "GO_SEND_ZSTD_LINE_%06d_GGGGGGGGGGGGGGGGGGGGGGGGGGGG\n", i)
		}
		compData := compBuf.Bytes()[:160*1024]
		randData := deterministicPayload("go_send_rand", 40*1024)
		incData := []byte("incremental-from-go-v1\n")

		dev, err := blockdev.Open(srcImg, false)
		if err != nil {
			t.Fatal(err)
		}
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		if _, err := fs.SubvolCreate("/work"); err != nil {
			t.Fatal(err)
		}
		if err := fs.Mkdir("/work/d", 0o755); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFileWithOptions("/work/comp.bin", compData, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
			t.Fatal(err)
		}
		if err := fs.CloneFile("/work/comp.bin", "/work/comp_clone.bin"); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFile("/work/d/raw.bin", randData, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Link("/work/d/raw.bin", "/work/d/raw_hl.bin"); err != nil {
			t.Fatal(err)
		}
		if err := fs.Symlink("d/raw.bin", "/work/link.sym"); err != nil {
			t.Fatal(err)
		}
		if err := fs.SetXattr("/work/comp.bin", "user.sender", []byte("go-btrfs")); err != nil {
			t.Fatal(err)
		}
		if _, err := fs.SubvolSnapshot("/work", "/g1", true); err != nil {
			t.Fatal(err)
		}
		// Mutate /work for incremental snapshot /g2
		if err := fs.WriteFile("/work/d/inc.txt", incData, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Remove("/work/d/raw_hl.bin"); err != nil {
			t.Fatal(err)
		}
		if err := fs.SetXattr("/work/comp.bin", "user.sender", []byte("go-btrfs-v2")); err != nil {
			t.Fatal(err)
		}
		if _, err := fs.SubvolSnapshot("/work", "/g2", true); err != nil {
			t.Fatal(err)
		}

		writeStream := func(outPath, svPath string, opts SendOptions) {
			f, err := os.Create(outPath)
			if err != nil {
				t.Fatal(err)
			}
			if err := fs.Send(svPath, f, opts); err != nil {
				_ = f.Close()
				t.Fatalf("fs.Send(%s): %v", svPath, err)
			}
			if err := f.Close(); err != nil {
				t.Fatal(err)
			}
		}
		writeStream(goV1Full, "/g1", SendOptions{Proto: 1})
		writeStream(goV1Inc, "/g2", SendOptions{ParentPath: "/g1", Proto: 1})
		writeStream(goV2Comp, "/g1", SendOptions{Proto: 2, Compressed: true})

		if err := fs.Close(); err != nil {
			t.Fatal(err)
		}
		_ = dev.Close()

		// Receive ALL 3 Go-generated streams using REAL Linux 6.18 `btrfs receive`!
		runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p6-greceiv-$$
mkdir -p "$WORK/mnt"
cleanup() { umount "$WORK/mnt" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
truncate -s 128M "$WORK/dst.img"
mkfs.btrfs -q -f "$WORK/dst.img"
mount -o loop "$WORK/dst.img" "$WORK/mnt"
mkdir -p "$WORK/mnt/r1" "$WORK/mnt/r2"
btrfs receive -q "$WORK/mnt/r1" -f '%s'
btrfs receive -q "$WORK/mnt/r1" -f '%s'
btrfs receive -q "$WORK/mnt/r2" -f '%s'

test "$(sha256sum "$WORK/mnt/r1/g1/comp.bin" | awk '{print $1}')" = "%s"
test "$(sha256sum "$WORK/mnt/r1/g1/comp_clone.bin" | awk '{print $1}')" = "%s"
test "$(sha256sum "$WORK/mnt/r1/g1/d/raw.bin" | awk '{print $1}')" = "%s"
test "$(sha256sum "$WORK/mnt/r1/g1/d/raw_hl.bin" | awk '{print $1}')" = "%s"
test "$(readlink "$WORK/mnt/r1/g1/link.sym")" = "d/raw.bin"
test "$(getfattr --only-values -n user.sender "$WORK/mnt/r1/g1/comp.bin")" = "go-btrfs"

test "$(sha256sum "$WORK/mnt/r1/g2/d/inc.txt" | awk '{print $1}')" = "%s"
test ! -e "$WORK/mnt/r1/g2/d/raw_hl.bin"
test "$(getfattr --only-values -n user.sender "$WORK/mnt/r1/g2/comp.bin")" = "go-btrfs-v2"

test "$(sha256sum "$WORK/mnt/r2/g1/comp.bin" | awk '{print $1}')" = "%s"
test "$(sha256sum "$WORK/mnt/r2/g1/comp_clone.bin" | awk '{print $1}')" = "%s"
sync
umount "$WORK/mnt"
btrfs check --readonly --check-data-csum "$WORK/dst.img"
`, winToWSLPath(t, goV1Full), winToWSLPath(t, goV1Inc), winToWSLPath(t, goV2Comp),
			sha256Hex(compData), sha256Hex(compData), sha256Hex(randData), sha256Hex(randData),
			sha256Hex(incData), sha256Hex(compData), sha256Hex(compData)))
	})
}
