package vhdx

import (
	"bytes"
	"path/filepath"
	"runtime"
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
