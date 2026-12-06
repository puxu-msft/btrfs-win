package btrfs

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

func TestPhase4CompressedWriteAllAlgosAndFallback(t *testing.T) {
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

	// Highly compressible 300 KiB payload (spans 3 x 128 KiB compressed extents: 128K + 128K + 44K).
	var compBuf bytes.Buffer
	for i := 0; compBuf.Len() < 300*1024; i++ {
		fmt.Fprintf(&compBuf, "BTRFS_PHASE4_COMPRESS_LINE_%06d_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n", i)
	}
	compPayload := compBuf.Bytes()[:300*1024]

	// Incompressible 64 KiB pseudo-random payload (must automatically fall back to CompressNone).
	incompPayload := deterministicPayload("incompressible_rand", 64*1024)

	algos := []struct {
		name string
		algo uint8
		path string
	}{
		{"zlib", CompressZlib, "/comp_zlib.bin"},
		{"zstd", CompressZstd, "/comp_zstd.bin"},
		{"lzo", CompressLZO, "/comp_lzo.bin"},
	}

	for _, a := range algos {
		if err := fs.WriteFileWithOptions(a.path, compPayload, 0o644, WriteOptions{HasCompress: true, Compress: a.algo}); err != nil {
			t.Fatalf("WriteFile(%s): %v", a.name, err)
		}
		exts, err := fs.FileExtents(a.path)
		if err != nil {
			t.Fatalf("FileExtents(%s): %v", a.name, err)
		}
		if len(exts) < 3 {
			t.Fatalf("%s: expected >= 3 extents for 300 KiB compressed file, got %d", a.name, len(exts))
		}
		for i, fe := range exts {
			if fe.Compression != a.algo {
				t.Fatalf("%s extent %d: compression=%d, want %d", a.name, i, fe.Compression, a.algo)
			}
			if fe.DiskNumBytes >= fe.RamBytes {
				t.Fatalf("%s extent %d: expected DiskNumBytes (%d) < RamBytes (%d)", a.name, i, fe.DiskNumBytes, fe.RamBytes)
			}
		}
		got, err := fs.ReadFile(a.path)
		if err != nil {
			t.Fatalf("ReadFile(%s): %v", a.name, err)
		}
		if !bytes.Equal(got, compPayload) {
			t.Fatalf("ReadFile(%s) content mismatch", a.name)
		}
	}

	// Verify incompressible data falls back to CompressNone even when zstd is requested.
	if err := fs.WriteFileWithOptions("/incomp_fallback.bin", incompPayload, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
		t.Fatal(err)
	}
	fbExts, err := fs.FileExtents("/incomp_fallback.bin")
	if err != nil {
		t.Fatal(err)
	}
	for _, fe := range fbExts {
		if fe.Compression != CompressNone {
			t.Fatalf("incompressible file unexpectedly stored compressed (%d)", fe.Compression)
		}
	}

	// Verify INODE_NOCOMPRESS (+m) suppresses default FS compression.
	if err := fs.SetCompression(CompressZstd); err != nil {
		t.Fatal(err)
	}
	if err := fs.CreateFile("/nocomp_flag.bin", 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetInodeFlags("/nocomp_flag.bin", InodeNoCompress, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.WriteAt("/nocomp_flag.bin", compPayload[:65536], 0); err != nil {
		t.Fatal(err)
	}
	ncExts, err := fs.FileExtents("/nocomp_flag.bin")
	if err != nil {
		t.Fatal(err)
	}
	for _, fe := range ncExts {
		if fe.Compression != CompressNone {
			t.Fatalf("INODE_NOCOMPRESS file unexpectedly compressed (%d)", fe.Compression)
		}
	}

	// Superblock must have both ZSTD and LZO incompat flags set.
	sb := fs.Superblock()
	if sb.IncompatFlags&IncompatCompressZstd == 0 || sb.IncompatFlags&IncompatCompressLZO == 0 {
		t.Fatalf("expected IncompatCompressZstd|IncompatCompressLZO in superblock, got 0x%x", sb.IncompatFlags)
	}

	if _, err := fs.Verify(); err != nil {
		t.Fatalf("Go Verify() failed: %v", err)
	}
	if err := fs.Close(); err != nil {
		t.Fatal(err)
	}
	_ = dev.Close()

	// Full Linux 6.18 kernel read + SHA-256 + btrfs check --readonly --check-data-csum!
	verifyWithLinuxOracle(t, imgPath, &verifyManifest{
		Exact: false,
		Entries: []verifyEntry{
			{Path: "comp_zlib.bin", Type: "file", Size: uint64(len(compPayload)), SHA256: sha256Hex(compPayload)},
			{Path: "comp_zstd.bin", Type: "file", Size: uint64(len(compPayload)), SHA256: sha256Hex(compPayload)},
			{Path: "comp_lzo.bin", Type: "file", Size: uint64(len(compPayload)), SHA256: sha256Hex(compPayload)},
			{Path: "incomp_fallback.bin", Type: "file", Size: uint64(len(incompPayload)), SHA256: sha256Hex(incompPayload)},
			{Path: "nocomp_flag.bin", Type: "file", Size: 65536, SHA256: sha256Hex(compPayload[:65536])},
		},
	}, true)
}

func TestPhase4SubvolSnapshotCOWAndDeleteOrdering(t *testing.T) {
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

	// 1. Create subvolume /sv_orig and populate enough files to create a multi-level B-tree (level >= 1) + regular extent.
	svOrigID, err := fs.SubvolCreate("/sv_orig")
	if err != nil {
		t.Fatalf("SubvolCreate /sv_orig: %v", err)
	}
	bigOrig := deterministicPayload("sv_big", 64*1024)
	if err := fs.WriteFile("/sv_orig/big.bin", bigOrig, 0o644); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 160; i++ {
		p := fmt.Sprintf("/sv_orig/f_%04d.txt", i)
		if err := fs.WriteFile(p, []byte(fmt.Sprintf("orig-entry-%04d-padding-data-for-multi-leaf", i)), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if fs.subvols[svOrigID].Level < 1 {
		t.Fatalf("expected /sv_orig B-tree level >= 1, got %d", fs.subvols[svOrigID].Level)
	}

	// 2. Create writable snapshot /snap_rw and read-only snapshot /snap_ro.
	if _, err := fs.SubvolSnapshot("/sv_orig", "/snap_rw", false); err != nil {
		t.Fatalf("SubvolSnapshot /snap_rw: %v", err)
	}
	if _, err := fs.SubvolSnapshot("/sv_orig", "/snap_ro", true); err != nil {
		t.Fatalf("SubvolSnapshot /snap_ro: %v", err)
	}

	// Read-only snapshot must reject writes!
	if err := fs.WriteFile("/snap_ro/blocked.txt", []byte("no"), 0o644); !errors.Is(err, ErrReadOnlyFS) {
		t.Fatalf("expected ErrReadOnlyFS writing to /snap_ro, got %v", err)
	}

	// 3. Diverge BOTH /sv_orig (original owner -> Case A FULL_BACKREF split!) AND /snap_rw (snapshot -> Case B split!).
	origPatch := deterministicPayload("orig_patch", 8192)
	if _, err := fs.WriteAt("/sv_orig/big.bin", origPatch, 8192); err != nil {
		t.Fatalf("modify /sv_orig/big.bin: %v", err)
	}
	if err := fs.WriteFile("/sv_orig/f_0001.txt", []byte("modified-in-orig"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Remove("/sv_orig/f_0002.txt"); err != nil {
		t.Fatal(err)
	}

	snapPatch := deterministicPayload("snap_patch", 8192)
	if _, err := fs.WriteAt("/snap_rw/big.bin", snapPatch, 16384); err != nil {
		t.Fatalf("modify /snap_rw/big.bin: %v", err)
	}
	if err := fs.WriteFile("/snap_rw/f_0001.txt", []byte("modified-in-snap"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Remove("/snap_rw/f_0003.txt"); err != nil {
		t.Fatal(err)
	}

	// Verify full isolation across all 3 trees!
	gotRO, err := fs.ReadFile("/snap_ro/big.bin")
	if err != nil || !bytes.Equal(gotRO, bigOrig) {
		t.Fatalf("/snap_ro/big.bin corrupted after fork writes!")
	}
	expectedSnapBig := append([]byte(nil), bigOrig...)
	copy(expectedSnapBig[16384:], snapPatch)
	gotSnap, err := fs.ReadFile("/snap_rw/big.bin")
	if err != nil || !bytes.Equal(gotSnap, expectedSnapBig) {
		t.Fatalf("/snap_rw/big.bin content mismatch")
	}

	// 4. Test nested subvolume deletion guard & set-ro toggle.
	if _, err := fs.SubvolCreate("/sv_orig/nested"); err != nil {
		t.Fatalf("SubvolCreate nested: %v", err)
	}
	if err := fs.SubvolDelete("/sv_orig"); !errors.Is(err, ErrNotEmpty) {
		t.Fatalf("expected ErrNotEmpty deleting subvol with nested child, got %v", err)
	}
	if err := fs.SubvolDelete("/sv_orig/nested"); err != nil {
		t.Fatalf("SubvolDelete nested: %v", err)
	}

	// Delete ORIGINAL /sv_orig FIRST while keeping /snap_rw and /snap_ro (stresses FULL_BACKREF + shared leaf survival!).
	if err := fs.SubvolDelete("/sv_orig"); err != nil {
		t.Fatalf("SubvolDelete /sv_orig: %v", err)
	}

	// Toggle /snap_ro to writable, write a file, then toggle back to read-only.
	if err := fs.SubvolSetRO("/snap_ro", false); err != nil {
		t.Fatalf("SubvolSetRO false: %v", err)
	}
	if err := fs.WriteFile("/snap_ro/toggled.txt", []byte("after-set-rw"), 0o644); err != nil {
		t.Fatalf("write after set-ro false: %v", err)
	}
	if err := fs.SubvolSetRO("/snap_ro", true); err != nil {
		t.Fatalf("SubvolSetRO true: %v", err)
	}
	if err := fs.WriteFile("/snap_ro/toggled2.txt", []byte("blocked"), 0o644); !errors.Is(err, ErrReadOnlyFS) {
		t.Fatalf("expected ErrReadOnlyFS after set-ro true, got %v", err)
	}

	// Snapshot /snap_rw again, then delete /snap_rw so only /snap_rw_copy and /snap_ro remain!
	if _, err := fs.SubvolSnapshot("/snap_rw", "/snap_rw_copy", false); err != nil {
		t.Fatal(err)
	}
	if err := fs.SubvolDelete("/snap_rw"); err != nil {
		t.Fatalf("SubvolDelete /snap_rw: %v", err)
	}

	if _, err := fs.Verify(); err != nil {
		t.Fatalf("Go Verify() after snapshot/delete stress failed: %v", err)
	}
	if err := fs.Close(); err != nil {
		t.Fatal(err)
	}
	_ = dev.Close()

	verifyWithLinuxOracle(t, imgPath, &verifyManifest{
		Exact: false,
		Entries: []verifyEntry{
			{Path: "snap_ro/big.bin", Type: "file", Size: uint64(len(bigOrig)), SHA256: sha256Hex(bigOrig)},
			{Path: "snap_ro/toggled.txt", Type: "file", Size: 12, SHA256: sha256Hex([]byte("after-set-rw"))},
			{Path: "snap_rw_copy/big.bin", Type: "file", Size: uint64(len(expectedSnapBig)), SHA256: sha256Hex(expectedSnapBig)},
			{Path: "snap_rw_copy/f_0001.txt", Type: "file", Size: 16, SHA256: sha256Hex([]byte("modified-in-snap"))},
		},
	}, true)
}

func TestPhase4ReflinkHardlinkExtRefXattrNoCOWAndLogRoot(t *testing.T) {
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

	// 1. Reflink (whole file + partial range + compressed reflink + COW divergence)
	srcData := deterministicPayload("reflink_src", 128*1024)
	if err := fs.WriteFile("/ref_src.bin", srcData, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.CloneFile("/ref_src.bin", "/ref_clone.bin"); err != nil {
		t.Fatalf("CloneFile: %v", err)
	}
	srcExts, err := fs.FileExtents("/ref_src.bin")
	if err != nil {
		t.Fatal(err)
	}
	cloneExts, err := fs.FileExtents("/ref_clone.bin")
	if err != nil {
		t.Fatal(err)
	}
	if len(srcExts) == 0 || len(cloneExts) == 0 || srcExts[0].DiskBytenr != cloneExts[0].DiskBytenr {
		t.Fatalf("reflink did not share physical DiskBytenr: src=%+v clone=%+v", srcExts, cloneExts)
	}

	// Modify clone -> must COW diverge without affecting src!
	clonePatch := deterministicPayload("reflink_patch", 8192)
	if _, err := fs.WriteAt("/ref_clone.bin", clonePatch, 16384); err != nil {
		t.Fatal(err)
	}
	expectedClone := append([]byte(nil), srcData...)
	copy(expectedClone[16384:], clonePatch)
	if gotSrc, err := fs.ReadFile("/ref_src.bin"); err != nil || !bytes.Equal(gotSrc, srcData) {
		t.Fatalf("reflink source modified after clone write!")
	}

	// Range clone from compressed source file
	compSrc := bytes.Repeat([]byte("COMPRESSED_REFLINK_BLOCK_0123456789ABCDEF"), 4096)[:128*1024]
	if err := fs.WriteFileWithOptions("/comp_ref_src.bin", compSrc, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
		t.Fatal(err)
	}
	if err := fs.CreateFile("/comp_ref_range.bin", 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.CloneRange("/comp_ref_src.bin", "/comp_ref_range.bin", 4096, 8192, 65536); err != nil {
		t.Fatalf("CloneRange compressed: %v", err)
	}
	expectedCompRange := make([]byte, 8192+65536)
	copy(expectedCompRange[8192:], compSrc[4096:4096+65536])

	// 2. Hard links (same dir + cross dir + >2048B triggering INODE_EXTREF + unlink one keeps survivor)
	hlData := []byte("hardlink shared payload")
	if err := fs.WriteFile("/hl_orig.txt", hlData, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Mkdir("/hl_dir", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := fs.Link("/hl_orig.txt", "/hl_dir/hl_cross.txt"); err != nil {
		t.Fatalf("Link cross-dir: %v", err)
	}
	// Create 35 long hardlinks in / to spill INODE_REF (> 2048B) into INODE_EXTREF!
	for i := 0; i < 35; i++ {
		name := fmt.Sprintf("/hl_ext_%02d_%s.txt", i, strings.Repeat("x", 60))
		if err := fs.Link("/hl_orig.txt", name); err != nil {
			t.Fatalf("Link extref %d: %v", i, err)
		}
	}
	fiHL, err := fs.Stat("/hl_orig.txt")
	if err != nil || fiHL.NLink != 37 {
		t.Fatalf("expected NLink=37, got %+v err=%v", fiHL, err)
	}
	// Remove an extref link and original link; cross-dir survivor must stay intact!
	if err := fs.Remove(fmt.Sprintf("/hl_ext_34_%s.txt", strings.Repeat("x", 60))); err != nil {
		t.Fatalf("Remove extref hardlink: %v", err)
	}
	if err := fs.Remove("/hl_orig.txt"); err != nil {
		t.Fatalf("Remove original hardlink: %v", err)
	}

	// 3. Extended Attributes (XATTR_ITEM)
	if err := fs.SetXattr("/hl_dir/hl_cross.txt", "user.author", []byte("btrfs-win-go")); err != nil {
		t.Fatalf("SetXattr 1: %v", err)
	}
	if err := fs.SetXattr("/hl_dir/hl_cross.txt", "user.tag", []byte("phase4")); err != nil {
		t.Fatalf("SetXattr 2: %v", err)
	}
	if err := fs.SetXattr("/hl_dir/hl_cross.txt", "user.temp", []byte("dropme")); err != nil {
		t.Fatalf("SetXattr 3: %v", err)
	}
	if err := fs.RemoveXattr("/hl_dir/hl_cross.txt", "user.temp"); err != nil {
		t.Fatalf("RemoveXattr: %v", err)
	}
	names, err := fs.ListXattrs("/hl_dir/hl_cross.txt")
	if err != nil || len(names) != 2 || names[0] != "user.author" || names[1] != "user.tag" {
		t.Fatalf("ListXattrs mismatch: %v err=%v", names, err)
	}
	if val, err := fs.GetXattr("/hl_dir/hl_cross.txt", "user.author"); err != nil || string(val) != "btrfs-win-go" {
		t.Fatalf("GetXattr mismatch: %q err=%v", val, err)
	}

	// 4. NOCOW (+C): exclusive overwrite MUST reuse physical DiskBytenr; shared reflink overwrite MUST COW!
	nocowInit := deterministicPayload("nocow_init", 16384)
	if err := fs.WriteFileWithOptions("/nocow.bin", nocowInit, 0o644, WriteOptions{NoCOW: true}); err != nil {
		t.Fatal(err)
	}
	ncExts1, err := fs.FileExtents("/nocow.bin")
	if err != nil || len(ncExts1) != 1 {
		t.Fatalf("expected 1 extent for /nocow.bin, got %+v err=%v", ncExts1, err)
	}
	origBytenr := ncExts1[0].DiskBytenr

	// Exclusive overwrite of 4 KiB block inside /nocow.bin -> must stay in-place at origBytenr!
	nocowPatch1 := deterministicPayload("nocow_p1", 4096)
	if _, err := fs.WriteAt("/nocow.bin", nocowPatch1, 4096); err != nil {
		t.Fatal(err)
	}
	ncExts2, err := fs.FileExtents("/nocow.bin")
	if err != nil || len(ncExts2) != 1 || ncExts2[0].DiskBytenr != origBytenr {
		t.Fatalf("NOCOW exclusive overwrite did not reuse physical extent: before=0x%x after=%+v", origBytenr, ncExts2)
	}
	expectedNoCOWClone := append([]byte(nil), nocowInit...)
	copy(expectedNoCOWClone[4096:], nocowPatch1)

	// Now share /nocow.bin via reflink -> subsequent overwrite MUST fall back to COW!
	if err := fs.CloneFile("/nocow.bin", "/nocow_clone.bin"); err != nil {
		t.Fatal(err)
	}
	nocowPatch2 := deterministicPayload("nocow_p2", 4096)
	if _, err := fs.WriteAt("/nocow.bin", nocowPatch2, 0); err != nil {
		t.Fatal(err)
	}
	expectedNoCOWAfter := append([]byte(nil), expectedNoCOWClone...)
	copy(expectedNoCOWAfter[0:], nocowPatch2)

	// Verify /nocow_clone.bin was NOT clobbered!
	if gotNCClone, err := fs.ReadFile("/nocow_clone.bin"); err != nil || !bytes.Equal(gotNCClone, expectedNoCOWClone) {
		t.Fatalf("NOCOW shared overwrite clobbered reflink clone (err=%v len=%d want=%d)", err, len(gotNCClone), len(expectedNoCOWClone))
	}

	if _, err := fs.Verify(); err != nil {
		t.Fatalf("Go Verify() failed: %v", err)
	}
	if err := fs.Close(); err != nil {
		t.Fatal(err)
	}

	// 5. Simulate a non-zero superblock log_root on a copy: Open MUST preserve log_root on disk
	// and force read-only degradation (LOG-REPLAY-TRUNCATED safety guarantee).
	logCopyPath := filepath.Join(t.TempDir(), "log_root_copy.img")
	origBytes, err := os.ReadFile(imgPath)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(logCopyPath, origBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	logDev, err := blockdev.Open(logCopyPath, false)
	if err != nil {
		t.Fatal(err)
	}
	sbRaw := make([]byte, SuperblockSize)
	if _, err := logDev.ReadAt(sbRaw, SuperblockOffset0); err != nil {
		t.Fatal(err)
	}
	dirtySB, err := ParseSuperblock(sbRaw, SuperblockOffset0)
	if err != nil {
		t.Fatal(err)
	}
	dirtySB.LogRoot = dirtySB.Root
	dirtySB.LogRootTransID = dirtySB.Generation
	for _, off := range SuperblockOffsets {
		if off+SuperblockSize > logDev.Size() {
			continue
		}
		raw, err := dirtySB.Marshal(uint64(off))
		if err != nil {
			t.Fatal(err)
		}
		if _, err := logDev.WriteAt(raw, off); err != nil {
			t.Fatal(err)
		}
	}
	_ = logDev.Sync()

	fsRec, err := Open(logDev)
	if err != nil {
		t.Fatalf("Open with non-zero log_root should degrade gracefully to RO, got error: %v", err)
	}
	if !fsRec.ReadOnlyForced() || !fsRec.ReadOnly() {
		t.Fatalf("expected ReadOnlyForced=true for non-zero log_root")
	}
	if fsRec.Superblock().LogRoot != dirtySB.LogRoot {
		t.Fatalf("expected non-zero LogRoot 0x%x to be preserved untouched, got 0x%x", dirtySB.LogRoot, fsRec.Superblock().LogRoot)
	}
	if err := fsRec.WriteFile("/blocked.txt", []byte("no"), 0o644); !errors.Is(err, ErrReadOnlyFS) {
		t.Fatalf("expected ErrReadOnlyFS when writing to log_root volume, got %v", err)
	}
	if err := fsRec.Close(); err != nil {
		t.Fatal(err)
	}
	_ = logDev.Close()
	_ = dev.Close()

	// Real Linux 6.18 kernel + btrfs check verification!
	verifyWithLinuxOracle(t, imgPath, &verifyManifest{
		Exact: false,
		Entries: []verifyEntry{
			{Path: "ref_src.bin", Type: "file", Size: uint64(len(srcData)), SHA256: sha256Hex(srcData)},
			{Path: "ref_clone.bin", Type: "file", Size: uint64(len(expectedClone)), SHA256: sha256Hex(expectedClone)},
			{Path: "comp_ref_src.bin", Type: "file", Size: uint64(len(compSrc)), SHA256: sha256Hex(compSrc)},
			{Path: "comp_ref_range.bin", Type: "file", Size: uint64(len(expectedCompRange)), SHA256: sha256Hex(expectedCompRange)},
			{Path: "hl_dir/hl_cross.txt", Type: "file", Size: uint64(len(hlData)), SHA256: sha256Hex(hlData)},
			{Path: "nocow.bin", Type: "file", Size: uint64(len(expectedNoCOWAfter)), SHA256: sha256Hex(expectedNoCOWAfter)},
			{Path: "nocow_clone.bin", Type: "file", Size: uint64(len(expectedNoCOWClone)), SHA256: sha256Hex(expectedNoCOWClone)},
		},
	}, true)
}
