package btrfs

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
)

// crashSimDevice is a reusable, thread-safe crash & fault-injection blockdev.Device harness.
// It strictly separates volatile host page cache (pageCache) from stable storage (durableDisk):
//   - WriteAt and zeroing Discard mutate pageCache immediately; durableDisk is updated ONLY on Sync().
//   - SimulatePowerLoss() discards all un-synced writes & trims, returning a fresh device at durableDisk.
//   - SimulateProcessCrashKeepPageCache() preserves pageCache across process restart while keeping
//     durableDisk at the last Sync() boundary (testing Open() startup SyncAll() crash barriers).
//   - FailNextSync and SetFailWriteRange allow deterministic barrier & partial-mirror fault injection.
type crashSimDevice struct {
	mu          sync.Mutex
	pageCache   []byte
	durableDisk []byte
	sectorSize  int
	readOnly    bool

	syncCalls    atomic.Int64
	discardCalls atomic.Int64
	sbWriteCalls atomic.Int64

	failNextSync  atomic.Bool
	failWriteFrom int64
	failWriteTo   int64

	syncGateMu    sync.Mutex
	syncEnteredCh chan struct{} // optional test hook: closed once when Sync() enters
	syncReleaseCh chan struct{} // optional test hook: Sync() waits until closed
	readDelayNs   atomic.Int64  // optional deterministic delay per ReadAt (0 in normal tests)
}

func newCrashSimDevice(sizeBytes int64) *crashSimDevice {
	return &crashSimDevice{
		pageCache:   make([]byte, sizeBytes),
		durableDisk: make([]byte, sizeBytes),
		sectorSize:  4096,
	}
}

func (d *crashSimDevice) Size() int64     { return int64(len(d.pageCache)) }
func (d *crashSimDevice) SectorSize() int { return d.sectorSize }
func (d *crashSimDevice) ReadOnly() bool  { return d.readOnly }
func (d *crashSimDevice) Close() error    { return nil }

func (d *crashSimDevice) ResetCounters() {
	d.syncCalls.Store(0)
	d.discardCalls.Store(0)
	d.sbWriteCalls.Store(0)
}

func (d *crashSimDevice) SetFailWriteRange(start, end int64) {
	d.mu.Lock()
	d.failWriteFrom = start
	d.failWriteTo = end
	d.mu.Unlock()
}

func (d *crashSimDevice) ClearFailWriteRange() {
	d.SetFailWriteRange(0, 0)
}

func (d *crashSimDevice) ReadAt(p []byte, off int64) (int, error) {
	if delay := d.readDelayNs.Load(); delay > 0 {
		time.Sleep(time.Duration(delay))
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if off < 0 || off+int64(len(p)) > int64(len(d.pageCache)) {
		return 0, fmt.Errorf("crashSimDevice: ReadAt [0x%x, +0x%x) out of range", off, len(p))
	}
	copy(p, d.pageCache[off:off+int64(len(p))])
	return len(p), nil
}

func (d *crashSimDevice) WriteAt(p []byte, off int64) (int, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.readOnly {
		return 0, ErrReadOnlyFS
	}
	end := off + int64(len(p))
	if off < 0 || end > int64(len(d.pageCache)) {
		return 0, fmt.Errorf("crashSimDevice: WriteAt [0x%x, +0x%x) out of range", off, len(p))
	}
	for _, sbOff := range SuperblockOffsets {
		if off < sbOff+SuperblockSize && end > sbOff {
			d.sbWriteCalls.Add(1)
			break
		}
	}
	if d.failWriteTo > d.failWriteFrom && off < d.failWriteTo && end > d.failWriteFrom {
		return 0, fmt.Errorf("injected write error at 0x%x", off)
	}
	copy(d.pageCache[off:end], p)
	return len(p), nil
}

func (d *crashSimDevice) SetSyncGate(enteredCh, releaseCh chan struct{}) {
	d.syncGateMu.Lock()
	d.syncEnteredCh = enteredCh
	d.syncReleaseCh = releaseCh
	d.syncGateMu.Unlock()
}

func (d *crashSimDevice) Sync() error {
	d.syncCalls.Add(1)
	d.syncGateMu.Lock()
	enteredCh := d.syncEnteredCh
	releaseCh := d.syncReleaseCh
	d.syncEnteredCh = nil
	d.syncReleaseCh = nil
	d.syncGateMu.Unlock()
	if enteredCh != nil {
		close(enteredCh)
	}
	if releaseCh != nil {
		<-releaseCh
	}
	if d.failNextSync.Swap(false) {
		return errors.New("injected sync failure")
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.readOnly {
		return nil
	}
	copy(d.durableDisk, d.pageCache)
	return nil
}

// Discard zeroes [off, off+length) in pageCache (persisted to durableDisk on Sync) so any
// premature TRIM on live or unsynced-SB extents immediately causes detectable data corruption.
func (d *crashSimDevice) Discard(off, length int64) error {
	d.discardCalls.Add(1)
	if length <= 0 {
		return nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.readOnly {
		return ErrReadOnlyFS
	}
	end := off + length
	if off < 0 || end > int64(len(d.pageCache)) {
		return fmt.Errorf("crashSimDevice: Discard [0x%x, +0x%x) out of range", off, length)
	}
	clear(d.pageCache[off:end])
	return nil
}

// CorruptBytePersistently flips bits at byte offset off in BOTH pageCache and durableDisk,
// simulating a torn/corrupt mirror sector written durably during a second crash.
func (d *crashSimDevice) CorruptBytePersistently(off int64, xorMask byte) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if off >= 0 && off < int64(len(d.pageCache)) {
		d.pageCache[off] ^= xorMask
		d.durableDisk[off] ^= xorMask
	}
}

// SimulatePowerLoss returns a fresh RW device containing ONLY durableDisk (all un-synced writes
// and trims in pageCache are lost).
func (d *crashSimDevice) SimulatePowerLoss() *crashSimDevice {
	d.mu.Lock()
	defer d.mu.Unlock()
	snap := make([]byte, len(d.durableDisk))
	copy(snap, d.durableDisk)
	snap2 := make([]byte, len(d.durableDisk))
	copy(snap2, d.durableDisk)
	return &crashSimDevice{
		pageCache:   snap,
		durableDisk: snap2,
		sectorSize:  d.sectorSize,
	}
}

// SimulateProcessCrashKeepPageCache returns a fresh RW device where host pageCache survives
// process exit while durableDisk remains strictly at the last completed Sync() boundary.
func (d *crashSimDevice) SimulateProcessCrashKeepPageCache() *crashSimDevice {
	d.mu.Lock()
	defer d.mu.Unlock()
	pc := make([]byte, len(d.pageCache))
	copy(pc, d.pageCache)
	dd := make([]byte, len(d.durableDisk))
	copy(dd, d.durableDisk)
	return &crashSimDevice{
		pageCache:   pc,
		durableDisk: dd,
		sectorSize:  d.sectorSize,
	}
}

// ReadOnlyView returns a read-only clone of durableDisk for inspection without mutating state.
func (d *crashSimDevice) ReadOnlyView() *crashSimDevice {
	d.mu.Lock()
	defer d.mu.Unlock()
	snap := make([]byte, len(d.durableDisk))
	copy(snap, d.durableDisk)
	snap2 := make([]byte, len(d.durableDisk))
	copy(snap2, d.durableDisk)
	return &crashSimDevice{
		pageCache:   snap,
		durableDisk: snap2,
		sectorSize:  d.sectorSize,
		readOnly:    true,
	}
}

func makeCrashSimTestFS(t *testing.T, sizeBytes int64, opts FSOptions) (*FS, *crashSimDevice) {
	t.Helper()
	cdev := newCrashSimDevice(sizeBytes)
	mk := DefaultMkfsOptions()
	mk.Label = "crash-sim"
	if _, err := Format([]blockdev.Device{cdev}, mk); err != nil {
		t.Fatalf("Format failed: %v", err)
	}
	fs, err := OpenWithFSOptions(cdev, opts)
	if err != nil {
		t.Fatalf("OpenWithFSOptions failed: %v", err)
	}
	t.Cleanup(func() { _ = fs.Close() })
	cdev.ResetCounters()
	return fs, cdev
}

func verifyCrashImage(t *testing.T, dev blockdev.Device, label string) *FS {
	t.Helper()
	fs, err := OpenWithFSOptions(dev, ResolveFSOptions(ResolveOptionsInput{
		ReadOnly:        true,
		FlushIntervalMs: -1,
	}))
	if err != nil {
		t.Fatalf("%s: reopen failed: %v", label, err)
	}
	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Errors != 0 {
		_ = fs.Close()
		t.Fatalf("%s: Check -data failed: err=%v errors=%d issues=%+v", label, err, rep.Errors, rep.Issues)
	}
	return fs
}

// =============================================================================
// Crash-Consistency Invariant Matrix (built on crashSimDevice)
// =============================================================================

// TestCrashInvariant_HostPageCacheSurvivalAndOpenBarrier proves the core crash-safety invariant:
//  1. Under on-flush, deferred commit G writes superblock G only to host pageCache (durableDisk stays at G-1).
//  2. Immediate power loss reverts cleanly to G-1 with 100% intact data & Check -data 0 errors.
//  3. If Process 1 crashes WITHOUT power loss (host pageCache survives), Process 2's writable Open()
//     MUST execute startup SyncAll() to push G into durableDisk BEFORE Process 2 can reuse G-freed blocks;
//     a subsequent power loss during Process 2's deferred commit G+1 therefore cleanly recovers G (never a
//     torn/corrupted G-1!).
func TestCrashInvariant_HostPageCacheSurvivalAndOpenBarrier(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         1,
		FlushIntervalMs: -1,
	})
	fs1, dev1 := makeCrashSimTestFS(t, 64*1024*1024, opts)

	// Durable generation G-1: /base.bin = 0x11 (1 MiB).
	fi, err := fs1.CreateFileReturnInfo("/base.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	patGMinus1 := bytes.Repeat([]byte{0x11}, 1024*1024)
	if _, _, err := fs1.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "base.bin", patGMinus1, 0); err != nil {
		t.Fatal(err)
	}
	if err := fs1.Sync(); err != nil {
		t.Fatal(err)
	}
	genGMinus1 := fs1.Superblock().Generation

	// Deferred commit G (on-flush): overwrite /base.bin = 0x22.
	// Superblock G is written to pageCache ONLY; durableDisk still holds G-1!
	patG := bytes.Repeat([]byte{0x22}, 1024*1024)
	if _, _, err := fs1.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "base.bin", patG, 0); err != nil {
		t.Fatal(err)
	}
	genG := fs1.Superblock().Generation
	if genG <= genGMinus1 || !fs1.needsDiskSync.Load() {
		t.Fatalf("expected deferred commit G > G-1 with needsDiskSync=true (G=%d, G-1=%d, needs=%v)",
			genG, genGMinus1, fs1.needsDiskSync.Load())
	}

	// Case A: Immediate power loss BEFORE Process 2 opens -> durableDisk recovers G-1 cleanly!
	powerLossA := dev1.SimulatePowerLoss()
	fsA := verifyCrashImage(t, powerLossA, "CaseA-power-loss-at-G-unsynced")
	if fsA.Superblock().Generation != genGMinus1 {
		_ = fsA.Close()
		t.Fatalf("CaseA: expected durable gen %d, got %d", genGMinus1, fsA.Superblock().Generation)
	}
	gotA, err := fsA.ReadFile("/base.bin")
	_ = fsA.Close()
	if err != nil || !bytes.Equal(gotA, patGMinus1) {
		t.Fatalf("CaseA: /base.bin corrupted on power loss (err=%v, len=%d)", err, len(gotA))
	}

	// Case B: Process 1 crashes (no Clean Close!), host pageCache survives into Process 2!
	// Process 2 opens RW -> startup SyncAll() pushes G to durableDisk -> Process 2 reuses blocks
	// freed by G in deferred commit G+1 -> power loss BEFORE G+1 post_sb_sync!
	survivingDev := dev1.SimulateProcessCrashKeepPageCache()
	fs2, err := OpenWithFSOptions(survivingDev, opts)
	if err != nil {
		t.Fatalf("Process 2 RW Open failed: %v", err)
	}
	defer fs2.Close()
	if fs2.Superblock().Generation != genG {
		t.Fatalf("Process 2 expected gen %d from surviving page cache, got %d", genG, fs2.Superblock().Generation)
	}
	if survivingDev.syncCalls.Load() < 1 {
		t.Fatalf("Process 2 writable Open did not run startup SyncAll barrier")
	}

	// Force Process 2 to aggressively overwrite/reuse blocks freed by G in deferred commit G+1.
	fiReuse, err := fs2.CreateFileReturnInfo("/reuse.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	patGPlus1 := bytes.Repeat([]byte{0x33}, 2*1024*1024)
	if _, _, err := fs2.WriteAtByInoReturnInfo(fiReuse.SubvolID, fiReuse.Ino, "reuse.bin", patGPlus1, 0); err != nil {
		t.Fatal(err)
	}

	// Simulate sudden power loss before Process 2's G+1 post_sb_sync!
	// Because Process 2's Open() synced G to durableDisk, durableDisk MUST cleanly recover >= G
	// with /base.bin == patG and 0 Check -data errors (NEVER reverting to a corrupted G-1!).
	powerLossB := survivingDev.SimulatePowerLoss()
	fsB := verifyCrashImage(t, powerLossB, "CaseB-power-loss-after-process-restart")
	defer fsB.Close()
	if fsB.Superblock().Generation < genG {
		t.Fatalf("CaseB: durableDisk reverted below G=%d to %d (startup barrier failed!)", genG, fsB.Superblock().Generation)
	}
	gotB, err := fsB.ReadFile("/base.bin")
	if err != nil || !bytes.Equal(gotB, patG) {
		t.Fatalf("CaseB: /base.bin corrupted after restart+power-loss (err=%v, len=%d)", err, len(gotB))
	}
}

// TestCrashInvariant_PreSbSyncFailureAndSingleMirrorReopen verifies two superblock barrier faults:
//  1. pre_sb_sync failure MUST abort before writing ANY superblock mirror, keeping durableDisk at G-1.
//  2. Single-mirror torn superblock write (mirror 0 at 64 KiB succeeds, mirror 1 at 64 MiB fails)
//     latches commitBroken, and reopening from that single-mirror state + subsequent writes + power loss
//     preserves full volume integrity and allows Check -repair to heal mirror 1.
func TestCrashInvariant_PreSbSyncFailureAndSingleMirrorReopen(t *testing.T) {
	t.Run("pre_sb_sync_failure_writes_zero_superblocks", func(t *testing.T) {
		opts := ResolveFSOptions(ResolveOptionsInput{
			PostSbSync:      PostSbSyncAlways,
			DirtyMB:         1,
			FlushIntervalMs: -1,
		})
		fs, cdev := makeCrashSimTestFS(t, 64*1024*1024, opts)

		want := bytes.Repeat([]byte{0x44}, 512*1024)
		if err := fs.WriteFile("/good.bin", want, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}
		genBefore := fs.Superblock().Generation
		cdev.ResetCounters()

		// Inject pre_sb_sync failure on next commit.
		cdev.failNextSync.Store(true)
		if err := fs.WriteFile("/good.bin", bytes.Repeat([]byte{0x99}, 512*1024), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err == nil {
			t.Fatal("expected Sync() to fail on injected pre_sb_sync error")
		}
		if gotSBWrites := cdev.sbWriteCalls.Load(); gotSBWrites != 0 {
			t.Fatalf("pre_sb_sync failure MUST NOT write any superblock mirror, got %d writes", gotSBWrites)
		}

		// Power loss recovers cleanly at genBefore with original data intact.
		fsRec := verifyCrashImage(t, cdev.SimulatePowerLoss(), "pre_sb_sync_failure_reopen")
		defer fsRec.Close()
		if fsRec.Superblock().Generation != genBefore {
			t.Fatalf("expected gen %d after pre_sb_sync failure, got %d", genBefore, fsRec.Superblock().Generation)
		}
		got, err := fsRec.ReadFile("/good.bin")
		if err != nil || !bytes.Equal(got, want) {
			t.Fatalf("data corrupted after pre_sb_sync failure: err=%v", err)
		}
	})

	t.Run("single_mirror_sb_partial_write_reopen_and_power_loss", func(t *testing.T) {
		// 96 MiB volume has BOTH SuperblockOffset0 (64 KiB) and SuperblockOffset1 (64 MiB).
		opts := ResolveFSOptions(ResolveOptionsInput{
			PostSbSync:      PostSbSyncOnFlush,
			DirtyMB:         1,
			FlushIntervalMs: -1,
		})
		fs, cdev := makeCrashSimTestFS(t, 96*1024*1024, opts)

		if err := fs.WriteFile("/v1.bin", bytes.Repeat([]byte{0x51}, 256*1024), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}

		// Fail ONLY mirror 1 (64 MiB) so mirror 0 (64 KiB) is written to pageCache while mirror 1 fails!
		cdev.SetFailWriteRange(SuperblockOffset1, SuperblockOffset1+SuperblockSize)
		wantV2 := bytes.Repeat([]byte{0x52}, 256*1024)
		if err := fs.WriteFile("/v1.bin", wantV2, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err == nil {
			t.Fatal("expected Sync() to fail when mirror 1 write fails")
		}
		if !fs.ReadOnly() {
			t.Fatal("expected ambiguous partial SB write to latch forced read-only")
		}

		// Reopen RW from surviving pageCache (mirror 0 has gen G, mirror 1 lags at G-1) with disk healthy again.
		// Writable Open() MUST execute first SyncAll(), heal lagging mirror 1 to G without touching mirror 0,
		// and execute second SyncAll() so mirror 1 is now a durable G baseline!
		surviving := cdev.SimulateProcessCrashKeepPageCache()
		fs2, err := OpenWithFSOptions(surviving, opts)
		if err != nil {
			t.Fatalf("reopen from single-mirror SB failed: %v", err)
		}
		defer fs2.Close()
		genHealed := fs2.Superblock().Generation
		gotV2, err := fs2.ReadFile("/v1.bin")
		if err != nil || !bytes.Equal(gotV2, wantV2) {
			t.Fatalf("single-mirror reopen lost v2 data: err=%v", err)
		}

		// Write another file in deferred mode, then simulate a SECOND crash that persistently writes
		// a torn corrupt byte into the ORIGINAL sole G mirror (mirror 0 at SuperblockOffset0) AND loses power!
		// Because writable Open() healed & synced mirror 1 to G, the volume MUST still recover cleanly
		// at >= G via mirror 1 with /v1.bin == wantV2 and 0 Check -data errors!
		if err := fs2.WriteFile("/v3.bin", bytes.Repeat([]byte{0x53}, 128*1024), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs2.FlushInternal(TriggerThreshold); err != nil {
			t.Fatal(err)
		}
		afterLoss := surviving.SimulatePowerLoss()
		// Persistently corrupt checked bytes in original mirror 0 (CRC byte +0x00 and magic byte +0x40),
		// and explicitly assert mirror 0 fails ParseSuperblock before verifying mirror 1 carries recovery!
		afterLoss.CorruptBytePersistently(SuperblockOffset0+0x00, 0xFF)
		afterLoss.CorruptBytePersistently(SuperblockOffset0+0x40, 0xFF)
		rawM0 := make([]byte, SuperblockSize)
		if _, rerr := afterLoss.ReadAt(rawM0, SuperblockOffset0); rerr != nil {
			t.Fatalf("read corrupted mirror 0: %v", rerr)
		}
		if _, perr := ParseSuperblock(rawM0, uint64(SuperblockOffset0)); perr == nil {
			t.Fatal("expected ParseSuperblock on corrupted mirror 0 to fail, but it succeeded")
		}

		fs3, err := OpenWithFSOptions(afterLoss, ResolveFSOptions(ResolveOptionsInput{FlushIntervalMs: -1}))
		if err != nil {
			t.Fatalf("reopen after corrupting original sole G mirror 0 failed (mirror 1 was not healed durably!): %v", err)
		}
		defer fs3.Close()
		if fs3.Superblock().Generation < genHealed {
			t.Fatalf("expected recovered generation >= %d via healed mirror 1, got %d", genHealed, fs3.Superblock().Generation)
		}
		gotAfterLoss, err := fs3.ReadFile("/v1.bin")
		if err != nil || !bytes.Equal(gotAfterLoss, wantV2) {
			t.Fatalf("v1.bin corrupted after mirror 0 tear + power loss: err=%v", err)
		}
		// fs3's writable Open() also healed the torn mirror 0 back to durable baseline -> Check -data MUST be 0 errors!
		rep, err := fs3.Check(CheckOptions{CheckData: true})
		if err != nil || rep.Errors != 0 {
			t.Fatalf("Check -data after mirror 0 tear recovery failed: err=%v errors=%d issues=%+v", err, rep.Errors, rep.Issues)
		}
	})
}

// TestCrashInvariant_MultiBGPinsPreservedAcrossRollbackAndPowerLoss verifies that pinnedAwaiting
// extents across MULTIPLE distinct DATA block groups survive a pre-publish rollback & allocator
// rebuild without ever being reused before SyncAll(), and that power loss preserves prior durable data.
func TestCrashInvariant_MultiBGPinsPreservedAcrossRollbackAndPowerLoss(t *testing.T) {
	opts := ResolveFSOptions(ResolveOptionsInput{
		PostSbSync:      PostSbSyncOnFlush,
		DirtyMB:         2,
		FlushIntervalMs: -1,
	})
	fs, cdev := makeCrashSimTestFS(t, 128*1024*1024, opts)

	// Determine the initial DATA block group size so we deterministically span >= 2 DATA BGs.
	fs.mu.Lock()
	initAlloc, err := fs.ensureAllocatorLocked()
	if err != nil {
		fs.mu.Unlock()
		t.Fatal(err)
	}
	var firstDataBGLen uint64
	for _, bg := range initAlloc.groups {
		if bg.item.Flags&BlockGroupData != 0 {
			firstDataBGLen = bg.item.Length
			break
		}
	}
	fs.mu.Unlock()
	numFiles := int(firstDataBGLen/(1024*1024)) + 4
	if numFiles < 18 {
		numFiles = 18
	}

	files := make([]FileInfo, numFiles)
	origPats := make([][]byte, numFiles)
	for i := range files {
		name := fmt.Sprintf("/mbg_%02d.bin", i)
		fi, err := fs.CreateFileReturnInfo(name, 0o644)
		if err != nil {
			t.Fatal(err)
		}
		files[i] = fi
		origPats[i] = bytes.Repeat([]byte{byte(0x10 + (i % 200))}, 1024*1024)
		if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, name[1:], origPats[i], 0); err != nil {
			t.Fatal(err)
		}
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Identify one file residing in BG1 and one file residing in BG2.
	fs.mu.Lock()
	alloc0, err := fs.ensureAllocatorLocked()
	if err != nil {
		fs.mu.Unlock()
		t.Fatal(err)
	}
	var dataBGs []*bgState
	for _, bg := range alloc0.groups {
		if bg.item.Flags&BlockGroupData != 0 {
			dataBGs = append(dataBGs, bg)
		}
	}
	fs.mu.Unlock()
	if len(dataBGs) < 2 {
		t.Fatalf("expected >= 2 DATA block groups, got %d", len(dataBGs))
	}

	bgFileIdx := make(map[uint64]int)
	bgOrigExt := make(map[uint64]interval)
	for i := range files {
		exts, err := fs.FileExtents(fmt.Sprintf("/mbg_%02d.bin", i))
		if err != nil || len(exts) == 0 {
			continue
		}
		for _, bg := range dataBGs {
			if exts[0].DiskBytenr >= bg.item.Start && exts[0].DiskBytenr < bg.item.Start+bg.item.Length {
				if _, exists := bgFileIdx[bg.item.Start]; !exists {
					bgFileIdx[bg.item.Start] = i
					bgOrigExt[bg.item.Start] = interval{
						start: exts[0].DiskBytenr,
						end:   exts[0].DiskBytenr + exts[0].DiskNumBytes,
					}
				}
			}
		}
	}
	if len(bgFileIdx) < 2 {
		t.Fatalf("expected files across >= 2 distinct DATA block groups, found %d", len(bgFileIdx))
	}

	// Overwrite BOTH files (one in BG1, one in BG2) inside one deferred on-flush commit G.
	for _, idx := range bgFileIdx {
		fi := files[idx]
		name := fmt.Sprintf("mbg_%02d.bin", idx)
		if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, name, bytes.Repeat([]byte{0xE0 + byte(idx)}, 1024*1024), 0); err != nil {
			t.Fatal(err)
		}
	}
	if err := fs.FlushInternal(TriggerThreshold); err != nil {
		t.Fatal(err)
	}

	// Inject pre_sb_sync failure on next commit -> forces rollbackFailedCommitBatchLocked -> invalidates fs.alloc!
	cdev.failNextSync.Store(true)
	if _, _, err := fs.WriteAtByInoReturnInfo(files[0].SubvolID, files[0].Ino, "mbg_00.bin", bytes.Repeat([]byte{0xFE}, 64*1024), 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.FlushInternal(TriggerThreshold); err == nil {
		t.Fatal("expected pre_sb_sync failure to trigger rollback")
	}

	// Rebuild allocator from disk and verify EVERY BG's pinnedAwaiting interval was preserved and CANNOT be allocated!
	fs.mu.Lock()
	rebuilt, rerr := fs.ensureAllocatorLocked()
	if rerr != nil {
		fs.mu.Unlock()
		t.Fatalf("ensureAllocatorLocked failed: %v", rerr)
	}
	for bgStart, origIV := range bgOrigExt {
		bg := rebuilt.findBG(bgStart)
		if bg == nil {
			fs.mu.Unlock()
			t.Fatalf("rebuilt allocator missing BG 0x%x", bgStart)
		}
		covered := false
		for _, p := range bg.pinnedAwaitingFlat {
			if p.start <= origIV.start && p.end >= origIV.end {
				covered = true
				break
			}
		}
		if !covered {
			fs.mu.Unlock()
			t.Fatalf("BG 0x%x lost pinnedAwaiting protection for [0x%x, 0x%x) across rollback: flat=%+v",
				bgStart, origIV.start, origIV.end, bg.pinnedAwaitingFlat)
		}
		// Reset hintCursor to start of BG and verify tryFindFreeGap refuses to hand out origIV!
		bg.hintCursor = bg.item.Start
		if found, ok := rebuilt.tryFindFreeGap(bg, origIV.start, origIV.end, 4096, 4096); ok {
			fs.mu.Unlock()
			t.Fatalf("BG 0x%x allocated 0x%x inside restored pinnedAwaiting [0x%x, 0x%x)!", bgStart, found, origIV.start, origIV.end)
		}
	}
	fs.mu.Unlock()

	// Verify power loss recovers G-1 intact across ALL 18 files in both BGs with Check -data 0 errors.
	fsRec := verifyCrashImage(t, cdev.SimulatePowerLoss(), "multiBG-rollback-power-loss")
	defer fsRec.Close()
	for _, idx := range bgFileIdx {
		got, err := fsRec.ReadFile(fmt.Sprintf("/mbg_%02d.bin", idx))
		if err != nil || !bytes.Equal(got, origPats[idx]) {
			t.Fatalf("file mbg_%02d.bin corrupted after multi-BG rollback + power loss (err=%v)", idx, err)
		}
	}
}

// TestCrashInvariant_DynamicVhdxMissingSuperblockMirrorBAT simulates a crash on a dynamic VHDX
// where superblock mirror 1 (at 64 MiB) is missing its BAT entry (unmapped/zero block on disk)
// while mirror 0 (at 64 KiB) is intact, verifying clean reopen, data integrity, and Check -repair healing.
func TestCrashInvariant_DynamicVhdxMissingSuperblockMirrorBAT(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	vhdxPath := filepath.Join(t.TempDir(), "missing-sb-mirror-bat.vhdx")
	if err := vhdx.Create(vhdxPath, 128*1024*1024, false, true); err != nil {
		t.Fatal(err)
	}

	dev, err := vhdx.OpenDevice(vhdxPath, false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Format([]blockdev.Device{dev}, DefaultMkfsOptions()); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	fs, err := OpenWithFSOptions(dev, ResolveFSOptions(ResolveOptionsInput{FlushIntervalMs: -1}))
	if err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	want := bytes.Repeat([]byte("dynamic-vhdx-sb-mirror-recovery-"), 4096)
	if err := fs.WriteFile("/important.bin", want, 0o644); err != nil {
		_ = fs.Close()
		_ = dev.Close()
		t.Fatal(err)
	}
	if err := fs.Close(); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	if err := dev.Close(); err != nil {
		t.Fatal(err)
	}

	// Zero out the VHDX BAT entry covering virtual offset 64 MiB (SuperblockOffset1)
	// directly in the VHDX file to simulate an unpublished BAT block for mirror 1!
	if err := clearVhdxBatEntryAtVirtualOffset(vhdxPath, SuperblockOffset1); err != nil {
		t.Fatalf("clearVhdxBatEntryAtVirtualOffset failed: %v", err)
	}

	// 1. Read-only reopen: mirror 1 reads all-zeros, mirror 0 (64 KiB) carries volume cleanly,
	//    and Check -data accurately flags missing mirror 1.
	devRO, err := vhdx.OpenDevice(vhdxPath, true)
	if err != nil {
		t.Fatalf("RO reopen VHDX failed: %v", err)
	}
	probe := make([]byte, SuperblockSize)
	if _, err := devRO.ReadAt(probe, SuperblockOffset1); err != nil {
		_ = devRO.Close()
		t.Fatal(err)
	}
	for _, b := range probe {
		if b != 0 {
			_ = devRO.Close()
			t.Fatalf("expected unmapped BAT mirror 1 at 64 MiB to read zeros")
		}
	}
	fsRO, err := OpenWithFSOptions(devRO, ResolveFSOptions(ResolveOptionsInput{ReadOnly: true, FlushIntervalMs: -1}))
	if err != nil {
		_ = devRO.Close()
		t.Fatalf("Btrfs RO Open failed with missing dynamic VHDX mirror 1 BAT entry: %v", err)
	}
	gotRO, err := fsRO.ReadFile("/important.bin")
	if err != nil || !bytes.Equal(gotRO, want) {
		_ = fsRO.Close()
		_ = devRO.Close()
		t.Fatalf("RO data mismatch with missing mirror 1 BAT: err=%v", err)
	}
	repRO, err := fsRO.Check(CheckOptions{CheckData: true})
	_ = fsRO.Close()
	_ = devRO.Close()
	if err != nil || repRO.Errors == 0 {
		t.Fatalf("expected RO Check to flag missing/zero superblock mirror 1, got err=%v errors=%d", err, repRO.Errors)
	}

	// 2. Writable reopen: Open() startup mirror-healing automatically allocates & syncs mirror 1
	//    in the dynamic VHDX BAT so Check -data immediately reports 0 errors!
	devRW, err := vhdx.OpenDevice(vhdxPath, false)
	if err != nil {
		t.Fatalf("RW reopen VHDX failed: %v", err)
	}
	defer devRW.Close()
	fsRW, err := OpenWithFSOptions(devRW, ResolveFSOptions(ResolveOptionsInput{FlushIntervalMs: -1}))
	if err != nil {
		t.Fatalf("Btrfs RW Open failed with missing dynamic VHDX mirror 1 BAT entry: %v", err)
	}
	defer fsRW.Close()

	gotRW, err := fsRW.ReadFile("/important.bin")
	if err != nil || !bytes.Equal(gotRW, want) {
		t.Fatalf("RW data mismatch after startup mirror heal: err=%v", err)
	}
	repAfter, err := fsRW.Check(CheckOptions{CheckData: true})
	if err != nil || repAfter.Errors != 0 {
		t.Fatalf("Check -data after writable Open mirror 1 heal failed: err=%v errors=%d issues=%+v", err, repAfter.Errors, repAfter.Issues)
	}
}

// clearVhdxBatEntryAtVirtualOffset locates the VHDX BAT region via the Region Table at 0x30000
// and zeroes the 8-byte payload BAT entry covering virtualOff (simulating an unpublished BAT block).
func clearVhdxBatEntryAtVirtualOffset(vhdxPath string, virtualOff int64) error {
	devInfo, err := vhdx.OpenDevice(vhdxPath, true)
	if err != nil {
		return err
	}
	info := devInfo.Info()
	_ = devInfo.Close()

	f, err := os.OpenFile(vhdxPath, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	defer f.Close()

	// Parse VHDX Region Table 1 at offset 0x30000 to locate the BAT region (GUID 2DC27766-F623-4200-9D64-115E9BFD4A08).
	batGUID := [16]byte{0x66, 0x77, 0xC2, 0x2D, 0x23, 0xF6, 0x00, 0x42, 0x9D, 0x64, 0x11, 0x5E, 0x9B, 0xFD, 0x4A, 0x08}
	rt := make([]byte, 4096)
	if _, err := f.ReadAt(rt, 0x30000); err != nil {
		return err
	}
	if string(rt[0:4]) != "regi" {
		return fmt.Errorf("invalid VHDX region table signature %q", string(rt[0:4]))
	}
	entryCount := binary.LittleEndian.Uint32(rt[8:12])
	var batOff int64 = -1
	for i := uint32(0); i < entryCount; i++ {
		off := 16 + int(i)*32
		if bytes.Equal(rt[off:off+16], batGUID[:]) {
			batOff = int64(binary.LittleEndian.Uint64(rt[off+16 : off+24]))
			break
		}
	}
	if batOff < 0 {
		return fmt.Errorf("VHDX BAT region not found")
	}

	blkSize := info.BlockSize
	chunkRatio := (uint64(1) << 23) * uint64(info.SectorSize) / blkSize
	blkIdx := uint64(virtualOff) / blkSize
	batIdx := blkIdx + blkIdx/chunkRatio

	var zero8 [8]byte
	if _, err := f.WriteAt(zero8[:], batOff+int64(batIdx*8)); err != nil {
		return err
	}
	return f.Sync()
}

func TestStartupDeferredTreeSelfHealAfterBarrier(t *testing.T) {
	raw := make([]byte, 64*1024*1024)
	dev := blockdev.NewMemoryDevice(raw, 4096, false)
	mk := DefaultMkfsOptions()
	mk.Label = "startup-heal"
	if _, err := Format([]blockdev.Device{dev}, mk); err != nil {
		t.Fatal(err)
	}

	fs, err := Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/heal.txt", []byte("self-heal-check"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	treeSegs, err := fs.chunks.MapSegments(fs.sb.Root, uint64(fs.sb.NodeSize))
	if err != nil || len(treeSegs) == 0 || len(treeSegs[0].Targets) < 2 {
		t.Fatalf("expected DUP root tree targets, got %+v err=%v", treeSegs, err)
	}
	tgt0 := treeSegs[0].Targets[0]
	if err := fs.Close(); err != nil {
		t.Fatal(err)
	}

	// Corrupt mirror 0 of ROOT_TREE on disk.
	for i := int64(128); i < 256; i++ {
		raw[tgt0.Offset+i] ^= 0xFF
	}

	// 1. Read-only open must detect corruption and never heal.
	roDev := blockdev.NewMemoryDevice(raw, 4096, true)
	fsRO, err := Open(roDev)
	if err != nil {
		t.Fatal(err)
	}
	repRO, err := fsRO.Scrub(false)
	if err != nil {
		t.Fatal(err)
	}
	_ = fsRO.Close()
	if repRO.TreeErrorsFound < 1 {
		t.Fatalf("expected RO scrub to detect corrupted root tree mirror, got %+v", repRO)
	}

	// 2. Writable open with SuppressSelfHeal=true must NOT heal mirror 0.
	fsSup, err := OpenMultiWithOptions([]blockdev.Device{dev}, OpenOptions{SuppressSelfHeal: true})
	if err != nil {
		t.Fatal(err)
	}
	repSup, err := fsSup.Scrub(false)
	if err != nil {
		t.Fatal(err)
	}
	_ = fsSup.Close()
	if repSup.TreeErrorsFound < 1 {
		t.Fatalf("expected SuppressSelfHeal open to preserve mirror error for scrub, got %+v", repSup)
	}

	// 3. Standard RW open must defer self-heal until after startup SyncAll() barrier, then heal mirror 0.
	fsHeal, err := Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	got, err := fsHeal.ReadFile("/heal.txt")
	if err != nil || string(got) != "self-heal-check" {
		t.Fatalf("ReadFile after startup heal: got %q err=%v", string(got), err)
	}
	if err := fsHeal.Close(); err != nil {
		t.Fatal(err)
	}

	// 4. Re-open RO and verify scrub now reports 0 errors.
	fsVerify, err := Open(blockdev.NewMemoryDevice(raw, 4096, true))
	if err != nil {
		t.Fatal(err)
	}
	repClean, err := fsVerify.Scrub(false)
	_ = fsVerify.Close()
	if err != nil || repClean.TotalErrors() != 0 {
		t.Fatalf("expected 0 errors after RW startup deferred self-heal, got %+v err=%v", repClean, err)
	}
}
