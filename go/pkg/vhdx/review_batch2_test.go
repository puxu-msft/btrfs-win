package vhdx

import (
	"bytes"
	"encoding/binary"
	"hash/crc32"
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func rewriteVHDXHeader(t *testing.T, path string, slot int, mutate func([]byte)) {
	t.Helper()
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var hdr [4096]byte
	off := headerSlotOffset(slot)
	if _, err := f.ReadAt(hdr[:], off); err != nil {
		t.Fatal(err)
	}
	mutate(hdr[:])
	binary.LittleEndian.PutUint32(hdr[4:8], 0)
	crc := crc32.Checksum(hdr[:], vhdxCRC32CTable)
	binary.LittleEndian.PutUint32(hdr[4:8], crc)
	if _, err := f.WriteAt(hdr[:], off); err != nil {
		t.Fatal(err)
	}
	_ = f.Sync()
}

// TestBatch2_VHDXActiveHeaderAndDirtyLogFailOpen verifies VHDX-ACTIVE-HEADER & VHDX-DIRTY-LOG-FAIL-OPEN.
func TestBatch2_VHDXActiveHeaderAndDirtyLogFailOpen(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	// 1. Active header with Version==2 MUST be rejected even when older header has Version==1!
	t.Run("active_header_v2_rejected_no_fallback_to_v1", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "v2.vhdx")
		if err := Create(p, 64<<20, false, true); err != nil {
			t.Fatal(err)
		}
		rewriteVHDXHeader(t, p, 0, func(h []byte) {
			binary.LittleEndian.PutUint64(h[8:16], 10)
			binary.LittleEndian.PutUint16(h[66:68], 1)
		})
		rewriteVHDXHeader(t, p, 1, func(h []byte) {
			binary.LittleEndian.PutUint64(h[8:16], 20) // higher seq = active header!
			binary.LittleEndian.PutUint16(h[66:68], 2) // unsupported version 2
		})
		if d, err := OpenDevice(p, true); err == nil {
			_ = d.Close()
			t.Fatalf("expected VHDX with active header version 2 to be rejected")
		}
	})

	// 2. Both CRC-valid headers with identical SequenceNumber MUST be rejected!
	t.Run("equal_header_sequence_rejected", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "eqseq.vhdx")
		if err := Create(p, 64<<20, false, true); err != nil {
			t.Fatal(err)
		}
		rewriteVHDXHeader(t, p, 0, func(h []byte) { binary.LittleEndian.PutUint64(h[8:16], 42) })
		rewriteVHDXHeader(t, p, 1, func(h []byte) { binary.LittleEndian.PutUint64(h[8:16], 42) })
		if d, err := OpenDevice(p, true); err == nil {
			_ = d.Close()
			t.Fatalf("expected VHDX with identical header sequence numbers to be rejected")
		}
	})

	// 3. Non-zero LogGuid with empty log region MUST fail closed on BOTH RO and RW open!
	t.Run("dirty_log_guid_without_sequence_fails_closed", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "emptylog.vhdx")
		if err := Create(p, 64<<20, false, true); err != nil {
			t.Fatal(err)
		}
		dirtyGUID, _ := randomGUID()
		rewriteVHDXHeader(t, p, 1, func(h []byte) {
			binary.LittleEndian.PutUint64(h[8:16], 99)
			copy(h[48:64], dirtyGUID[:])
		})
		if d, err := OpenDevice(p, true); err == nil {
			_ = d.Close()
			t.Fatalf("expected RO open with non-zero LogGuid and empty log to fail")
		}
		if d, err := OpenDevice(p, false); err == nil {
			_ = d.Close()
			t.Fatalf("expected RW open with non-zero LogGuid and empty log to fail (must NOT clear LogGuid)")
		}
	})
}

// TestBatch2_VHDXUnvalidatedExtents verifies VHDX-UNVALIDATED-EXTENTS (BAT overlapping Metadata rejected).
func TestBatch2_VHDXUnvalidatedExtents(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(t.TempDir(), "badbat.vhdx")
	if err := Create(p, 64<<20, false, true); err != nil {
		t.Fatal(err)
	}
	d, err := OpenDevice(p, true)
	if err != nil {
		t.Fatal(err)
	}
	batOff := d.batFileOff
	_ = d.Close()

	// Point BAT[0] at FileOffsetMB = 1 (which overlaps the Log/Metadata/BAT region!)
	f, err := os.OpenFile(p, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	var eb [8]byte
	binary.LittleEndian.PutUint64(eb[:], (uint64(1)<<20)|batStateFullyPresent)
	if _, err := f.WriteAt(eb[:], batOff); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()

	if d2, err := OpenDevice(p, false); err == nil {
		_ = d2.Close()
		t.Fatalf("expected BAT extent overlapping container metadata region to be rejected")
	}
}

// TestBatch2_VHDXCompactPreservesDataWriteGUIDAndNoOverlap verifies VHDX-GUID-LIFECYCLE,
// VHDX-COMPACT-OVERLAP, VHDX-UNMAPPED-PARENT, and VHDX-DIFF-BITMAP-DURABILITY.
func TestBatch2_VHDXCompactPreservesDataWriteGUIDAndNoOverlap(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	dir := t.TempDir()
	parentPath := filepath.Join(dir, "parent.vhdx")
	childPath := filepath.Join(dir, "child.avhdx")

	if err := Create(parentPath, 64<<20, false, true); err != nil {
		t.Fatal(err)
	}
	pd, err := OpenDevice(parentPath, false)
	if err != nil {
		t.Fatal(err)
	}
	// Write block 0 and block 1 (2 MiB each), then zero block 0 so Compact reclaims it!
	blk0 := bytes.Repeat([]byte("A"), 4096)
	blk1 := bytes.Repeat([]byte("B"), 4096)
	if _, err := pd.WriteAt(blk0, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := pd.WriteAt(blk1, 2*1024*1024); err != nil {
		t.Fatal(err)
	}
	if _, err := pd.WriteAt(make([]byte, 4096), 0); err != nil {
		t.Fatal(err)
	}
	_ = pd.Sync()
	infoBefore := pd.Info()
	_ = pd.Close()

	// Create differencing child linked to parent's DataWriteGuid.
	if err := CreateDifferencing(parentPath, childPath, true); err != nil {
		t.Fatal(err)
	}

	// Compact parent: MUST rotate FileWriteGuid while preserving DataWriteGuid!
	rep, err := Compact(parentPath)
	if err != nil {
		t.Fatalf("Compact parent: %v", err)
	}
	if rep.BlocksReclaimed == 0 {
		t.Fatalf("expected Compact to reclaim zeroed block 0: %+v", rep)
	}
	pd2, err := OpenDevice(parentPath, true)
	if err != nil {
		t.Fatal(err)
	}
	infoAfter := pd2.Info()
	_ = pd2.Close()
	if infoAfter.FileWriteGUID == infoBefore.FileWriteGUID {
		t.Fatalf("expected Compact to rotate FileWriteGUID")
	}
	if infoAfter.DataWriteGUID != infoBefore.DataWriteGUID {
		t.Fatalf("VHDX-GUID-LIFECYCLE regression: Compact changed DataWriteGUID, breaking differencing child!")
	}

	// Child MUST still open cleanly against compacted parent and read block 1 accurately!
	cd, err := OpenDeviceWithOptions(childPath, false, OpenOptions{EnableWriteLog: true})
	if err != nil {
		t.Fatalf("child failed to open after parent Compact: %v", err)
	}
	got := make([]byte, 4096)
	if _, err := cd.ReadAt(got, 2*1024*1024); err != nil || !bytes.Equal(got, blk1) {
		t.Fatalf("child read from compacted parent mismatch: err=%v", err)
	}

	// Write partial sector to child with EnableWriteLog=true (tests VHDX-DIFF-BITMAP-DURABILITY journal path).
	patch := bytes.Repeat([]byte("C"), 512)
	if _, err := cd.WriteAt(patch, 2*1024*1024+512); err != nil {
		t.Fatalf("journaled diff partial write: %v", err)
	}
	// Verify sector 0 came from parent ("B") and sector 1 came from child ("C")!
	got2 := make([]byte, 1024)
	if _, err := cd.ReadAt(got2, 2*1024*1024); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got2[:512], bytes.Repeat([]byte("B"), 512)) || !bytes.Equal(got2[512:], patch) {
		t.Fatalf("differencing partial sector merge mismatch")
	}

	// Test VHDX-UNMAPPED-PARENT: BAT_STATE_UNMAPPED MUST return zeros (not fall back to parent)!
	cd.mu.Lock()
	batIdx1 := cd.payloadBATIndex(1)
	cd.batEntries[batIdx1] = batStateUnmapped
	cd.mu.Unlock()
	unmappedRead := make([]byte, 512)
	if _, err := cd.ReadAt(unmappedRead, 2*1024*1024); err != nil {
		t.Fatal(err)
	}
	if !isAllZeroBytes(unmappedRead) {
		t.Fatalf("VHDX-UNMAPPED-PARENT regression: BAT_STATE_UNMAPPED fell back to parent instead of returning zeros")
	}
	_ = cd.Close()
}

// TestBatch2_VHDXParentLocatorFallbackAndOrder verifies VHDX-PARENT-LOCATOR.
func TestBatch2_VHDXParentLocatorFallbackAndOrder(t *testing.T) {
	pl := &parentLocator{
		relativePath:  `.\parent.vhdx`,
		volumePath:    `\\?\Volume{12345678-1234-1234-1234-1234567890ab}\dir\parent.vhdx`,
		absoluteWin32: `C:\dir\parent.vhdx`,
	}
	cands := resolveParentCandidates(`C:\work\child.avhdx`, pl)
	if len(cands) != 3 {
		t.Fatalf("expected 3 candidates, got %v", cands)
	}
	// Verify order: relative -> volume -> absolute, and \\?\Volume{...} NOT stripped!
	if cands[1] != pl.volumePath {
		t.Fatalf("expected cands[1] to preserve volume_path %q, got %q", pl.volumePath, cands[1])
	}
	if cands[2] != pl.absoluteWin32 {
		t.Fatalf("expected cands[2] to be absolute_win32_path %q, got %q", pl.absoluteWin32, cands[2])
	}

	// Verify mismatched first candidate does NOT mask a valid second candidate!
	if runtime.GOOS != "windows" {
		return
	}
	dir := t.TempDir()
	wrongParent := filepath.Join(dir, "wrong.vhdx")
	rightParent := filepath.Join(dir, "right.vhdx")
	if err := Create(wrongParent, 32<<20, false, true); err != nil {
		t.Fatal(err)
	}
	if err := Create(rightParent, 32<<20, false, true); err != nil {
		t.Fatal(err)
	}
	rd, err := OpenDevice(rightParent, true)
	if err != nil {
		t.Fatal(err)
	}
	rightGUID := formatWindowsGUID(rd.dataWriteGUID)
	_ = rd.Close()

	pl2 := &parentLocator{
		parentLinkage: rightGUID,
		relativePath:  "wrong.vhdx", // exists on disk, wrong DataWriteGuid!
		absoluteWin32: rightParent,  // matches DataWriteGuid!
	}
	opened, err := openParentVHDX(filepath.Join(dir, "child.avhdx"), pl2, 0)
	if err != nil {
		t.Fatalf("expected openParentVHDX to skip mismatched first candidate and open valid second candidate, got %v", err)
	}
	_ = opened.Close()
}
