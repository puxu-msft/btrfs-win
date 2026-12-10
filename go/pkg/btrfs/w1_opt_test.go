package btrfs

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

type benchSyncCounterDev struct {
	blockdev.Device
	syncCalls atomic.Int64
}

func (c *benchSyncCounterDev) Sync() error {
	c.syncCalls.Add(1)
	return c.Device.Sync()
}

func TestPostSbSyncModeParsingAndMetricsConfig(t *testing.T) {
	// Verify global default is "always" across DefaultFSOptions and every TuningProfile.
	if def := DefaultFSOptions(); def.PostSbSync != PostSbSyncAlways {
		t.Fatalf("DefaultFSOptions().PostSbSync = %v, want always", def.PostSbSync)
	}
	for _, prof := range []TuningProfile{ProfileDefault, ProfileHdd, ProfileSsd, ProfileLowMem} {
		if opts := ResolveFSOptions(ResolveOptionsInput{Profile: prof}); opts.PostSbSync != PostSbSyncAlways {
			t.Fatalf("profile %s defaulted PostSbSync to %v, want always", TuningProfileName(prof), opts.PostSbSync)
		}
	}

	for _, tc := range []struct {
		in   string
		want PostSbSyncMode
	}{
		{"on-flush", PostSbSyncOnFlush},
		{"ON-FLUSH", PostSbSyncOnFlush},
		{" always ", PostSbSyncAlways},
		{"ALWAYS", PostSbSyncAlways},
	} {
		got, err := ParsePostSbSyncMode(tc.in)
		if err != nil || got != tc.want {
			t.Fatalf("ParsePostSbSyncMode(%q) = (%v, %v), want (%v, nil)", tc.in, got, err, tc.want)
		}
	}
	for _, bad := range []string{"", "never", "on_flush", "true", "invalid"} {
		if _, err := ParsePostSbSyncMode(bad); err == nil {
			t.Fatalf("ParsePostSbSyncMode(%q) expected error, got nil", bad)
		}
	}

	// Verify metrics.json exposes config.post_sb_sync accurately for both modes.
	for _, mode := range []PostSbSyncMode{PostSbSyncOnFlush, PostSbSyncAlways} {
		opts := ResolveFSOptions(ResolveOptionsInput{
			Profile:         ProfileSsd,
			PostSbSync:      mode,
			FlushIntervalMs: -1,
		})
		fs, _ := makeCrashSimTestFS(t, 64*1024*1024, opts)
		raw, err := SerializeMetricsSnapshotJSON(fs, fs.DeviceSet(), nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		var doc map[string]any
		if err := json.Unmarshal(raw, &doc); err != nil {
			t.Fatal(err)
		}
		cfg := doc["config"].(map[string]any)
		wantName := PostSbSyncModeName(mode)
		if cfg["post_sb_sync"] != wantName {
			t.Fatalf("metrics config.post_sb_sync = %v, want %q", cfg["post_sb_sync"], wantName)
		}
	}
}

func TestPostSbSyncOnFlushVsAlwaysSyncCounts(t *testing.T) {
	run := func(mode PostSbSyncMode) (afterIntermediateSyncs int64, needsAfterIntermediate bool, totalSyncsAfterFlush int64) {
		opts := ResolveFSOptions(ResolveOptionsInput{
			Profile:         ProfileDefault,
			PostSbSync:      mode,
			DirtyMB:         1, // 1 MiB threshold
			FlushIntervalMs: -1,
		})
		fs, cdev := makeCrashSimTestFS(t, 64*1024*1024, opts)
		fi, err := fs.CreateFileReturnInfo("/seq.bin", 0o644)
		if err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}
		cdev.ResetCounters()

		// Write 2 x 1 MiB -> triggers 2 intermediate TriggerThreshold commits.
		blk := bytes.Repeat([]byte{0x33}, 1024*1024)
		for i := 0; i < 2; i++ {
			if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "seq.bin", blk, int64(i)*1024*1024); err != nil {
				t.Fatal(err)
			}
		}
		afterIntermediateSyncs = cdev.syncCalls.Load()
		needsAfterIntermediate = fs.needsDiskSync.Load()

		// Verify real power-loss durability at the intermediate boundary!
		midLossFS := verifyCrashImage(t, cdev.SimulatePowerLoss(), "mid-power-loss-"+PostSbSyncModeName(mode))
		midData, rerr := midLossFS.ReadFile("/seq.bin")
		_ = midLossFS.Close()
		if rerr != nil {
			t.Fatalf("mode=%s mid power-loss read failed: %v", PostSbSyncModeName(mode), rerr)
		}
		if mode == PostSbSyncAlways {
			if len(midData) != 2*1024*1024 {
				t.Fatalf("mode=always: expected full 2 MiB durable before explicit Sync, got %d bytes", len(midData))
			}
		} else {
			// Under on-flush, commit 2's pre_sb_sync made commit 1 (1 MiB) durable while commit 2's SB is un-synced.
			if len(midData) != 1024*1024 {
				t.Fatalf("mode=on-flush: expected 1 MiB durable before final Sync, got %d bytes", len(midData))
			}
		}

		// Explicit Flush with ZERO new dirty data must sync pending superblock in on-flush mode,
		// and be a no-op in always mode.
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}
		if fs.needsDiskSync.Load() {
			t.Fatalf("mode=%s: needsDiskSync still true after explicit Sync()", PostSbSyncModeName(mode))
		}
		totalSyncsAfterFlush = cdev.syncCalls.Load()

		// After explicit Sync(), power loss MUST retain all 2 MiB cleanly in BOTH modes!
		finalLossFS := verifyCrashImage(t, cdev.SimulatePowerLoss(), "final-power-loss-"+PostSbSyncModeName(mode))
		finalData, ferr := finalLossFS.ReadFile("/seq.bin")
		_ = finalLossFS.Close()
		if ferr != nil || len(finalData) != 2*1024*1024 {
			t.Fatalf("mode=%s final power-loss expected 2 MiB intact, got len=%d err=%v", PostSbSyncModeName(mode), len(finalData), ferr)
		}
		return
	}

	onFlushMid, onFlushNeeds, onFlushTotal := run(PostSbSyncOnFlush)
	alwaysMid, alwaysNeeds, alwaysTotal := run(PostSbSyncAlways)

	// on-flush: 2 threshold commits = 2 pre_sb_syncs (0 post_sb_syncs) + 1 final Flush sync = 3 total!
	if onFlushMid != 2 || !onFlushNeeds || onFlushTotal != 3 {
		t.Fatalf("on-flush unexpected syncs: mid=%d needs=%v total=%d (want 2, true, 3)", onFlushMid, onFlushNeeds, onFlushTotal)
	}
	// always: 2 threshold commits = 4 syncs (2 pre + 2 post), needsDiskSync=false, final empty Sync = 0 extra = 4 total!
	if alwaysMid != 4 || alwaysNeeds || alwaysTotal != 4 {
		t.Fatalf("always unexpected syncs: mid=%d needs=%v total=%d (want 4, false, 4)", alwaysMid, alwaysNeeds, alwaysTotal)
	}
}

func TestDeferredPostSbSyncPinnedAwaitingNoReuseAndRelease(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		Profile:         ProfileDefault,
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         1,
		FlushIntervalMs: -1,
	})
	fs, cdev := makeCrashSimTestFS(t, 64*1024*1024, opts)

	// 1. Write & durably sync initial 1 MiB file, record its physical data extent [oldStart, oldEnd).
	fi, err := fs.CreateFileReturnInfo("/overwrite.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	buf1 := bytes.Repeat([]byte{0x11}, 1024*1024)
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "overwrite.bin", buf1, 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	exts1, err := fs.FileExtents("/overwrite.bin")
	if err != nil || len(exts1) != 1 {
		t.Fatalf("expected 1 initial extent, got %d (err=%v)", len(exts1), err)
	}
	oldStart := exts1[0].DiskBytenr
	oldEnd := oldStart + exts1[0].DiskNumBytes

	// 2. Overwrite entire 1 MiB via threshold commit (syncToDisk=false):
	//    old extent MUST enter pinnedAwaitingSync and NOT be reused before next SyncAll().
	cdev.syncCalls.Store(0)
	buf2 := bytes.Repeat([]byte{0x22}, 1024*1024)
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "overwrite.bin", buf2, 0); err != nil {
		t.Fatal(err)
	}
	if !fs.needsDiskSync.Load() {
		t.Fatal("expected needsDiskSync=true after intermediate threshold commit")
	}
	if cdev.syncCalls.Load() != 1 {
		t.Fatalf("expected exactly 1 pre_sb_sync on intermediate commit, got %d", cdev.syncCalls.Load())
	}

	fs.mu.Lock()
	pinnedAfterG := fs.alloc.totalPinnedAwaitingBytes()
	// Reset hintCursor to start of BG to try forcing allocator to reuse oldStart if it weren't pinned!
	if bg := fs.alloc.findBG(oldStart); bg != nil {
		bg.hintCursor = bg.item.Start
	}
	fs.mu.Unlock()
	if pinnedAfterG < 1024*1024 {
		t.Fatalf("expected >= 1 MiB in pinnedAwaitingSync after deferred overwrite, got %d", pinnedAfterG)
	}

	// 3. Allocate a new 1 MiB file in the next intermediate commit (G+1):
	//    Its new extent MUST NOT overlap [oldStart, oldEnd) because G's superblock wasn't synced when G+1 allocated!
	fiNew, err := fs.CreateFileReturnInfo("/probe.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	buf3 := bytes.Repeat([]byte{0x33}, 1024*1024)
	if _, _, err := fs.WriteAtByInoReturnInfo(fiNew.SubvolID, fiNew.Ino, "probe.bin", buf3, 0); err != nil {
		t.Fatal(err)
	}

	// Inspect /probe.bin's committed extent WITHOUT calling fs.FileExtents() (which calls Sync()).
	var extsNew []FileExtent
	fs.mu.RLock()
	rootBytenr, ok := fs.liveSubvolRootLocked(fiNew.SubvolID)
	if !ok {
		fs.mu.RUnlock()
		t.Fatal("missing subvol root")
	}
	scanErr := fs.ScanRange(rootBytenr,
		DiskKey{ObjectID: fiNew.Ino, Type: ExtentDataKey, Offset: 0},
		DiskKey{ObjectID: fiNew.Ino, Type: ExtentDataKey, Offset: ^uint64(0)},
		func(item LeafItem) error {
			fe, perr := ParseFileExtent(item.Key.Offset, item.Data)
			if perr != nil {
				return perr
			}
			extsNew = append(extsNew, fe)
			return nil
		})
	pinnedAfterG1 := fs.alloc.totalPinnedAwaitingBytes()
	fs.mu.RUnlock()
	if scanErr != nil || len(extsNew) != 1 {
		t.Fatalf("expected 1 probe extent, got %d (err=%v)", len(extsNew), scanErr)
	}
	newStart := extsNew[0].DiskBytenr
	newEnd := newStart + extsNew[0].DiskNumBytes
	if newStart < oldEnd && newEnd > oldStart {
		t.Fatalf("CRASH-CONSISTENCY VIOLATION: allocated [0x%x, 0x%x) overlapped unsynced pinned [0x%x, 0x%x)!",
			newStart, newEnd, oldStart, oldEnd)
	}

	// G+1's pre_sb_sync already made G's superblock durable, so G's 1 MiB data extent MUST now be released,
	// while G+1 itself still has needsDiskSync=true (waiting for explicit Sync or next commit)!
	if pinnedAfterG1 >= 1024*1024 {
		t.Fatalf("expected G's 1 MiB data pin released by G+1's pre_sb_sync, still pinned=%d", pinnedAfterG1)
	}
	if !fs.needsDiskSync.Load() {
		t.Fatal("expected needsDiskSync=true after G+1 intermediate commit")
	}

	// Real power-loss check right before G+1's explicit Sync: G's overwrite (buf2) MUST be durable and Check -data 0 errors!
	fsLossG1 := verifyCrashImage(t, cdev.SimulatePowerLoss(), "power-loss-after-G1-pre-sync")
	gotG1, err := fsLossG1.ReadFile("/overwrite.bin")
	_ = fsLossG1.Close()
	if err != nil || !bytes.Equal(gotG1, buf2) {
		t.Fatalf("power loss after G+1 pre_sb_sync did not preserve G's buf2: err=%v", err)
	}

	// 4. Explicit Sync() with zero dirty data must flush G+1's superblock and drop pinnedAwaiting to 0.
	syncsBefore := cdev.syncCalls.Load()
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if cdev.syncCalls.Load() != syncsBefore+1 {
		t.Fatalf("expected explicit Sync() to run 1 pending post_sb_sync, got delta=%d", cdev.syncCalls.Load()-syncsBefore)
	}
	if fs.needsDiskSync.Load() {
		t.Fatal("expected needsDiskSync=false after explicit Sync()")
	}
	fs.mu.Lock()
	pinnedFinal := fs.alloc.totalPinnedAwaitingBytes()
	fs.mu.Unlock()
	if pinnedFinal != 0 {
		t.Fatalf("expected 0 pinnedAwaitingBytes after explicit Sync(), got %d", pinnedFinal)
	}

	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Errors > 0 {
		t.Fatalf("Check failed: err=%v errs=%d", err, rep.Errors)
	}
}

func TestDeferredPostSbSyncGatesOnlineDiscard(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		Profile:         ProfileDefault,
		PostSbSync:      PostSbSyncOnFlush,
		Discard:         true,
		DirtyMB:         1,
		FlushIntervalMs: -1,
	})
	fs, cdev := makeCrashSimTestFS(t, 64*1024*1024, opts)

	fi, err := fs.CreateFileReturnInfo("/trim.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	pat1 := bytes.Repeat([]byte{0x55}, 1024*1024)
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "trim.bin", pat1, 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	cdev.ResetCounters()

	// Overwrite via intermediate threshold commit (post_sb_sync skipped): MUST NOT discard freed extent yet!
	pat2 := bytes.Repeat([]byte{0x66}, 1024*1024)
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "trim.bin", pat2, 0); err != nil {
		t.Fatal(err)
	}
	if got := cdev.discardCalls.Load(); got != 0 {
		t.Fatalf("expected 0 Discard calls before post_sb_sync, got %d", got)
	}
	// Real power loss before Sync(): crashSimDevice zeroes discarded blocks, so pat1 MUST still be 100% intact!
	fsLoss1 := verifyCrashImage(t, cdev.SimulatePowerLoss(), "online-discard-before-post-sb-sync")
	gotLoss1, err := fsLoss1.ReadFile("/trim.bin")
	_ = fsLoss1.Close()
	if err != nil || !bytes.Equal(gotLoss1, pat1) {
		t.Fatalf("power loss before post_sb_sync corrupted pat1 (premature TRIM?): err=%v", err)
	}

	// Explicit Sync() persists superblock and MUST now flush the deferred zeroing discard cleanly!
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if got := cdev.discardCalls.Load(); got == 0 {
		t.Fatal("expected deferred Discard to fire after explicit Sync()")
	}
	fsLoss2 := verifyCrashImage(t, cdev.SimulatePowerLoss(), "online-discard-after-post-sb-sync")
	gotLoss2, err := fsLoss2.ReadFile("/trim.bin")
	_ = fsLoss2.Close()
	if err != nil || !bytes.Equal(gotLoss2, pat2) {
		t.Fatalf("power loss after post_sb_sync + zeroing discard corrupted pat2: err=%v", err)
	}
}

func TestDirtySegPoolConcurrentReadWriteCommitRollbackNoRace(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		Profile:         ProfileSsd,
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         4,
		BackpressureMB:  16,
		FlushIntervalMs: 15,
	})
	fs, _ := makeCrashSimTestFS(t, 128*1024*1024, opts)

	// 1. Multi-segment streaming > 16 MiB (exercises 4K->64K->256K->1M->2M->4M->8M + direct 8M seg-2 reuse)
	//    with concurrent readers verifying zero use-after-return / pool corruption!
	fiBig, err := fs.CreateFileReturnInfo("/stream20m.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	const totalBig = 20 * 1024 * 1024
	const step = 64 * 1024
	const numSteps = totalBig / step

	var stopRead atomic.Bool
	var wg sync.WaitGroup
	wg.Add(2)
	for r := 0; r < 2; r++ {
		go func() {
			defer wg.Done()
			buf := make([]byte, 128*1024)
			for !stopRead.Load() {
				_, _ = fs.ReadAtByIno(fiBig.SubvolID, fiBig.Ino, buf, 0)
				_, _ = fs.StatByIno(fiBig.SubvolID, fiBig.Ino, "stream20m.bin")
			}
		}()
	}

	for i := 0; i < numSteps; i++ {
		pat := bytes.Repeat([]byte{byte((i*7 + 3) & 0xFF)}, step)
		if _, _, err := fs.WriteAtByInoReturnInfo(fiBig.SubvolID, fiBig.Ino, "stream20m.bin", pat, int64(i)*step); err != nil {
			stopRead.Store(true)
			wg.Wait()
			t.Fatalf("stream write step %d: %v", i, err)
		}
	}
	// Random overwrite + truncate + regrow on another pooled file concurrently
	fiRand, err := fs.CreateFileReturnInfo("/randpool.bin", 0o644)
	if err != nil {
		stopRead.Store(true)
		wg.Wait()
		t.Fatal(err)
	}
	for i := 0; i < 64; i++ {
		off := int64(((i * 13) % 32) * 4096)
		p := bytes.Repeat([]byte{byte(i)}, 12*1024)
		if _, _, err := fs.WriteAtByInoReturnInfo(fiRand.SubvolID, fiRand.Ino, "randpool.bin", p, off); err != nil {
			stopRead.Store(true)
			wg.Wait()
			t.Fatal(err)
		}
		if i == 30 {
			if err := fs.TruncateByIno(fiRand.SubvolID, fiRand.Ino, 32*1024); err != nil {
				stopRead.Store(true)
				wg.Wait()
				t.Fatal(err)
			}
		}
	}
	// Small files (< 4 KiB) use tier 0 (4 KiB) without memory waste
	for i := 0; i < 20; i++ {
		if err := fs.WriteFile(fmt.Sprintf("/small_%02d.txt", i), []byte("tiny-payload"), 0o644); err != nil {
			stopRead.Store(true)
			wg.Wait()
			t.Fatal(err)
		}
	}

	if err := fs.Sync(); err != nil {
		stopRead.Store(true)
		wg.Wait()
		t.Fatal(err)
	}
	stopRead.Store(true)
	wg.Wait()

	// Verify every single 64 KiB block of the 20 MiB stream!
	gotBig, err := fs.ReadFile("/stream20m.bin")
	if err != nil {
		t.Fatal(err)
	}
	if len(gotBig) != totalBig {
		t.Fatalf("stream20m size=%d want=%d", len(gotBig), totalBig)
	}
	for i := 0; i < numSteps; i++ {
		want := byte((i*7 + 3) & 0xFF)
		if gotBig[i*step] != want || gotBig[(i+1)*step-1] != want {
			t.Fatalf("stream20m corruption at block %d: got 0x%x/0x%x want 0x%x",
				i, gotBig[i*step], gotBig[(i+1)*step-1], want)
		}
	}

	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Errors > 0 {
		t.Fatalf("Check failed: err=%v errs=%d", err, rep.Errors)
	}
}

// BenchmarkW1Sequential256MiBWriteback simulates W1 (256 MiB high-entropy incompressible sequential
// 64 KiB writes under ProfileSsd: 32 MiB dirty threshold, 128 MiB backpressure, zstd + blake2b)
// to quantify dirtySeg pooling heap/GC reduction and deferred post_sb_sync barrier reduction.
func BenchmarkW1Sequential256MiBWriteback(b *testing.B) {
	const totalBytes = 256 * 1024 * 1024
	const chunkSize = 64 * 1024

	// Prepare 64 KiB high-entropy incompressible chunk (reused across writes).
	chunk := make([]byte, chunkSize)
	if _, err := rand.Read(chunk); err != nil {
		b.Fatal(err)
	}

	rawBuf := make([]byte, 512*1024*1024)
	mem := blockdev.NewMemoryDevice(rawBuf, 4096, false)
	cdev := &benchSyncCounterDev{Device: mem}
	mk := DefaultMkfsOptions()
	mk.CsumType = CsumTypeBlake2
	if _, err := Format([]blockdev.Device{cdev}, mk); err != nil {
		b.Fatal(err)
	}

	opts := ResolveFSOptions(ResolveOptionsInput{
		Profile:         ProfileSsd,
		PostSbSync:      PostSbSyncOnFlush,
		Compression:     CompressZstd,
		FlushIntervalMs: -1, // deterministic threshold commits on 32 MiB boundaries
	})
	fs, err := OpenWithFSOptions(cdev, opts)
	if err != nil {
		b.Fatal(err)
	}
	defer fs.Close()

	fi, err := fs.CreateFileReturnInfo("/w1_256m.bin", 0o644)
	if err != nil {
		b.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		b.Fatal(err)
	}

	b.SetBytes(totalBytes)
	b.ReportAllocs()
	cdev.syncCalls.Store(0)
	b.ResetTimer()

	for i := 0; i < b.N; i++ {
		if err := fs.TruncateByIno(fi.SubvolID, fi.Ino, 0); err != nil {
			b.Fatal(err)
		}
		for off := int64(0); off < totalBytes; off += chunkSize {
			if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "w1_256m.bin", chunk, off); err != nil {
				b.Fatal(err)
			}
		}
		if err := fs.Sync(); err != nil {
			b.Fatal(err)
		}
	}

	b.StopTimer()
	b.ReportMetric(float64(cdev.syncCalls.Load())/float64(b.N), "syncs/op")
}

// BenchmarkW1DirectRead256MiB simulates W1 256 MiB sequential direct read in 4 MiB chunks
// with BLAKE2b sector checksum verification enabled.
func BenchmarkW1DirectRead256MiB(b *testing.B) {
	const totalBytes = 256 * 1024 * 1024
	const writeChunk = 1 * 1024 * 1024
	const readChunk = 4 * 1024 * 1024

	incomp := make([]byte, writeChunk)
	if _, err := rand.Read(incomp); err != nil {
		b.Fatal(err)
	}

	rawBuf := make([]byte, 512*1024*1024)
	mem := blockdev.NewMemoryDevice(rawBuf, 4096, false)
	mk := DefaultMkfsOptions()
	mk.CsumType = CsumTypeBlake2
	if _, err := Format([]blockdev.Device{mem}, mk); err != nil {
		b.Fatal(err)
	}

	opts := ResolveFSOptions(ResolveOptionsInput{
		Profile:         ProfileSsd,
		PostSbSync:      PostSbSyncOnFlush,
		Compression:     CompressZstd,
		FlushIntervalMs: -1,
	})
	fs, err := OpenWithFSOptions(mem, opts)
	if err != nil {
		b.Fatal(err)
	}
	defer fs.Close()

	fi, err := fs.CreateFileReturnInfo("/w1_read_256m.bin", 0o644)
	if err != nil {
		b.Fatal(err)
	}
	for off := int64(0); off < totalBytes; off += writeChunk {
		if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "w1_read_256m.bin", incomp, off); err != nil {
			b.Fatal(err)
		}
	}
	if err := fs.Sync(); err != nil {
		b.Fatal(err)
	}

	readBuf := make([]byte, readChunk)
	b.SetBytes(totalBytes)
	b.ReportAllocs()
	b.ResetTimer()

	for i := 0; i < b.N; i++ {
		for off := int64(0); off < totalBytes; off += readChunk {
			n, err := fs.ReadAtByIno(fi.SubvolID, fi.Ino, readBuf, off)
			if err != nil || n != readChunk {
				b.Fatalf("ReadAtByIno off=%d: n=%d err=%v", off, n, err)
			}
		}
	}
}

// BenchmarkW2CompressZstd256MiBWriteback simulates W2 (256 MiB compressible log text sequential
// 64 KiB writes under ProfileSsd: 32 MiB dirty threshold, zstd + blake2b + on-flush).
func BenchmarkW2CompressZstd256MiBWriteback(b *testing.B) {
	const totalBytes = 256 * 1024 * 1024
	const chunkSize = 64 * 1024

	// Construct realistic semi-structured compressible log lines (~4-5x zstd ratio).
	line := []byte("2026-12-10T16:00:00.123456Z INFO  worker=07 req_id=9f8a7b6c-1234-5678-90ab-cdef01234567 path=/api/v1/storage/volumes/btrfs-win status=200 latency_us=412 bytes_tx=65536\n")
	chunk := make([]byte, chunkSize)
	for pos := 0; pos < chunkSize; {
		n := copy(chunk[pos:], line)
		// Slightly vary digits per line so zstd performs real dictionary matching rather than trivial RLE.
		if pos+45 < chunkSize {
			chunk[pos+40] = byte('0' + ((pos / 128) % 10))
			chunk[pos+41] = byte('0' + ((pos / 1280) % 10))
		}
		pos += n
	}

	rawBuf := make([]byte, 512*1024*1024)
	mem := blockdev.NewMemoryDevice(rawBuf, 4096, false)
	cdev := &benchSyncCounterDev{Device: mem}
	mk := DefaultMkfsOptions()
	mk.CsumType = CsumTypeBlake2
	if _, err := Format([]blockdev.Device{cdev}, mk); err != nil {
		b.Fatal(err)
	}

	opts := ResolveFSOptions(ResolveOptionsInput{
		Profile:         ProfileSsd,
		PostSbSync:      PostSbSyncOnFlush,
		Compression:     CompressZstd,
		FlushIntervalMs: -1,
	})
	fs, err := OpenWithFSOptions(cdev, opts)
	if err != nil {
		b.Fatal(err)
	}
	defer fs.Close()

	fi, err := fs.CreateFileReturnInfo("/w2_comp_256m.log", 0o644)
	if err != nil {
		b.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		b.Fatal(err)
	}

	b.SetBytes(totalBytes)
	b.ReportAllocs()
	cdev.syncCalls.Store(0)
	b.ResetTimer()

	for i := 0; i < b.N; i++ {
		if err := fs.TruncateByIno(fi.SubvolID, fi.Ino, 0); err != nil {
			b.Fatal(err)
		}
		for off := int64(0); off < totalBytes; off += chunkSize {
			if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "w2_comp_256m.log", chunk, off); err != nil {
				b.Fatal(err)
			}
		}
		if err := fs.Sync(); err != nil {
			b.Fatal(err)
		}
	}

	b.StopTimer()
	b.ReportMetric(float64(cdev.syncCalls.Load())/float64(b.N), "syncs/op")
}

// TestDeferredTrimNeverErasesReusedSameGenExtent verifies that discardLogicalIntervalsLocked
// intersects deferred/online discard candidates with live allocator state so a range allocated
// and freed within the same transaction (pin == false) and then reused in the next transaction
// is NEVER zeroed by a deferred TRIM.
func TestDeferredTrimNeverErasesReusedSameGenExtent(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         1,
		FlushIntervalMs: -1,
	})
	opts.DiscardOnFree = true
	fs, _ := makeCrashSimTestFS(t, 64*1024*1024, opts)

	// Create a non-inline file (8 KiB) and commit it so we have a clean base.
	fiA, err := fs.CreateFileReturnInfo("/a.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	fiB, err := fs.CreateFileReturnInfo("/b.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := fs.WriteAtByInoReturnInfo(fiA.SubvolID, fiA.Ino, "a.bin", bytes.Repeat([]byte{0x11}, 8192), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Now in ONE deferred commit (TriggerThreshold), perform two separated writes to the same
	// sector of a.bin (forcing same-generation extent allocation + replacement so pin == false
	// on the first newly allocated sector, which gets queued in deferredDiscards).
	fs.mu.Lock()
	fs.dirtyFiles[inodeKey{subvolID: fiA.SubvolID, ino: fiA.Ino}] = &dirtyFile{
		baseInode: InodeItem{Size: 8192, Mode: ModeReg | 0o644, NLink: 1},
		hasBase:   true,
		size:      8192,
		segs: []dirtySeg{
			{off: 0, data: bytes.Repeat([]byte{0x22}, 4096)},
			{off: 0, data: bytes.Repeat([]byte{0x33}, 4096)},
		},
	}
	fs.mu.Unlock()
	if err := fs.FlushInternal(TriggerThreshold); err != nil {
		t.Fatal(err)
	}
	if !fs.needsDiskSync.Load() {
		t.Fatal("expected needsDiskSync after TriggerThreshold")
	}

	// Next commit reuses free space (including the unpinned same-gen freed sector) for b.bin,
	// and finalization flushes deferredDiscards from the previous generation.
	wantB := bytes.Repeat([]byte{0xAB}, 64*1024)
	if _, _, err := fs.WriteAtByInoReturnInfo(fiB.SubvolID, fiB.Ino, "b.bin", wantB, 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Verify both files' contents are intact (NOT zeroed by TRIM) and Check -data passes!
	gotA, err := fs.ReadFile("/a.bin")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(gotA[:4096], bytes.Repeat([]byte{0x33}, 4096)) {
		t.Fatalf("a.bin first sector corrupted after deferred TRIM: got %x", gotA[:16])
	}
	gotB, err := fs.ReadFile("/b.bin")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(gotB, wantB) {
		t.Fatalf("b.bin corrupted (erased) by deferred TRIM on reused extent!")
	}
	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Errors != 0 {
		t.Fatalf("Check -data failed after deferred TRIM: err=%v errors=%d issues=%v", err, rep.Errors, rep.Issues)
	}
}

// TestBalanceDrainsPendingSyncAndProtectsPinnedAwaiting verifies that removeEmptyBlockGroupLocked
// refuses to detach a block group carrying pinnedAwaiting entries and that Balance drains pending
// superblock sync before touching block groups.
func TestBalanceDrainsPendingSyncAndProtectsPinnedAwaiting(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         1,
		FlushIntervalMs: -1,
	})
	fs, _ := makeCrashSimTestFS(t, 96*1024*1024, opts)

	// Write and commit data, then overwrite via deferred commit so pinnedAwaiting is non-empty.
	fi, err := fs.CreateFileReturnInfo("/bal.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "bal.bin", bytes.Repeat([]byte{0x55}, 32*1024), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "bal.bin", bytes.Repeat([]byte{0x66}, 32*1024), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.FlushInternal(TriggerThreshold); err != nil {
		t.Fatal(err)
	}
	if !fs.needsDiskSync.Load() {
		t.Fatal("expected needsDiskSync after TriggerThreshold")
	}

	// Directly verify removeEmptyBlockGroupLocked rejects a BG with synthetic pinnedAwaiting
	// even if Used==0 and allocated==nil (when needsDiskSync is false so guard itself is tested).
	fs.mu.Lock()
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		fs.mu.Unlock()
		t.Fatal(err)
	}
	var dataBG *bgState
	for _, bg := range alloc.groups {
		if bg.item.Flags&BlockGroupData != 0 {
			dataBG = bg
			break
		}
	}
	if dataBG == nil {
		fs.mu.Unlock()
		t.Fatal("missing data BG")
	}
	origUsed := dataBG.item.Used
	origAlloc := dataBG.allocated
	origAwaiting := dataBG.pinnedAwaiting
	origFlat := dataBG.pinnedAwaitingFlat
	savedNeeds := fs.needsDiskSync.Swap(false)
	dataBG.item.Used = 0
	dataBG.allocated = nil
	dataBG.pinnedAwaiting = []pinnedGenEntry{{freeGen: fs.sb.Generation + 10, iv: interval{start: dataBG.item.Start, end: dataBG.item.Start + 4096}}}
	rebuildPinnedAwaitingFlat(dataBG)

	remErr := fs.removeEmptyBlockGroupLocked(dataBG.item.Start)

	dataBG.item.Used = origUsed
	dataBG.allocated = origAlloc
	dataBG.pinnedAwaiting = origAwaiting
	dataBG.pinnedAwaitingFlat = origFlat
	fs.needsDiskSync.Store(savedNeeds)
	fs.mu.Unlock()

	if remErr == nil {
		t.Fatal("expected removeEmptyBlockGroupLocked to reject BG carrying pinnedAwaiting")
	}

	// Now run full Balance while needsDiskSync == true; it must drain pending sync and succeed cleanly.
	if _, err := fs.Balance(BalanceOptions{HasDataUsage: true, DataUsageMax: 100}); err != nil {
		t.Fatalf("Balance failed with pending deferred post_sb_sync: %v", err)
	}
	if fs.needsDiskSync.Load() {
		t.Fatal("expected Balance to drain needsDiskSync")
	}
}

// TestWriteRacingWithCloseNeverPanics verifies that concurrent WriteAtByInoReturnInfo,
// TruncateByIno, and SetSyncMode calls racing with Close() return ErrClosed (or succeed cleanly)
// and never panic on a nil dirtyFiles map or trigger data races under -race.
func TestWriteRacingWithCloseNeverPanics(t *testing.T) {
	for iter := 0; iter < 5; iter++ {
		opts := ResolveFSOptions(ResolveOptionsInput{
			PostSbSync:      PostSbSyncOnFlush,
			DirtyMB:         1,
			FlushIntervalMs: 10,
		})
		fs, _ := makeCrashSimTestFS(t, 64*1024*1024, opts)
		fi, err := fs.CreateFileReturnInfo("/race_close.bin", 0o644)
		if err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}

		var wg sync.WaitGroup
		startedCh := make(chan struct{}, 4)
		payload := bytes.Repeat([]byte{0x77}, 8192)
		for w := 0; w < 4; w++ {
			wg.Add(1)
			go func(id int) {
				defer wg.Done()
				signaled := false
				for i := 0; i < 40; i++ {
					_, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "race_close.bin", payload, int64((id*40+i)*4096))
					if !signaled {
						startedCh <- struct{}{}
						signaled = true
					}
					if err != nil {
						if errors.Is(err, ErrClosed) {
							return
						}
					}
					if i%10 == 0 {
						if err := fs.TruncateByIno(fi.SubvolID, fi.Ino, 4096); errors.Is(err, ErrClosed) {
							return
						}
					}
				}
			}(w)
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 10; i++ {
				_ = fs.SetSyncMode(i%2 == 0)
			}
		}()

		// Deterministic barrier: wait until at least 2 writers have executed writes before Close().
		<-startedCh
		<-startedCh
		_ = fs.Close()
		wg.Wait()

		// Subsequent writes after Close must cleanly return ErrClosed without panicking.
		if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "race_close.bin", payload, 0); !errors.Is(err, ErrClosed) {
			t.Fatalf("iter %d: expected ErrClosed after Close, got %v", iter, err)
		}
		if err := fs.TruncateByIno(fi.SubvolID, fi.Ino, 0); !errors.Is(err, ErrClosed) {
			t.Fatalf("iter %d: expected ErrClosed on TruncateByIno after Close, got %v", iter, err)
		}
	}
}

// TestAllocDataRangeReclaimsPinsWhenNewChunkTooSmall verifies that allocDataRange still calls
// reclaimPinnedAwaitingOnNoSpaceLocked when a newly allocated chunk is smaller than the requested
// extent length (so chunk allocation succeeded with cerr==nil, yet retry returned ErrNoSpace).
func TestAllocDataRangeReclaimsPinsWhenNewChunkTooSmall(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         1,
		FlushIntervalMs: -1,
	})
	fs, cdev := makeCrashSimTestFS(t, 64*1024*1024, opts)

	// Create a deferred pin on the data BG.
	fi, err := fs.CreateFileReturnInfo("/pin.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "pin.bin", bytes.Repeat([]byte{0x12}, 256*1024), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "pin.bin", bytes.Repeat([]byte{0x34}, 256*1024), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.FlushInternal(TriggerThreshold); err != nil {
		t.Fatal(err)
	}

	fs.mu.Lock()
	defer fs.mu.Unlock()
	alloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		t.Fatal(err)
	}
	var dataBG *bgState
	for _, bg := range alloc.groups {
		if bg.item.Flags&BlockGroupData != 0 {
			dataBG = bg
			break
		}
	}
	if dataBG == nil || len(dataBG.pinnedAwaiting) == 0 {
		t.Fatalf("expected non-empty pinnedAwaiting in data BG")
	}

	// Pin the entire remaining free space of dataBG in pinnedAwaiting, leaving only a 128 KiB
	// unpinned gap — then request an extent of length equal to dataBG.item.Length (minus Used)
	// after making a huge contiguous request that even a newly carved chunk cannot satisfy, OR
	// request a span that fits ONLY once pinnedAwaiting in dataBG is reclaimed!
	// Specifically: set dataBG.pinnedAwaiting to cover the whole free tail (say 4 MiB) and
	// allocate a new chunk of size <= 2 MiB? Simpler: temporarily request an extent larger than
	// any unallocated device gap (so chunk allocation returns a smaller chunk), yet smaller than
	// dataBG's free space once pinnedAwaiting is reclaimed!
	// Wait: easier deterministic setup: fill remaining device space except 4 MiB (minChunk),
	// mark all free space in dataBG except 0 as pinnedAwaiting, and ask for 6 MiB!
	// Chunk allocation will succeed with a 4 MiB chunk (< 6 MiB), retry fails with ErrNoSpace,
	// and reclaimPinnedAwaitingOnNoSpaceLocked MUST sync + release dataBG's pinnedAwaiting so 6 MiB succeeds!
	txObj, err := fs.ensureActiveTxLocked()
	if err != nil {
		t.Fatal(err)
	}
	freeInBG := freeSpaceIntervals(dataBG)
	var largestFree interval
	for _, iv := range freeInBG {
		if iv.end-iv.start > largestFree.end-largestFree.start {
			largestFree = iv
		}
	}
	if largestFree.end-largestFree.start < 6*1024*1024 {
		t.Skipf("largest free gap %d < 6 MiB", largestFree.end-largestFree.start)
	}
	// Mark all of largestFree as pinnedAwaiting so initial allocRange returns ErrNoSpace.
	dataBG.pinnedAwaiting = append(dataBG.pinnedAwaiting, pinnedGenEntry{
		freeGen: fs.lastWrittenSbGen,
		iv:      largestFree,
	})
	rebuildPinnedAwaitingFlat(dataBG)
	// Also ensure any new chunk carved from remaining device space is strictly < 6 MiB by
	// reserving device space or setting dataBG to hold a >6 MiB free gap while dev has only 4 MiB left:
	// First check total free device space; if > 4 MiB, allocate chunks until <= 4 MiB remains?
	// Even better: call allocDataRange(largestFree.end - largestFree.start) which is guaranteed
	// to fit in dataBG ONLY after reclaiming pinnedAwaiting, and larger than any chunk if we cap desired?
	// Actually, if a 64 MiB volume has a 24 MiB dataBG (with 20 MiB free) and only ~20 MiB dev space left,
	// chunk allocator caps SINGLE chunk at devTotal/8 = 8 MiB! So requesting 10 MiB guarantees:
	//   1) Initial allocRange -> ErrNoSpace (largestFree is in pinnedAwaiting)
	//   2) allocateNewChunk -> SUCCEEDS with an 8 MiB chunk (cerr == nil)!
	//   3) Retry allocRange(10 MiB) -> STILL ErrNoSpace (8 MiB < 10 MiB)!
	//   4) Fix triggers reclaimPinnedAwaitingOnNoSpaceLocked() -> SyncAll() + releases largestFree (>= 10 MiB)!
	//   5) Final retry allocRange(10 MiB) -> SUCCEEDS!
	reqLen := uint64(10 * 1024 * 1024)
	if largestFree.end-largestFree.start < reqLen {
		t.Skipf("largest free gap %d < %d", largestFree.end-largestFree.start, reqLen)
	}
	syncsBefore := cdev.syncCalls.Load()
	addr, err := txObj.allocDataRange(reqLen)
	if err != nil {
		t.Fatalf("allocDataRange(%d) failed even though pinnedAwaiting held enough space: %v", reqLen, err)
	}
	if addr == 0 {
		t.Fatal("expected non-zero allocated address")
	}
	if cdev.syncCalls.Load() <= syncsBefore {
		t.Fatalf("expected reclaimPinnedAwaitingOnNoSpaceLocked to execute SyncAll()")
	}
	fs.rollbackFailedCommitLocked()
}

// TestWritableOpenExecutesStartupSyncAllBarrier verifies that writable Open executes a startup
// SyncAll() crash barrier before returning (and fails if SyncAll fails), while read-only Open
// does not issue a SyncAll().
func TestWritableOpenExecutesStartupSyncAllBarrier(t *testing.T) {
	cdev := newCrashSimDevice(64 * 1024 * 1024)
	if _, err := Format([]blockdev.Device{cdev}, DefaultMkfsOptions()); err != nil {
		t.Fatal(err)
	}

	// 1. Writable open MUST execute startup SyncAll barrier.
	cdev.ResetCounters()
	fs, err := OpenWithFSOptions(cdev, ResolveFSOptions(ResolveOptionsInput{FlushIntervalMs: -1}))
	if err != nil {
		t.Fatalf("writable OpenWithFSOptions failed: %v", err)
	}
	if got := cdev.syncCalls.Load(); got < 1 {
		_ = fs.Close()
		t.Fatalf("expected >= 1 SyncAll on writable Open, got %d", got)
	}
	_ = fs.Close()

	// 2. Writable open MUST fail cleanly if startup SyncAll fails.
	cdev.failNextSync.Store(true)
	if fs2, err := OpenWithFSOptions(cdev, ResolveFSOptions(ResolveOptionsInput{FlushIntervalMs: -1})); err == nil {
		_ = fs2.Close()
		t.Fatal("expected writable OpenWithFSOptions to fail when startup SyncAll fails")
	}

	// 3. Read-only open must NOT call SyncAll.
	roCdev := cdev.ReadOnlyView()
	fsRO, err := OpenWithFSOptions(roCdev, ResolveFSOptions(ResolveOptionsInput{ReadOnly: true, FlushIntervalMs: -1}))
	if err != nil {
		t.Fatalf("read-only OpenWithFSOptions failed: %v", err)
	}
	defer fsRO.Close()
	if got := roCdev.syncCalls.Load(); got != 0 {
		t.Fatalf("expected 0 SyncAll on read-only Open, got %d", got)
	}
}

// TestCommitOwnershipPreventsBatchOvertaking stresses concurrent background/decoupled flushes
// racing against locked commits (SetVolumeLabel, Discard, CreateSubvol, continuous writes to
// the same inode) to verify no newer batch can overtake an already-swapped older batch.
func TestCommitOwnershipPreventsBatchOvertaking(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		Profile:         ProfileSsd,
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         1,
		BackpressureMB:  4,
		FlushIntervalMs: 5,
	})
	fs, _ := makeCrashSimTestFS(t, 128*1024*1024, opts)

	fi, err := fs.CreateFileReturnInfo("/overtake.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	const iterations = 60
	var stop atomic.Bool
	var wg sync.WaitGroup
	errCh := make(chan error, 8)

	// Concurrent background/explicit flusher exercising commitStagedAndDirtyUnderCommitMu.
	wg.Add(1)
	go func() {
		defer wg.Done()
		for !stop.Load() {
			if err := fs.FlushInternal(TriggerThreshold); err != nil {
				errCh <- fmt.Errorf("FlushInternal: %w", err)
				return
			}
			time.Sleep(time.Millisecond)
		}
	}()

	// Concurrent locked-commit callers (SetVolumeLabel, Discard, CreateSubvol).
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; !stop.Load(); i++ {
			switch i % 3 {
			case 0:
				if err := fs.SetVolumeLabel(fmt.Sprintf("LBL-%d", i%10)); err != nil {
					errCh <- fmt.Errorf("SetVolumeLabel: %w", err)
					return
				}
			case 1:
				if _, err := fs.Discard(); err != nil {
					errCh <- fmt.Errorf("Discard: %w", err)
					return
				}
			case 2:
				sv := fmt.Sprintf("/sv_%d", i)
				if _, err := fs.SubvolCreate(sv); err != nil && !errors.Is(err, ErrExist) {
					errCh <- fmt.Errorf("SubvolCreate: %w", err)
					return
				}
			}
		}
	}()

	// Monotonic overwrites of the same 64 KiB file: latest sequence MUST win, never overwritten by an older batch!
	var finalWant []byte
	for seq := 1; seq <= iterations; seq++ {
		buf := bytes.Repeat([]byte{byte(seq)}, 64*1024)
		if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "overtake.bin", buf, 0); err != nil {
			stop.Store(true)
			wg.Wait()
			t.Fatalf("WriteAt seq=%d: %v", seq, err)
		}
		finalWant = buf
		if seq%5 == 0 {
			time.Sleep(time.Millisecond)
		}
	}

	stop.Store(true)
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatal(err)
	}

	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	got, err := fs.ReadFile("/overtake.bin")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, finalWant) {
		t.Fatalf("batch overtaking detected! got first byte 0x%02x (len=%d), want 0x%02x (len=%d)",
			got[0], len(got), finalWant[0], len(finalWant))
	}
	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Errors != 0 {
		t.Fatalf("Check -data failed: err=%v errors=%d issues=%v", err, rep.Errors, rep.Issues)
	}
}

// TestEncodedReceiveConcurrentWithBackgroundFlush verifies that applySendEncodedWrite performs
// dirtyFile lookup, mutation, and dirty-byte accounting atomically under a single wbMu lock
// without racing against concurrent background flushes.
func TestEncodedReceiveConcurrentWithBackgroundFlush(t *testing.T) {
	// Build a v2 compressed send stream from a source filesystem.
	srcFS, _ := makeCrashSimTestFS(t, 64*1024*1024, ResolveFSOptions(ResolveOptionsInput{
		Compression:     CompressZstd,
		FlushIntervalMs: -1,
	}))
	if _, err := srcFS.SubvolCreate("/src"); err != nil {
		t.Fatal(err)
	}
	wantPayload := bytes.Repeat([]byte("encoded-receive-concurrent-pattern-0123456789abcdef"), 4096)
	if err := srcFS.WriteFileWithOptions("/src/enc.bin", wantPayload, 0o644, WriteOptions{
		HasCompress: true,
		Compress:    CompressZstd,
	}); err != nil {
		t.Fatal(err)
	}
	if err := srcFS.Sync(); err != nil {
		t.Fatal(err)
	}
	if err := srcFS.SubvolSetRO("/src", true); err != nil {
		t.Fatal(err)
	}
	var streamBuf bytes.Buffer
	if err := srcFS.Send("/src", &streamBuf, SendOptions{Proto: 2, Compressed: true}); err != nil {
		t.Fatalf("Send v2 compressed failed: %v", err)
	}
	streamBytes := streamBuf.Bytes()

	// Receive repeatedly into destination FS while a background goroutine continuously flushes.
	dstFS, _ := makeCrashSimTestFS(t, 128*1024*1024, ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         1,
		FlushIntervalMs: 5,
	}))
	var stop atomic.Bool
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for !stop.Load() {
			_ = dstFS.FlushInternal(TriggerTimer)
			time.Sleep(time.Millisecond)
		}
	}()

	for i := 0; i < 4; i++ {
		dir := fmt.Sprintf("/recv_%d", i)
		if err := dstFS.Mkdir(dir, 0o755); err != nil {
			stop.Store(true)
			wg.Wait()
			t.Fatal(err)
		}
		if _, err := dstFS.Receive(dir, bytes.NewReader(streamBytes)); err != nil {
			stop.Store(true)
			wg.Wait()
			t.Fatalf("Receive iter %d failed: %v", i, err)
		}
	}
	stop.Store(true)
	wg.Wait()

	if err := dstFS.Sync(); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 4; i++ {
		got, err := dstFS.ReadFile(fmt.Sprintf("/recv_%d/src/enc.bin", i))
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(got, wantPayload) {
			t.Fatalf("recv_%d data mismatch (got len=%d want len=%d)", i, len(got), len(wantPayload))
		}
	}
}

// TestSetVolumeLabelAdvancesSyncedSbGenAndMetricsAlignment verifies that:
//  1. Deferred on-flush commits increment commit.post_sb_sync_skipped and keep last_synced_sb_gen < last_written_sb_gen with pending_pin_bytes > 0;
//  2. SetVolumeLabel syncs mirrors, advances last_synced_sb_gen == last_written_sb_gen, and drains pending_pin_bytes to 0;
//  3. metrics.json exposes commit.post_sb_sync_skipped, last_written_sb_gen, last_synced_sb_gen, pending_pin_bytes, and config.effective_vhdx_log.
func TestSetVolumeLabelAdvancesSyncedSbGenAndMetricsAlignment(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         1,
		FlushIntervalMs: -1,
	})
	fs, _ := makeCrashSimTestFS(t, 64*1024*1024, opts)

	fi, err := fs.CreateFileReturnInfo("/lbl.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "lbl.bin", bytes.Repeat([]byte{0x11}, 64*1024), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Overwrite with deferred threshold commit so pinnedAwaiting > 0 and post_sb_sync_skipped >= 1.
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "lbl.bin", bytes.Repeat([]byte{0x22}, 64*1024), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.FlushInternal(TriggerThreshold); err != nil {
		t.Fatal(err)
	}

	readMetrics := func() (cfgMap, commitMap map[string]any) {
		raw, err := SerializeMetricsSnapshotJSON(fs, fs.DeviceSet(), nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		var doc map[string]any
		if err := json.Unmarshal(raw, &doc); err != nil {
			t.Fatal(err)
		}
		return doc["config"].(map[string]any), doc["commit"].(map[string]any)
	}

	cfg1, cm1 := readMetrics()
	if _, ok := cfg1["effective_vhdx_log"]; !ok {
		t.Fatal("missing config.effective_vhdx_log in metrics.json")
	}
	if cm1["post_sb_sync_skipped"].(float64) < 1 {
		t.Fatalf("expected commit.post_sb_sync_skipped >= 1, got %v", cm1["post_sb_sync_skipped"])
	}
	wGen1 := uint64(cm1["last_written_sb_gen"].(float64))
	sGen1 := uint64(cm1["last_synced_sb_gen"].(float64))
	pin1 := uint64(cm1["pending_pin_bytes"].(float64))
	if !(sGen1 < wGen1 && pin1 > 0) {
		t.Fatalf("expected last_synced_sb_gen(%d) < last_written_sb_gen(%d) and pending_pin_bytes(%d) > 0", sGen1, wGen1, pin1)
	}

	// SetVolumeLabel syncs superblocks and MUST advance last_synced_sb_gen and drain pending_pin_bytes!
	if err := fs.SetVolumeLabel("SYNCED_LBL"); err != nil {
		t.Fatal(err)
	}
	_, cm2 := readMetrics()
	wGen2 := uint64(cm2["last_written_sb_gen"].(float64))
	sGen2 := uint64(cm2["last_synced_sb_gen"].(float64))
	pin2 := uint64(cm2["pending_pin_bytes"].(float64))
	if sGen2 != wGen2 || pin2 != 0 || fs.needsDiskSync.Load() {
		t.Fatalf("after SetVolumeLabel: written=%d synced=%d pendingPin=%d needsDiskSync=%v",
			wGen2, sGen2, pin2, fs.needsDiskSync.Load())
	}
}

// TestCommitBatchStateMachineTransitions verifies that commitBatch enforces unified state
// transitions (NoOp, WrittenUnsynced, Durable, RolledBack, Broken) across both decoupled and
// held-mu commit paths and releases pooled dirtySeg buffers ONLY on safe terminal states.
func TestCommitBatchStateMachineTransitions(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         1,
		FlushIntervalMs: -1,
	})
	fs, cdev := makeCrashSimTestFS(t, 96*1024*1024, opts)

	fi, err := fs.CreateFileReturnInfo("/fsm.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// 1. Empty commit -> commitBatchNoOp (does not bump CommitsTotal).
	commits0 := fs.Metrics().CommitsTotal.Load()
	bNoOp := newCommitBatch(fs, TriggerExplicitFlush, true, false)
	fs.commitMu.Lock()
	fs.mu.Lock()
	bNoOp.swapDirtyUnderWbMu()
	ready, _, err := bNoOp.prepareTxLocked(nil)
	fs.mu.Unlock()
	fs.commitMu.Unlock()
	if err != nil || ready || bNoOp.state != commitBatchNoOp {
		t.Fatalf("expected NoOp transition, got ready=%v state=%v err=%v", ready, bNoOp.state, err)
	}
	bNoOp.completeAfterFinalize()
	if fs.Metrics().CommitsTotal.Load() != commits0 {
		t.Fatalf("NoOp commit must not increment CommitsTotal")
	}

	// 2. Decoupled on-flush intermediate commit -> commitBatchWrittenUnsynced.
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "fsm.bin", bytes.Repeat([]byte{0x11}, 64*1024), 0); err != nil {
		t.Fatal(err)
	}
	bUnsync := newCommitBatch(fs, TriggerThreshold, false, true)
	fs.commitMu.Lock()
	bUnsync.swapDirtyUnderWbMu()
	fs.mu.Lock()
	ready, _, err = bUnsync.prepareTxLocked(nil)
	if err != nil || !ready {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		t.Fatalf("prepareTxLocked failed: ready=%v err=%v", ready, err)
	}
	bUnsync.publishProvisionalLocked()
	if bUnsync.state != commitBatchProvisional {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		t.Fatalf("expected Provisional state, got %v", bUnsync.state)
	}
	fs.mu.Unlock()
	if err := bUnsync.tx.commitPhase2PersistToDisk(bUnsync.plan, false); err != nil {
		fs.commitMu.Unlock()
		t.Fatalf("commitPhase2PersistToDisk failed: %v", err)
	}
	fs.mu.Lock()
	bUnsync.finalizeCommittedLocked()
	fs.mu.Unlock()
	fs.commitMu.Unlock()
	if bUnsync.state != commitBatchWrittenUnsynced {
		t.Fatalf("expected WrittenUnsynced state, got %v", bUnsync.state)
	}
	bUnsync.completeAfterFinalize()
	if bUnsync.files != nil {
		t.Fatal("expected pooled batch reference cleared after completeAfterFinalize")
	}

	// 3. Held-mu sync commit -> commitBatchDurable.
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "fsm.bin", bytes.Repeat([]byte{0x22}, 64*1024), 0); err != nil {
		t.Fatal(err)
	}
	bDur := newCommitBatch(fs, TriggerExplicitFlush, true, false)
	fs.commitMu.Lock()
	fs.mu.Lock()
	bDur.swapDirtyUnderWbMu()
	ready, _, err = bDur.prepareTxLocked(nil)
	if err != nil || !ready {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		t.Fatalf("held-mu prepareTxLocked failed: ready=%v err=%v", ready, err)
	}
	if err := bDur.tx.commitPhase2PersistToDisk(bDur.plan, true); err != nil {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		t.Fatalf("held-mu persist failed: %v", err)
	}
	bDur.finalizeCommittedLocked()
	bDur.completeAfterFinalize()
	fs.mu.Unlock()
	fs.commitMu.Unlock()
	if bDur.state != commitBatchDurable || fs.needsDiskSync.Load() {
		t.Fatalf("expected Durable state and needsDiskSync=false, got state=%v needs=%v", bDur.state, fs.needsDiskSync.Load())
	}

	// 4. Pre-publish pre_sb_sync failure -> commitBatchRolledBack (merges batch back into dirtyFiles, never releases to pool).
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "fsm.bin", bytes.Repeat([]byte{0x33}, 64*1024), 0); err != nil {
		t.Fatal(err)
	}
	cdev.failNextSync.Store(true)
	bRb := newCommitBatch(fs, TriggerExplicitFlush, true, false)
	fs.commitMu.Lock()
	fs.mu.Lock()
	bRb.swapDirtyUnderWbMu()
	ready, _, err = bRb.prepareTxLocked(nil)
	if err != nil || !ready {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		t.Fatalf("rollback setup prepare failed: ready=%v err=%v", ready, err)
	}
	perr := bRb.tx.commitPhase2PersistToDisk(bRb.plan, true)
	if perr == nil {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		t.Fatal("expected injected pre_sb_sync error")
	}
	_ = bRb.handlePersistErrorLocked(perr)
	fs.mu.Unlock()
	fs.commitMu.Unlock()
	if bRb.state != commitBatchRolledBack || bRb.files != nil {
		t.Fatalf("expected RolledBack state with cleared b.files, got state=%v files=%v", bRb.state, bRb.files)
	}
	if fs.CurrentDirtyBytes() == 0 {
		t.Fatal("expected rolled-back dirty bytes merged back into dirtyFiles")
	}

	// 5. Ambiguous superblock publish failure -> commitBatchBroken (latches forced read-only).
	fs2, cdev2 := makeCrashSimTestFS(t, 96*1024*1024, opts)
	if err := fs2.WriteFile("/ambig.bin", bytes.Repeat([]byte{0x44}, 64*1024), 0o644); err != nil {
		t.Fatal(err)
	}
	cdev2.SetFailWriteRange(SuperblockOffset1, SuperblockOffset1+SuperblockSize)
	bBrk := newCommitBatch(fs2, TriggerExplicitFlush, true, true)
	fs2.commitMu.Lock()
	bBrk.swapDirtyUnderWbMu()
	fs2.mu.Lock()
	ready, _, err = bBrk.prepareTxLocked(nil)
	if err != nil || !ready {
		fs2.mu.Unlock()
		fs2.commitMu.Unlock()
		t.Fatalf("broken setup prepare failed: ready=%v err=%v", ready, err)
	}
	bBrk.publishProvisionalLocked()
	fs2.mu.Unlock()
	perr = bBrk.tx.commitPhase2PersistToDisk(bBrk.plan, true)
	if perr == nil {
		fs2.commitMu.Unlock()
		t.Fatal("expected injected SB mirror 1 write error")
	}
	fs2.mu.Lock()
	_ = bBrk.handlePersistErrorLocked(perr)
	fs2.mu.Unlock()
	fs2.commitMu.Unlock()
	if bBrk.state != commitBatchBroken || !fs2.ReadOnly() || bBrk.files != nil {
		t.Fatalf("expected Broken state + forced read-only, got state=%v ro=%v", bBrk.state, fs2.ReadOnly())
	}
	// Once commitBroken latches readOnly=true on an originally-RW volume, FlushInternal MUST
	// continue returning the error (never a false nil from an unlocked readOnly check).
	if err := fs2.FlushInternal(TriggerExplicitFlush); err == nil {
		t.Fatal("FlushInternal returned nil after commitBroken forced read-only!")
	}
}

// TestSetTimesPreservedAcrossSwappedFlushingBatchAndSyncMode verifies that explicit SetTimes
// updates are never clobbered by an older write batch already swapped into flushingFiles,
// in both SyncMode and decoupled writeback commits.
func TestSetTimesPreservedAcrossSwappedFlushingBatchAndSyncMode(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncAlways,
		DirtyMB:         1,
		FlushIntervalMs: -1,
	})
	fs, _ := makeCrashSimTestFS(t, 64*1024*1024, opts)

	fi, err := fs.CreateFileReturnInfo("/times.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Stage a write, swap it into flushingFiles (as Phase 1 of decoupled commit does outside fs.mu),
	// then run SetTimes BEFORE Phase 2 acquires fs.mu.Lock() and commits the older batch!
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "times.bin", bytes.Repeat([]byte{0xAA}, 8192), 0); err != nil {
		t.Fatal(err)
	}
	wantMTime := time.Date(2025, 1, 2, 3, 4, 5, 0, time.UTC)
	wantCTime := time.Date(2025, 1, 2, 3, 4, 6, 0, time.UTC)

	b := newCommitBatch(fs, TriggerThreshold, true, true)
	fs.commitMu.Lock()
	b.swapDirtyUnderWbMu()

	// Concurrent SetTimes runs between Phase 1 swap and Phase 2 fs.mu.Lock().
	if err := fs.SetTimes("/times.bin", wantMTime, wantMTime, wantCTime); err != nil {
		fs.commitMu.Unlock()
		t.Fatalf("SetTimes failed: %v", err)
	}

	// Complete Phase 2..4 of the older swapped batch.
	fs.mu.Lock()
	ready, _, err := b.prepareTxLocked(nil)
	if err != nil || !ready {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		t.Fatalf("prepareTxLocked failed: ready=%v err=%v", ready, err)
	}
	b.publishProvisionalLocked()
	fs.mu.Unlock()
	if err := b.tx.commitPhase2PersistToDisk(b.plan, true); err != nil {
		fs.commitMu.Unlock()
		t.Fatalf("commitPhase2PersistToDisk failed: %v", err)
	}
	fs.mu.Lock()
	b.finalizeCommittedLocked()
	fs.mu.Unlock()
	fs.commitMu.Unlock()
	b.completeAfterFinalize()

	st, err := fs.Stat("/times.bin")
	if err != nil {
		t.Fatal(err)
	}
	if st.MTime.Unix() != wantMTime.Unix() || st.CTime.Unix() != wantCTime.Unix() {
		t.Fatalf("explicit SetTimes clobbered by older swapped batch: got mtime=%d ctime=%d, want mtime=%d ctime=%d",
			st.MTime.Unix(), st.CTime.Unix(), wantMTime.Unix(), wantCTime.Unix())
	}

	// Verify SyncMode keeps write + SetTimes strictly atomic with no clobbering.
	if err := fs.SetSyncMode(true); err != nil {
		t.Fatal(err)
	}
	wantMTime2 := time.Date(2026, 6, 7, 8, 9, 10, 0, time.UTC)
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "times.bin", bytes.Repeat([]byte{0xBB}, 4096), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetTimes("/times.bin", wantMTime2, wantMTime2, wantMTime2); err != nil {
		t.Fatal(err)
	}
	st2, err := fs.Stat("/times.bin")
	if err != nil {
		t.Fatal(err)
	}
	if st2.MTime.Unix() != wantMTime2.Unix() {
		t.Fatalf("SyncMode SetTimes mismatch: got mtime=%d want %d", st2.MTime.Unix(), wantMTime2.Unix())
	}
}

// TestParallelReadVerifyDetectsCorruptionAndSelfHealsRAID1 verifies that parallel BLAKE2b and
// SHA256 sector verification (>= 64 sectors) in readSegmentsVerified:
//   1. Accurately detects a single corrupted sector on mirror 0 and self-heals from mirror 1;
//   2. Falls back cleanly to sector-by-sector multi-replica recovery & healing when mirror 0 and
//      mirror 1 have different corrupted sectors (split corruption across the same 512 KiB segment);
//   3. Returns an error (never silent corrupt data) when BOTH mirrors corrupt the same sector.
func TestParallelReadVerifyDetectsCorruptionAndSelfHealsRAID1(t *testing.T) {
	for _, csumType := range []uint16{CsumTypeBlake2, CsumTypeSHA256} {
		t.Run(CsumTypeName(csumType), func(t *testing.T) {
			d0 := newCrashSimDevice(64 * 1024 * 1024)
			d1 := newCrashSimDevice(64 * 1024 * 1024)
			mk := DefaultMkfsOptions()
			mk.CsumType = csumType
			mk.DataProfile = BlockGroupRAID1
			mk.HasDataProfile = true
			mk.MetadataProfile = BlockGroupRAID1
			mk.HasMetadataProfile = true
			if _, err := Format([]blockdev.Device{d0, d1}, mk); err != nil {
				t.Fatalf("Format RAID1 (%s) failed: %v", CsumTypeName(csumType), err)
			}

			opts := ResolveFSOptions(ResolveOptionsInput{
				PostSbSync:      PostSbSyncAlways,
				Compression:     CompressNone,
				FlushIntervalMs: -1,
			})
			fs, err := OpenMultiWithFSOptions([]blockdev.Device{d0, d1}, opts)
			if err != nil {
				t.Fatalf("OpenMulti RAID1 failed: %v", err)
			}
			defer fs.Close()

			// 512 KiB = 128 sectors (>= 64 sectors triggers parallel verification path).
			const fileLen = 512 * 1024
			const sectorSz = 4096
			want := make([]byte, fileLen)
			if _, err := rand.Read(want); err != nil {
				t.Fatal(err)
			}
			fi, err := fs.CreateFileReturnInfo("/raid1_par.bin", 0o644)
			if err != nil {
				t.Fatal(err)
			}
			if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "raid1_par.bin", want, 0); err != nil {
				t.Fatal(err)
			}
			if err := fs.Sync(); err != nil {
				t.Fatal(err)
			}

			exts, err := fs.FileExtents("/raid1_par.bin")
			if err != nil || len(exts) != 1 || exts[0].DiskNumBytes != fileLen {
				t.Fatalf("expected 1 contiguous 512 KiB extent, got %+v (err=%v)", exts, err)
			}
			segs, err := fs.chunks.MapSegments(exts[0].DiskBytenr, fileLen)
			if err != nil || len(segs) != 1 || len(segs[0].Targets) != 2 {
				t.Fatalf("expected 1 RAID1 mapped segment with 2 targets, got %+v (err=%v)", segs, err)
			}
			devByID := map[uint64]*crashSimDevice{1: d0, 2: d1}
			t0, t1 := segs[0].Targets[0], segs[0].Targets[1]
			dev0, dev1 := devByID[t0.DevID], devByID[t1.DevID]

			// Case 1: Corrupt sector 91 on mirror 0 only -> parallel verify detects mismatch,
			// switches to mirror 1, and self-heals mirror 0 on disk!
			dev0.CorruptBytePersistently(t0.Offset+91*sectorSz+13, 0xFF)
			got := make([]byte, fileLen)
			if n, err := fs.ReadAtByIno(fi.SubvolID, fi.Ino, got, 0); err != nil || n != fileLen {
				t.Fatalf("Case 1 ReadAtByIno failed: n=%d err=%v", n, err)
			}
			if !bytes.Equal(got, want) {
				t.Fatal("Case 1 read data mismatch after mirror-1 failover")
			}
			// Verify mirror 0 was self-healed on disk!
			secProbe := make([]byte, sectorSz)
			if _, err := dev0.ReadAt(secProbe, t0.Offset+91*sectorSz); err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(secProbe, want[91*sectorSz:92*sectorSz]) {
				t.Fatal("Case 1 expected mirror 0 sector 91 to be self-healed on disk")
			}

			// Case 2: Split corruption (mirror 0 sector 17 bad AND mirror 1 sector 103 bad) ->
			// BOTH mirrors fail parallel segment verify -> falls back to sector-by-sector recovery & self-heals both!
			dev0.CorruptBytePersistently(t0.Offset+17*sectorSz+5, 0xA5)
			dev1.CorruptBytePersistently(t1.Offset+103*sectorSz+7, 0x5A)
			clear(got)
			if n, err := fs.ReadAtByIno(fi.SubvolID, fi.Ino, got, 0); err != nil || n != fileLen {
				t.Fatalf("Case 2 split-corruption ReadAtByIno failed: n=%d err=%v", n, err)
			}
			if !bytes.Equal(got, want) {
				t.Fatal("Case 2 split-corruption read data mismatch")
			}
			rep, err := fs.Check(CheckOptions{CheckData: true})
			if err != nil || rep.Errors != 0 {
				t.Fatalf("Case 2 Check -data failed after split-corruption self-heal: err=%v errs=%d issues=%+v", err, rep.Errors, rep.Issues)
			}

			// Case 3: Both mirrors corrupt the SAME sector 75 -> MUST return error (never silent corrupt bytes)!
			dev0.CorruptBytePersistently(t0.Offset+75*sectorSz+11, 0xFF)
			dev1.CorruptBytePersistently(t1.Offset+75*sectorSz+11, 0xFF)
			if _, err := fs.ReadAtByIno(fi.SubvolID, fi.Ino, got, 0); err == nil {
				t.Fatal("Case 3 expected checksum error when BOTH mirrors corrupt sector 75, got nil")
			}
		})
	}
}

// TestPooledZstdCompressionConcurrentAndRollbackIntegrity verifies that compressBufPool and
// flat multi-segment zstd batch preparation stay race-free and bit-exact across concurrent
// writes/reads, mixed compressible+incompressible segments, and pre-publish sync failure rollback.
func TestPooledZstdCompressionConcurrentAndRollbackIntegrity(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		Profile:         ProfileSsd,
		PostSbSync:      PostSbSyncOnFlush,
		Compression:     CompressZstd,
		DirtyMB:         4,
		BackpressureMB:  16,
		FlushIntervalMs: 10,
	})
	fs, cdev := makeCrashSimTestFS(t, 128*1024*1024, opts)

	// Write 12 MiB (>1 8 MiB dirtySeg -> exercises flat multi-segment batch compression + compressBufPool reuse)
	// with mixed compressible log text and incompressible random blocks.
	fi, err := fs.CreateFileReturnInfo("/zstd_pool.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	const total = 12 * 1024 * 1024
	const blk = 256 * 1024
	want := make([]byte, total)
	incomp := make([]byte, blk)
	if _, err := rand.Read(incomp); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < total/blk; i++ {
		if i%4 == 0 {
			copy(want[i*blk:(i+1)*blk], incomp)
		} else {
			pat := bytes.Repeat([]byte(fmt.Sprintf("pooled-zstd-block-%02d-abcdef0123456789\n", i)), blk/32)
			copy(want[i*blk:(i+1)*blk], pat[:blk])
		}
	}

	var stopRead atomic.Bool
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		buf := make([]byte, 256*1024)
		for !stopRead.Load() {
			_, _ = fs.ReadAtByIno(fi.SubvolID, fi.Ino, buf, 0)
		}
	}()

	for off := 0; off < total; off += 64 * 1024 {
		if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "zstd_pool.bin", want[off:off+64*1024], int64(off)); err != nil {
			stopRead.Store(true)
			wg.Wait()
			t.Fatalf("write off=%d: %v", off, err)
		}
	}
	if err := fs.Sync(); err != nil {
		stopRead.Store(true)
		wg.Wait()
		t.Fatal(err)
	}
	stopRead.Store(true)
	wg.Wait()

	got, err := fs.ReadFile("/zstd_pool.bin")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatal("pooled zstd compressed file data mismatch")
	}

	// Verify power-loss image passes full Check -data with 0 errors (and verify zstd actually hit).
	if fs.Metrics().CompressHits.Load() == 0 {
		t.Fatal("expected zstd CompressHits > 0")
	}
	fsRec := verifyCrashImage(t, cdev.SimulatePowerLoss(), "zstd-pool-power-loss")
	defer fsRec.Close()
	gotRec, err := fsRec.ReadFile("/zstd_pool.bin")
	if err != nil || !bytes.Equal(gotRec, want) {
		t.Fatalf("reopened zstd file mismatch: err=%v", err)
	}

	// Verify tiered pool sizing (small 4 KiB output uses 4 KiB tier, not 128 KiB) and
	// zstd frame checksum flag: withCsum=true clears Content_Checksum_Flag (bit 2 of FHD byte 4),
	// while withCsum=false (NODATASUM) sets Content_Checksum_Flag so integrity remains covered.
	smallPlain := bytes.Repeat([]byte("A"), 8192)
	dWithCsum, p1, ok1, err1 := CompressExtentPooled(CompressZstd, smallPlain, 4096, true)
	if err1 != nil || !ok1 || p1 == nil {
		t.Fatalf("CompressExtentPooled(withCsum=true) failed: ok=%v err=%v", ok1, err1)
	}
	if cap(*p1) != 4096 {
		putCompressBuf(p1)
		t.Fatalf("expected 4 KiB compressed output to use 4 KiB pool tier, got cap=%d", cap(*p1))
	}
	if len(dWithCsum) < 5 || (dWithCsum[4]&0x04) != 0 {
		putCompressBuf(p1)
		t.Fatalf("expected Content_Checksum_Flag=0 when withCsum=true, FHD=0x%02x", dWithCsum[4])
	}
	putCompressBuf(p1)

	dNoCsum, p2, ok2, err2 := CompressExtentPooled(CompressZstd, smallPlain, 4096, false)
	if err2 != nil || !ok2 || p2 == nil {
		t.Fatalf("CompressExtentPooled(withCsum=false) failed: ok=%v err=%v", ok2, err2)
	}
	if len(dNoCsum) < 5 || (dNoCsum[4]&0x04) == 0 {
		putCompressBuf(p2)
		t.Fatalf("expected Content_Checksum_Flag=1 when withCsum=false (NODATASUM), FHD=0x%02x", dNoCsum[4])
	}
	putCompressBuf(p2)
}

// TestSmallWriteAntiStarvationBackpressureHeadroom verifies the anti-starvation backpressure policy:
//   1. When bulk streams saturate bpBytes (with commitMu busy flushing), a 4 KiB small/interactive
//      write on a small file (<= 64 KiB write, file dirtyBytes <= 256 KiB) bypasses bpBytes using
//      the +16 MiB headroom without stalling on commitMu;
//   2. A large write (> 64 KiB) blocks immediately at bpBytes;
//   3. A 4 KiB write to a file whose own buffered dirtyBytes > 256 KiB is throttled at bpBytes;
//   4. Once total in-flight dirty bytes reach bpBytes + 16 MiB, even a 4 KiB small write blocks
//      on commitMu (enforcing the OOM hard cap);
//   5. Even when a full bpBytes + 16 MiB batch has been swapped into flushingFiles (dirty == 0)
//      and is stalled in disk I/O, an incoming 4 KiB write MUST still block at the hard cap!
func TestSmallWriteAntiStarvationBackpressureHeadroom(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         2,
		BackpressureMB:  4,
		FlushIntervalMs: 60000, // enables asyncWb without timer noise during deterministic setup
	})
	fs, cdev := makeCrashSimTestFS(t, 128*1024*1024, opts)

	fiBulk, err := fs.CreateFileReturnInfo("/bulk.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	fiBulk2, err := fs.CreateFileReturnInfo("/bulk2.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	fiSmall, err := fs.CreateFileReturnInfo("/small.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	fiGrow, err := fs.CreateFileReturnInfo("/grow.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Helper: run a write expected NOT to block with a bounded timeout so any regression
	// fails cleanly instead of hanging until test timeout.
	mustNotBlockWrite := func(desc string, unlockGate func(), fi FileInfo, name string, payload []byte, off int64) {
		t.Helper()
		done := make(chan error, 1)
		go func() {
			_, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, name, payload, off)
			done <- err
		}()
		select {
		case err := <-done:
			if err != nil {
				if unlockGate != nil {
					unlockGate()
				}
				t.Fatalf("%s failed: %v", desc, err)
			}
		case <-time.After(2 * time.Second):
			if unlockGate != nil {
				unlockGate()
			}
			<-done
			t.Fatalf("%s unexpectedly blocked on backpressure!", desc)
		}
	}

	// Helper: launch a write expected TO block on backpressure, verify TriggerBackpressure advances
	// AND the goroutine remains blocked while gate is held, then release gate and verify clean completion.
	mustBlockUntilRelease := func(desc string, releaseGate func(), fi FileInfo, name string, payload []byte, off int64) {
		t.Helper()
		bpBefore := fs.Metrics().TriggerBackpressure.Load()
		done := make(chan error, 1)
		go func() {
			_, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, name, payload, off)
			done <- err
		}()
		deadline := time.Now().Add(2 * time.Second)
		for fs.Metrics().TriggerBackpressure.Load() == bpBefore && time.Now().Before(deadline) {
			time.Sleep(time.Millisecond)
		}
		if fs.Metrics().TriggerBackpressure.Load() == bpBefore {
			releaseGate()
			<-done
			t.Fatalf("%s did not trigger backpressure", desc)
		}
		select {
		case err := <-done:
			releaseGate()
			t.Fatalf("%s completed prematurely while gate was held (err=%v)", desc, err)
		default:
		}
		releaseGate()
		if err := <-done; err != nil {
			t.Fatalf("%s failed after releasing gate: %v", desc, err)
		}
	}

	fillToBackpressure := func(targetBytes int64, unlockGate func()) {
		t.Helper()
		chunk1M := bytes.Repeat([]byte{0xAB}, 1024*1024)
		for off := int64(0); off < targetBytes; off += int64(len(chunk1M)) {
			mustNotBlockWrite(fmt.Sprintf("fillToBackpressure(off=%d)", off), unlockGate, fiBulk, "bulk.bin", chunk1M, off)
		}
	}

	// Case 1 & 2: Hold commitMu -> fill dirty to bpBytes (4 MiB) -> 4 KiB small write bypasses, 128 KiB bulk blocks.
	fs.commitMu.Lock()
	fillToBackpressure(4*1024*1024, fs.commitMu.Unlock)
	if got := fs.CurrentDirtyBytes(); got < 4*1024*1024 {
		fs.commitMu.Unlock()
		t.Fatalf("expected dirty >= 4 MiB, got %d", got)
	}

	mustNotBlockWrite("Case 1 small 4 KiB write", fs.commitMu.Unlock, fiSmall, "small.bin", bytes.Repeat([]byte{0x42}, 4096), 0)
	gotSmall := make([]byte, 4096)
	if n, err := fs.ReadAtByIno(fiSmall.SubvolID, fiSmall.Ino, gotSmall, 0); err != nil || n != 4096 || gotSmall[0] != 0x42 {
		fs.commitMu.Unlock()
		t.Fatalf("Case 1 small write readback mismatch: n=%d err=%v b0=0x%x", n, err, gotSmall[0])
	}

	mustBlockUntilRelease("Case 2 large 128 KiB write", fs.commitMu.Unlock, fiBulk2, "bulk2.bin", bytes.Repeat([]byte{0x77}, 128*1024), 0)
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Case 3: Small 4 KiB write on a file whose own dirtyBytes > 256 KiB MUST block at bpBytes!
	fs.commitMu.Lock()
	fillToBackpressure(4*1024*1024, fs.commitMu.Unlock)
	chunk64K := bytes.Repeat([]byte{0x55}, 64*1024)
	for i := 0; i < 5; i++ {
		mustNotBlockWrite(fmt.Sprintf("Case 3 grow write %d", i), fs.commitMu.Unlock, fiGrow, "grow.bin", chunk64K, int64(i)*64*1024)
	}
	mustBlockUntilRelease("Case 3 small write on >256 KiB dirty file", fs.commitMu.Unlock, fiGrow, "grow.bin", bytes.Repeat([]byte{0x56}, 4096), 5*64*1024)
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Case 4: Hard OOM cap at bpBytes + 16 MiB (= 20 MiB) with bytes in dirtyFiles.
	const numHardCapFiles = 260
	hardFiles := make([]FileInfo, numHardCapFiles+1)
	for i := range hardFiles {
		fi, err := fs.CreateFileReturnInfo(fmt.Sprintf("/hc_%03d.bin", i), 0o644)
		if err != nil {
			t.Fatal(err)
		}
		hardFiles[i] = fi
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	fs.commitMu.Lock()
	fillToBackpressure(4*1024*1024, fs.commitMu.Unlock)
	for i := 0; i < 256; i++ {
		mustNotBlockWrite(fmt.Sprintf("Case 4 headroom fill %d", i), fs.commitMu.Unlock, hardFiles[i], fmt.Sprintf("hc_%03d.bin", i), chunk64K, 0)
	}
	if got := fs.CurrentDirtyBytes(); got < 20*1024*1024 {
		fs.commitMu.Unlock()
		t.Fatalf("Case 4 expected dirty >= 20 MiB, got %d", got)
	}
	mustBlockUntilRelease("Case 4 small write at dirty hard cap", fs.commitMu.Unlock, hardFiles[numHardCapFiles], "hc_last.bin", bytes.Repeat([]byte{0x99}, 4096), 0)
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Case 5: Hard OOM cap enforced even when the full 20 MiB batch is swapped into flushingFiles
	// (dirtyAtomic == 0, flushingAtomic == 20 MiB) and stalled inside disk Sync()!
	fs.commitMu.Lock()
	fillToBackpressure(4*1024*1024, fs.commitMu.Unlock)
	for i := 0; i < 256; i++ {
		mustNotBlockWrite(fmt.Sprintf("Case 5 headroom fill %d", i), fs.commitMu.Unlock, hardFiles[i], fmt.Sprintf("hc_%03d.bin", i), chunk64K, 0)
	}
	enteredSync := make(chan struct{})
	releaseSync := make(chan struct{})
	cdev.SetSyncGate(enteredSync, releaseSync)
	// Release commitMu so bgFlusher (or explicit Flush) swaps the 20 MiB batch into flushingFiles and stalls at pre_sb_sync.
	flushDone := make(chan error, 1)
	go func() {
		flushDone <- fs.FlushInternal(TriggerThreshold)
	}()
	fs.commitMu.Unlock()

	select {
	case <-enteredSync:
	case <-time.After(5 * time.Second):
		close(releaseSync)
		<-flushDone
		t.Fatal("Case 5 timed out waiting for stalled flush to enter Sync()")
	}
	if fs.CurrentDirtyBytes() != 0 || fs.CurrentFlushingBytes() < 20*1024*1024 {
		close(releaseSync)
		<-flushDone
		t.Fatalf("Case 5 expected dirty==0 and flushing>=20 MiB while stalled, got dirty=%d flushing=%d",
			fs.CurrentDirtyBytes(), fs.CurrentFlushingBytes())
	}
	var releaseOnce sync.Once
	releaseFlush := func() { releaseOnce.Do(func() { close(releaseSync) }) }
	mustBlockUntilRelease("Case 5 small write while 20 MiB flushing stalled (dirty==0)", releaseFlush, hardFiles[numHardCapFiles], "hc_last.bin", bytes.Repeat([]byte{0x7A}, 4096), 0)
	if err := <-flushDone; err != nil {
		t.Fatalf("Case 5 stalled flush failed: %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Errors != 0 {
		t.Fatalf("Check -data failed: err=%v errors=%d", err, rep.Errors)
	}
}

// TestDirtySegDirect8MiBPoolPromotion verifies dirtySeg pool tier selection:
// small/medium/sparse high-offset writes stay compact (no 8 MiB RAM amplification), while
// bulk >= 2 MiB writes, confirmed double-buffered stream continuations, > 1 MiB tail growth,
// and < 2 MiB sequential segment overflows borrow warm 8 MiB pooled buffers directly.
func TestDirtySegDirect8MiBPoolPromotion(t *testing.T) {
	now := TimespecFromTime(time.Now().UTC())

	// 1. Small 4 KiB write at offset 0 -> 4 KiB tier.
	dfSmall := newDirtyFile(InodeItem{})
	dfSmall.write(0, make([]byte, 4096), now)
	if got := cap(dfSmall.segs[0].data); got != 4096 {
		t.Fatalf("4 KiB file expected cap=4096, got %d", got)
	}
	dfSmall.release()

	// 2. First sparse 64 KiB write at high offset (10 MiB) on an empty or committed file ->
	//    MUST stay compact at 64 KiB tier (never 8 MiB!).
	dfSparse := newDirtyFile(InodeItem{})
	dfSparse.write(10*1024*1024, make([]byte, 64*1024), now)
	if got := cap(dfSparse.segs[0].data); got != 64*1024 {
		t.Fatalf("sparse 64 KiB write at 10 MiB expected cap=65536 (no RAM bloat), got %d", got)
	}
	dfSparse.release()

	dfRand := newDirtyFile(InodeItem{Size: 32 * 1024 * 1024})
	dfRand.write(10*1024*1024, make([]byte, 64*1024), now)
	if got := cap(dfRand.segs[0].data); got != 64*1024 {
		t.Fatalf("random 64 KiB overwrite at 10 MiB expected cap=65536, got %d", got)
	}
	dfRand.release()

	// 3. Medium 64 KiB write at offset 0 -> stays compact at 64 KiB tier; growing sequentially past 1 MiB jumps to 8 MiB.
	dfMed := newDirtyFile(InodeItem{})
	dfMed.write(0, make([]byte, 64*1024), now)
	if got := cap(dfMed.segs[0].data); got != 64*1024 {
		t.Fatalf("64 KiB new file expected cap=65536, got %d", got)
	}
	for i := 1; i < 17; i++ {
		dfMed.write(uint64(i)*64*1024, make([]byte, 64*1024), now)
	}
	if got := cap(dfMed.segs[0].data); got != int(maxDataExtent) {
		t.Fatalf("sequential stream > 1 MiB expected jump to 8 MiB pool, got cap=%d", got)
	}
	// Isolate sequential overflow with a chunk STRICTLY < 2 MiB (1 MiB) crossing the 8 MiB boundary:
	// Fill segment 0 to 7.5 MiB, then append 1 MiB (7.5 + 1.0 = 8.5 > 8.0 MiB).
	for i := 17; i < 120; i++ { // 120 * 64 KiB = 7.5 MiB
		dfMed.write(uint64(i)*64*1024, make([]byte, 64*1024), now)
	}
	if len(dfMed.segs) != 1 || len(dfMed.segs[0].data) != 120*64*1024 {
		t.Fatalf("expected 1 segment of 7.5 MiB, got segs=%d len0=%d", len(dfMed.segs), len(dfMed.segs[0].data))
	}
	dfMed.write(120*64*1024, make([]byte, 1024*1024), now) // 1 MiB < 2 MiB bulk threshold!
	if len(dfMed.segs) != 2 {
		dfMed.release()
		t.Fatalf("expected overflow into 2nd segment, got %d segments", len(dfMed.segs))
	}
	if got := cap(dfMed.segs[1].data); got != int(maxDataExtent) {
		dfMed.release()
		t.Fatalf("1 MiB sequential overflow segment expected direct 8 MiB pool, got cap=%d", got)
	}
	dfMed.release()

	// 4. Bulk 2.67 MiB WinFsp-style first write -> borrows warm 8 MiB pool directly.
	dfBulk := newDirtyFile(InodeItem{})
	bulkChunk := make([]byte, 2*1024*1024+700*1024)
	dfBulk.write(0, bulkChunk, now)
	if got := cap(dfBulk.segs[0].data); got != int(maxDataExtent) {
		dfBulk.release()
		t.Fatalf("2.67 MiB bulk write expected direct 8 MiB pool, got cap=%d", got)
	}
	dfBulk.release()

	// 5. Confirmed double-buffered stream continuation (streamContinuation==true, off==EOF, 64 KiB chunk) -> 8 MiB pool!
	dfPostSwap := newDirtyFile(InodeItem{Size: 32 * 1024 * 1024})
	dfPostSwap.streamContinuation = true
	dfPostSwap.write(32*1024*1024, make([]byte, 64*1024), now)
	if got := cap(dfPostSwap.segs[0].data); got != int(maxDataExtent) {
		dfPostSwap.release()
		t.Fatalf("confirmed post-swap stream continuation expected direct 8 MiB pool, got cap=%d", got)
	}
	dfPostSwap.release()
}

// TestReadPathBreakdownMetricsRecordedAndSerialized verifies that verified reads populate
// ReadCsumLookupNs, ReadDevIoNs, and ReadVerifyNs deterministically and serialize them into
// metrics.json with exact ns -> us conversion under "read" and "winfsp".
func TestReadPathBreakdownMetricsRecordedAndSerialized(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncAlways,
		Compression:     CompressNone,
		FlushIntervalMs: -1,
	})
	cdev := newCrashSimDevice(64 * 1024 * 1024)
	mk := DefaultMkfsOptions()
	mk.Label = "read-metrics"
	mk.CsumType = CsumTypeBlake2
	if _, err := Format([]blockdev.Device{cdev}, mk); err != nil {
		t.Fatalf("Format failed: %v", err)
	}
	fs, err := OpenWithFSOptions(cdev, opts)
	if err != nil {
		t.Fatalf("OpenWithFSOptions failed: %v", err)
	}
	t.Cleanup(func() { _ = fs.Close() })

	const sz = 4 * 1024 * 1024
	data := make([]byte, sz)
	if _, err := rand.Read(data); err != nil {
		t.Fatal(err)
	}
	fi, err := fs.CreateFileReturnInfo("/read_metrics.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "read_metrics.bin", data, 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Inject a tiny 1 ms ReadAt delay on cold nodeCache so both lookupDataCsumsInto (CSUM_TREE read)
	// and data ReadAt deterministically exceed Windows' monotonic clock granularity without flakiness.
	fs.nodeCache.Clear()
	fs.Metrics().ReadCsumLookupNs.Store(0)
	fs.Metrics().ReadDevIoNs.Store(0)
	fs.Metrics().ReadVerifyNs.Store(0)
	cdev.readDelayNs.Store(int64(time.Millisecond))
	buf := make([]byte, sz)
	n, err := fs.ReadAtByIno(fi.SubvolID, fi.Ino, buf, 0)
	cdev.readDelayNs.Store(0)
	if err != nil || n != sz {
		t.Fatalf("ReadAtByIno failed: n=%d err=%v", n, err)
	}
	if !bytes.Equal(buf, data) {
		t.Fatal("readback mismatch")
	}
	if fs.Metrics().ReadCsumLookupNs.Load() <= 0 || fs.Metrics().ReadDevIoNs.Load() <= 0 {
		t.Fatalf("expected csum lookup and dev io timers > 0, got csum=%d io=%d",
			fs.Metrics().ReadCsumLookupNs.Load(), fs.Metrics().ReadDevIoNs.Load())
	}
	// On coarse Windows system timer ticks (up to 15.625 ms on windows-arm64 CI runners),
	// repeat 4 MiB BLAKE2b reads within a bounded deadline until ReadVerifyNs crosses at least one tick.
	verifyDeadline := time.Now().Add(250 * time.Millisecond)
	for fs.Metrics().ReadVerifyNs.Load() == 0 && time.Now().Before(verifyDeadline) {
		if _, err := fs.ReadAtByIno(fi.SubvolID, fi.Ino, buf, 0); err != nil {
			t.Fatal(err)
		}
	}
	if fs.Metrics().ReadVerifyNs.Load() <= 0 {
		t.Fatalf("expected ReadVerifyNs > 0, got %d", fs.Metrics().ReadVerifyNs.Load())
	}

	// Verify exact ns -> us JSON serialization using deterministic seeded durations.
	fs.Metrics().ReadCsumLookupNs.Store(123456)
	fs.Metrics().ReadDevIoNs.Store(789123)
	fs.Metrics().ReadVerifyNs.Store(456789)
	wf := &WinFspMetrics{}
	wf.GetFileInfoCalls.Add(3)
	wf.GetFileInfoNs.Add(45000)
	wf.GetSecurityCalls.Add(2)
	wf.GetSecurityNs.Add(12000)
	rawJSON, err := SerializeMetricsSnapshotJSON(fs, fs.DeviceSet(), wf, nil)
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := json.Unmarshal(rawJSON, &doc); err != nil {
		t.Fatal(err)
	}
	rd := doc["read"].(map[string]any)
	if int64(rd["read_csum_lookup_us"].(float64)) != 123 ||
		int64(rd["read_dev_io_us"].(float64)) != 789 ||
		int64(rd["read_verify_us"].(float64)) != 456 {
		t.Fatalf("unexpected read breakdown JSON conversion: %+v", rd)
	}
	wfm := doc["winfsp"].(map[string]any)
	if int64(wfm["cb_get_file_info_calls"].(float64)) != 3 || int64(wfm["cb_get_file_info_us"].(float64)) != 45 ||
		int64(wfm["cb_get_security_calls"].(float64)) != 2 || int64(wfm["cb_get_security_us"].(float64)) != 12 {
		t.Fatalf("unexpected winfsp get_file_info/get_security metrics: %+v", wfm)
	}
}






