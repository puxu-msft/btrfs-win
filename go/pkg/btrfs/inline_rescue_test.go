package btrfs

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

func inspectInodeExtentsTest(t *testing.T, fs *FS, path string) (InodeItem, []FileExtent) {
	t.Helper()
	if !fs.ReadOnly() {
		if err := fs.Sync(); err != nil {
			t.Fatalf("Sync before inspect %q: %v", path, err)
		}
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	r, err := fs.resolvePath(fs.defaultSubvol, path)
	if err != nil {
		t.Fatalf("resolvePath(%q): %v", path, err)
	}
	rootBytenr, ok := fs.liveSubvolRootLocked(r.subvolID)
	if !ok {
		t.Fatalf("missing subvol %d", r.subvolID)
	}
	var exts []FileExtent
	minK := DiskKey{ObjectID: r.ino, Type: ExtentDataKey, Offset: 0}
	maxK := DiskKey{ObjectID: r.ino, Type: ExtentDataKey, Offset: math.MaxUint64}
	if err := fs.ScanRange(rootBytenr, minK, maxK, func(item LeafItem) error {
		fe, perr := ParseFileExtent(item.Key.Offset, item.Data)
		if perr != nil {
			return perr
		}
		exts = append(exts, fe)
		return nil
	}); err != nil {
		t.Fatalf("ScanRange(%q): %v", path, err)
	}
	return r.item, exts
}

func fileSHA256Hex(t *testing.T, p string) string {
	t.Helper()
	raw, err := os.ReadFile(p)
	if err != nil {
		t.Fatalf("read %s: %v", p, err)
	}
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:])
}

func stampSuperblockLogRoot(t *testing.T, imgPath string, logRoot, transID uint64, level uint8) {
	t.Helper()
	dev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatalf("open %s: %v", imgPath, err)
	}
	defer dev.Close()
	sb, err := readBestSuperblock(dev)
	if err != nil {
		t.Fatalf("readBestSuperblock: %v", err)
	}
	sb.LogRoot = logRoot
	sb.LogRootTransID = transID
	sb.LogRootLevel = level
	for _, off := range SuperblockOffsets {
		if off+SuperblockSize > dev.Size() {
			continue
		}
		raw, err := sb.Marshal(uint64(off))
		if err != nil {
			t.Fatalf("marshal sb: %v", err)
		}
		if _, err := dev.WriteAt(raw, off); err != nil {
			t.Fatalf("write sb: %v", err)
		}
	}
	if err := dev.Sync(); err != nil {
		t.Fatalf("sync sb: %v", err)
	}
}

func TestCompressedInlineExtentWritesAndLifecycle(t *testing.T) {
	algos := []struct {
		name         string
		algo         uint8
		incompatFlag uint64
	}{
		{"zstd", CompressZstd, IncompatCompressZstd},
		{"zlib", CompressZlib, 0},
		{"lzo", CompressLZO, IncompatCompressLZO},
	}

	for _, tc := range algos {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			imgPath := filepath.Join(dir, "inline_"+tc.name+".img")
			mkOpts := DefaultMkfsOptions()
			mkOpts.Label = "inl-" + tc.name
			if _, err := PrepareAndFormatPaths([]string{imgPath}, 64*1024*1024, false, false, true, mkOpts); err != nil {
				t.Fatalf("mkfs: %v", err)
			}

			dev, err := blockdev.Open(imgPath, false)
			if err != nil {
				t.Fatal(err)
			}
			fsOpts := DefaultFSOptions()
			fsOpts.Compression = tc.algo
			fs, err := OpenWithFSOptions(dev, fsOpts)
			if err != nil {
				_ = dev.Close()
				t.Fatal(err)
			}
			defer func() {
				_ = fs.Close()
				_ = dev.Close()
			}()

			// 1. Compressible small files: <= maxInline (1200B, 2048B) and (maxInline, sectorSize] (3420B, 4096B).
			sizes := []int{1200, 2048, 3420, 4096}
			expectedFiles := make(map[string][]byte)
			for _, sz := range sizes {
				p := fmt.Sprintf("/comp_%d.txt", sz)
				data := bytes.Repeat([]byte("BTRFS_COMPRESSED_INLINE_PAYLOAD_0123456789\n"), sz/43+2)[:sz]
				if err := fs.WriteFile(p, data, 0o644); err != nil {
					t.Fatalf("WriteFile(%s): %v", p, err)
				}
				expectedFiles[p] = data
			}

			// 2. File strictly exceeding sectorSize (4097B) -> MUST be regular extent, not inline!
			overData := bytes.Repeat([]byte("OVER_SECTOR_"), 400)[:4097]
			if err := fs.WriteFile("/over_4097.txt", overData, 0o644); err != nil {
				t.Fatal(err)
			}
			expectedFiles["/over_4097.txt"] = overData

			// 3. Incompressible fallbacks: 1024B random -> uncompressed inline; 3072B random -> regular extent.
			randSmall := deterministicPayload("rand_small_"+tc.name, 1024)
			if err := fs.WriteFile("/rand_1024.bin", randSmall, 0o644); err != nil {
				t.Fatal(err)
			}
			expectedFiles["/rand_1024.bin"] = randSmall

			randMed := deterministicPayload("rand_med_"+tc.name, 3072)
			if err := fs.WriteFile("/rand_3072.bin", randMed, 0o644); err != nil {
				t.Fatal(err)
			}
			expectedFiles["/rand_3072.bin"] = randMed

			// 4. INODE_NOCOMPRESS (+m) and INODE_NODATACOW (+C) MUST NOT produce compressed inline extents.
			nocompData := bytes.Repeat([]byte("NOCOMP_INLINE_DATA_"), 80)[:1200]
			if err := fs.CreateFile("/nocomp.txt", 0o644); err != nil {
				t.Fatal(err)
			}
			if err := fs.SetInodeFlags("/nocomp.txt", InodeNoCompress, 0); err != nil {
				t.Fatal(err)
			}
			if _, err := fs.WriteAt("/nocomp.txt", nocompData, 0); err != nil {
				t.Fatal(err)
			}
			expectedFiles["/nocomp.txt"] = nocompData

			if err := fs.WriteFileWithOptions("/nocow.txt", nocompData, 0o644, WriteOptions{NoCOW: true}); err != nil {
				t.Fatal(err)
			}
			expectedFiles["/nocow.txt"] = nocompData

			if err := fs.Sync(); err != nil {
				t.Fatal(err)
			}

			// Verify superblock incompat flag bit for zstd / lzo.
			if tc.incompatFlag != 0 && (fs.Superblock().IncompatFlags&tc.incompatFlag) == 0 {
				t.Fatalf("expected incompat flag 0x%x to be set after %s inline write, got 0x%x",
					tc.incompatFlag, tc.name, fs.Superblock().IncompatFlags)
			}

			// Verify compressed inline extents and exact NBytes == RamBytes == Size.
			for _, sz := range sizes {
				p := fmt.Sprintf("/comp_%d.txt", sz)
				in, exts := inspectInodeExtentsTest(t, fs, p)
				if len(exts) != 1 || exts[0].Type != FileExtentInline {
					t.Fatalf("%s: expected 1 FileExtentInline, got %+v", p, exts)
				}
				fe := exts[0]
				if fe.Compression != tc.algo {
					t.Fatalf("%s: expected compression=%d, got %d", p, tc.algo, fe.Compression)
				}
				if fe.RamBytes != uint64(sz) || in.Size != uint64(sz) || in.NBytes != uint64(sz) {
					t.Fatalf("%s: expected size/nbytes/ram_bytes=%d, got size=%d nbytes=%d ram=%d",
						p, sz, in.Size, in.NBytes, fe.RamBytes)
				}
				if len(fe.InlineData) >= sz {
					t.Fatalf("%s: expected compressed inline len < %d, got %d", p, sz, len(fe.InlineData))
				}
			}

			// Verify 4097B is regular, 1024B random is uncompressed inline, 3072B random is regular,
			// nocomp is uncompressed inline, nocow is regular.
			if _, exts := inspectInodeExtentsTest(t, fs, "/over_4097.txt"); len(exts) != 1 || exts[0].Type != FileExtentReg {
				t.Fatalf("/over_4097.txt: expected regular extent, got %+v", exts)
			}
			if in, exts := inspectInodeExtentsTest(t, fs, "/rand_1024.bin"); len(exts) != 1 || exts[0].Type != FileExtentInline || exts[0].Compression != CompressNone || in.NBytes != 1024 {
				t.Fatalf("/rand_1024.bin: expected uncompressed inline fallback, got in=%+v exts=%+v", in, exts)
			}
			if _, exts := inspectInodeExtentsTest(t, fs, "/rand_3072.bin"); len(exts) != 1 || exts[0].Type != FileExtentReg {
				t.Fatalf("/rand_3072.bin: expected regular extent fallback, got %+v", exts)
			}
			if _, exts := inspectInodeExtentsTest(t, fs, "/nocomp.txt"); len(exts) != 1 || exts[0].Type != FileExtentInline || exts[0].Compression != CompressNone {
				t.Fatalf("/nocomp.txt: expected uncompressed inline, got %+v", exts)
			}
			if _, exts := inspectInodeExtentsTest(t, fs, "/nocow.txt"); len(exts) != 1 || exts[0].Type != FileExtentReg {
				t.Fatalf("/nocow.txt: expected regular extent for NOCOW, got %+v", exts)
			}

			// 5. Partial mid-file overwrite on compressed inline extent -> remains compressed inline with exact content!
			patch := []byte("PATCHED_MID_SECTION!")
			if _, err := fs.WriteAt("/comp_3420.txt", patch, 500); err != nil {
				t.Fatal(err)
			}
			copy(expectedFiles["/comp_3420.txt"][500:], patch)
			if in, exts := inspectInodeExtentsTest(t, fs, "/comp_3420.txt"); len(exts) != 1 || exts[0].Type != FileExtentInline || exts[0].Compression != tc.algo || in.NBytes != 3420 {
				t.Fatalf("/comp_3420.txt after mid overwrite: expected compressed inline nbytes=3420, got in=%+v exts=%+v", in, exts)
			}

			// 6. Overwriting compressed inline 3420B with incompressible 3420B random bytes -> must promote cleanly to regular!
			randOver := deterministicPayload("promote_incomp_"+tc.name, 3420)
			if _, err := fs.WriteAt("/comp_3420.txt", randOver, 0); err != nil {
				t.Fatal(err)
			}
			expectedFiles["/comp_3420.txt"] = randOver
			if in, exts := inspectInodeExtentsTest(t, fs, "/comp_3420.txt"); len(exts) != 1 || exts[0].Type != FileExtentReg || in.NBytes != 4096 {
				t.Fatalf("/comp_3420.txt after random overwrite: expected promoted regular extent nbytes=4096, got in=%+v exts=%+v", in, exts)
			}

			// 7. Append past sectorSize on /comp_1200.txt -> promoteInlineToRegularTx + exact NBytes!
			tail := deterministicPayload("append_tail_"+tc.name, 5000)
			if _, err := fs.WriteAt("/comp_1200.txt", tail, 1200); err != nil {
				t.Fatal(err)
			}
			expectedFiles["/comp_1200.txt"] = append(append([]byte(nil), expectedFiles["/comp_1200.txt"]...), tail...)
			if in, exts := inspectInodeExtentsTest(t, fs, "/comp_1200.txt"); len(exts) == 0 || exts[0].Type != FileExtentReg || in.Size != 6200 || in.NBytes != 8192 {
				t.Fatalf("/comp_1200.txt after append promote: got size=%d nbytes=%d exts=%+v", in.Size, in.NBytes, exts)
			}

			// 8. Truncate shrink on /comp_4096.txt (4096 -> 1500 stays compressed inline),
			//    and truncate grow on /comp_2048.txt (2048 -> 3000 stays compressed inline, then -> 6000 promotes to regular).
			if err := fs.Truncate("/comp_4096.txt", 1500); err != nil {
				t.Fatal(err)
			}
			expectedFiles["/comp_4096.txt"] = expectedFiles["/comp_4096.txt"][:1500]
			if in, exts := inspectInodeExtentsTest(t, fs, "/comp_4096.txt"); len(exts) != 1 || exts[0].Type != FileExtentInline || exts[0].Compression != tc.algo || in.NBytes != 1500 {
				t.Fatalf("/comp_4096.txt after shrink: got in=%+v exts=%+v", in, exts)
			}

			if err := fs.Truncate("/comp_2048.txt", 3000); err != nil {
				t.Fatal(err)
			}
			grown := make([]byte, 3000)
			copy(grown, expectedFiles["/comp_2048.txt"])
			expectedFiles["/comp_2048.txt"] = grown
			if in, exts := inspectInodeExtentsTest(t, fs, "/comp_2048.txt"); len(exts) != 1 || exts[0].Type != FileExtentInline || exts[0].Compression != tc.algo || in.NBytes != 3000 {
				t.Fatalf("/comp_2048.txt after grow to 3000: got in=%+v exts=%+v", in, exts)
			}

			// 9. Reflink clone of compressed inline file + Send/Receive v1 & v2!
			if err := fs.CloneFile("/comp_4096.txt", "/cloned_inline.txt"); err != nil {
				t.Fatalf("CloneFile compressed inline: %v", err)
			}
			expectedFiles["/cloned_inline.txt"] = append([]byte(nil), expectedFiles["/comp_4096.txt"]...)
			if in, exts := inspectInodeExtentsTest(t, fs, "/cloned_inline.txt"); len(exts) != 1 || exts[0].Type != FileExtentInline || exts[0].Compression != tc.algo || in.NBytes != 1500 {
				t.Fatalf("/cloned_inline.txt: expected compressed inline clone, got in=%+v exts=%+v", in, exts)
			}

			// Grow /comp_2048.txt past sectorSize (3000 -> 6000) -> promotes to regular.
			if err := fs.Truncate("/comp_2048.txt", 6000); err != nil {
				t.Fatal(err)
			}
			grown6k := make([]byte, 6000)
			copy(grown6k, expectedFiles["/comp_2048.txt"])
			expectedFiles["/comp_2048.txt"] = grown6k
			if in, exts := inspectInodeExtentsTest(t, fs, "/comp_2048.txt"); len(exts) == 0 || exts[0].Type != FileExtentReg || in.Size != 6000 || in.NBytes != 4096 {
				t.Fatalf("/comp_2048.txt after grow to 6000: got size=%d nbytes=%d exts=%+v", in.Size, in.NBytes, exts)
			}

			// Send/Receive v1 + v2 round-trip on subvolume with compressed inline file.
			if _, err := fs.SubvolCreate("/sv_inl"); err != nil {
				t.Fatal(err)
			}
			svInlineData := bytes.Repeat([]byte("SEND_RECV_INLINE_"), 100)[:1700]
			if err := fs.WriteFile("/sv_inl/tiny.txt", svInlineData, 0o644); err != nil {
				t.Fatal(err)
			}
			if err := fs.SubvolSetRO("/sv_inl", true); err != nil {
				t.Fatal(err)
			}
			var streamBuf bytes.Buffer
			if err := fs.Send("/sv_inl", &streamBuf, SendOptions{Proto: 2, Compressed: true}); err != nil {
				t.Fatalf("Send v2: %v", err)
			}
			if err := fs.Mkdir("/recv_dir", 0o755); err != nil {
				t.Fatal(err)
			}
			if _, err := fs.Receive("/recv_dir", &streamBuf); err != nil {
				t.Fatalf("Receive v2: %v", err)
			}
			gotRecv, err := fs.ReadFile("/recv_dir/sv_inl/tiny.txt")
			if err != nil || !bytes.Equal(gotRecv, svInlineData) {
				t.Fatalf("received compressed inline file mismatch: err=%v len=%d", err, len(gotRecv))
			}

			// chattr +C on a compressed inline file must promote to regular with exact NBytes == 4096!
			if err := fs.SetInodeFlags("/cloned_inline.txt", InodeNoDataCow|InodeNoDataSum, 0); err != nil {
				t.Fatalf("SetInodeFlags +C on compressed inline: %v", err)
			}
			if in, exts := inspectInodeExtentsTest(t, fs, "/cloned_inline.txt"); len(exts) != 1 || exts[0].Type != FileExtentReg || in.NBytes != 4096 {
				t.Fatalf("/cloned_inline.txt after +C: expected promoted regular nbytes=4096, got in=%+v exts=%+v", in, exts)
			}

			// Verify all file contents, Check(CheckData: true), Verify(), and metrics JSON compress_inline_hits > 0.
			for p, want := range expectedFiles {
				got, err := fs.ReadFile(p)
				if err != nil {
					t.Fatalf("ReadFile(%s): %v", p, err)
				}
				if !bytes.Equal(got, want) {
					t.Fatalf("ReadFile(%s) mismatch: got len=%d want len=%d", p, len(got), len(want))
				}
			}
			if _, err := fs.Verify(); err != nil {
				t.Fatalf("Verify() failed: %v", err)
			}
			rep, err := fs.Check(CheckOptions{CheckData: true})
			if err != nil {
				t.Fatalf("Check(-data) failed: %v", err)
			}
			if rep.Errors != 0 || rep.Remaining != 0 {
				t.Fatalf("Check(-data) reported errors: %+v", rep)
			}

			rawMetrics, err := SerializeMetricsSnapshotJSON(fs, fs.DeviceSet(), nil, nil)
			if err != nil {
				t.Fatalf("SerializeMetricsSnapshotJSON: %v", err)
			}
			var parsed map[string]any
			if err := json.Unmarshal(rawMetrics, &parsed); err != nil {
				t.Fatalf("unmarshal metrics json: %v", err)
			}
			commitMap := parsed["commit"].(map[string]any)
			if hits, _ := commitMap["compress_inline_hits"].(float64); hits < 4 {
				t.Fatalf("expected compress_inline_hits >= 4 in metrics.json, got %v", commitMap["compress_inline_hits"])
			}
		})
	}

	// Regression: 64 KiB sector compressed inline extent sent via Send v1 (u16 TLV chunking).
	t.Run("send_v1_64k_inline", func(t *testing.T) {
		dir := t.TempDir()
		imgPath := filepath.Join(dir, "inline_64k.img")
		mkOpts := DefaultMkfsOptions()
		mkOpts.SectorSize = 65536
		mkOpts.NodeSize = 65536
		if _, err := PrepareAndFormatPaths([]string{imgPath}, 128*1024*1024, false, false, true, mkOpts); err != nil {
			t.Fatalf("mkfs 64k: %v", err)
		}
		dev, err := blockdev.Open(imgPath, false)
		if err != nil {
			t.Fatal(err)
		}
		defer dev.Close()
		fsOpts := DefaultFSOptions()
		fsOpts.Compression = CompressZstd
		fs, err := OpenWithFSOptions(dev, fsOpts)
		if err != nil {
			t.Fatal(err)
		}
		defer fs.Close()

		if _, err := fs.SubvolCreate("/sv64"); err != nil {
			t.Fatal(err)
		}
		payload64 := bytes.Repeat([]byte("BIG_SECTOR_64K_INLINE_SEND_V1_TEST_"), 2000)[:65536]
		if err := fs.WriteFile("/sv64/full64k.txt", payload64, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}
		if in, exts := inspectInodeExtentsTest(t, fs, "/sv64/full64k.txt"); len(exts) != 1 || exts[0].Type != FileExtentInline || exts[0].Compression != CompressZstd || in.NBytes != 65536 {
			t.Fatalf("expected 64 KiB compressed inline extent, got in=%+v exts=%+v", in, exts)
		}
		if err := fs.SubvolSetRO("/sv64", true); err != nil {
			t.Fatal(err)
		}
		var v1Stream bytes.Buffer
		if err := fs.Send("/sv64", &v1Stream, SendOptions{Proto: 1}); err != nil {
			t.Fatalf("Send v1 on 64 KiB inline failed: %v", err)
		}
		if err := fs.Mkdir("/recv64", 0o755); err != nil {
			t.Fatal(err)
		}
		if _, err := fs.Receive("/recv64", &v1Stream); err != nil {
			t.Fatalf("Receive v1 on 64 KiB inline failed: %v", err)
		}
		got, err := fs.ReadFile("/recv64/sv64/full64k.txt")
		if err != nil || !bytes.Equal(got, payload64) {
			t.Fatalf("64 KiB inline v1 send/recv mismatch: err=%v len=%d", err, len(got))
		}
	})
}

func TestRescueZeroLogSafetyAndMultiDevice(t *testing.T) {
	dir := t.TempDir()

	// 1. Single-disk corrupt log_root (0xdeadbeef000) + non-CRC32C csum (xxhash)
	img := filepath.Join(dir, "rescue_single.img")
	mkOpts := DefaultMkfsOptions()
	mkOpts.Label = "rescue-xxh"
	mkOpts.CsumType = CsumTypeXXHash
	if _, err := PrepareAndFormatPaths([]string{img}, 128*1024*1024, false, false, true, mkOpts); err != nil {
		t.Fatalf("mkfs single: %v", err)
	}
	{
		dev, err := blockdev.Open(img, false)
		if err != nil {
			t.Fatal(err)
		}
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		if err := fs.WriteFile("/before.txt", []byte("intact-before-crash"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Close(); err != nil {
			t.Fatal(err)
		}
		_ = dev.Close()
	}

	// Already clean -> no-op with zero bytes modified.
	cleanHash := fileSHA256Hex(t, img)
	{
		dev, err := blockdev.Open(img, true)
		if err != nil {
			t.Fatal(err)
		}
		rep, err := ZeroLogDevices([]blockdev.Device{dev}, ZeroLogOptions{})
		_ = dev.Close()
		if err != nil || !rep.AlreadyClean || rep.SuperblocksUpdated != 0 {
			t.Fatalf("expected AlreadyClean no-op, got rep=%+v err=%v", rep, err)
		}
	}
	if fileSHA256Hex(t, img) != cleanHash {
		t.Fatalf("already-clean image was modified")
	}

	// Stamp corrupt log_root = 0xdeadbeef000 across primary + backup superblocks.
	stampSuperblockLogRoot(t, img, 0xdeadbeef000, 99, 1)
	dirtyHash := fileSHA256Hex(t, img)

	// Guardrail A: Normal Open MUST still degrade to forced RO and leave disk untouched!
	{
		dev, err := blockdev.Open(img, false)
		if err != nil {
			t.Fatal(err)
		}
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatalf("Open with corrupt log_root: %v", err)
		}
		if !fs.ReadOnly() || !fs.ReadOnlyForced() || fs.Superblock().LogRoot != 0xdeadbeef000 {
			t.Fatalf("expected ReadOnlyForced with preserved log_root, got ro=%v forced=%v lr=0x%x",
				fs.ReadOnly(), fs.ReadOnlyForced(), fs.Superblock().LogRoot)
		}
		_ = fs.Close()
		_ = dev.Close()
	}
	if fileSHA256Hex(t, img) != dirtyHash {
		t.Fatalf("normal Open mutated disk on non-zero log_root")
	}

	// Guardrail B: Missing either confirmation flag -> ErrConfirmationRequired and ZERO bytes modified!
	for _, opts := range []ZeroLogOptions{
		{},
		{Confirm: true, UnderstandDataLoss: false},
		{Confirm: false, UnderstandDataLoss: true},
	} {
		dev, err := blockdev.Open(img, false)
		if err != nil {
			t.Fatal(err)
		}
		rep, err := ZeroLogDevices([]blockdev.Device{dev}, opts)
		_ = dev.Close()
		if !errors.Is(err, ErrConfirmationRequired) {
			t.Fatalf("opts=%+v: expected ErrConfirmationRequired, got %v", opts, err)
		}
		if rep.PreviousLogRoot != 0xdeadbeef000 || rep.SuperblocksUpdated != 0 {
			t.Fatalf("opts=%+v: unexpected report %+v", opts, rep)
		}
		if fileSHA256Hex(t, img) != dirtyHash {
			t.Fatalf("opts=%+v: disk was mutated without double confirmation", opts)
		}
	}

	// Guardrail C: DryRun -> succeeds, reports mirrors, ZERO bytes modified!
	{
		dev, err := blockdev.Open(img, true)
		if err != nil {
			t.Fatal(err)
		}
		rep, err := ZeroLogDevices([]blockdev.Device{dev}, ZeroLogOptions{DryRun: true})
		_ = dev.Close()
		if err != nil || !rep.DryRun || rep.AlreadyClean || rep.SuperblocksUpdated != 0 || rep.TargetSuperblocks < 2 {
			t.Fatalf("unexpected dry-run report=%+v err=%v", rep, err)
		}
		if fileSHA256Hex(t, img) != dirtyHash {
			t.Fatalf("dry-run mutated disk")
		}
	}

	// Guardrail D: Unknown incompat or unknown compat_ro -> fail-closed rejected!
	{
		badImg := filepath.Join(dir, "bad_flags.img")
		raw, err := os.ReadFile(img)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(badImg, raw, 0o644); err != nil {
			t.Fatal(err)
		}
		dev, err := blockdev.Open(badImg, false)
		if err != nil {
			t.Fatal(err)
		}
		sb, err := readBestSuperblock(dev)
		if err != nil {
			t.Fatal(err)
		}
		sb.CompatROFlags |= 1 << 60
		for _, off := range SuperblockOffsets {
			if off+SuperblockSize <= dev.Size() {
				b, _ := sb.Marshal(uint64(off))
				_, _ = dev.WriteAt(b, off)
			}
		}
		_ = dev.Sync()
		badHash := fileSHA256Hex(t, badImg)
		_, err = ZeroLogDevices([]blockdev.Device{dev}, ZeroLogOptions{Confirm: true, UnderstandDataLoss: true})
		_ = dev.Close()
		if !errors.Is(err, ErrUnsupported) {
			t.Fatalf("expected ErrUnsupported for unknown compat_ro_flags, got %v", err)
		}
		if fileSHA256Hex(t, badImg) != badHash {
			t.Fatalf("unknown compat_ro_flags image was mutated")
		}
	}

	// Confirmed zero-log -> updates primary AND backup mirrors, restores RW, passes Check(-data)!
	{
		dev, err := blockdev.Open(img, false)
		if err != nil {
			t.Fatal(err)
		}
		rep, err := ZeroLogDevices([]blockdev.Device{dev}, ZeroLogOptions{Confirm: true, UnderstandDataLoss: true})
		if err != nil {
			_ = dev.Close()
			t.Fatalf("confirmed ZeroLogDevices failed: %v", err)
		}
		if rep.DevicesUpdated != 1 || rep.SuperblocksUpdated != 2 || rep.PreviousLogRoot != 0xdeadbeef000 {
			_ = dev.Close()
			t.Fatalf("unexpected zero-log report: %+v", rep)
		}
		// Verify EVERY superblock mirror has valid checksum and log_root == 0.
		sbBuf := make([]byte, SuperblockSize)
		for _, off := range []int64{SuperblockOffset0, SuperblockOffset1} {
			if _, err := dev.ReadAt(sbBuf, off); err != nil {
				t.Fatal(err)
			}
			parsed, err := ParseSuperblock(sbBuf, uint64(off))
			if err != nil {
				t.Fatalf("mirror 0x%x invalid after zero-log: %v", off, err)
			}
			if parsed.LogRoot != 0 || parsed.LogRootTransID != 0 || parsed.LogRootLevel != 0 {
				t.Fatalf("mirror 0x%x still non-zero: lr=0x%x tid=%d lvl=%d", off, parsed.LogRoot, parsed.LogRootTransID, parsed.LogRootLevel)
			}
		}

		// Reopen RW, write new file, and run Check(-data)!
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatalf("reopen RW after zero-log: %v", err)
		}
		if fs.ReadOnly() || fs.ReadOnlyForced() {
			t.Fatalf("expected writable FS after zero-log, got ro=%v forced=%v (%s)", fs.ReadOnly(), fs.ReadOnlyForced(), fs.ReadOnlyReason())
		}
		if err := fs.WriteFile("/after_rescue.txt", []byte("rw-restored"), 0o644); err != nil {
			t.Fatalf("write after zero-log: %v", err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}
		chk, err := fs.Check(CheckOptions{CheckData: true})
		if err != nil || chk.Errors != 0 {
			t.Fatalf("Check after zero-log failed: err=%v rep=%+v", err, chk)
		}
		_ = fs.Close()
		_ = dev.Close()
	}

	// 2. Multi-device (2-disk RAID1) zero-log test
	d1 := filepath.Join(dir, "raid_d1.img")
	d2 := filepath.Join(dir, "raid_d2.img")
	mkMulti := DefaultMkfsOptions()
	mkMulti.Label = "rescue-raid1"
	mkMulti.DataProfile = BlockGroupRAID1
	mkMulti.MetadataProfile = BlockGroupRAID1
	if _, err := PrepareAndFormatPaths([]string{d1, d2}, 128*1024*1024, false, false, true, mkMulti); err != nil {
		t.Fatalf("mkfs multi: %v", err)
	}
	stampSuperblockLogRoot(t, d1, 0xfeedface000, 77, 0)
	stampSuperblockLogRoot(t, d2, 0xfeedface000, 77, 0)

	// Incomplete single disk from 2-disk set MUST be rejected fail-closed!
	{
		dev1, err := blockdev.Open(d1, false)
		if err != nil {
			t.Fatal(err)
		}
		_, err = ZeroLogDevices([]blockdev.Device{dev1}, ZeroLogOptions{Confirm: true, UnderstandDataLoss: true})
		_ = dev1.Close()
		if err == nil {
			t.Fatalf("expected error on incomplete multi-device set")
		}
	}

	// Complete 2-disk zero-log MUST update all mirrors on both disks and restore RW!
	{
		devs, err := OpenDevices(d1+","+d2, "", false)
		if err != nil {
			t.Fatal(err)
		}
		rep, err := ZeroLogDevices(devs, ZeroLogOptions{Confirm: true, UnderstandDataLoss: true})
		if err != nil {
			for _, d := range devs {
				_ = d.Close()
			}
			t.Fatalf("multi-device ZeroLogDevices: %v", err)
		}
		if rep.DevicesUpdated != 2 || rep.SuperblocksUpdated != 4 {
			t.Fatalf("expected 2 devices / 4 superblocks updated, got %+v", rep)
		}
		fs, err := OpenMulti(devs)
		if err != nil {
			t.Fatalf("OpenMulti after zero-log: %v", err)
		}
		if fs.ReadOnly() || fs.ReadOnlyForced() {
			t.Fatalf("expected writable multi-device FS after zero-log")
		}
		if err := fs.WriteFile("/raid_ok.txt", []byte("multi-disk-rescued"), 0o644); err != nil {
			t.Fatal(err)
		}
		chk, err := fs.Check(CheckOptions{CheckData: true})
		if err != nil || chk.Errors != 0 {
			t.Fatalf("multi-device Check failed: err=%v rep=%+v", err, chk)
		}
		_ = fs.Close()
		for _, d := range devs {
			_ = d.Close()
		}
	}
}
