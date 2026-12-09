package btrfs

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
)

func makeTestBtrfsFS(t *testing.T, sizeBytes int64, opts FSOptions) (*FS, *blockdev.MemoryDevice) {
	t.Helper()
	buf := make([]byte, sizeBytes)
	dev := blockdev.NewMemoryDevice(buf, 4096, false)
	mk := DefaultMkfsOptions()
	mk.Label = "parity-test"
	if _, err := Format([]blockdev.Device{dev}, mk); err != nil {
		t.Fatalf("Format failed: %v", err)
	}
	fs, err := OpenWithFSOptions(dev, opts)
	if err != nil {
		t.Fatalf("OpenWithFSOptions failed: %v", err)
	}
	t.Cleanup(func() { _ = fs.Close() })
	return fs, dev
}

func TestTuningProfilePrecedence(t *testing.T) {
	// Profile defaults
	hdd := ResolveFSOptions(ResolveOptionsInput{Profile: ProfileHdd})
	if hdd.DirtyFlushThresholdBytes != 128*1024*1024 || hdd.DirtyBackpressureBytes != 384*1024*1024 ||
		hdd.NodeCacheCapacity != 32768 || hdd.BackgroundFlushInterval != 15*time.Second {
		t.Fatalf("unexpected hdd preset: %+v", hdd)
	}

	low := ResolveFSOptions(ResolveOptionsInput{Profile: ProfileLowMem})
	if low.DirtyFlushThresholdBytes != 16*1024*1024 || low.DirtyBackpressureBytes != 48*1024*1024 ||
		low.NodeCacheCapacity != 4096 || low.StagedMetaMaxOps != 1024 {
		t.Fatalf("unexpected low-mem preset: %+v", low)
	}

	// Explicit override > profile > default; DirtyMB scales BackpressureMB >= 3x DirtyMB
	over := ResolveFSOptions(ResolveOptionsInput{
		Profile:         ProfileLowMem,
		DirtyMB:         64,
		NodeCacheNodes:  20000,
		FlushIntervalMs: 7500,
	})
	if over.DirtyFlushThresholdBytes != 64*1024*1024 {
		t.Fatalf("explicit dirty-mb did not override profile: got %d", over.DirtyFlushThresholdBytes)
	}
	if over.DirtyBackpressureBytes != 192*1024*1024 {
		t.Fatalf("expected auto 3x backpressure 192 MiB, got %d", over.DirtyBackpressureBytes)
	}
	if over.NodeCacheCapacity != 20000 {
		t.Fatalf("explicit node-cache-nodes did not override profile: got %d", over.NodeCacheCapacity)
	}
	if over.BackgroundFlushInterval != 7500*time.Millisecond {
		t.Fatalf("explicit flush-interval-ms did not override profile: got %v", over.BackgroundFlushInterval)
	}

	// Explicit backpressure overrides auto 3x scaling
	overBP := ResolveFSOptions(ResolveOptionsInput{
		Profile:        ProfileHdd,
		DirtyMB:        32,
		BackpressureMB: 100,
	})
	if overBP.DirtyBackpressureBytes != 100*1024*1024 {
		t.Fatalf("explicit backpressure-mb failed: got %d", overBP.DirtyBackpressureBytes)
	}
}

func TestSpaceAllocatorFSTFastPathAndBitmapMerge(t *testing.T) {
	// 1. Unit test cross-boundary FREE_SPACE_BITMAP decoding & merging.
	const sector = uint64(4096)
	// Bitmap 1 covers [0x100000, +8 sectors), bits 5..7 free (0b11100000)
	// Bitmap 2 covers [0x108000, +8 sectors), bits 0..2 free (0b00000111)
	// Adjacent free runs must merge into a single 6-sector interval [0x105000, 0x10b000)!
	var freeList []interval
	freeList = decodeFreeSpaceBitmap(0x100000, 8*sector, []byte{0xE0}, sector, freeList)
	freeList = decodeFreeSpaceBitmap(0x108000, 8*sector, []byte{0x07}, sector, freeList)
	if len(freeList) != 1 || freeList[0].start != 0x100000+5*sector || freeList[0].end != 0x108000+3*sector {
		t.Fatalf("cross-boundary bitmap merge failed: got %+v", freeList)
	}

	// 2. Full Btrfs volume: verify FST fast-path initializes identically to EXTENT_TREE scan.
	evPath := filepath.Join(t.TempDir(), "events.jsonl")
	opts := DefaultFSOptions()
	opts.EventLog = NewEventLog(evPath)
	fs, dev := makeTestBtrfsFS(t, 128*1024*1024, opts)

	payload := bytes.Repeat([]byte("hello-fst-allocator-"), 8192)
	for i := 0; i < 12; i++ {
		if err := fs.WriteFile(fmt.Sprintf("/f%02d.bin", i), payload, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	_ = fs.Close()

	// Reopen and trigger allocator init via a write.
	opts2 := DefaultFSOptions()
	opts2.EventLog = NewEventLog(evPath)
	fs2, err := OpenWithFSOptions(dev, opts2)
	if err != nil {
		t.Fatal(err)
	}
	defer fs2.Close()

	fs2.mu.Lock()
	allocFST, err := newSpaceAllocator(fs2)
	if err != nil {
		fs2.mu.Unlock()
		t.Fatal(err)
	}
	allocExt, _, err := newSpaceAllocatorFromExtentTree(fs2)
	fs2.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}

	src, _ := fs2.Metrics().SpaceAllocSource.Load().(string)
	if src != "free_space_tree" {
		t.Fatalf("expected space_alloc_source=free_space_tree, got %q", src)
	}
	if len(allocFST.groups) != len(allocExt.groups) {
		t.Fatalf("BG count mismatch: fst=%d ext=%d", len(allocFST.groups), len(allocExt.groups))
	}
	for i := range allocFST.groups {
		g1, g2 := allocFST.groups[i], allocExt.groups[i]
		if g1.item.Used != g2.item.Used || len(g1.allocated) != len(g2.allocated) {
			t.Fatalf("BG[%d] mismatch: fst=(used=%d len=%d) ext=(used=%d len=%d)",
				i, g1.item.Used, len(g1.allocated), g2.item.Used, len(g2.allocated))
		}
		for j := range g1.allocated {
			if g1.allocated[j] != g2.allocated[j] {
				t.Fatalf("BG[%d] interval[%d] mismatch: fst=%+v ext=%+v", i, j, g1.allocated[j], g2.allocated[j])
			}
		}
	}
}

func TestSpaceAllocatorCorruptFSTFallbackAndEventLog(t *testing.T) {
	evPath := filepath.Join(t.TempDir(), "fallback-events.jsonl")
	opts := DefaultFSOptions()
	opts.EventLog = NewEventLog(evPath)
	fs, _ := makeTestBtrfsFS(t, 64*1024*1024, opts)

	// Corrupt FREE_SPACE_INFO ExtentCount in FREE_SPACE_TREE via a raw tx edit to trigger fallback.
	fs.mu.Lock()
	t0, err := fs.beginTxLocked()
	if err != nil {
		fs.mu.Unlock()
		t.Fatal(err)
	}
	fst, err := t0.tree(FreeSpaceTreeObjectID)
	if err != nil {
		fs.mu.Unlock()
		t.Fatal(err)
	}
	// Find first FREE_SPACE_INFO key and corrupt its ExtentCount to 999999.
	var targetKey DiskKey
	var found bool
	_ = fst.ScanRange(DiskKey{}, DiskKey{ObjectID: ^uint64(0), Type: 255, Offset: ^uint64(0)}, func(it LeafItem) error {
		if it.Key.Type == FreeSpaceInfoKey {
			targetKey = it.Key
			found = true
			return errStopScan
		}
		return nil
	})
	if !found {
		fs.mu.Unlock()
		t.Fatal("FREE_SPACE_INFO not found")
	}
	bad := make([]byte, 8)
	binary.LittleEndian.PutUint32(bad[0:4], 999999)
	if err := fst.Put(targetKey, bad); err != nil {
		fs.mu.Unlock()
		t.Fatal(err)
	}
	// Point freeSpaceRoot at the mutated FST node in nodeCache with matching generation so we test extent_count mismatch fallback.
	fs.freeSpaceRoot.Bytenr = fst.root
	fs.freeSpaceRoot.Generation = t0.gen
	fs.freeSpaceRoot.Level = fst.level
	for k, n := range t0.dirtyNodes {
		fs.nodeCache.Put(k, n)
	}
	fs.alloc = nil
	alloc, err := newSpaceAllocator(fs)
	fs.mu.Unlock()
	if err != nil {
		t.Fatalf("expected fallback to succeed, got error: %v", err)
	}
	if len(alloc.groups) == 0 {
		t.Fatal("expected non-empty groups after fallback")
	}
	src, _ := fs.Metrics().SpaceAllocSource.Load().(string)
	if src != "extent_tree_fallback" {
		t.Fatalf("expected extent_tree_fallback, got %q", src)
	}

	raw, err := os.ReadFile(evPath)
	if err != nil {
		t.Fatalf("read event log: %v", err)
	}
	if !strings.Contains(string(raw), `"fallback":true`) || !strings.Contains(string(raw), "extent_count mismatch") {
		t.Fatalf("expected fallback reason in event log, got:\n%s", string(raw))
	}
}

func TestThreePhaseTxConvergenceMultiBGAndFragmentedFST(t *testing.T) {
	opts := DefaultFSOptions()
	opts.BackgroundFlushInterval = -1
	fs, _ := makeTestBtrfsFS(t, 128*1024*1024, opts)

	// Fragment block groups across many files & alternating deletes to stress multi-leaf EXTENT_TREE & FST.
	block := make([]byte, 32*1024)
	for i := range block {
		block[i] = byte((i*31 + 7) & 0xFF)
	}
	for round := 0; round < 3; round++ {
		for i := 0; i < 80; i++ {
			name := fmt.Sprintf("/frag_r%d_%03d.bin", round, i)
			if err := fs.WriteFile(name, block, 0o644); err != nil {
				t.Fatalf("write %s: %v", name, err)
			}
		}
		if err := fs.Sync(); err != nil {
			t.Fatalf("sync round %d write: %v", round, err)
		}
		// Delete odd-numbered files to create many disjoint free intervals in FST.
		for i := 1; i < 80; i += 2 {
			name := fmt.Sprintf("/frag_r%d_%03d.bin", round, i)
			if err := fs.Remove(name); err != nil {
				t.Fatalf("remove %s: %v", name, err)
			}
		}
		if err := fs.Sync(); err != nil {
			t.Fatalf("sync round %d delete: %v", round, err)
		}
	}

	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil {
		t.Fatalf("Check failed: %v", err)
	}
	if rep.Errors > 0 {
		t.Fatalf("expected 0 check errors, got %d: %+v", rep.Errors, rep)
	}
}

func TestLargeFileLocalizedScanAppendFastPathAndNBytes(t *testing.T) {
	opts := DefaultFSOptions()
	opts.BackgroundFlushInterval = -1
	fs, _ := makeTestBtrfsFS(t, 128*1024*1024, opts)

	fi, err := fs.CreateFileReturnInfo("/big.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	chunk := bytes.Repeat([]byte{0xAB}, 256*1024)
	// Sequential appends across 16 segments (4 MiB total)
	for i := 0; i < 16; i++ {
		if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "big.bin", chunk, int64(i)*int64(len(chunk))); err != nil {
			t.Fatal(err)
		}
		if i%4 == 3 {
			if err := fs.Sync(); err != nil {
				t.Fatal(err)
			}
		}
	}
	if fs.Metrics().AppendFastPathHits.Load() == 0 {
		t.Fatal("expected AppendFastPathHits > 0 on sequential appends")
	}

	st, err := fs.Stat("/big.bin")
	if err != nil {
		t.Fatal(err)
	}
	if st.Size != 4*1024*1024 || st.NBytes != 4*1024*1024 {
		t.Fatalf("expected Size=4MiB NBytes=4MiB, got Size=%d NBytes=%d", st.Size, st.NBytes)
	}

	// Overwrite middle 64 KiB and truncate to 1.5 MiB -> verify incremental NBytes stays exact!
	mid := bytes.Repeat([]byte{0xCD}, 64*1024)
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "big.bin", mid, 512*1024); err != nil {
		t.Fatal(err)
	}
	if err := fs.TruncateByIno(fi.SubvolID, fi.Ino, 1536*1024); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	st, err = fs.Stat("/big.bin")
	if err != nil {
		t.Fatal(err)
	}
	if st.Size != 1536*1024 || st.NBytes != 1536*1024 {
		t.Fatalf("after truncate expected Size=1536KiB NBytes=1536KiB, got Size=%d NBytes=%d", st.Size, st.NBytes)
	}
	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Errors > 0 {
		t.Fatalf("Check failed: err=%v errs=%d report=%+v", err, rep.Errors, rep)
	}
}

func TestDoubleBufferMergeOlderUnderAndConcurrentWriteRead(t *testing.T) {
	// 1. Unit test dirtyFile.mergeOlderUnder rollback semantics.
	now := TimespecFromTime(time.Now().UTC())
	older := newDirtyFile(InodeItem{Size: 0})
	older.write(0, []byte("AAAAAAAA"), now)
	older.write(8, []byte("BBBBBBBB"), now)

	newer := newDirtyFile(older.liveInode())
	newer.write(4, []byte("XXXX"), now) // overlaps older [4..8)
	newer.truncate(12, now)             // truncates older [12..16)

	newer.mergeOlderUnder(older)
	if newer.size != 12 {
		t.Fatalf("expected size=12, got %d", newer.size)
	}
	got := make([]byte, 12)
	newer.overlayRead(got, 0)
	if string(got) != "AAAAXXXXBBBB" {
		t.Fatalf("mergeOlderUnder mismatch: got %q want %q", string(got), "AAAAXXXXBBBB")
	}

	// 2. Concurrent double-buffered write + flush + read on same inode.
	opts := DefaultFSOptions()
	opts.DirtyFlushThresholdBytes = 256 * 1024
	opts.DirtyBackpressureBytes = 2 * 1024 * 1024
	opts.BackgroundFlushInterval = 50 * time.Millisecond
	fs, _ := makeTestBtrfsFS(t, 128*1024*1024, opts)

	fi, err := fs.CreateFileReturnInfo("/concurrent.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	const blocks = 64
	const blkSz = 32 * 1024
	var stopRead atomic.Bool
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		buf := make([]byte, blkSz)
		for !stopRead.Load() {
			_, _ = fs.ReadAtByIno(fi.SubvolID, fi.Ino, buf, 0)
		}
	}()
	for i := 0; i < blocks; i++ {
		b := bytes.Repeat([]byte{byte(i + 1)}, blkSz)
		if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "concurrent.bin", b, int64(i)*blkSz); err != nil {
			stopRead.Store(true)
			wg.Wait()
			t.Fatalf("write block %d: %v", i, err)
		}
	}
	stopRead.Store(true)
	wg.Wait()
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	data, err := fs.ReadFile("/concurrent.bin")
	if err != nil {
		t.Fatal(err)
	}
	if len(data) != blocks*blkSz {
		t.Fatalf("expected len=%d got %d", blocks*blkSz, len(data))
	}
	for i := 0; i < blocks; i++ {
		want := byte(i + 1)
		if data[i*blkSz] != want || data[(i+1)*blkSz-1] != want {
			t.Fatalf("data mismatch at block %d: got 0x%x/0x%x want 0x%x", i, data[i*blkSz], data[(i+1)*blkSz-1], want)
		}
	}
}

func TestParallelCompressionHeuristicProbeAndParallelCsum(t *testing.T) {
	// 1. Heuristic probe: high-entropy random data vs compressible text.
	incomp := make([]byte, 128*1024)
	if _, err := rand.Read(incomp); err != nil {
		t.Fatal(err)
	}
	if IsLikelyCompressible(incomp) {
		t.Fatal("expected IsLikelyCompressible=false for cryptographic random 128 KiB buffer")
	}
	comp := bytes.Repeat([]byte("The quick brown fox jumps over the lazy dog 0123456789\n"), 2500)[:128*1024]
	if !IsLikelyCompressible(comp) {
		t.Fatal("expected IsLikelyCompressible=true for repeated text buffer")
	}

	// 2. Parallel sector checksums match single-threaded for all 4 algorithms.
	big := make([]byte, 512*1024) // 128 sectors (triggers parallel workers for SHA256 & BLAKE2b)
	_, _ = rand.Read(big)
	for _, ct := range []uint16{CsumTypeCRC32C, CsumTypeXXHash, CsumTypeSHA256, CsumTypeBlake2} {
		seq, err := ComputeSectorCsums(ct, big, 4096)
		if err != nil {
			t.Fatal(err)
		}
		par, err := ComputeSectorCsumsParallel(ct, big, 4096)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(seq, par) {
			t.Fatalf("parallel csum mismatch for %s", CsumTypeName(ct))
		}
	}

	// 3. End-to-end mixed compressible + incompressible write with zstd compression enabled.
	opts := DefaultFSOptions()
	opts.Compression = CompressZstd
	opts.BackgroundFlushInterval = -1
	fs, _ := makeTestBtrfsFS(t, 128*1024*1024, opts)

	mixed := make([]byte, 0, 1024*1024)
	for i := 0; i < 4; i++ {
		mixed = append(mixed, incomp...) // 512 KiB high entropy (coalesces into single uncompressed extent)
	}
	for i := 0; i < 4; i++ {
		mixed = append(mixed, comp...) // 512 KiB highly compressible
	}
	if err := fs.WriteFile("/mixed.bin", mixed, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if fs.Metrics().CompressHeuristicSkips.Load() < 4 {
		t.Fatalf("expected >=4 heuristic skips, got %d", fs.Metrics().CompressHeuristicSkips.Load())
	}
	if fs.Metrics().CompressHits.Load() < 4 {
		t.Fatalf("expected >=4 compress hits, got %d", fs.Metrics().CompressHits.Load())
	}
	got, err := fs.ReadFile("/mixed.bin")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, mixed) {
		t.Fatal("mixed compressed/incompressible readback mismatch")
	}
	if _, err := fs.Verify(); err != nil {
		t.Fatalf("Verify failed: %v", err)
	}
}

func TestStagedNodeMapCOWAndIsolation(t *testing.T) {
	live := make(map[uint64]*TreeNode)
	touched := make(map[uint64]struct{})
	for i := uint64(1); i <= 100; i++ {
		addr := i * 16384
		live[addr] = &TreeNode{Header: Header{Bytenr: addr, Generation: 1}}
		touched[addr] = struct{}{}
	}
	snap1 := EmptyStagedNodeMap.WithUpdates(touched, nil, live)
	if snap1.Len() != 100 {
		t.Fatalf("expected 100 entries, got %d", snap1.Len())
	}

	// Update 1 node and free 1 node; snap1 must remain untouched and snap2 reflects both changes.
	addrUpdate := uint64(16384)
	addrFree := uint64(32768)
	live[addrUpdate] = &TreeNode{Header: Header{Bytenr: addrUpdate, Generation: 2}}
	delete(live, addrFree)
	snap2 := snap1.WithUpdates(
		map[uint64]struct{}{addrUpdate: {}},
		map[uint64]struct{}{addrFree: {}},
		live,
	)

	n1, ok1 := snap1.Get(addrUpdate)
	if !ok1 || n1.Header.Generation != 1 {
		t.Fatalf("snap1 mutated unexpectedly: ok=%v gen=%v", ok1, n1)
	}
	if _, stillIn1 := snap1.Get(addrFree); !stillIn1 {
		t.Fatal("snap1 lost freed node")
	}
	n2, ok2 := snap2.Get(addrUpdate)
	if !ok2 || n2.Header.Generation != 2 {
		t.Fatalf("snap2 did not see updated node: ok=%v", ok2)
	}
	if _, in2 := snap2.Get(addrFree); in2 {
		t.Fatal("snap2 still contains freed node")
	}
}

func TestMetricsJSONAndEventLogThrottling(t *testing.T) {
	dir := t.TempDir()
	var dev blockdev.Device
	hasVhdx := false
	if runtime.GOOS == "windows" {
		vhdxPath := filepath.Join(dir, "metrics.vhdx")
		if err := vhdx.Create(vhdxPath, 64*1024*1024, false, false); err != nil {
			t.Fatal(err)
		}
		vdev, err := vhdx.OpenDevice(vhdxPath, false)
		if err != nil {
			t.Fatal(err)
		}
		defer vdev.Close()
		dev = vdev
		hasVhdx = true
	} else {
		dev = blockdev.NewMemoryDevice(make([]byte, 64*1024*1024), 4096, false)
	}

	if _, err := Format([]blockdev.Device{dev}, DefaultMkfsOptions()); err != nil {
		t.Fatal(err)
	}

	evPath := filepath.Join(dir, "events.jsonl")
	evLog := NewEventLogWithOptions(evPath, EventLogOptions{
		ThrottleInterval:      10 * time.Second,
		SlowCommitTotalMs:     10,
		SlowCommitPreSbSyncMs: 5,
		HighConvergenceIters:  2,
	})
	opts := ResolveFSOptions(ResolveOptionsInput{
		Profile:  ProfileSsd,
		EventLog: evLog,
	})
	fs, err := OpenWithFSOptions(dev, opts)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	if err := fs.WriteFile("/hello.txt", []byte("observability"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	wfMetrics := &WinFspMetrics{}
	wfMetrics.WriteCalls.Add(3)
	wfMetrics.WriteBytes.Add(4096)
	wfMetrics.WriteLatency.Record(500 * time.Microsecond)
	wfMetrics.RecordWriteSizeBucket(4096)
	wfMetrics.SetOpenHandleCount(5)

	timeoutVal := FileInfoTimeoutInfinite
	metricsPath := filepath.Join(dir, "metrics.json")
	if err := WriteMetricsSnapshotAtomic(metricsPath, fs, fs.DeviceSet(), wfMetrics, &MetricsConfigSnapshot{
		FileInfoTimeoutMs:      &timeoutVal,
		DirCaseCacheMaxDirs:    1024,
		DirCaseCacheMaxEntries: 262144,
		LiveUpgradeActive:      true,
		EnableStreams:          true,
	}); err != nil {
		t.Fatalf("WriteMetricsSnapshotAtomic failed: %v", err)
	}

	raw, err := os.ReadFile(metricsPath)
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("metrics.json invalid JSON: %v", err)
	}
	sections := []string{"config", "startup", "winfsp", "writeback", "commit", "node_cache", "gc"}
	if hasVhdx {
		sections = append(sections, "vhdx")
	}
	for _, section := range sections {
		if _, ok := doc[section]; !ok {
			t.Fatalf("metrics.json missing section %q", section)
		}
	}

	// Test EventLog throttling: 3 rapid slow commits within 2s -> 1 logged + suppressed counted
	evLog.LogSlowCommitIfExceeded(TriggerThreshold, 1024, 1, 2, 50, 10, 5, 20, 2, 10, 4, 8)
	evLog.LogSlowCommitIfExceeded(TriggerThreshold, 1024, 1, 2, 50, 10, 5, 20, 2, 10, 4, 8)
	evLog.LogSlowCommitIfExceeded(TriggerThreshold, 1024, 1, 2, 50, 10, 5, 20, 2, 10, 4, 8)
	evLog.LogStickyWriteError(errors.New("simulated disk io error"))

	evBytes, err := os.ReadFile(evPath)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(evBytes)), "\n")
	slowCount := 0
	stickyCount := 0
	for _, line := range lines {
		var row map[string]any
		if err := json.Unmarshal([]byte(line), &row); err != nil {
			t.Fatalf("invalid JSONL line %q: %v", line, err)
		}
		if row["event"] == "slow_commit" {
			slowCount++
		}
		if row["event"] == "sticky_write_error" {
			stickyCount++
		}
	}
	if slowCount != 1 {
		t.Fatalf("expected 1 throttled slow_commit event, got %d", slowCount)
	}
	if stickyCount != 1 {
		t.Fatalf("expected 1 sticky_write_error event, got %d", stickyCount)
	}
}

func TestMergeOlderUnderPreservesPostTruncateWrites(t *testing.T) {
	now := TimespecFromTime(time.Now().UTC())
	// Older batch truncated file to 0, THEN wrote 14 bytes at offset 0.
	older := newDirtyFile(InodeItem{Size: 100})
	older.truncate(0, now)
	older.write(0, []byte("OLD_POST_TRUNC"), now)

	// Newer batch did NOT truncate; it appended 4 bytes at offset 14.
	newer := newDirtyFile(older.liveInode())
	newer.write(14, []byte("_NEW"), now)

	newer.mergeOlderUnder(older)
	if !newer.hasTruncate || newer.truncatedTo != 0 {
		t.Fatalf("expected merged hasTruncate=true truncatedTo=0, got (%v, %d)", newer.hasTruncate, newer.truncatedTo)
	}
	if newer.size != 18 {
		t.Fatalf("expected merged size=18, got %d", newer.size)
	}
	got := make([]byte, 18)
	newer.overlayRead(got, 0)
	if string(got) != "OLD_POST_TRUNC_NEW" {
		t.Fatalf("mergeOlderUnder clipped older post-truncate write: got %q want %q", string(got), "OLD_POST_TRUNC_NEW")
	}

	// Verify newer.truncatedTo STILL clips older segments beyond newer's truncate!
	older2 := newDirtyFile(InodeItem{Size: 100})
	older2.truncate(0, now)
	older2.write(0, []byte("0123456789ABCDEF"), now)
	newer2 := newDirtyFile(older2.liveInode())
	newer2.truncate(6, now)
	newer2.write(6, []byte("XYZ"), now)
	newer2.mergeOlderUnder(older2)
	got2 := make([]byte, 9)
	newer2.overlayRead(got2, 0)
	if string(got2) != "012345XYZ" {
		t.Fatalf("mergeOlderUnder with newer truncate mismatch: got %q want %q", string(got2), "012345XYZ")
	}
}

func TestConcurrentDirtyFilesWriteAndMetadataNoRace(t *testing.T) {
	opts := DefaultFSOptions()
	opts.DirtyFlushThresholdBytes = 256 * 1024
	opts.DirtyBackpressureBytes = 2 * 1024 * 1024
	opts.BackgroundFlushInterval = 20 * time.Millisecond
	fs, _ := makeTestBtrfsFS(t, 128*1024*1024, opts)

	const numFiles = 6
	files := make([]FileInfo, numFiles)
	for i := 0; i < numFiles; i++ {
		fi, err := fs.CreateFileReturnInfo(fmt.Sprintf("/race_%d.bin", i), 0o644)
		if err != nil {
			t.Fatal(err)
		}
		files[i] = fi
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	var wg sync.WaitGroup
	// Concurrent writers hitting both cold and hot paths of WriteAtByInoReturnInfo & TruncateByIno.
	for i := 0; i < numFiles; i++ {
		fi := files[i]
		name := fmt.Sprintf("race_%d.bin", i)
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			blk := bytes.Repeat([]byte{byte(0x41 + idx)}, 8192)
			for iter := 0; iter < 30; iter++ {
				if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, name, blk, int64(iter)*8192); err != nil {
					t.Errorf("write %s iter %d: %v", name, iter, err)
					return
				}
			}
		}(i)
	}
	// Concurrent metadata mutators (SetXattrByIno, RemoveXattrByIno, ChmodByIno, SetTimesByIno) & Readers.
	wg.Add(2)
	go func() {
		defer wg.Done()
		for iter := 0; iter < 40; iter++ {
			fi := files[iter%numFiles]
			_ = fs.SetXattrByIno(fi.SubvolID, fi.Ino, "user.tag", []byte(fmt.Sprintf("v%d", iter)))
			_ = fs.ChmodByIno(fi.SubvolID, fi.Ino, 0o640)
			_ = fs.SetTimesByIno(fi.SubvolID, fi.Ino, time.Now(), time.Now(), time.Now())
			if iter%3 == 0 {
				_ = fs.RemoveXattrByIno(fi.SubvolID, fi.Ino, "user.tag")
			}
		}
	}()
	go func() {
		defer wg.Done()
		buf := make([]byte, 8192)
		for iter := 0; iter < 40; iter++ {
			fi := files[iter%numFiles]
			_, _ = fs.ReadAtByIno(fi.SubvolID, fi.Ino, buf, 0)
			_, _ = fs.StatByIno(fi.SubvolID, fi.Ino, fi.Name)
		}
	}()
	wg.Wait()

	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	for i, fi := range files {
		st, err := fs.StatByIno(fi.SubvolID, fi.Ino, fi.Name)
		if err != nil {
			t.Fatal(err)
		}
		if st.Size != 30*8192 {
			t.Fatalf("file %d lost data under concurrent cold-path write+flush: size=%d want=%d", i, st.Size, 30*8192)
		}
	}
	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Errors > 0 {
		t.Fatalf("Check failed after concurrency stress: err=%v errs=%d", err, rep.Errors)
	}
}

func TestUnalignedMaxDataExtentBytesClampedToSectorSize(t *testing.T) {
	for _, rawMax := range []uint64{100, 5000, 10000} {
		opts := DefaultFSOptions()
		opts.MaxDataExtentBytes = rawMax
		opts.BackgroundFlushInterval = -1
		fs, _ := makeTestBtrfsFS(t, 64*1024*1024, opts)

		sector := uint64(fs.Superblock().SectorSize)
		eff := fs.Options().MaxDataExtentBytes
		if eff < sector || eff%sector != 0 {
			t.Fatalf("rawMax=%d: expected sector-aligned MaxDataExtentBytes >= %d, got %d", rawMax, sector, eff)
		}

		payload := bytes.Repeat([]byte{0x7E}, 32*1024)
		if err := fs.WriteFile("/aligned.bin", payload, 0o644); err != nil {
			t.Fatalf("rawMax=%d write failed: %v", rawMax, err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatalf("rawMax=%d sync failed: %v", rawMax, err)
		}
		rep, err := fs.Check(CheckOptions{CheckData: true})
		if err != nil || rep.Errors > 0 {
			t.Fatalf("rawMax=%d Check failed: err=%v errs=%d", rawMax, err, rep.Errors)
		}
	}
}

// --- Go-Specific High-Concurrency Optimization Benchmarks ---

func BenchmarkNodeCacheConcurrentReads(b *testing.B) {
	c := newShardedNodeCache(16384)
	for i := uint64(1); i <= 4096; i++ {
		c.Put(i*16384, &TreeNode{Header: Header{Bytenr: i * 16384, Generation: 1}})
	}
	b.ResetTimer()
	b.RunParallel(func(pb *testing.PB) {
		var k uint64 = 1
		for pb.Next() {
			k = (k & 4095) + 1
			if _, ok := c.Get(k * 16384); !ok {
				b.Fatal("cache miss")
			}
		}
	})
}

func BenchmarkParallelCompressAndCsum8MiB(b *testing.B) {
	opts := DefaultFSOptions()
	opts.Compression = CompressZstd
	opts.BackgroundFlushInterval = -1
	buf := make([]byte, 256*1024*1024)
	dev := blockdev.NewMemoryDevice(buf, 4096, false)
	mk := DefaultMkfsOptions()
	mk.CsumType = CsumTypeBlake2
	if _, err := Format([]blockdev.Device{dev}, mk); err != nil {
		b.Fatal(err)
	}
	fs, err := OpenWithFSOptions(dev, opts)
	if err != nil {
		b.Fatal(err)
	}
	defer fs.Close()

	// 8 MiB payload: 4 MiB high-entropy random + 4 MiB compressible text
	randPart := make([]byte, 4*1024*1024)
	_, _ = rand.Read(randPart)
	textPart := bytes.Repeat([]byte("btrfs-win-go-1.27-parallel-pipeline-benchmark-line\n"), 85000)[:4*1024*1024]
	payload := append(randPart, textPart...)

	b.SetBytes(int64(len(payload)))
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if err := fs.WriteFile("/bench8m.bin", payload, 0o644); err != nil {
			b.Fatal(err)
		}
		if err := fs.Sync(); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkStagedNodeMapIncrementalUpdate(b *testing.B) {
	live := make(map[uint64]*TreeNode, 512)
	initTouched := make(map[uint64]struct{}, 512)
	for i := uint64(1); i <= 512; i++ {
		addr := i * 16384
		live[addr] = &TreeNode{Header: Header{Bytenr: addr, Generation: 1}}
		initTouched[addr] = struct{}{}
	}
	cur := EmptyStagedNodeMap.WithUpdates(initTouched, nil, live)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		addr := (uint64(i%512) + 1) * 16384
		live[addr] = &TreeNode{Header: Header{Bytenr: addr, Generation: uint64(i + 2)}}
		cur = cur.WithUpdates(map[uint64]struct{}{addr: {}}, nil, live)
	}
	_ = cur
}

func BenchmarkDoubleBufferConcurrentWriteRead(b *testing.B) {
	opts := DefaultFSOptions()
	opts.DirtyFlushThresholdBytes = 16 * 1024 * 1024
	opts.DirtyBackpressureBytes = 64 * 1024 * 1024
	opts.BackgroundFlushInterval = 200 * time.Millisecond
	buf := make([]byte, 256*1024*1024)
	dev := blockdev.NewMemoryDevice(buf, 4096, false)
	if _, err := Format([]blockdev.Device{dev}, DefaultMkfsOptions()); err != nil {
		b.Fatal(err)
	}
	fs, err := OpenWithFSOptions(dev, opts)
	if err != nil {
		b.Fatal(err)
	}
	defer fs.Close()

	fi, err := fs.CreateFileReturnInfo("/dbbench.bin", 0o644)
	if err != nil {
		b.Fatal(err)
	}
	blk := bytes.Repeat([]byte{0x5A}, 64*1024)
	b.SetBytes(int64(len(blk)))
	b.ResetTimer()
	b.RunParallel(func(pb *testing.PB) {
		var off int64
		for pb.Next() {
			if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "dbbench.bin", blk, off); err != nil {
				b.Fatal(err)
			}
			off = (off + int64(len(blk))) % (32 * 1024 * 1024)
		}
	})
}
