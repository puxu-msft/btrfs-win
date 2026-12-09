package vhdx

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"hash/crc32"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
)

func fileSHA256(t *testing.T, p string) [32]byte {
	t.Helper()
	raw, err := os.ReadFile(p)
	if err != nil {
		t.Fatalf("read %s: %v", p, err)
	}
	return sha256.Sum256(raw)
}

func makePattern(seed byte, size int) []byte {
	b := make([]byte, size)
	for i := range b {
		b[i] = byte((int(seed)*31 + i*17 + (i >> 8)) & 0xff)
		if b[i] == 0 {
			b[i] = 0x5a
		}
	}
	return b
}

func rewriteHeaderWithCRC(t *testing.T, path string, slot int, mutate func(hdr []byte)) {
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
}

func TestStrictHeaderVersionAndIsRequiredValidation(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}

	// 1. Header Version != 1 must be rejected.
	t.Run("header_version_rejected", func(t *testing.T) {
		p := filepath.Join(t.TempDir(), "badver.vhdx")
		if err := Create(p, 16*vhdxMiB, false, true); err != nil {
			t.Fatal(err)
		}
		for slot := 0; slot < 2; slot++ {
			rewriteHeaderWithCRC(t, p, slot, func(hdr []byte) {
				binary.LittleEndian.PutUint16(hdr[66:68], 2) // Version = 2 (unsupported)
			})
		}
		if _, err := OpenDevice(p, true); err == nil || !strings.Contains(err.Error(), "version") {
			t.Fatalf("expected unsupported version error, got %v", err)
		}
	})

	// 2. Unknown Region Table entry: IsRequired=1 rejected, IsRequired=0 accepted.
	t.Run("region_is_required", func(t *testing.T) {
		for _, req := range []uint32{0, 1} {
			p := filepath.Join(t.TempDir(), "reg.vhdx")
			if err := Create(p, 16*vhdxMiB, false, true); err != nil {
				t.Fatal(err)
			}
			f, err := os.OpenFile(p, os.O_RDWR, 0)
			if err != nil {
				t.Fatal(err)
			}
			for _, off := range []int64{0x30000, 0x40000} {
				var reg [65536]byte
				if _, err := f.ReadAt(reg[:], off); err != nil {
					t.Fatal(err)
				}
				cnt := binary.LittleEndian.Uint32(reg[8:12])
				base := 16 + cnt*32
				copy(reg[base:base+16], []byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16})
				binary.LittleEndian.PutUint64(reg[base+16:base+24], 5*vhdxMiB)
				binary.LittleEndian.PutUint32(reg[base+24:base+28], vhdxMiB)
				binary.LittleEndian.PutUint32(reg[base+28:base+32], req)
				binary.LittleEndian.PutUint32(reg[8:12], cnt+1)
				binary.LittleEndian.PutUint32(reg[4:8], 0)
				crc := crc32.Checksum(reg[:], vhdxCRC32CTable)
				binary.LittleEndian.PutUint32(reg[4:8], crc)
				if _, err := f.WriteAt(reg[:], off); err != nil {
					t.Fatal(err)
				}
			}
			// Ensure the optional test region at [5 MiB, 6 MiB) lies within the physical file size.
			if err := f.Truncate(6 * vhdxMiB); err != nil {
				t.Fatal(err)
			}
			_ = f.Close()

			dev, err := OpenDevice(p, true)
			if req == 1 {
				if err == nil || !strings.Contains(err.Error(), "unknown required region") {
					t.Fatalf("req=1: expected unknown required region error, got dev=%v err=%v", dev, err)
				}
			} else {
				if err != nil {
					t.Fatalf("req=0: expected open to succeed, got %v", err)
				}
				_ = dev.Close()
			}
		}
	})

	// 3. Unknown Metadata Table item: IsRequired=1 rejected, IsRequired=0 accepted.
	t.Run("metadata_is_required", func(t *testing.T) {
		for _, flags := range []uint32{0, metaFlagIsRequired} {
			p := filepath.Join(t.TempDir(), "meta.vhdx")
			if err := Create(p, 16*vhdxMiB, false, true); err != nil {
				t.Fatal(err)
			}
			f, err := os.OpenFile(p, os.O_RDWR, 0)
			if err != nil {
				t.Fatal(err)
			}
			var reg [65536]byte
			if _, err := f.ReadAt(reg[:], 0x30000); err != nil {
				t.Fatal(err)
			}
			var metaOff int64
			cnt := binary.LittleEndian.Uint32(reg[8:12])
			for i := uint32(0); i < cnt; i++ {
				base := 16 + i*32
				var g [16]byte
				copy(g[:], reg[base:base+16])
				if g == guidRegionMetadata {
					metaOff = int64(binary.LittleEndian.Uint64(reg[base+16 : base+24]))
				}
			}
			var meta [65536]byte
			if _, err := f.ReadAt(meta[:], metaOff); err != nil {
				t.Fatal(err)
			}
			mc := binary.LittleEndian.Uint16(meta[10:12])
			base := 32 + int(mc)*32
			copy(meta[base:base+16], []byte{0xaa, 0xbb, 0xcc, 0xdd, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0, 1, 2})
			binary.LittleEndian.PutUint32(meta[base+16:base+20], 65536)
			binary.LittleEndian.PutUint32(meta[base+20:base+24], 0)
			binary.LittleEndian.PutUint32(meta[base+24:base+28], flags)
			binary.LittleEndian.PutUint16(meta[10:12], mc+1)
			if _, err := f.WriteAt(meta[:], metaOff); err != nil {
				t.Fatal(err)
			}
			_ = f.Close()

			dev, err := OpenDevice(p, true)
			if flags != 0 {
				if err == nil || !strings.Contains(err.Error(), "unknown required metadata") {
					t.Fatalf("flags=IsRequired: expected error, got dev=%v err=%v", dev, err)
				}
			} else {
				if err != nil {
					t.Fatalf("flags=0: expected open to succeed, got %v", err)
				}
				_ = dev.Close()
			}
		}
	})
}

func TestFirstWriteGUIDRotation(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(t.TempDir(), "guidrot.vhdx")
	if err := Create(p, 16*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}

	ro0, err := OpenDevice(p, true)
	if err != nil {
		t.Fatal(err)
	}
	initInfo := ro0.Info()
	_ = ro0.Close()

	// Opening RW without writing must NOT rotate GUIDs or bump HeaderSequence.
	rwNoWrite, err := OpenDevice(p, false)
	if err != nil {
		t.Fatal(err)
	}
	var scratch [4096]byte
	if _, err := rwNoWrite.ReadAt(scratch[:], 0); err != nil {
		t.Fatal(err)
	}
	_ = rwNoWrite.Close()

	ro1, err := OpenDevice(p, true)
	if err != nil {
		t.Fatal(err)
	}
	if ro1.Info().FileWriteGUID != initInfo.FileWriteGUID || ro1.Info().DataWriteGUID != initInfo.DataWriteGUID || ro1.Info().HeaderSequence != initInfo.HeaderSequence {
		t.Fatalf("RW open with read-only activity rotated GUIDs unexpectedly")
	}
	_ = ro1.Close()

	// First write rotates both GUIDs once; subsequent writes in same session do NOT increment HeaderSequence again.
	rw, err := OpenDevice(p, false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := rw.WriteAt(makePattern(1, 4096), 4096); err != nil {
		t.Fatal(err)
	}
	afterFirst := rw.Info()
	if afterFirst.FileWriteGUID == initInfo.FileWriteGUID || afterFirst.DataWriteGUID == initInfo.DataWriteGUID {
		t.Fatalf("expected FileWriteGUID and DataWriteGUID to rotate on first write")
	}
	if afterFirst.HeaderSequence <= initInfo.HeaderSequence {
		t.Fatalf("expected HeaderSequence to increase: %d <= %d", afterFirst.HeaderSequence, initInfo.HeaderSequence)
	}

	// Second and third writes must keep HeaderSequence unchanged (zero hot-path header overhead).
	if _, err := rw.WriteAt(makePattern(2, 4096), 8192); err != nil {
		t.Fatal(err)
	}
	if _, err := rw.WriteAt(makePattern(3, 4096), 3*vhdxMiB); err != nil {
		t.Fatal(err)
	}
	afterThird := rw.Info()
	if afterThird.HeaderSequence != afterFirst.HeaderSequence {
		t.Fatalf("subsequent writes unexpectedly modified header sequence (%d -> %d)", afterFirst.HeaderSequence, afterThird.HeaderSequence)
	}
	_ = rw.Close()

	// Verify both header slots (0x10000 and 0x20000) persisted rotated GUIDs with valid CRCs.
	rawFile, err := os.ReadFile(p)
	if err != nil {
		t.Fatal(err)
	}
	for slot := 0; slot < 2; slot++ {
		off := headerSlotOffset(slot)
		hdr := append([]byte(nil), rawFile[off:off+4096]...)
		gotCRC := binary.LittleEndian.Uint32(hdr[4:8])
		binary.LittleEndian.PutUint32(hdr[4:8], 0)
		if crc32.Checksum(hdr, vhdxCRC32CTable) != gotCRC {
			t.Fatalf("header slot %d has invalid CRC32C", slot)
		}
		var fg, dg [16]byte
		copy(fg[:], hdr[16:32])
		copy(dg[:], hdr[32:48])
		if fg != afterFirst.FileWriteGUID || dg != afterFirst.DataWriteGUID {
			t.Fatalf("header slot %d GUID mismatch", slot)
		}
	}
}

func TestLogReplayROOverlayAndRWRecovery(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(t.TempDir(), "dirtylog.vhdx")
	if err := Create(p, 16*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}

	// Seed block 0 (at virtual offset 0) and block 1 (at virtual offset 2 MiB) so both are allocated in BAT.
	dev, err := OpenDevice(p, false)
	if err != nil {
		t.Fatal(err)
	}
	origBlk0 := makePattern(0x11, 4096)
	origBlk1 := makePattern(0x22, 4096)
	if _, err := dev.WriteAt(origBlk0, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := dev.WriteAt(origBlk1, int64(dev.blockSize)); err != nil {
		t.Fatal(err)
	}
	_ = dev.Sync()
	blk0PhysOff := int64((dev.batEntries[0] >> 20) << 20)
	blk1PhysOff := int64((dev.batEntries[1] >> 20) << 20)
	logOff := int64(dev.logOffset)
	fileEnd := uint64(dev.fileEndOff)
	_ = dev.Close()

	// Synthesize a dirty [MS-VHDX] §2.5 log sequence of 2 entries:
	// Entry 1 (seq=10, tail=0): Data Descriptor overwriting block 0's first 4 KiB with newBlk0.
	// Entry 2 (seq=11, tail=0): Zero Descriptor zeroing block 1's first 4 KiB.
	newBlk0 := makePattern(0x77, 4096)
	var secData [vhdxLogSectorSize]byte
	copy(secData[:], newBlk0)
	dirtyGUID, err := randomGUID()
	if err != nil {
		t.Fatal(err)
	}

	entry1 := buildLogEntryBytes(dirtyGUID, 10, 0, fileEnd, fileEnd, []logDataUpdate{
		{fileOffset: blk0PhysOff, sectorData: secData},
	})
	// Build entry 2 with a Zero Descriptor (4 KiB single sector, entryLen=4096).
	entry2 := make([]byte, vhdxLogSectorSize)
	copy(entry2[0:4], vhdxLogEntrySig)
	binary.LittleEndian.PutUint32(entry2[8:12], vhdxLogSectorSize)
	binary.LittleEndian.PutUint32(entry2[12:16], 0) // tail = offset of entry1
	binary.LittleEndian.PutUint64(entry2[16:24], 11)
	binary.LittleEndian.PutUint32(entry2[24:28], 1) // 1 zero descriptor
	copy(entry2[32:48], dirtyGUID[:])
	binary.LittleEndian.PutUint64(entry2[48:56], fileEnd)
	binary.LittleEndian.PutUint64(entry2[56:64], fileEnd)
	copy(entry2[64:68], vhdxLogZeroDescSig)
	binary.LittleEndian.PutUint32(entry2[68:72], 0)
	binary.LittleEndian.PutUint64(entry2[72:80], vhdxLogSectorSize)
	binary.LittleEndian.PutUint64(entry2[80:88], uint64(blk1PhysOff))
	binary.LittleEndian.PutUint64(entry2[88:96], 11)
	binary.LittleEndian.PutUint32(entry2[4:8], crc32.Checksum(entry2, vhdxCRC32CTable))

	f, err := os.OpenFile(p, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.WriteAt(entry1, logOff); err != nil {
		t.Fatal(err)
	}
	if _, err := f.WriteAt(entry2, logOff+int64(len(entry1))); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()

	for slot := 0; slot < 2; slot++ {
		rewriteHeaderWithCRC(t, p, slot, func(hdr []byte) {
			copy(hdr[48:64], dirtyGUID[:])
			binary.LittleEndian.PutUint16(hdr[64:66], 0)
		})
	}

	dirtyHash := fileSHA256(t, p)

	// 1. RO open must NOT modify disk, yet must expose replayed data + zeroed sector via overlay.
	ro, err := OpenDevice(p, true)
	if err != nil {
		t.Fatalf("RO open on dirty VHDX failed: %v", err)
	}
	if !ro.Info().LogReplayed {
		t.Fatalf("expected LogReplayed=true on RO dirty VHDX")
	}
	got0 := make([]byte, 4096)
	got1 := make([]byte, 4096)
	if _, err := ro.ReadAt(got0, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := ro.ReadAt(got1, int64(ro.blockSize)); err != nil {
		t.Fatal(err)
	}
	_ = ro.Close()

	if !bytes.Equal(got0, newBlk0) {
		t.Fatalf("RO overlay did not reflect replayed Data Descriptor on block 0")
	}
	if !isAllZeroBytes(got1) {
		t.Fatalf("RO overlay did not reflect replayed Zero Descriptor on block 1")
	}
	if fileSHA256(t, p) != dirtyHash {
		t.Fatalf("RO open modified the dirty VHDX file on disk!")
	}

	// 2. RW open must replay entries to disk and clear LogGuid in both headers.
	rw, err := OpenDevice(p, false)
	if err != nil {
		t.Fatalf("RW open on dirty VHDX failed: %v", err)
	}
	var zeroGUID [16]byte
	if !rw.Info().LogReplayed || rw.Info().LogGUID != zeroGUID {
		t.Fatalf("expected LogReplayed=true and cleared LogGUID, got %+v", rw.Info())
	}
	_ = rw.Close()

	// 3. Reopen RO cleanly: no replay needed, replayed data persisted.
	roClean, err := OpenDevice(p, true)
	if err != nil {
		t.Fatal(err)
	}
	if roClean.Info().LogReplayed || roClean.Info().LogGUID != zeroGUID {
		t.Fatalf("expected clean VHDX after RW replay, got %+v", roClean.Info())
	}
	if _, err := roClean.ReadAt(got0, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := roClean.ReadAt(got1, int64(roClean.blockSize)); err != nil {
		t.Fatal(err)
	}
	_ = roClean.Close()
	if !bytes.Equal(got0, newBlk0) || !isAllZeroBytes(got1) {
		t.Fatalf("replayed updates were not persisted to disk")
	}
}

func TestDifferencingMultiLevelAndLinkageGuard(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	tmp := t.TempDir()
	basePath := filepath.Join(tmp, "base.vhdx")
	child1Path := filepath.Join(tmp, "child1.avhdx")
	child2Path := filepath.Join(tmp, "child2.avhdx")

	if err := Create(basePath, 32*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}

	base, err := OpenDevice(basePath, false)
	if err != nil {
		t.Fatal(err)
	}
	blkSize := int64(base.blockSize)
	baseP0 := makePattern(0x31, 16384)
	baseP1 := makePattern(0x41, 16384)
	baseP2 := makePattern(0x51, 8192)
	if _, err := base.WriteAt(baseP0, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := base.WriteAt(baseP1, blkSize); err != nil {
		t.Fatal(err)
	}
	if _, err := base.WriteAt(baseP2, 2*blkSize); err != nil {
		t.Fatal(err)
	}
	_ = base.Sync()
	_ = base.Close()

	baseHashBefore := fileSHA256(t, basePath)

	// Level 1 differencing disk
	if err := CreateDifferencing(basePath, child1Path, true); err != nil {
		t.Fatalf("CreateDifferencing L1: %v", err)
	}
	if !IsVHDXPath(child1Path) {
		t.Fatalf("expected IsVHDXPath(.avhdx) == true")
	}
	c1, err := OpenDevice(child1Path, false)
	if err != nil {
		t.Fatalf("OpenDevice child1: %v", err)
	}
	if !c1.Info().HasParent {
		t.Fatalf("expected child1 HasParent=true")
	}

	// Sub-sector unaligned write inside block 0 (offset 100..600) + aligned write at 4096..8192.
	patch1 := makePattern(0x91, 500)
	patch2 := makePattern(0x92, 4096)
	if _, err := c1.WriteAt(patch1, 100); err != nil {
		t.Fatal(err)
	}
	if _, err := c1.WriteAt(patch2, 4096); err != nil {
		t.Fatal(err)
	}
	// Discard entire block 2 -> must read as zeros on child1, NOT parent baseP2!
	if err := c1.Discard(2*blkSize, blkSize); err != nil {
		t.Fatal(err)
	}
	_ = c1.Sync()
	_ = c1.Close()

	if fileSHA256(t, basePath) != baseHashBefore {
		t.Fatalf("parent base.vhdx was modified when writing to child1!")
	}

	// Level 2 differencing disk on top of child1
	if err := CreateDifferencing(child1Path, child2Path, true); err != nil {
		t.Fatalf("CreateDifferencing L2: %v", err)
	}
	c2, err := OpenDevice(child2Path, false)
	if err != nil {
		t.Fatalf("OpenDevice child2: %v", err)
	}
	patch3 := makePattern(0xA3, 1024)
	if _, err := c2.WriteAt(patch3, blkSize+2048); err != nil {
		t.Fatal(err)
	}
	_ = c2.Sync()

	// Concurrent verification across 3-level chain under -race.
	wantBlk0 := append([]byte(nil), baseP0...)
	copy(wantBlk0[100:600], patch1)
	copy(wantBlk0[4096:8192], patch2)

	wantBlk1 := append([]byte(nil), baseP1...)
	copy(wantBlk1[2048:3072], patch3)

	var wg sync.WaitGroup
	for g := 0; g < 6; g++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			b0 := make([]byte, len(wantBlk0))
			if _, err := c2.ReadAt(b0, 0); err != nil {
				t.Errorf("ReadAt blk0: %v", err)
				return
			}
			if !bytes.Equal(b0, wantBlk0) {
				t.Errorf("blk0 mismatch on L2 differencing chain")
			}
			b1 := make([]byte, len(wantBlk1))
			if _, err := c2.ReadAt(b1, blkSize); err != nil {
				t.Errorf("ReadAt blk1: %v", err)
				return
			}
			if !bytes.Equal(b1, wantBlk1) {
				t.Errorf("blk1 mismatch on L2 differencing chain")
			}
			b2 := make([]byte, len(baseP2))
			if _, err := c2.ReadAt(b2, 2*blkSize); err != nil {
				t.Errorf("ReadAt blk2: %v", err)
				return
			}
			if !isAllZeroBytes(b2) {
				t.Errorf("blk2 discarded in child1 bled parent data into child2")
			}
		}()
	}
	wg.Wait()
	_ = c2.Close()

	// Mutating base.vhdx rotates its DataWriteGuid -> opening child1 MUST fail linkage validation!
	baseMut, err := OpenDevice(basePath, false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := baseMut.WriteAt(makePattern(0xEE, 512), 128*1024); err != nil {
		t.Fatal(err)
	}
	_ = baseMut.Close()

	if _, err := OpenDevice(child1Path, true); err == nil || !strings.Contains(err.Error(), "linkage mismatch") {
		t.Fatalf("expected parent linkage mismatch after parent mutation, got %v", err)
	}
}

func TestDiscardSparseAndCompactShrink(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(t.TempDir(), "compact.vhdx")
	if err := Create(p, 32*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}

	dev, err := OpenDevice(p, false)
	if err != nil {
		t.Fatal(err)
	}
	blkSize := int64(dev.blockSize) // 2 MiB
	patterns := make([][]byte, 8)
	for i := 0; i < 8; i++ {
		patterns[i] = makePattern(byte(0x20+i), 8192)
		if _, err := dev.WriteAt(patterns[i], int64(i)*blkSize); err != nil {
			t.Fatal(err)
		}
	}
	// Discard blocks 0..3 (4 blocks = 8 MiB) and zero block 4 explicitly (another 2 MiB).
	if err := dev.Discard(0, 4*blkSize); err != nil {
		t.Fatal(err)
	}
	zeroBlk := make([]byte, blkSize)
	if _, err := dev.WriteAt(zeroBlk, 4*blkSize); err != nil {
		t.Fatal(err)
	}
	_ = dev.Sync()
	_ = dev.Close()

	rep, err := Compact(p)
	if err != nil {
		t.Fatalf("Compact failed: %v", err)
	}
	t.Logf("Compact report: before=%d after=%d saved=%d reclaimed=%d moved=%d",
		rep.BeforeBytes, rep.AfterBytes, rep.BeforeBytes-rep.AfterBytes, rep.BlocksReclaimed, rep.BlocksMoved)
	if rep.AfterBytes >= rep.BeforeBytes {
		t.Fatalf("expected physical size reduction, got before=%d after=%d", rep.BeforeBytes, rep.AfterBytes)
	}
	if rep.BeforeBytes-rep.AfterBytes < 5*blkSize {
		t.Fatalf("expected at least %d bytes reclaimed, saved only %d", 5*blkSize, rep.BeforeBytes-rep.AfterBytes)
	}
	if rep.BlocksMoved == 0 || rep.BlocksReclaimed == 0 {
		t.Fatalf("expected BlocksMoved>0 and BlocksReclaimed>0, got %+v", rep)
	}

	// Verify data integrity after compaction.
	ro, err := OpenDevice(p, true)
	if err != nil {
		t.Fatal(err)
	}
	defer ro.Close()
	buf := make([]byte, 8192)
	for i := 0; i < 5; i++ {
		if _, err := ro.ReadAt(buf, int64(i)*blkSize); err != nil {
			t.Fatal(err)
		}
		if !isAllZeroBytes(buf) {
			t.Fatalf("block %d expected zero after compact", i)
		}
	}
	for i := 5; i < 8; i++ {
		if _, err := ro.ReadAt(buf, int64(i)*blkSize); err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(buf, patterns[i]) {
			t.Fatalf("block %d corrupted after compact", i)
		}
	}
}

func TestOptInWriteLogJournalingAndSimulatedCrashReplay(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(t.TempDir(), "writelog.vhdx")
	if err := Create(p, 16*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}

	dev, err := OpenDeviceWithOptions(p, false, OpenOptions{EnableWriteLog: true})
	if err != nil {
		t.Fatal(err)
	}
	blkSize := int64(dev.blockSize)
	pat0 := makePattern(0x61, 8192)
	pat1 := makePattern(0x62, 8192)
	if _, err := dev.WriteAt(pat0, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := dev.WriteAt(pat1, blkSize); err != nil {
		t.Fatal(err)
	}
	if err := dev.Sync(); err != nil {
		t.Fatal(err)
	}
	var zeroGUID [16]byte
	if dev.Info().LogGUID != zeroGUID {
		t.Fatalf("expected LogGUID to be cleared after committed journaled BAT writes")
	}
	batOff := dev.batFileOff
	logOff := int64(dev.logOffset)
	// Locate the last log entry written (for block 1 BAT update) inside the circular log region.
	lastLogPos := dev.logWritePos - 2*vhdxLogSectorSize
	_ = dev.Close()

	// Simulate a crash BEFORE BAT[1] was applied and BEFORE LogGuid was cleared:
	// 1. Read the logged entry's LogGuid from the circular log buffer.
	// 2. Zero BAT[1] on disk.
	// 3. Put that LogGuid back into both VHDX headers.
	f, err := os.OpenFile(p, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	var entryHdr [64]byte
	if _, err := f.ReadAt(entryHdr[:], logOff+int64(lastLogPos)); err != nil {
		t.Fatal(err)
	}
	if string(entryHdr[0:4]) != vhdxLogEntrySig {
		t.Fatalf("expected 'loge' at lastLogPos=0x%x, got %q", lastLogPos, string(entryHdr[0:4]))
	}
	var loggedGUID [16]byte
	copy(loggedGUID[:], entryHdr[32:48])

	var zero8 [8]byte
	if _, err := f.WriteAt(zero8[:], batOff+8); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()

	for slot := 0; slot < 2; slot++ {
		rewriteHeaderWithCRC(t, p, slot, func(hdr []byte) {
			copy(hdr[48:64], loggedGUID[:])
			binary.LittleEndian.PutUint16(hdr[64:66], 0)
		})
	}

	// RO open must recover BAT[1] via overlay and read pat1 cleanly.
	ro, err := OpenDevice(p, true)
	if err != nil {
		t.Fatalf("RO crash recovery open failed: %v", err)
	}
	got1 := make([]byte, len(pat1))
	if _, err := ro.ReadAt(got1, blkSize); err != nil {
		t.Fatal(err)
	}
	_ = ro.Close()
	if !bytes.Equal(got1, pat1) {
		t.Fatalf("RO replay failed to recover journaled BAT[1]")
	}

	// RW open must permanently replay BAT[1] and clear LogGuid.
	rw, err := OpenDevice(p, false)
	if err != nil {
		t.Fatalf("RW crash recovery open failed: %v", err)
	}
	_ = rw.Close()

	ro2, err := OpenDevice(p, true)
	if err != nil {
		t.Fatal(err)
	}
	defer ro2.Close()
	if ro2.Info().LogGUID != zeroGUID {
		t.Fatalf("expected cleared LogGUID after RW replay")
	}
	got0 := make([]byte, len(pat0))
	if _, err := ro2.ReadAt(got0, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := ro2.ReadAt(got1, blkSize); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got0, pat0) || !bytes.Equal(got1, pat1) {
		t.Fatalf("post-replay data mismatch")
	}
}

func BenchmarkVHDXWriteLogOffVsOn(b *testing.B) {
	if runtime.GOOS != "windows" {
		b.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	const numBlocks = 16
	const diskSize = 64 * vhdxMiB
	payload := make([]byte, 4096)
	for i := range payload {
		payload[i] = byte(i*7 + 3)
	}

	for _, enableLog := range []bool{false, true} {
		name := "WriteLogOff"
		if enableLog {
			name = "WriteLogOn"
		}
		b.Run(name, func(b *testing.B) {
			b.ReportAllocs()
			for iter := 0; iter < b.N; iter++ {
				b.StopTimer()
				p := filepath.Join(b.TempDir(), "bench.vhdx")
				if err := Create(p, diskSize, false, true); err != nil {
					b.Fatal(err)
				}
				dev, err := OpenDeviceWithOptions(p, false, OpenOptions{EnableWriteLog: enableLog})
				if err != nil {
					b.Fatal(err)
				}
				blkSize := int64(dev.blockSize)
				b.StartTimer()

				for blk := 0; blk < numBlocks; blk++ {
					if _, err := dev.WriteAt(payload, int64(blk)*blkSize); err != nil {
						b.Fatal(err)
					}
				}
				if err := dev.Sync(); err != nil {
					b.Fatal(err)
				}

				b.StopTimer()
				_ = dev.Close()
			}
		})
	}
}
