package btrfs

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync/atomic"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
)

// faultDevice wraps a blockdev.Device to inject deterministic write/sync errors on command.
type faultDevice struct {
	base      blockdev.Device
	failWrite atomic.Bool
	failSync  atomic.Bool
	failAtOff atomic.Int64 // if > 0, fail WriteAt when off == failAtOff
}

func (f *faultDevice) ReadAt(p []byte, off int64) (int, error) { return f.base.ReadAt(p, off) }
func (f *faultDevice) WriteAt(p []byte, off int64) (int, error) {
	if f.failWrite.Load() {
		return 0, errors.New("injected write error")
	}
	if target := f.failAtOff.Load(); target > 0 && off == target {
		return 0, fmt.Errorf("injected write error at 0x%x", off)
	}
	return f.base.WriteAt(p, off)
}
func (f *faultDevice) Size() int64     { return f.base.Size() }
func (f *faultDevice) ReadOnly() bool  { return f.base.ReadOnly() }
func (f *faultDevice) Sync() error {
	if f.failSync.Load() {
		return errors.New("injected sync error")
	}
	return f.base.Sync()
}
func (f *faultDevice) Close() error                    { return f.base.Close() }
func (f *faultDevice) Discard(off, length int64) error { return f.base.Discard(off, length) }
func (f *faultDevice) SectorSize() int                 { return f.base.SectorSize() }

func mkTestImg(t *testing.T, sizeBytes uint64, opts MkfsOptions) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "test.img")
	if _, err := PrepareAndFormatPaths([]string{p}, sizeBytes, false, false, true, opts); err != nil {
		t.Fatalf("PrepareAndFormatPaths: %v", err)
	}
	return p
}

// TestBatch1_WBStickyAndSBPartial verifies WB-ASYNC-LOSS and WB-SB-PARTIAL:
// 1. A failed writeback commit latches wbErr so subsequent Sync/Close NEVER return nil.
// 2. A failure after writing primary SB (e.g. writing backup SB at 64 MiB) latches commitBroken
//    permanently, blocking further writes so the volume never allocates over the newer generation.
func TestBatch1_WBStickyAndSBPartial(t *testing.T) {
	// Subtest A: pre-SB write failure latches sticky wbErr.
	t.Run("sticky_wb_err_propagates_to_sync_and_close", func(t *testing.T) {
		img := mkTestImg(t, 64<<20, DefaultMkfsOptions())
		rawDev, err := blockdev.Open(img, false)
		if err != nil {
			t.Fatal(err)
		}
		fdev := &faultDevice{base: rawDev}
		fs, err := Open(fdev)
		if err != nil {
			rawDev.Close()
			t.Fatal(err)
		}
		if err := fs.WriteFile("/buffered.txt", []byte("must-not-silently-drop"), 0o644); err != nil {
			t.Fatal(err)
		}
		// Inject write error before flushing.
		fdev.failWrite.Store(true)
		if err := fs.Sync(); err == nil {
			t.Fatalf("expected Sync to fail under injected write error")
		}
		// Even after clearing fault, subsequent Sync and Close MUST still report sticky wbErr!
		fdev.failWrite.Store(false)
		if err := fs.Sync(); err == nil {
			t.Fatalf("expected subsequent Sync to return sticky writeback error, got nil")
		}
		if err := fs.Close(); err == nil {
			t.Fatalf("expected Close to return sticky writeback error, got nil")
		}
		_ = rawDev.Close()
	})

	// Subtest B: partial superblock publication (64 KiB succeeds, 64 MiB fails) permanently halts writes.
	t.Run("partial_sb_publish_halts_writes", func(t *testing.T) {
		img := mkTestImg(t, 96<<20, DefaultMkfsOptions())
		rawDev, err := blockdev.Open(img, false)
		if err != nil {
			t.Fatal(err)
		}
		fdev := &faultDevice{base: rawDev}
		fs, err := Open(fdev)
		if err != nil {
			rawDev.Close()
			t.Fatal(err)
		}
		if err := fs.WriteFile("/before_sb_fault.txt", []byte("payload"), 0o644); err != nil {
			t.Fatal(err)
		}
		// Fail backup superblock at 64 MiB AFTER primary superblock at 64 KiB has been written!
		fdev.failAtOff.Store(SuperblockOffset1)
		if err := fs.Sync(); err == nil {
			t.Fatalf("expected Sync to fail on backup SB write")
		}
		fdev.failAtOff.Store(0)
		if !fs.ReadOnly() || !fs.ReadOnlyForced() {
			t.Fatalf("expected volume to halt writes (ReadOnlyForced) after ambiguous SB publication")
		}
		if err := fs.WriteFile("/after_fault.txt", []byte("blocked"), 0o644); err == nil {
			t.Fatalf("expected subsequent write to be rejected after ambiguous SB publication")
		}
		if err := fs.Close(); err == nil {
			t.Fatalf("expected Close to return commitBrokenErr")
		}
		_ = rawDev.Close()
	})
}

// TestBatch1_OpIsolationAndSquota verifies WB-OP-ISOLATION and SQUOTA-BUFFERED-WRITE:
// 1. Failing quota check or failing Rename MUST NOT destroy previously accepted dirty writes.
// 2. Repeated writes on the same dirty inode continuously enforce simple quota limits.
func TestBatch1_OpIsolationAndSquota(t *testing.T) {
	opts := DefaultMkfsOptions()
	opts.SimpleQuota = true
	img := mkTestImg(t, 64<<20, opts)

	dev, err := blockdev.Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	if _, err := fs.SubvolCreate("/qsub"); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.QuotaSetLimit("/qsub", 64*1024, false, 0); err != nil {
		t.Fatal(err)
	}

	// Accept a valid buffered write first.
	if err := fs.WriteFile("/good_prior.txt", []byte("must-survive"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Trigger a quota rejection on /qsub/too_big.bin (128 KiB > 64 KiB limit).
	if err := fs.WriteFile("/qsub/too_big.bin", bytes.Repeat([]byte("A"), 128*1024), 0o644); !errors.Is(err, ErrNoSpace) {
		t.Fatalf("expected ErrNoSpace from quota limit, got %v", err)
	}
	// Trigger a failing Rename (non-empty dir overwrite).
	if err := fs.Mkdir("/nonempty", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/nonempty/child.txt", []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Mkdir("/src_dir", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := fs.Rename("/src_dir", "/nonempty"); !errors.Is(err, ErrNotEmpty) {
		t.Fatalf("expected ErrNotEmpty renaming over non-empty dir, got %v", err)
	}

	// Verify /good_prior.txt and /src_dir survived intact!
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync after isolated op failures: %v", err)
	}
	got, err := fs.ReadFile("/good_prior.txt")
	if err != nil || string(got) != "must-survive" {
		t.Fatalf("prior dirty write lost after failed op: got=%q err=%v", string(got), err)
	}
	if _, err := fs.Stat("/src_dir"); err != nil {
		t.Fatalf("src_dir lost after failed rename: %v", err)
	}

	// Verify consecutive buffered writes on the same inode enforce squota on the df.hasBase fast path!
	fi, err := fs.CreateFileReturnInfo("/qsub/inc.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	chunk := bytes.Repeat([]byte("Z"), 24*1024)
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "inc.bin", chunk, 0); err != nil {
		t.Fatalf("first 24K write should succeed: %v", err)
	}
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "inc.bin", chunk, 24*1024); err != nil {
		t.Fatalf("second 24K write should succeed: %v", err)
	}
	// Third 24K write pushes total to 72K > 64K limit -> MUST be rejected even on fast path!
	if _, _, err := fs.WriteAtByInoReturnInfo(fi.SubvolID, fi.Ino, "inc.bin", chunk, 48*1024); !errors.Is(err, ErrNoSpace) {
		t.Fatalf("expected ErrNoSpace on 3rd buffered write over same inode, got %v", err)
	}
}

// TestBatch1_MultiLevelSnapshotDeleteAndNoCOW verifies COW-ROOT-GENERATION, COW-DESCENT-ORDER,
// and SNAP-NOCOW-ALIAS across a multi-level (height >= 2) shared B-tree with snapshots.
func TestBatch1_MultiLevelSnapshotDeleteAndNoCOW(t *testing.T) {
	opts := DefaultMkfsOptions()
	opts.NodeSize = 4096 // small nodesize creates a multi-level (L2+) tree quickly!
	img := mkTestImg(t, 96<<20, opts)

	dev, err := blockdev.Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	if _, err := fs.SubvolCreate("/sv"); err != nil {
		t.Fatal(err)
	}
	// Populate enough files + a NOCOW file to force height >= 2 (3-level tree: L2 -> L1 -> L0).
	nocowOrig := bytes.Repeat([]byte("N"), 8192)
	if err := fs.WriteFileWithOptions("/sv/nocow.bin", nocowOrig, 0o644, WriteOptions{NoCOW: true}); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 180; i++ {
		name := fmt.Sprintf("/sv/file_%04d_padding_name_for_splits.txt", i)
		if err := fs.WriteFile(name, []byte(fmt.Sprintf("val-%04d", i)), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if fs.subvols[256].Level < 1 {
		t.Fatalf("expected multi-level subvol tree, got level %d", fs.subvols[256].Level)
	}

	// Create two snapshots of the multi-level tree.
	if _, err := fs.SubvolSnapshot("/sv", "/snap1", false); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.SubvolSnapshot("/sv", "/snap2", true); err != nil {
		t.Fatal(err)
	}

	// SNAP-NOCOW-ALIAS: Overwriting NOCOW file in /sv MUST COW and NOT corrupt /snap1 or /snap2!
	nocowNew := bytes.Repeat([]byte("M"), 8192)
	if _, err := fs.WriteAt("/sv/nocow.bin", nocowNew, 0); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	gotSnap1, err := fs.ReadFile("/snap1/nocow.bin")
	if err != nil || !bytes.Equal(gotSnap1, nocowOrig) {
		t.Fatalf("SNAP-NOCOW-ALIAS regression: /snap1/nocow.bin was mutated! err=%v", err)
	}
	gotSnap2, err := fs.ReadFile("/snap2/nocow.bin")
	if err != nil || !bytes.Equal(gotSnap2, nocowOrig) {
		t.Fatalf("SNAP-NOCOW-ALIAS regression: /snap2/nocow.bin was mutated! err=%v", err)
	}

	// COW-DESCENT-ORDER + COW-ROOT-GENERATION: Delete almost all files in /snap1 (forcing merges & root collapse)
	// and delete a subset in /sv in alternating order, then verify full 7-dim offline Check = 0 errors!
	for i := 0; i < 178; i++ {
		if err := fs.Remove(fmt.Sprintf("/snap1/file_%04d_padding_name_for_splits.txt", i)); err != nil {
			t.Fatalf("remove in snap1 idx %d: %v", i, err)
		}
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync after snap1 bulk delete + collapse: %v", err)
	}
	for i := 179; i >= 10; i-- {
		if err := fs.Remove(fmt.Sprintf("/sv/file_%04d_padding_name_for_splits.txt", i)); err != nil {
			t.Fatalf("remove in sv idx %d: %v", i, err)
		}
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync after sv bulk delete + collapse: %v", err)
	}

	rep, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Remaining != 0 {
		t.Fatalf("Check failed after multi-level snapshot deletes & root collapse: err=%v rep=%+v issues=%+v", err, rep, rep.Issues)
	}
}

// TestBatch1_RenameDeepAncestry verifies RENAME-ANCESTRY-CAP (depth > 256).
func TestBatch1_RenameDeepAncestry(t *testing.T) {
	img := mkTestImg(t, 64<<20, DefaultMkfsOptions())
	dev, err := blockdev.Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	// Build a 270-level deep directory chain (/d0/d1/.../d269).
	cur := ""
	for i := 0; i < 270; i++ {
		cur = fmt.Sprintf("%s/d%d", cur, i)
		if err := fs.Mkdir(cur, 0o755); err != nil {
			t.Fatalf("Mkdir depth %d: %v", i, err)
		}
	}
	// Attempting to move /d0 into /d0/d1/.../d269/moved MUST be rejected!
	if err := fs.Rename("/d0", cur+"/moved"); !errors.Is(err, ErrInvalidPath) {
		t.Fatalf("expected ErrInvalidPath moving dir into depth-270 descendant, got %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.Stat("/d0"); err != nil {
		t.Fatalf("/d0 should still exist after rejected deep rename: %v", err)
	}
}

// TestBatch1_MkfsPreflightNoWipe verifies MKFS-PREFLIGHT-WIPE:
// Failing layout (17 MiB default single-device DUP) and invalid options MUST NOT wipe or truncate existing disk!
func TestBatch1_MkfsPreflightNoWipe(t *testing.T) {
	// 1. Existing 17 MiB raw image with sentinel at 64 KiB (superblock offset)
	p := filepath.Join(t.TempDir(), "small17m.img")
	const sz17M = 17 * 1024 * 1024
	f, err := os.Create(p)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(sz17M); err != nil {
		t.Fatal(err)
	}
	sentinel := []byte("ORIGINAL_DISK_BYTES_MUST_REMAIN_INTACT")
	if _, err := f.WriteAt(sentinel, SuperblockOffset0); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()

	if _, err := PrepareAndFormatPaths([]string{p}, 0, false, false, true, DefaultMkfsOptions()); err == nil {
		t.Fatalf("expected 17 MiB default DUP mkfs to fail preflight")
	}
	got := make([]byte, len(sentinel))
	rf, err := os.Open(p)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = rf.ReadAt(got, SuperblockOffset0)
	_ = rf.Close()
	if !bytes.Equal(got, sentinel) {
		t.Fatalf("MKFS-PREFLIGHT-WIPE regression: existing disk bytes at 0x10000 were wiped!")
	}

	// 2. Invalid options with explicit -size must not truncate existing file
	badOpts := DefaultMkfsOptions()
	badOpts.SectorSize = 12345
	if _, err := PrepareAndFormatPaths([]string{p}, 64<<20, false, false, true, badOpts); err == nil {
		t.Fatalf("expected invalid sectorSize to fail")
	}
	st, err := os.Stat(p)
	if err != nil || st.Size() != sz17M {
		t.Fatalf("existing file size altered on bad options: got %d want %d", st.Size(), sz17M)
	}
}

// TestBatch1_SendOutputAliasAndVhdxParent verifies SEND-OUTPUT-ALIAS.
func TestBatch1_SendOutputAliasAndVhdxParent(t *testing.T) {
	dir := t.TempDir()
	rawImg := filepath.Join(dir, "src.img")
	if _, err := PrepareAndFormatPaths([]string{rawImg}, 64<<20, false, false, true, DefaultMkfsOptions()); err != nil {
		t.Fatal(err)
	}
	rawDevs, err := OpenDevices(rawImg, "", true)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		for _, d := range rawDevs {
			_ = d.Close()
		}
	}()
	// Must refuse overwriting source raw image even with force=true!
	if err := CheckSendOutputPath(rawImg, []string{rawImg}, rawDevs, true); err == nil {
		t.Fatalf("expected CheckSendOutputPath to reject aliasing src.img")
	}
	// Must refuse overwriting existing unrelated file when force=false
	existing := filepath.Join(dir, "existing.stream")
	if err := os.WriteFile(existing, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := CheckSendOutputPath(existing, []string{rawImg}, rawDevs, false); err == nil {
		t.Fatalf("expected CheckSendOutputPath to reject overwriting existing file without force")
	}

	if runtime.GOOS != "windows" {
		return
	}
	parentV := filepath.Join(dir, "parent.vhdx")
	childV := filepath.Join(dir, "child.avhdx")
	if _, err := PrepareAndFormatPaths([]string{parentV}, 64<<20, true, false, true, DefaultMkfsOptions()); err != nil {
		t.Fatal(err)
	}
	if err := vhdx.CreateDifferencing(parentV, childV, true); err != nil {
		t.Fatal(err)
	}
	devs, err := OpenDevices(childV, "", true)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		for _, d := range devs {
			_ = d.Close()
		}
	}()

	// Must refuse overwriting either child.avhdx or parent.vhdx even with force=true!
	if err := CheckSendOutputPath(childV, []string{childV}, devs, true); err == nil {
		t.Fatalf("expected CheckSendOutputPath to reject aliasing child.avhdx")
	}
	if err := CheckSendOutputPath(parentV, []string{childV}, devs, true); err == nil {
		t.Fatalf("expected CheckSendOutputPath to reject aliasing parent.vhdx")
	}
}

// TestBatch1_VerityBoundedSparseAndHugeRejection verifies VERITY-UNBOUNDED-FILE.
func TestBatch1_VerityBoundedSparseAndHugeRejection(t *testing.T) {
	img := mkTestImg(t, 64<<20, DefaultMkfsOptions())
	dev, err := blockdev.Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	// 1. Sparse file (1 MiB logical with 4 KiB written at offset 0 and 4 KiB at end)
	if err := fs.CreateFile("/sparse.bin", 0o644); err != nil {
		t.Fatal(err)
	}
	head := bytes.Repeat([]byte("H"), 4096)
	tail := bytes.Repeat([]byte("T"), 4096)
	if _, err := fs.WriteAt("/sparse.bin", head, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.WriteAt("/sparse.bin", tail, (1<<20)-4096); err != nil {
		t.Fatal(err)
	}
	refData := make([]byte, 1<<20)
	copy(refData[:4096], head)
	copy(refData[(1<<20)-4096:], tail)
	wantDigest := ComputeFsVerityDigest(refData)

	gotDigest, err := fs.EnableVerity("/sparse.bin")
	if err != nil {
		t.Fatalf("EnableVerity on sparse file failed: %v", err)
	}
	if gotDigest != wantDigest {
		t.Fatalf("streaming sparse verity digest mismatch: got %s want %s", gotDigest, wantDigest)
	}
	measured, err := fs.MeasureVerity("/sparse.bin")
	if err != nil || measured != wantDigest {
		t.Fatalf("MeasureVerity mismatch: got=%s err=%v", measured, err)
	}

	// 2. Huge 1 TiB sparse file MUST be rejected immediately before allocating Merkle tree (no OOM/panic!)
	if err := fs.CreateFile("/huge_sparse.bin", 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Truncate("/huge_sparse.bin", 1<<40); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.EnableVerity("/huge_sparse.bin"); !errors.Is(err, ErrNoSpace) {
		t.Fatalf("expected ErrNoSpace for 1 TiB sparse file verity, got %v", err)
	}
}

// TestBatch1_RstWireLayoutAndLegacyRO verifies RST-WIRE-LAYOUT:
// Linux 6.18 bare 16B stride format vs legacy 8B header read-only degradation, and mixed-bg exclusion.
func TestBatch1_RstWireLayoutAndLegacyRO(t *testing.T) {
	e := RaidStripeExtent{
		Logical: 0x1000000,
		Length:  65536,
		Strides: []RaidStride{{DevID: 1, Physical: 0x200000}, {DevID: 2, Physical: 0x300000}},
	}
	wire := MarshalRaidStripeExtent(e)
	if len(wire) != 32 {
		t.Fatalf("Linux 6.18 RST wire size = %d, want 32 (bare 2x16B strides)", len(wire))
	}
	if binary.LittleEndian.Uint64(wire[0:8]) != 1 || binary.LittleEndian.Uint64(wire[8:16]) != 0x200000 {
		t.Fatalf("stride[0] offset 0 mismatch")
	}
	parsed, err := ParseRaidStripeExtent(DiskKey{ObjectID: e.Logical, Type: RaidStripeKey, Offset: e.Length}, wire)
	if err != nil || parsed.IsLegacyHeader || len(parsed.Strides) != 2 {
		t.Fatalf("ParseRaidStripeExtent 6.18 failed: %+v %v", parsed, err)
	}

	// Legacy 8-byte encoding header format must be tagged IsLegacyHeader=true
	legacy := make([]byte, 8+32)
	legacy[0] = RaidStripeEncodingRAID0
	copy(legacy[8:], wire)
	parsedLegacy, err := ParseRaidStripeExtent(DiskKey{ObjectID: e.Logical, Type: RaidStripeKey, Offset: e.Length}, legacy)
	if err != nil || !parsedLegacy.IsLegacyHeader || parsedLegacy.Encoding != RaidStripeEncodingRAID0 {
		t.Fatalf("ParseRaidStripeExtent legacy detection failed: %+v %v", parsedLegacy, err)
	}

	// Mixed DATA|METADATA must return needsRaidStripe == false
	fs := &FS{hasRaidStripe: true}
	if fs.needsRaidStripe(BlockGroupData | BlockGroupMetadata | BlockGroupDUP) {
		t.Fatalf("mixed DATA|METADATA must NOT use RAID_STRIPE_TREE")
	}
	if !fs.needsRaidStripe(BlockGroupData | BlockGroupRAID0) {
		t.Fatalf("pure DATA RAID0 must use RAID_STRIPE_TREE")
	}
}

// TestBatch1_CheckStaleReplicaAndBalanceMixed verifies CHECK-STALE-REPLICA and BALANCE-MIXED-PROFILE.
func TestBatch1_CheckStaleReplicaAndBalanceMixed(t *testing.T) {
	// 1. BALANCE-MIXED-PROFILE: conflicting -dconvert and -mconvert on mixed-bg must be rejected.
	mixedOpts := DefaultMkfsOptions()
	mixedOpts.MixedBG = true
	mImg := mkTestImg(t, 64<<20, mixedOpts)
	mDev, err := blockdev.Open(mImg, false)
	if err != nil {
		t.Fatal(err)
	}
	mFS, err := Open(mDev)
	if err != nil {
		mDev.Close()
		t.Fatal(err)
	}
	_, berr := mFS.Balance(BalanceOptions{
		HasDataConvert: true, DataProfile: 0,
		HasMetaConvert: true, MetaProfile: BlockGroupDUP,
	})
	if !errors.Is(berr, ErrUnsupported) {
		t.Fatalf("expected ErrUnsupported for conflicting mixed-bg profiles, got %v", berr)
	}
	_ = mFS.Close()
	_ = mDev.Close()

	// 2. CHECK-STALE-REPLICA: DUP FS_TREE block where mirror 0 has valid CRC/FSID/bytenr but stale generation
	//    and mirror 1 has current generation: check -repair MUST heal mirror 0 from mirror 1!
	img := mkTestImg(t, 64<<20, DefaultMkfsOptions())
	dev, err := blockdev.Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	fs, err := Open(dev)
	if err != nil {
		dev.Close()
		t.Fatal(err)
	}
	if err := fs.WriteFile("/v1.txt", []byte("fresh-gen"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	fsRootLogical := fs.subvols[FSTreeObjectID].Bytenr
	segs, err := fs.chunks.MapSegments(fsRootLogical, uint64(fs.sb.NodeSize))
	if err != nil || len(segs) != 1 || len(segs[0].Targets) < 2 {
		t.Fatalf("expected DUP FS_TREE root, segs=%+v err=%v", segs, err)
	}
	mirror0Off := segs[0].Targets[0].Offset
	mirror1Off := segs[0].Targets[1].Offset
	nodeSize := int(fs.sb.NodeSize)
	csumType := fs.sb.CsumType
	_ = fs.Close()

	// Craft a CRC-valid STALE generation copy on mirror 0 (same FSID & bytenr, generation - 1)!
	goodRaw := make([]byte, nodeSize)
	if _, err := dev.ReadAt(goodRaw, mirror1Off); err != nil {
		t.Fatal(err)
	}
	staleRaw := append([]byte(nil), goodRaw...)
	origGen := binary.LittleEndian.Uint64(staleRaw[0x50:0x58])
	binary.LittleEndian.PutUint64(staleRaw[0x50:0x58], origGen-1)
	sum, _, err := ComputeCsum(csumType, staleRaw[0x20:])
	if err != nil {
		t.Fatal(err)
	}
	copy(staleRaw[0:0x20], sum[:])
	if _, err := dev.WriteAt(staleRaw, mirror0Off); err != nil {
		t.Fatal(err)
	}
	_ = dev.Sync()

	// Reopen with SuppressSelfHeal and run check -repair!
	fsChk, err := OpenMultiWithOptions([]blockdev.Device{dev}, OpenOptions{SuppressSelfHeal: true})
	if err != nil {
		t.Fatal(err)
	}
	rep, err := fsChk.Check(CheckOptions{Repair: true, CheckData: true})
	if err != nil || rep.Remaining != 0 || rep.Repaired == 0 {
		t.Fatalf("expected check -repair to heal stale mirror 0 from current mirror 1: err=%v rep=%+v issues=%+v", err, rep, rep.Issues)
	}
	_ = fsChk.Close()

	// Confirm mirror 0 now equals goodRaw (mirror 1) byte-for-byte!
	healedRaw := make([]byte, nodeSize)
	if _, err := dev.ReadAt(healedRaw, mirror0Off); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(healedRaw, goodRaw) {
		t.Fatalf("CHECK-STALE-REPLICA regression: mirror 0 was not healed from current mirror 1!")
	}
	_ = dev.Close()
}

// TestBatch1_ReceiveStagingAndSpecialInodes verifies RECV-FAILED-PUBLISH and RECV-TYPE-LOSS.
func TestBatch1_ReceiveStagingAndSpecialInodes(t *testing.T) {
	img := mkTestImg(t, 64<<20, DefaultMkfsOptions())
	dev, err := blockdev.Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	// Helper to encode a minimal btrfs send v1 stream command
	var buf bytes.Buffer
	buf.WriteString("btrfs-stream\x00")
	_ = binary.Write(&buf, binary.LittleEndian, uint32(1))
	writeCmd := func(cmd uint16, attrs []struct {
		t uint16
		v []byte
	}) {
		var body bytes.Buffer
		for _, a := range attrs {
			_ = binary.Write(&body, binary.LittleEndian, a.t)
			_ = binary.Write(&body, binary.LittleEndian, uint16(len(a.v)))
			body.Write(a.v)
		}
		var hdr [10]byte
		binary.LittleEndian.PutUint32(hdr[0:4], uint32(body.Len()))
		binary.LittleEndian.PutUint16(hdr[4:6], cmd)
		raw := append(hdr[:], body.Bytes()...)
		crc := sendStreamCRC32C(raw)
		binary.LittleEndian.PutUint32(raw[6:10], crc)
		buf.Write(raw)
	}
	u64b := func(v uint64) []byte {
		var b [8]byte
		binary.LittleEndian.PutUint64(b[:], v)
		return b[:]
	}

	// 1. Truncated stream (SUBVOL + MKFILE, missing END) MUST NOT leave /aborted_sv behind!
	u1, _ := NewRandomUUID()
	writeCmd(sendCmdSubvol, []struct {
		t uint16
		v []byte
	}{
		{sendAttrPath, []byte("aborted_sv")},
		{sendAttrUUID, u1[:]},
		{sendAttrCTransID, u64b(10)},
	})
	writeCmd(sendCmdMkfile, []struct {
		t uint16
		v []byte
	}{
		{sendAttrPath, []byte("partial.txt")},
	})
	if _, err := fs.Receive("/", bytes.NewReader(buf.Bytes())); err == nil {
		t.Fatalf("expected truncated receive stream without END to fail")
	}
	if _, err := fs.Stat("/aborted_sv"); err == nil {
		t.Fatalf("RECV-FAILED-PUBLISH regression: aborted subvolume /aborted_sv was left published!")
	}
	entries, err := fs.ReadDir("/")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Fatalf("expected clean root directory after failed receive, found %+v", entries)
	}

	// 2. Valid stream with MKFIFO, MKSOCK, and MKNOD preserves exact POSIX file types & rdev!
	buf.Reset()
	buf.WriteString("btrfs-stream\x00")
	_ = binary.Write(&buf, binary.LittleEndian, uint32(1))
	u2, _ := NewRandomUUID()
	writeCmd(sendCmdSubvol, []struct {
		t uint16
		v []byte
	}{
		{sendAttrPath, []byte("special_sv")},
		{sendAttrUUID, u2[:]},
		{sendAttrCTransID, u64b(11)},
	})
	writeCmd(sendCmdMkfifo, []struct {
		t uint16
		v []byte
	}{{sendAttrPath, []byte("myfifo")}})
	writeCmd(sendCmdMksock, []struct {
		t uint16
		v []byte
	}{{sendAttrPath, []byte("mysock")}})
	writeCmd(sendCmdMknod, []struct {
		t uint16
		v []byte
	}{
		{sendAttrPath, []byte("mynull")},
		{sendAttrMode, u64b(uint64(ModeChrDev | 0o666))},
		{sendAttrRdev, u64b(0x0103)},
	})
	writeCmd(sendCmdEnd, nil)

	rep, err := fs.Receive("/", bytes.NewReader(buf.Bytes()))
	if err != nil {
		t.Fatalf("Receive with special inodes failed: %v", err)
	}
	fiFifo, err := fs.Stat("/special_sv/myfifo")
	if err != nil || (fiFifo.Mode&ModeTypeMask) != ModeFifo {
		t.Fatalf("myfifo lost FIFO mode: %+v %v", fiFifo, err)
	}
	fiSock, err := fs.Stat("/special_sv/mysock")
	if err != nil || (fiSock.Mode&ModeTypeMask) != ModeSock {
		t.Fatalf("mysock lost SOCK mode: %+v %v", fiSock, err)
	}
	fiChr, err := fs.Stat("/special_sv/mynull")
	if err != nil || (fiChr.Mode&ModeTypeMask) != ModeChrDev {
		t.Fatalf("mynull lost CHRDEV mode: %+v %v", fiChr, err)
	}
	// Verify RDev on disk via getInode
	fs.mu.RLock()
	inChr, err := fs.getInode(rep.SubvolID, fiChr.Ino)
	fs.mu.RUnlock()
	if err != nil || inChr.RDev != 0x0103 {
		t.Fatalf("mynull lost RDev=0x0103: got 0x%x err=%v", inChr.RDev, err)
	}
}

// TestBatch1_CheckPreallocPartialWrite verifies CHECK-PREALLOC-NBYTES against a real Linux
// fallocate + partial write image (mixed PREALLOC + initialized REG sharing one physical extent).
func TestBatch1_CheckPreallocPartialWrite(t *testing.T) {
	if !hasWSLOracle() {
		t.Skip("WSL2 oracle unavailable")
	}
	imgPath := filepath.Join(t.TempDir(), "prealloc_partial.img")
	wslImg := winToWSLPath(t, imgPath)
	runWSLBash(t, fmt.Sprintf(`set -euo pipefail
truncate -s 128M '%s'
mkfs.btrfs -q '%s'
MNT=/tmp/btrfs-prealloc-test-$$
mkdir -p "$MNT"
trap 'umount "$MNT" 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true' EXIT
mount -o loop -t btrfs '%s' "$MNT"
fallocate -l 65536 "$MNT/prealloc_partial.bin"
dd if=/dev/urandom of="$MNT/prealloc_partial.bin" bs=4096 seek=2 count=2 conv=notrunc status=none
sync
umount "$MNT"
`, wslImg, wslImg, wslImg))

	dev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	rep, err := fs.Check(CheckOptions{CheckData: true, Repair: false})
	if err != nil || rep.Errors != 0 || rep.Remaining != 0 {
		t.Fatalf("CHECK-PREALLOC-NBYTES regression on Linux fallocate+partial write: err=%v rep=%+v issues=%+v", err, rep, rep.Issues)
	}
}
