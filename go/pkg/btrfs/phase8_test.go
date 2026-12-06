package btrfs

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

func tamperRawTreeNode(t *testing.T, dev blockdev.Device, fs *FS, logical uint64, mutate func(node *TreeNode)) {
	t.Helper()
	nodeSize := int(fs.sb.NodeSize)
	segs, err := fs.chunks.MapSegments(logical, uint64(nodeSize))
	if err != nil || len(segs) != 1 {
		t.Fatalf("MapSegments(0x%x): segs=%d err=%v", logical, len(segs), err)
	}
	raw := make([]byte, nodeSize)
	if _, err := dev.ReadAt(raw, segs[0].Targets[0].Offset); err != nil {
		t.Fatal(err)
	}
	node, err := ParseTreeNode(raw, fs.sb.CsumType, fs.sb.EffectiveMetadataUUID(), logical)
	if err != nil {
		t.Fatal(err)
	}
	mutate(node)
	rebuilt, err := MarshalTreeNode(node, nodeSize, fs.sb.CsumType)
	if err != nil {
		t.Fatal(err)
	}
	for _, tgt := range segs[0].Targets {
		if _, err := dev.WriteAt(rebuilt, tgt.Offset); err != nil {
			t.Fatal(err)
		}
	}
}

func TestPhase8CheckAndRepairAllDimensions(t *testing.T) {
	dir := t.TempDir()
	imgPath := filepath.Join(dir, "check_repair.img")

	opts := DefaultMkfsOptions()
	opts.Label = "p8-check"
	if _, err := PrepareAndFormatPaths([]string{imgPath}, 128*1024*1024, false, false, true, opts); err != nil {
		t.Fatalf("PrepareAndFormatPaths: %v", err)
	}

	payload := deterministicPayload("p8_check_payload", 128*1024)
	var compBuf bytes.Buffer
	for i := 0; compBuf.Len() < 96*1024; i++ {
		fmt.Fprintf(&compBuf, "CHECK_REPAIR_ZSTD_LINE_%05d_ZZZZZZZZZZZZZZZZZZZZ\n", i)
	}
	compData := compBuf.Bytes()[:96*1024]

	dev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatal(err)
	}
	fs, err := Open(dev)
	if err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	if err := fs.Mkdir("/docs", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/docs/data.bin", payload, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFileWithOptions("/docs/comp.bin", compData, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.SubvolCreate("/sv1"); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/sv1/item.txt", []byte("subvol-file\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.SubvolSnapshot("/sv1", "/sv1_snap", true); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Clean check MUST report 0 errors.
	cleanRep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil {
		t.Fatalf("clean Check failed: %v", err)
	}
	if cleanRep.Errors != 0 || cleanRep.Remaining != 0 {
		t.Fatalf("expected 0 errors on clean volume, got %+v", cleanRep)
	}

	// Capture locations before closing for surgical multi-dimension corruption injection.
	sbCopy := fs.Superblock()
	fsRootBytenr := fs.subvols[FSTreeObjectID].Bytenr
	extRootBytenr := fs.extentRoot.Bytenr
	chunkRootBytenr := sbCopy.ChunkRoot
	fstRootBytenr := fs.freeSpaceRoot.Bytenr

	// 1. Corrupt backup superblock at 64 MiB (0x4000000).
	var badSB [64]byte
	for i := range badSB {
		badSB[i] = 0xAA
	}
	if _, err := dev.WriteAt(badSB[:], SuperblockOffset1); err != nil {
		t.Fatal(err)
	}

	// 2. Tamper DEV_ITEM.BytesUsed in CHUNK_TREE.
	tamperRawTreeNode(t, dev, fs, chunkRootBytenr, func(n *TreeNode) {
		for i := range n.Items {
			if n.Items[i].Key.Type == DevItemKey {
				di, err := ParseDevItem(n.Items[i].Data)
				if err == nil {
					di.BytesUsed += 4 * 1024 * 1024
					PutDevItem(n.Items[i].Data, di)
					break
				}
			}
		}
	})

	// 3. Tamper a BLOCK_GROUP_ITEM.Used in EXTENT_TREE.
	tamperRawTreeNode(t, dev, fs, extRootBytenr, func(n *TreeNode) {
		for i := range n.Items {
			if n.Items[i].Key.Type == BlockGroupItemKey {
				bg, err := ParseBlockGroupItem(n.Items[i].Key, n.Items[i].Data)
				if err == nil {
					bg.Used += 8192
					n.Items[i].Data = MarshalBlockGroupItem(bg)
					break
				}
			}
		}
	})

	// 4. Tamper FREE_SPACE_INFO.ExtentCount in FREE_SPACE_TREE.
	tamperRawTreeNode(t, dev, fs, fstRootBytenr, func(n *TreeNode) {
		for i := range n.Items {
			if n.Items[i].Key.Type == FreeSpaceInfoKey && len(n.Items[i].Data) >= 4 {
				cnt := binary.LittleEndian.Uint32(n.Items[i].Data[0:4])
				binary.LittleEndian.PutUint32(n.Items[i].Data[0:4], cnt+7)
				break
			}
		}
	})

	// 5. Tamper inode.NLink, inode.NBytes (regular file), and dir inode.Size in FS_TREE.
	tamperRawTreeNode(t, dev, fs, fsRootBytenr, func(n *TreeNode) {
		fixedDir := false
		fixedReg := false
		for i := range n.Items {
			if n.Items[i].Key.Type != InodeItemKey {
				continue
			}
			in, err := ParseInodeItem(n.Items[i].Data)
			if err != nil {
				continue
			}
			if in.IsDir() && !fixedDir {
				in.Size += 10
				n.Items[i].Data = MarshalInodeItem(in)
				fixedDir = true
			} else if in.IsRegular() && !fixedReg {
				in.NLink += 3
				in.NBytes += 4096
				n.Items[i].Data = MarshalInodeItem(in)
				fixedReg = true
			}
		}
	})

	// 6. Tamper primary superblock BytesUsed AND corrupt ONE mirror of DUP ROOT_TREE block!
	sbCopy.BytesUsed += 16384
	rawPrimarySB, err := sbCopy.Marshal(SuperblockOffset0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := dev.WriteAt(rawPrimarySB, SuperblockOffset0); err != nil {
		t.Fatal(err)
	}
	rootSegs, err := fs.chunks.MapSegments(sbCopy.Root, uint64(sbCopy.NodeSize))
	if err != nil || len(rootSegs) != 1 || len(rootSegs[0].Targets) < 2 {
		t.Fatalf("expected DUP ROOT_TREE with 2 mirrors")
	}
	// Corrupt mirror 1 of ROOT_TREE (leaving mirror 0 intact!).
	var junk [128]byte
	for i := range junk {
		junk[i] = 0x55
	}
	if _, err := dev.WriteAt(junk[:], rootSegs[0].Targets[1].Offset+64); err != nil {
		t.Fatal(err)
	}

	_ = dev.Sync()
	_ = fs.Close()
	_ = dev.Close()

	// Step A: Offline RO Check MUST detect all injected errors without modifying disk.
	roDev, err := blockdev.Open(imgPath, true)
	if err != nil {
		t.Fatal(err)
	}
	fsRO, err := OpenMultiWithOptions([]blockdev.Device{roDev}, OpenOptions{SuppressSelfHeal: true})
	if err != nil {
		_ = roDev.Close()
		t.Fatal(err)
	}
	detRep, err := fsRO.Check(CheckOptions{Repair: false, CheckData: true})
	_ = fsRO.Close()
	_ = roDev.Close()
	if err != nil {
		t.Fatalf("RO Check failed: %v", err)
	}
	if detRep.Errors < 7 || detRep.Remaining != detRep.Errors || detRep.Repaired != 0 {
		t.Fatalf("expected >=7 detected unrepaired errors, got %+v", detRep)
	}
	t.Logf("Detected %d injected errors cleanly across all dimensions", detRep.Errors)

	// Step B: Run Check with Repair=true, CheckData=true -> all errors MUST be repaired!
	rwDev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatal(err)
	}
	fsRW, err := OpenMultiWithOptions([]blockdev.Device{rwDev}, OpenOptions{SuppressSelfHeal: true})
	if err != nil {
		_ = rwDev.Close()
		t.Fatal(err)
	}
	repRep, err := fsRW.Check(CheckOptions{Repair: true, CheckData: true})
	_ = fsRW.Close()
	_ = rwDev.Close()
	if err != nil {
		t.Fatalf("Check -repair failed: %v", err)
	}
	if repRep.Remaining != 0 || repRep.Repaired != repRep.Errors || repRep.Repaired < 7 {
		t.Fatalf("expected all errors repaired (remaining=0), got %+v", repRep)
	}

	// Step C: Re-open RO and verify Check(CheckData: true) now reports 0 errors + data intact!
	roDev2, err := blockdev.Open(imgPath, true)
	if err != nil {
		t.Fatal(err)
	}
	fsRO2, err := OpenMultiWithOptions([]blockdev.Device{roDev2}, OpenOptions{SuppressSelfHeal: true})
	if err != nil {
		_ = roDev2.Close()
		t.Fatal(err)
	}
	postRep, err := fsRO2.Check(CheckOptions{Repair: false, CheckData: true})
	if err != nil {
		t.Fatalf("post-repair Check failed: %v", err)
	}
	if postRep.Errors != 0 || postRep.Remaining != 0 {
		t.Fatalf("expected 0 errors after repair, got %+v", postRep)
	}
	gotData, err := fsRO2.ReadFile("/docs/data.bin")
	if err != nil || !bytes.Equal(gotData, payload) {
		t.Fatalf("data.bin readback mismatch after repair: err=%v", err)
	}
	gotComp, err := fsRO2.ReadFile("/docs/comp.bin")
	if err != nil || !bytes.Equal(gotComp, compData) {
		t.Fatalf("comp.bin readback mismatch after repair: err=%v", err)
	}
	_ = fsRO2.Close()
	_ = roDev2.Close()

	// Step D: Cross-verify repaired image with real Linux btrfs check --readonly --check-data-csum!
	if canRunLinuxBtrfsCheck() {
		verifyMultiDevWSL(t, []string{imgPath}, map[string]string{
			"/docs/data.bin": sha256Hex(payload),
			"/docs/comp.bin": sha256Hex(compData),
			"/sv1/item.txt":  sha256Hex([]byte("subvol-file\n")),
		}, true, true)
	}
}

func TestPhase8BigSectors16KAnd64K(t *testing.T) {
	rawPayload := deterministicPayload("p8_bigsec_raw", 256*1024)
	var compBuf bytes.Buffer
	for i := 0; compBuf.Len() < 256*1024; i++ {
		fmt.Fprintf(&compBuf, "BIGSECTOR_COMPRESS_ROW_%06d_BBBBBBBBBBBBBBBBBBBBBBBBBBBB\n", i)
	}
	compData := compBuf.Bytes()[:256*1024]

	for _, ss := range []uint32{16384, 65536} {
		t.Run(fmt.Sprintf("native_mkfs_s%d", ss), func(t *testing.T) {
			dir := t.TempDir()
			imgPath := filepath.Join(dir, fmt.Sprintf("native_s%d.img", ss))

			opts := DefaultMkfsOptions()
			opts.Label = fmt.Sprintf("sec-%d", ss)
			opts.SectorSize = ss
			opts.NodeSize = ss
			if _, err := PrepareAndFormatPaths([]string{imgPath}, 128*1024*1024, false, false, true, opts); err != nil {
				t.Fatalf("PrepareAndFormatPaths(s=%d): %v", ss, err)
			}

			dev, err := blockdev.Open(imgPath, false)
			if err != nil {
				t.Fatal(err)
			}
			fs, err := Open(dev)
			if err != nil {
				_ = dev.Close()
				t.Fatal(err)
			}
			if fs.Superblock().SectorSize != ss || fs.Superblock().NodeSize != ss {
				t.Fatalf("got sector=%d node=%d, want %d/%d", fs.Superblock().SectorSize, fs.Superblock().NodeSize, ss, ss)
			}

			if err := fs.WriteFile("/raw.bin", rawPayload, 0o644); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFileWithOptions("/zstd.bin", compData, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFileWithOptions("/zlib.bin", compData, 0o644, WriteOptions{HasCompress: true, Compress: CompressZlib}); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFileWithOptions("/lzo.bin", compData, 0o644, WriteOptions{HasCompress: true, Compress: CompressLZO}); err != nil {
				t.Fatal(err)
			}
			if err := fs.CloneFile("/zstd.bin", "/zstd_clone.bin"); err != nil {
				t.Fatal(err)
			}
			if _, err := fs.SubvolCreate("/sv"); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFile("/sv/small.txt", []byte("inline-under-big-sector\n"), 0o644); err != nil {
				t.Fatal(err)
			}
			if _, err := fs.SubvolSnapshot("/sv", "/sv_snap", true); err != nil {
				t.Fatal(err)
			}
			if err := fs.Close(); err != nil {
				t.Fatal(err)
			}
			_ = dev.Close()

			// Verify RO readback + Go deep Check(CheckData: true)
			roDev, err := blockdev.Open(imgPath, true)
			if err != nil {
				t.Fatal(err)
			}
			fsRO, err := Open(roDev)
			if err != nil {
				_ = roDev.Close()
				t.Fatal(err)
			}
			for _, tc := range []struct {
				p    string
				want []byte
			}{
				{"/raw.bin", rawPayload},
				{"/zstd.bin", compData},
				{"/zlib.bin", compData},
				{"/lzo.bin", compData},
				{"/zstd_clone.bin", compData},
				{"/sv/small.txt", []byte("inline-under-big-sector\n")},
				{"/sv_snap/small.txt", []byte("inline-under-big-sector\n")},
			} {
				got, rerr := fsRO.ReadFile(tc.p)
				if rerr != nil || !bytes.Equal(got, tc.want) {
					t.Fatalf("s=%d readback %s failed: err=%v len=%d/%d", ss, tc.p, rerr, len(got), len(tc.want))
				}
			}
			chk, err := fsRO.Check(CheckOptions{CheckData: true})
			if err != nil || chk.Errors != 0 {
				t.Fatalf("s=%d Go Check failed: err=%v rep=%+v", ss, err, chk)
			}
			_ = fsRO.Close()
			_ = roDev.Close()

			// Cross-verify with Linux btrfs check --readonly --check-data-csum (no kernel mount since x86_64 PAGE_SIZE=4096).
			if canRunLinuxBtrfsCheck() {
				out := runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p8-s%d-$$
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT
cp '%s' "$WORK/s.img"
btrfs check --readonly --check-data-csum "$WORK/s.img"
`, ss, winToWSLPath(t, imgPath)))
				if !strings.Contains(out, "no error found") {
					t.Fatalf("Linux btrfs check on native s=%d failed:\n%s", ss, out)
				}
			}
		})

		t.Run(fmt.Sprintf("linux_mkfs_s%d", ss), func(t *testing.T) {
			if !canRunLinuxBtrfsCheck() {
				t.Skip("WSL2/native btrfs-progs unavailable")
			}
			dir := t.TempDir()
			imgPath := filepath.Join(dir, fmt.Sprintf("linux_s%d.img", ss))
			runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p8-lmkfs-s%d-$$
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT
truncate -s 128M "$WORK/s.img"
mkfs.btrfs -q -f -s %d -n %d "$WORK/s.img"
cp "$WORK/s.img" '%s'
`, ss, ss, ss, winToWSLPath(t, imgPath)))

			dev, err := blockdev.Open(imgPath, false)
			if err != nil {
				t.Fatal(err)
			}
			fs, err := Open(dev)
			if err != nil {
				_ = dev.Close()
				t.Fatal(err)
			}
			if err := fs.WriteFile("/from_go.bin", rawPayload, 0o644); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFileWithOptions("/from_go_zstd.bin", compData, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFileWithOptions("/from_go_lzo.bin", compData, 0o644, WriteOptions{HasCompress: true, Compress: CompressLZO}); err != nil {
				t.Fatal(err)
			}
			if err := fs.Close(); err != nil {
				t.Fatal(err)
			}
			_ = dev.Close()

			out := runWSLBash(t, fmt.Sprintf(`set -euo pipefail
WORK=/tmp/go-p8-lchk-s%d-$$
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT
cp '%s' "$WORK/s.img"
btrfs check --readonly --check-data-csum "$WORK/s.img"
`, ss, winToWSLPath(t, imgPath)))
			if !strings.Contains(out, "no error found") {
				t.Fatalf("Linux btrfs check after Go writes on linux s=%d failed:\n%s", ss, out)
			}
		})
	}
}

func TestPhase8GracefulReadOnlyFallback(t *testing.T) {
	makeSeededImage := func(t *testing.T) string {
		t.Helper()
		p := filepath.Join(t.TempDir(), "ro_fallback.img")
		opts := DefaultMkfsOptions()
		opts.Label = "ro-fallback"
		if _, err := PrepareAndFormatPaths([]string{p}, 64*1024*1024, false, false, true, opts); err != nil {
			t.Fatal(err)
		}
		dev, err := blockdev.Open(p, false)
		if err != nil {
			t.Fatal(err)
		}
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		if err := fs.WriteFile("/hello.txt", []byte("readable-under-forced-ro\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		_ = fs.Close()
		_ = dev.Close()
		return p
	}

	rewriteAllSBs := func(t *testing.T, imgPath string, mutate func(sb *Superblock)) {
		t.Helper()
		dev, err := blockdev.Open(imgPath, false)
		if err != nil {
			t.Fatal(err)
		}
		defer dev.Close()
		sb, err := readBestSuperblock(dev)
		if err != nil {
			t.Fatal(err)
		}
		mutate(sb)
		for _, off := range SuperblockOffsets {
			if off+SuperblockSize > dev.Size() {
				continue
			}
			raw, err := sb.Marshal(uint64(off))
			if err != nil {
				t.Fatal(err)
			}
			if _, err := dev.WriteAt(raw, off); err != nil {
				t.Fatal(err)
			}
		}
		_ = dev.Sync()
	}

	t.Run("unknown_compat_ro_flags_forces_ro", func(t *testing.T) {
		img := makeSeededImage(t)
		rewriteAllSBs(t, img, func(sb *Superblock) {
			sb.CompatROFlags |= uint64(1) << 60
		})

		dev, err := blockdev.Open(img, false)
		if err != nil {
			t.Fatal(err)
		}
		defer dev.Close()
		fs, err := Open(dev)
		if err != nil {
			t.Fatalf("expected graceful RO open on unknown CompatROFlags, got error: %v", err)
		}
		defer fs.Close()

		if !fs.ReadOnly() || !fs.ReadOnlyForced() || !strings.Contains(fs.ReadOnlyReason(), "compat_ro_flags") {
			t.Fatalf("expected forced RO with compat_ro_flags reason, got ro=%v forced=%v reason=%q",
				fs.ReadOnly(), fs.ReadOnlyForced(), fs.ReadOnlyReason())
		}
		got, err := fs.ReadFile("/hello.txt")
		if err != nil || string(got) != "readable-under-forced-ro\n" {
			t.Fatalf("read failed under forced RO: got=%q err=%v", string(got), err)
		}
		if err := fs.WriteFile("/blocked.txt", []byte("x"), 0o644); !errors.Is(err, ErrReadOnlyFS) {
			t.Fatalf("expected ErrReadOnlyFS on WriteFile, got %v", err)
		}
		if err := fs.Mkdir("/blocked_dir", 0o755); !errors.Is(err, ErrReadOnlyFS) {
			t.Fatalf("expected ErrReadOnlyFS on Mkdir, got %v", err)
		}
		if _, err := fs.Check(CheckOptions{Repair: true}); !errors.Is(err, ErrReadOnlyFS) {
			t.Fatalf("expected ErrReadOnlyFS on Check(Repair: true), got %v", err)
		}
		if rep, err := fs.Check(CheckOptions{CheckData: true}); err != nil || rep.Errors != 0 {
			t.Fatalf("expected RO Check to succeed cleanly, got err=%v rep=%+v", err, rep)
		}
	})

	t.Run("corrupt_log_root_forces_ro", func(t *testing.T) {
		img := makeSeededImage(t)
		rewriteAllSBs(t, img, func(sb *Superblock) {
			sb.LogRoot = 0xdeadbeef000 // unmapped / corrupt log_root
			sb.LogRootTransID = sb.Generation
		})

		dev, err := blockdev.Open(img, false)
		if err != nil {
			t.Fatal(err)
		}
		defer dev.Close()
		fs, err := Open(dev)
		if err != nil {
			t.Fatalf("expected graceful RO open on corrupt log_root, got error: %v", err)
		}
		defer fs.Close()

		if !fs.ReadOnly() || !fs.ReadOnlyForced() || !strings.Contains(fs.ReadOnlyReason(), "log_root") {
			t.Fatalf("expected forced RO with log_root reason, got ro=%v forced=%v reason=%q",
				fs.ReadOnly(), fs.ReadOnlyForced(), fs.ReadOnlyReason())
		}
		if got, err := fs.ReadFile("/hello.txt"); err != nil || string(got) != "readable-under-forced-ro\n" {
			t.Fatalf("read failed under corrupt log_root forced RO: got=%q err=%v", string(got), err)
		}
		if err := fs.WriteFile("/blocked.txt", []byte("x"), 0o644); !errors.Is(err, ErrReadOnlyFS) {
			t.Fatalf("expected ErrReadOnlyFS on WriteFile, got %v", err)
		}
	})

	t.Run("unknown_incompat_flags_rejected", func(t *testing.T) {
		img := makeSeededImage(t)
		rewriteAllSBs(t, img, func(sb *Superblock) {
			sb.IncompatFlags |= uint64(1) << 55
		})
		dev, err := blockdev.Open(img, true)
		if err != nil {
			t.Fatal(err)
		}
		defer dev.Close()
		if _, err := Open(dev); !errors.Is(err, ErrUnsupported) {
			t.Fatalf("expected ErrUnsupported for unknown IncompatFlags, got %v", err)
		}
	})
}
