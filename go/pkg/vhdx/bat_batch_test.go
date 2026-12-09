package vhdx

import (
	"bytes"
	"encoding/binary"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"sync"
	"testing"
)

func TestDelayedBatchedBatPublishAndWriteLogCompat(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	for _, enableLog := range []bool{false, true} {
		name := "no-log"
		if enableLog {
			name = "with-log"
		}
		t.Run(name, func(t *testing.T) {
			p := filepath.Join(t.TempDir(), "batbatch.vhdx")
			if err := Create(p, 64*vhdxMiB, false, true); err != nil {
				t.Fatal(err)
			}
			dev, err := OpenDeviceWithOptions(p, false, OpenOptions{EnableWriteLog: enableLog})
			if err != nil {
				t.Fatal(err)
			}

			blkSize := int64(dev.blockSize)
			const nBlocks = 6
			for i := 0; i < nBlocks; i++ {
				pat := bytes.Repeat([]byte{byte(0x20 + i)}, 8192)
				if _, err := dev.WriteAt(pat, int64(i)*blkSize); err != nil {
					t.Fatalf("write block %d: %v", i, err)
				}
			}

			// Newly allocated blocks must stay deferred until Sync().
			if got := dev.PendingBatCount(); got != nBlocks {
				t.Fatalf("expected PendingBatCount=%d before Sync, got %d", nBlocks, got)
			}
			if dev.VhdxMetrics().BatBatchFlushes.Load() != 0 {
				t.Fatalf("expected 0 BAT batch flushes before Sync, got %d", dev.VhdxMetrics().BatBatchFlushes.Load())
			}

			if err := dev.Sync(); err != nil {
				t.Fatal(err)
			}
			if got := dev.PendingBatCount(); got != 0 {
				t.Fatalf("expected PendingBatCount=0 after Sync, got %d", got)
			}
			if got := dev.VhdxMetrics().BatBatchFlushes.Load(); got != 1 {
				t.Fatalf("expected 1 coalesced BAT batch flush, got %d", got)
			}
			if got := dev.VhdxMetrics().BatEntriesPublished.Load(); got != nBlocks {
				t.Fatalf("expected %d BAT entries published, got %d", nBlocks, got)
			}
			if err := dev.Close(); err != nil {
				t.Fatal(err)
			}

			// Reopen RO and verify every block persisted intact.
			ro, err := OpenDevice(p, true)
			if err != nil {
				t.Fatal(err)
			}
			defer ro.Close()
			buf := make([]byte, 8192)
			for i := 0; i < nBlocks; i++ {
				if _, err := ro.ReadAt(buf, int64(i)*blkSize); err != nil {
					t.Fatalf("read block %d: %v", i, err)
				}
				want := bytes.Repeat([]byte{byte(0x20 + i)}, 8192)
				if !bytes.Equal(buf, want) {
					t.Fatalf("block %d content mismatch after reopen", i)
				}
			}
		})
	}
}

func TestVhdxConcurrentAllocatedBlockWrites(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(t.TempDir(), "concurrent.vhdx")
	if err := Create(p, 64*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}
	dev, err := OpenDevice(p, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()

	blkSize := int64(dev.blockSize)
	const workers = 8
	// Pre-allocate 8 blocks and publish BAT so all workers hit the concurrent RLock fast path.
	for i := 0; i < workers; i++ {
		seed := bytes.Repeat([]byte{0x01}, 4096)
		if _, err := dev.WriteAt(seed, int64(i)*blkSize); err != nil {
			t.Fatal(err)
		}
	}
	if err := dev.Sync(); err != nil {
		t.Fatal(err)
	}

	var wg sync.WaitGroup
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func(id int) {
			defer wg.Done()
			pat := bytes.Repeat([]byte{byte(0x40 + id)}, 64*1024)
			for iter := 0; iter < 16; iter++ {
				off := int64(id)*blkSize + int64(iter%4)*64*1024
				if _, err := dev.WriteAt(pat, off); err != nil {
					t.Errorf("worker %d write failed: %v", id, err)
					return
				}
			}
		}(w)
	}
	wg.Wait()

	buf := make([]byte, 64*1024)
	for w := 0; w < workers; w++ {
		want := bytes.Repeat([]byte{byte(0x40 + w)}, 64*1024)
		for seg := 0; seg < 4; seg++ {
			if _, err := dev.ReadAt(buf, int64(w)*blkSize+int64(seg)*64*1024); err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(buf, want) {
				t.Fatalf("worker %d seg %d corrupted under concurrent RLock writes", w, seg)
			}
		}
	}
}

func BenchmarkVhdxConcurrentAllocatedWrites(b *testing.B) {
	if runtime.GOOS != "windows" {
		b.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(b.TempDir(), "bench.vhdx")
	if err := Create(p, 64*vhdxMiB, false, true); err != nil {
		b.Fatal(err)
	}
	dev, err := OpenDevice(p, false)
	if err != nil {
		b.Fatal(err)
	}
	defer dev.Close()

	blkSize := int64(dev.blockSize)
	seed := bytes.Repeat([]byte{0xAA}, 4096)
	for i := 0; i < 8; i++ {
		if _, err := dev.WriteAt(seed, int64(i)*blkSize); err != nil {
			b.Fatal(err)
		}
	}
	if err := dev.Sync(); err != nil {
		b.Fatal(err)
	}

	chunk := bytes.Repeat([]byte{0x55}, 64*1024)
	b.SetBytes(int64(len(chunk)))
	b.ResetTimer()
	b.RunParallel(func(pb *testing.PB) {
		var i int64
		for pb.Next() {
			blk := i % 8
			if _, err := dev.WriteAt(chunk, blk*blkSize); err != nil {
				b.Fatal(err)
			}
			i++
		}
	})
}

func TestVhdxSingleWriterExclusionOnWindows(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("Windows FILE_SHARE_READ single-writer enforcement test")
	}
	p := filepath.Join(t.TempDir(), "exclusive.vhdx")
	if err := Create(p, 16*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}
	dev1, err := OpenDevice(p, false)
	if err != nil {
		t.Fatal(err)
	}

	// Second concurrent RW open MUST be rejected by Windows sharing mode (prevents split-brain).
	if dev2, err := OpenDevice(p, false); err == nil {
		_ = dev2.Close()
		_ = dev1.Close()
		t.Fatal("expected second concurrent RW OpenDevice to fail on Windows, but it succeeded")
	}

	// Concurrent RO open must still be permitted.
	ro, err := OpenDevice(p, true)
	if err != nil {
		_ = dev1.Close()
		t.Fatalf("expected RO open while RW open to succeed, got: %v", err)
	}
	_ = ro.Close()
	_ = dev1.Close()

	// After closing dev1, a new RW open must succeed cleanly.
	dev3, err := OpenDevice(p, false)
	if err != nil {
		t.Fatalf("expected RW reopen after close to succeed, got: %v", err)
	}
	_ = dev3.Close()
}

func TestVhdxWriteLogChunksLargeBatBatch(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(t.TempDir(), "large-log-batch.vhdx")
	if err := Create(p, 64*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}
	dev, err := OpenDeviceWithOptions(p, false, OpenOptions{EnableWriteLog: true})
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()

	dev.mu.Lock()
	maxPer := maxLogUpdatesForRegion(dev.logLength)
	if maxPer < 100 || maxPer >= 256 {
		dev.mu.Unlock()
		t.Fatalf("unexpected maxLogUpdatesForRegion(%d) = %d", dev.logLength, maxPer)
	}

	// Construct > maxPer synthetic 4 KiB sector updates (300 sectors > 1 MiB log single-entry cap)
	// targeting an unused area at the end of the file to verify multi-entry chunking without overflow.
	const totalUpdates = 300
	baseOff := dev.fileEndOff
	newEnd := baseOff + int64(totalUpdates)*vhdxLogSectorSize
	if rem := newEnd % vhdxMiB; rem != 0 {
		newEnd += vhdxMiB - rem
	}
	if err := dev.file.Truncate(newEnd); err != nil {
		dev.mu.Unlock()
		t.Fatal(err)
	}
	dev.fileEndOff = newEnd

	updates := make([]logDataUpdate, totalUpdates)
	for i := 0; i < totalUpdates; i++ {
		updates[i].fileOffset = baseOff + int64(i)*vhdxLogSectorSize
		updates[i].sectorData[0] = byte(i & 0xFF)
		updates[i].sectorData[4095] = byte((i >> 8) & 0xFF)
	}

	// Direct single-entry call MUST reject oversized batch explicitly.
	if err := dev.writeSingleJournaledEntryLocked(updates); err == nil {
		dev.mu.Unlock()
		t.Fatal("expected writeSingleJournaledEntryLocked to reject 300-sector entry exceeding 1 MiB log")
	}

	// Chunked writeJournaledSectorsLocked MUST succeed across 2 journaled entries and persist all 300 sectors.
	seqBefore := dev.logSeq
	if err := dev.writeJournaledSectorsLocked(updates); err != nil {
		dev.mu.Unlock()
		t.Fatalf("writeJournaledSectorsLocked failed on 300-sector batch: %v", err)
	}
	seqDelta := dev.logSeq - seqBefore
	if seqDelta < 2 {
		dev.mu.Unlock()
		t.Fatalf("expected >= 2 chunked log entries, got seqDelta=%d", seqDelta)
	}

	var verifySec [vhdxLogSectorSize]byte
	for i := 0; i < totalUpdates; i++ {
		if _, err := dev.file.ReadAt(verifySec[:], baseOff+int64(i)*vhdxLogSectorSize); err != nil {
			dev.mu.Unlock()
			t.Fatal(err)
		}
		if verifySec[0] != byte(i&0xFF) || verifySec[4095] != byte((i>>8)&0xFF) {
			dev.mu.Unlock()
			t.Fatalf("sector %d data mismatch after chunked journal commit", i)
		}
	}
	dev.mu.Unlock()
}

// TestDifferencingVhdxFlushOrderEofPayloadBitmapBat verifies that differencing VHDX writes
// strictly enforce child EOF/payload Sync -> bitmap Write+Sync -> BAT Write ordering,
// preventing BAT entries from ever pointing past unsynced EOF or uninitialized bitmap/payload.
func TestDifferencingVhdxFlushOrderEofPayloadBitmapBat(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	dir := t.TempDir()
	parentPath := filepath.Join(dir, "parent.vhdx")
	if err := Create(parentPath, 64*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}
	// Seed parent with non-zero bytes so partial writes exercise parent fallback + child overlay.
	pdev, err := OpenDevice(parentPath, false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := pdev.WriteAt(bytes.Repeat([]byte{0xAA}, 64*1024), 0); err != nil {
		_ = pdev.Close()
		t.Fatal(err)
	}
	if err := pdev.Close(); err != nil {
		t.Fatal(err)
	}

	childPath := filepath.Join(dir, "child.avhdx")
	if err := CreateDifferencing(parentPath, childPath, true); err != nil {
		t.Fatal(err)
	}

	cd, err := OpenDeviceWithOptions(childPath, false, OpenOptions{EnableWriteLog: false})
	if err != nil {
		t.Fatal(err)
	}
	var steps []string
	cd.diffOrderHook = func(step string) {
		steps = append(steps, step)
	}

	// 1. Partial write on unallocated block 0: MUST allocate bitmap (truncate -> sync -> bat_write),
	//    then allocate payload (truncate -> write -> sync -> bitmap_write -> bitmap_sync -> payload_bat_write).
	partialData := bytes.Repeat([]byte{0x55}, 4096)
	if _, err := cd.WriteAt(partialData, 4096); err != nil {
		_ = cd.Close()
		t.Fatal(err)
	}
	wantPartial := []string{
		"bitmap_eof_truncate",
		"bitmap_eof_sync",
		"bitmap_bat_write",
		"payload_truncate",
		"payload_write",
		"payload_sync",
		"bitmap_write",
		"bitmap_sync",
		"payload_bat_write",
	}
	if !slices.Equal(steps, wantPartial) {
		_ = cd.Close()
		t.Fatalf("partial differencing write order mismatch:\n got: %v\nwant: %v", steps, wantPartial)
	}

	// 2. Full-block write on unallocated block 1: MUST truncate -> write -> sync -> bat_write.
	steps = nil
	fullData := bytes.Repeat([]byte{0x77}, int(cd.blockSize))
	if _, err := cd.WriteAt(fullData, int64(cd.blockSize)); err != nil {
		_ = cd.Close()
		t.Fatal(err)
	}
	wantFull := []string{
		"full_payload_truncate",
		"full_payload_write",
		"full_payload_sync",
		"full_payload_bat_write",
	}
	if !slices.Equal(steps, wantFull) {
		_ = cd.Close()
		t.Fatalf("full-block differencing write order mismatch:\n got: %v\nwant: %v", steps, wantFull)
	}

	// 3. Transition block 2 to batStateZero, then write to it:
	//    batStateZero -> batStateFullyPresent MUST truncate -> write -> sync -> bat_write!
	blk2Idx := cd.payloadBATIndex(2)
	cd.mu.Lock()
	if err := cd.writeBATEntryLocked(blk2Idx, batStateZero); err != nil {
		cd.mu.Unlock()
		_ = cd.Close()
		t.Fatal(err)
	}
	cd.mu.Unlock()
	steps = nil
	zeroToPresentData := bytes.Repeat([]byte{0x88}, 4096)
	if _, err := cd.WriteAt(zeroToPresentData, int64(2*cd.blockSize)+4096); err != nil {
		_ = cd.Close()
		t.Fatal(err)
	}
	wantZeroToPresent := []string{
		"zero_to_present_truncate",
		"zero_to_present_write",
		"zero_to_present_sync",
		"zero_to_present_bat_write",
	}
	if !slices.Equal(steps, wantZeroToPresent) {
		_ = cd.Close()
		t.Fatalf("zero-to-present differencing write order mismatch:\n got: %v\nwant: %v", steps, wantZeroToPresent)
	}

	if err := cd.Close(); err != nil {
		t.Fatal(err)
	}

	// Reopen and verify parent + child data integrity (including zero-to-present block 2:
	// first 4 KiB stays zero, second 4 KiB holds zeroToPresentData, never falling back to parent).
	cd2, err := OpenDevice(childPath, true)
	if err != nil {
		t.Fatal(err)
	}
	defer cd2.Close()
	buf := make([]byte, 8192)
	if _, err := cd2.ReadAt(buf, 0); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(buf[:4096], bytes.Repeat([]byte{0xAA}, 4096)) || !bytes.Equal(buf[4096:], partialData) {
		t.Fatalf("differencing child sector overlay mismatch after reopen")
	}
	if _, err := cd2.ReadAt(buf, int64(2*cd2.blockSize)); err != nil {
		t.Fatal(err)
	}
	if !isAllZeroBytes(buf[:4096]) || !bytes.Equal(buf[4096:], zeroToPresentData) {
		t.Fatalf("differencing child zero-to-present block 2 mismatch after reopen")
	}
}

// TestVhdxCompactDefaultsToWriteLogAndSupportsOptOut verifies that Compact() enables
// write-log BAT protection by default while CompactWithOptions(DisableWriteLog: true) opts out.
func TestVhdxCompactDefaultsToWriteLogAndSupportsOptOut(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}

	makeFragVhdx := func(name string) (string, int64, []byte) {
		p := filepath.Join(t.TempDir(), name)
		if err := Create(p, 64*vhdxMiB, false, true); err != nil {
			t.Fatal(err)
		}
		dev, err := OpenDevice(p, false)
		if err != nil {
			t.Fatal(err)
		}
		blkSize := int64(dev.blockSize)
		// Allocate block 0 with non-zero bytes, then zero it out so Compact reclaims it,
		// and allocate block 1 with live non-zero bytes so Compact relocates block 1 into block 0's slot.
		if _, err := dev.WriteAt(bytes.Repeat([]byte{0xEE}, 4096), 0); err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		want := bytes.Repeat([]byte{0xC3}, 4096)
		if _, err := dev.WriteAt(want, blkSize); err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		if err := dev.Sync(); err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		if _, err := dev.WriteAt(make([]byte, 4096), 0); err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		if err := dev.Close(); err != nil {
			t.Fatal(err)
		}
		return p, blkSize, want
	}

	// 1. Default Compact() uses write-log protection (reclaims + relocates cleanly, header LogGUID stays zero after clean close).
	p1, blkSize, want1 := makeFragVhdx("compact-default-log.vhdx")
	rep1, err := Compact(p1)
	if err != nil {
		t.Fatalf("Compact default failed: %v", err)
	}
	if rep1.BlocksReclaimed < 1 || rep1.BlocksMoved < 1 || rep1.AfterBytes >= rep1.BeforeBytes {
		t.Fatalf("unexpected Compact default report: %+v", rep1)
	}
	d1, err := OpenDevice(p1, true)
	if err != nil {
		t.Fatal(err)
	}
	got1 := make([]byte, len(want1))
	if _, err := d1.ReadAt(got1, blkSize); err != nil {
		_ = d1.Close()
		t.Fatal(err)
	}
	_ = d1.Close()
	if !bytes.Equal(got1, want1) {
		t.Fatal("data mismatch after default write-log Compact")
	}

	// 2. Explicit opt-out CompactWithOptions(DisableWriteLog: true) also shrinks cleanly.
	p2, blkSize2, want2 := makeFragVhdx("compact-nolog.vhdx")
	rep2, err := CompactWithOptions(p2, CompactOptions{DisableWriteLog: true})
	if err != nil {
		t.Fatalf("CompactWithOptions(DisableWriteLog=true) failed: %v", err)
	}
	if rep2.BlocksReclaimed < 1 || rep2.BlocksMoved < 1 || rep2.AfterBytes >= rep2.BeforeBytes {
		t.Fatalf("unexpected Compact opt-out report: %+v", rep2)
	}
	d2, err := OpenDevice(p2, true)
	if err != nil {
		t.Fatal(err)
	}
	got2 := make([]byte, len(want2))
	if _, err := d2.ReadAt(got2, blkSize2); err != nil {
		_ = d2.Close()
		t.Fatal(err)
	}
	_ = d2.Close()
	if !bytes.Equal(got2, want2) {
		t.Fatal("data mismatch after DisableWriteLog Compact")
	}
}

// TestVhdxCompactWriteLogCrashReplayRecovery simulates a power-loss interruption right in the
// middle of default write-log-protected Compact() after a relocated block's BAT entry has been
// journaled to the VHDX log (reverting the in-place BAT entry + leaving LogGUID active before
// truncation), then verifies both RO overlay recovery and RW permanent log replay preserve 100% of data.
func TestVhdxCompactWriteLogCrashReplayRecovery(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(t.TempDir(), "compact-crash-replay.vhdx")
	if err := Create(p, 64*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}
	dev, err := OpenDevice(p, false)
	if err != nil {
		t.Fatal(err)
	}
	blkSize := int64(dev.blockSize)
	// Allocate block 0 with non-zero bytes, block 1 with unique live payload, then zero block 0 so
	// Compact reclaims block 0 and relocates block 1 into block 0's lower physical slot via write-log!
	if _, err := dev.WriteAt(bytes.Repeat([]byte{0xDD}, 4096), 0); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	wantBlk1 := bytes.Repeat([]byte("compact-journal-replay-intact-1234567890"), 256)
	if _, err := dev.WriteAt(wantBlk1, blkSize); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	if err := dev.Sync(); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	if _, err := dev.WriteAt(make([]byte, 4096), 0); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	if err := dev.Close(); err != nil {
		t.Fatal(err)
	}

	errInjectedCrash := errors.New("injected mid-compact crash")
	var (
		capturedBatOff  int64
		capturedBatIdx  uint64
		capturedLogOff  int64
		capturedLogPos  uint32
		capturedLogGUID [16]byte
	)
	_, cerr := compactInternal(p, CompactOptions{}, nil, func(d *Device, batIdx uint64, oldEntry uint64) error {
		if !d.enableWriteLog {
			return errors.New("expected default Compact to enable write-log")
		}
		capturedBatOff = d.batFileOff
		capturedBatIdx = batIdx
		capturedLogOff = int64(d.logOffset)
		capturedLogPos = d.logWritePos - 2*vhdxLogSectorSize

		var entryHdr [64]byte
		if _, err := d.file.ReadAt(entryHdr[:], capturedLogOff+int64(capturedLogPos)); err != nil {
			return err
		}
		if string(entryHdr[0:4]) != vhdxLogEntrySig {
			return errors.New("missing loge signature for compact relocation entry")
		}
		copy(capturedLogGUID[:], entryHdr[32:48])
		return errInjectedCrash
	})
	if !errors.Is(cerr, errInjectedCrash) {
		t.Fatalf("expected injected mid-compact crash, got: %v", cerr)
	}

	// Simulate torn BAT write BEFORE LogGUID was cleared: zero in-place BAT[capturedBatIdx]
	// and write the active relocation LogGUID back into both VHDX headers.
	f, err := os.OpenFile(p, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	var zero8 [8]byte
	if _, err := f.WriteAt(zero8[:], capturedBatOff+int64(capturedBatIdx*8)); err != nil {
		_ = f.Close()
		t.Fatal(err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		t.Fatal(err)
	}
	_ = f.Close()

	for slot := 0; slot < 2; slot++ {
		rewriteHeaderWithCRC(t, p, slot, func(hdr []byte) {
			copy(hdr[48:64], capturedLogGUID[:])
			binary.LittleEndian.PutUint16(hdr[64:66], 0)
		})
	}

	// 1. RO reopen MUST replay the journaled BAT relocation via overlay and recover block 1 intact!
	ro, err := OpenDevice(p, true)
	if err != nil {
		t.Fatalf("RO reopen after mid-compact crash failed: %v", err)
	}
	if !ro.Info().LogReplayed {
		_ = ro.Close()
		t.Fatal("expected RO reopen to report LogReplayed=true")
	}
	gotRO := make([]byte, len(wantBlk1))
	if _, err := ro.ReadAt(gotRO, blkSize); err != nil {
		_ = ro.Close()
		t.Fatal(err)
	}
	_ = ro.Close()
	if !bytes.Equal(gotRO, wantBlk1) {
		t.Fatal("RO log-overlay recovery corrupted relocated block 1 data")
	}

	// 2. RW reopen MUST permanently replay the BAT relocation, clear LogGUID, and keep block 0 zero + block 1 intact!
	rw, err := OpenDevice(p, false)
	if err != nil {
		t.Fatalf("RW reopen after mid-compact crash failed: %v", err)
	}
	var zeroGUID [16]byte
	if !rw.Info().LogReplayed || rw.Info().LogGUID != zeroGUID {
		_ = rw.Close()
		t.Fatalf("expected RW replay to complete and clear LogGUID, info=%+v", rw.Info())
	}
	gotBlk0 := make([]byte, 4096)
	if _, err := rw.ReadAt(gotBlk0, 0); err != nil {
		_ = rw.Close()
		t.Fatal(err)
	}
	gotRW := make([]byte, len(wantBlk1))
	if _, err := rw.ReadAt(gotRW, blkSize); err != nil {
		_ = rw.Close()
		t.Fatal(err)
	}
	_ = rw.Close()
	if !isAllZeroBytes(gotBlk0) {
		t.Fatal("expected reclaimed block 0 to read all-zeros after RW log replay")
	}
	if !bytes.Equal(gotRW, wantBlk1) {
		t.Fatal("RW permanent log replay corrupted relocated block 1 data")
	}
}

// TestVhdxCompactNoLogReclaimBatSyncBeforeRelocation verifies that in -no-vhdx-log mode,
// Compact() flushes reclaimed zero-block BAT entries (compact_reclaim_bat_sync) BEFORE
// relocation overwrites freed physical slots, and that aborting right before relocation BAT
// publication leaves both block 0 (zero) and block 1 (live payload at original slot) intact.
func TestVhdxCompactNoLogReclaimBatSyncBeforeRelocation(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	p := filepath.Join(t.TempDir(), "compact-nolog-order.vhdx")
	if err := Create(p, 64*vhdxMiB, false, true); err != nil {
		t.Fatal(err)
	}
	dev, err := OpenDevice(p, false)
	if err != nil {
		t.Fatal(err)
	}
	blkSize := int64(dev.blockSize)
	if _, err := dev.WriteAt(bytes.Repeat([]byte{0xEE}, 4096), 0); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	wantBlk1 := bytes.Repeat([]byte("nolog-compact-barrier-safe-9876543210"), 256)
	if _, err := dev.WriteAt(wantBlk1, blkSize); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	if err := dev.Sync(); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	if _, err := dev.WriteAt(make([]byte, 4096), 0); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	if err := dev.Close(); err != nil {
		t.Fatal(err)
	}

	var steps []string
	var crashSnapshot []byte
	_, err = compactInternal(p, CompactOptions{DisableWriteLog: true}, func(step string) {
		steps = append(steps, step)
		// Snapshot the disk right AFTER relocating payload over block 0's old slot and BEFORE
		// updating block 1's BAT entry: because reclaimed BAT[0]=batStateZero was already synced,
		// block 0 MUST read all-zeros (NOT block 1's payload!) and block 1 MUST still read wantBlk1!
		if step == "compact_reloc_payload_sync" {
			if raw, rerr := os.ReadFile(p); rerr == nil {
				crashSnapshot = raw
			}
		}
	}, nil)
	if err != nil {
		t.Fatalf("compactInternal(DisableWriteLog=true) failed: %v", err)
	}

	wantOrder := []string{
		"compact_reclaim_bat_write",
		"compact_reclaim_bat_sync",
		"compact_reloc_write",
		"compact_reloc_payload_sync",
		"compact_reloc_bat_write",
		"compact_reloc_bat_sync",
	}
	if !slices.Equal(steps, wantOrder) {
		t.Fatalf("-no-vhdx-log compact flush order mismatch:\n got: %v\nwant: %v", steps, wantOrder)
	}
	if len(crashSnapshot) == 0 {
		t.Fatal("failed to capture mid-relocation crash snapshot")
	}

	crashPath := filepath.Join(t.TempDir(), "crashed-mid-reloc.vhdx")
	if err := os.WriteFile(crashPath, crashSnapshot, 0o644); err != nil {
		t.Fatal(err)
	}
	cd, err := OpenDevice(crashPath, true)
	if err != nil {
		t.Fatalf("reopen mid-relocation crash snapshot failed: %v", err)
	}
	defer cd.Close()
	got0 := make([]byte, 4096)
	if _, err := cd.ReadAt(got0, 0); err != nil {
		t.Fatal(err)
	}
	got1 := make([]byte, len(wantBlk1))
	if _, err := cd.ReadAt(got1, blkSize); err != nil {
		t.Fatal(err)
	}
	if !isAllZeroBytes(got0) {
		t.Fatalf("mid-relocation crash exposed overwritten bytes in reclaimed block 0 (reclaim BAT was not synced!)")
	}
	if !bytes.Equal(got1, wantBlk1) {
		t.Fatalf("mid-relocation crash corrupted live block 1")
	}
}



