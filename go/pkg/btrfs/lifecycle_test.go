package btrfs

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
)

func makeMemVol(t *testing.T, count int, sizeMiB int, dataProf, metaProf uint64) []*blockdev.MemoryDevice {
	t.Helper()
	devs := make([]blockdev.Device, count)
	mems := make([]*blockdev.MemoryDevice, count)
	for i := 0; i < count; i++ {
		m := blockdev.NewMemoryDevice(make([]byte, int64(sizeMiB)*1024*1024), 4096, false)
		mems[i] = m
		devs[i] = m
	}
	opts := DefaultMkfsOptions()
	opts.DataProfile = dataProf
	opts.HasDataProfile = true
	opts.MetadataProfile = metaProf
	opts.HasMetadataProfile = true
	if _, err := Format(devs, opts); err != nil {
		t.Fatalf("Mkfs(%d devs, data=%s meta=%s): %v", count, BlockGroupFlagsString(dataProf), BlockGroupFlagsString(metaProf), err)
	}
	return mems
}

func toDevSlice(mems []*blockdev.MemoryDevice) []blockdev.Device {
	out := make([]blockdev.Device, len(mems))
	for i, m := range mems {
		out[i] = m
	}
	return out
}

func TestDegradedToleranceMatrixAndEventLog(t *testing.T) {
	// 1. RAID0 tolerates 0 missing devices.
	t.Run("RAID0_RejectsMissing", func(t *testing.T) {
		mems := makeMemVol(t, 2, 64, BlockGroupRAID0, BlockGroupRAID1)
		if _, err := OpenMultiWithOptions([]blockdev.Device{mems[0]}, OpenOptions{Degraded: true}); err == nil {
			t.Fatalf("expected RAID0 degraded open to fail closed")
		}
	})

	// 2. RAID1 tolerates 1 missing device; default degraded is RO + logs degraded_mount; degraded-rw allows writes.
	t.Run("RAID1_DegradedRO_And_RW", func(t *testing.T) {
		mems := makeMemVol(t, 2, 64, BlockGroupRAID1, BlockGroupRAID1)
		fs, err := OpenMulti(toDevSlice(mems))
		if err != nil {
			t.Fatalf("OpenMulti: %v", err)
		}
		payload := bytes.Repeat([]byte("RAID1_PAYLOAD_"), 4096)
		if err := fs.WriteFile("/hello.bin", payload, 0o644); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
		if err := fs.Close(); err != nil {
			t.Fatalf("Close: %v", err)
		}

		// Non-degraded missing disk MUST fail closed.
		if _, err := OpenMulti([]blockdev.Device{mems[0]}); err == nil {
			t.Fatalf("expected non-degraded open with missing member to fail")
		}

		// Degraded default -> forced read-only + degraded_mount JSONL event!
		evPath := filepath.Join(t.TempDir(), "events.jsonl")
		evLog := NewEventLog(evPath)
		opts := DefaultFSOptions()
		opts.Degraded = true
		opts.EventLog = evLog
		dfs, err := OpenMultiWithFSOptions([]blockdev.Device{mems[0]}, opts)
		if err != nil {
			t.Fatalf("degraded RO open failed: %v", err)
		}
		if !dfs.ReadOnly() || !dfs.Degraded() {
			t.Fatalf("expected ReadOnly=true and Degraded=true, got ro=%v deg=%v", dfs.ReadOnly(), dfs.Degraded())
		}
		got, err := dfs.ReadFile("/hello.bin")
		if err != nil || !bytes.Equal(got, payload) {
			t.Fatalf("degraded read mismatch: err=%v len=%d", err, len(got))
		}
		if err := dfs.WriteFile("/blocked.txt", []byte("no"), 0o644); !errors.Is(err, ErrReadOnlyFS) {
			t.Fatalf("expected ErrReadOnlyFS on default degraded mount, got %v", err)
		}
		// Check -data in degraded RO mode must pass on healthy replica.
		chkRep, err := dfs.Check(CheckOptions{CheckData: true})
		if err != nil || chkRep.Remaining != 0 {
			t.Fatalf("degraded check -data failed: err=%v rep=%+v", err, chkRep)
		}
		_ = dfs.Close()

		// Verify structured degraded_mount event was written.
		rawEv, err := os.ReadFile(evPath)
		if err != nil {
			t.Fatalf("read event log: %v", err)
		}
		if !strings.Contains(string(rawEv), `"event":"degraded_mount"`) {
			t.Fatalf("missing degraded_mount event in log: %s", string(rawEv))
		}
		var parsed map[string]any
		if err := json.Unmarshal(bytes.Split(bytes.TrimSpace(rawEv), []byte("\n"))[0], &parsed); err != nil {
			t.Fatalf("parse event json: %v", err)
		}
		if parsed["read_only"] != true || parsed["degraded_rw"] != false {
			t.Fatalf("unexpected degraded_mount fields: %+v", parsed)
		}

		// Explicit degraded-rw allows writing to remaining healthy replica!
		rwOpts := DefaultFSOptions()
		rwOpts.Degraded = true
		rwOpts.DegradedRW = true
		rwfs, err := OpenMultiWithFSOptions([]blockdev.Device{mems[0]}, rwOpts)
		if err != nil {
			t.Fatalf("degraded-rw open failed: %v", err)
		}
		if rwfs.ReadOnly() || !rwfs.DegradedRW() {
			t.Fatalf("expected writable degraded-rw mount")
		}
		newPayload := []byte("WRITTEN_IN_DEGRADED_RW_MODE")
		if err := rwfs.WriteFile("/rescued.txt", newPayload, 0o644); err != nil {
			t.Fatalf("WriteFile in degraded-rw failed: %v", err)
		}
		if err := rwfs.Close(); err != nil {
			t.Fatalf("Close degraded-rw: %v", err)
		}

		// Re-open degraded RO and verify rescued.txt persisted cleanly.
		verifyFS, err := OpenMultiWithOptions([]blockdev.Device{mems[0]}, OpenOptions{Degraded: true})
		if err != nil {
			t.Fatalf("reopen after degraded-rw: %v", err)
		}
		got2, err := verifyFS.ReadFile("/rescued.txt")
		if err != nil || !bytes.Equal(got2, newPayload) {
			t.Fatalf("rescued.txt mismatch: err=%v got=%q", err, string(got2))
		}
		_ = verifyFS.Close()
	})

	// 3. RAID1C3 tolerates 2 missing devices; RAID1C4 tolerates 3 missing devices.
	t.Run("RAID1C3_And_RAID1C4", func(t *testing.T) {
		m3 := makeMemVol(t, 3, 64, BlockGroupRAID1C3, BlockGroupRAID1C3)
		fs3, err := OpenMultiWithOptions([]blockdev.Device{m3[0]}, OpenOptions{Degraded: true})
		if err != nil {
			t.Fatalf("RAID1C3 with 2 missing failed: %v", err)
		}
		_ = fs3.Close()

		m4 := makeMemVol(t, 4, 64, BlockGroupRAID1C4, BlockGroupRAID1C4)
		fs4, err := OpenMultiWithOptions([]blockdev.Device{m4[0]}, OpenOptions{Degraded: true})
		if err != nil {
			t.Fatalf("RAID1C4 with 3 missing failed: %v", err)
		}
		_ = fs4.Close()
	})

	// 4. RAID10 (4 devs) tolerates 1 missing per stripe group and rejects 2 missing in same group.
	t.Run("RAID10_PerStripeGroupTolerance", func(t *testing.T) {
		m4 := makeMemVol(t, 4, 64, BlockGroupRAID10, BlockGroupRAID1)
		fs, err := OpenMulti(toDevSlice(m4))
		if err != nil {
			t.Fatalf("OpenMulti RAID10: %v", err)
		}
		data := bytes.Repeat([]byte("RAID10_STRIPE_DATA_"), 16384)
		if err := fs.WriteFile("/r10.bin", data, 0o644); err != nil {
			t.Fatalf("WriteFile RAID10: %v", err)
		}
		_ = fs.Close()

		// Lose 1 device -> must succeed and read back intact!
		dfs, err := OpenMultiWithOptions([]blockdev.Device{m4[0], m4[1], m4[2]}, OpenOptions{Degraded: true})
		if err != nil {
			t.Fatalf("RAID10 with 1 missing failed: %v", err)
		}
		got, err := dfs.ReadFile("/r10.bin")
		if err != nil || !bytes.Equal(got, data) {
			t.Fatalf("RAID10 degraded read failed: err=%v len=%d", err, len(got))
		}
		_ = dfs.Close()

		// Lose 3 devices -> definitely loses at least one whole stripe group (and RAID1 metadata) -> must reject!
		if _, err := OpenMultiWithOptions([]blockdev.Device{m4[0]}, OpenOptions{Degraded: true}); err == nil {
			t.Fatalf("expected RAID10 with 3 missing devices to fail closed")
		}
	})
}

func TestOfflineResizeGrowAndShrinkAcross64MiBThreshold(t *testing.T) {
	dir := t.TempDir()
	useVHDX := runtime.GOOS == "windows"
	vp := filepath.Join(dir, "vol.img")
	if useVHDX {
		vp = filepath.Join(dir, "vol.vhdx")
	}
	opts := DefaultMkfsOptions()
	opts.DataProfile = 0
	opts.HasDataProfile = true
	opts.MetadataProfile = BlockGroupDUP
	opts.HasMetadataProfile = true

	// Start at 48 MiB (below 64 MiB backup superblock threshold).
	if _, err := PrepareAndFormatPaths([]string{vp}, 48*1024*1024, useVHDX, false, true, opts); err != nil {
		t.Fatalf("mkfs 48 MiB (vhdx=%v): %v", useVHDX, err)
	}

	// Grow backing container to 128 MiB -> resize max -> crosses 64 MiB backup superblock threshold!
	if useVHDX {
		if _, err := vhdx.Resize(vp, 128*1024*1024, vhdx.ResizeOptions{EnableWriteLog: true}); err != nil {
			t.Fatalf("vhdx resize 128 MiB: %v", err)
		}
	} else {
		if err := os.Truncate(vp, 128*1024*1024); err != nil {
			t.Fatalf("truncate raw image 128 MiB: %v", err)
		}
	}
	ds, sb, err := OpenDeviceSetFull(vp, "", false, vhdx.OpenOptions{}, 0)
	if err != nil {
		t.Fatalf("open for grow: %v", err)
	}
	fs, err := OpenDeviceSetWithFSOptions(ds, sb, DefaultFSOptions())
	if err != nil {
		t.Fatalf("OpenFS: %v", err)
	}
	growRep, err := fs.ResizeDevice(0, "max")
	if err != nil {
		t.Fatalf("ResizeDevice max: %v", err)
	}
	if growRep.OldBytes != 48*1024*1024 || growRep.NewBytes != 128*1024*1024 || growRep.TotalBytes != 128*1024*1024 {
		t.Fatalf("unexpected grow report: %+v", growRep)
	}

	// Verify backup superblock at 64 MiB was populated!
	sbBuf := make([]byte, SuperblockSize)
	if _, err := ds.Primary().ReadAt(sbBuf, SuperblockOffset1); err != nil {
		t.Fatalf("read 64 MiB backup sb: %v", err)
	}
	if parsed, err := ParseSuperblock(sbBuf, SuperblockOffset1); err != nil || parsed.TotalBytes != 128*1024*1024 {
		t.Fatalf("64 MiB backup superblock invalid after grow: err=%v parsed=%+v", err, parsed)
	}

	// Write enough data (~12 MiB) to force chunk allocation above 56 MiB, then delete half and shrink to 56 MiB!
	payloadA := bytes.Repeat([]byte("KEEP_ME_A_"), 400*1024) // ~4 MiB
	payloadB := bytes.Repeat([]byte("TEMP_DEL__"), 800*1024) // ~8 MiB
	if err := fs.WriteFile("/keep.bin", payloadA, 0o644); err != nil {
		t.Fatalf("WriteFile keep: %v", err)
	}
	if err := fs.WriteFile("/temp.bin", payloadB, 0o644); err != nil {
		t.Fatalf("WriteFile temp: %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync: %v", err)
	}
	if err := fs.Remove("/temp.bin"); err != nil {
		t.Fatalf("Remove temp: %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync after remove: %v", err)
	}

	// Shrink from 128 MiB down to 56 MiB (below 64 MiB threshold -> relocates high chunks AND wipes 64 MiB backup SB!).
	shrinkRep, err := fs.ResizeDevice(0, "56M")
	if err != nil {
		t.Fatalf("ResizeDevice shrink 56M: %v", err)
	}
	if shrinkRep.NewBytes != 56*1024*1024 || shrinkRep.TotalBytes != 56*1024*1024 {
		t.Fatalf("unexpected shrink report: %+v", shrinkRep)
	}

	// Verify 64 MiB out-of-range backup superblock magic was wiped!
	if _, err := ds.Primary().ReadAt(sbBuf, SuperblockOffset1); err != nil {
		t.Fatalf("read 64 MiB after shrink: %v", err)
	}
	if _, err := ParseSuperblock(sbBuf, SuperblockOffset1); err == nil {
		t.Fatalf("expected 64 MiB backup superblock to be wiped after shrinking to 56 MiB")
	}

	// Verify Check(-data) == 0 errors and /keep.bin intact!
	chk, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || chk.Remaining != 0 {
		t.Fatalf("Check after shrink failed: err=%v rep=%+v", err, chk)
	}
	gotA, err := fs.ReadFile("/keep.bin")
	if err != nil || !bytes.Equal(gotA, payloadA) {
		t.Fatalf("keep.bin corrupted after shrink")
	}
	_ = fs.Close()
	_ = ds.Close()
}

func TestOfflineDeviceAddRemoveAnd3DiskRaid1MissingRescue(t *testing.T) {
	// Part A: 2-disk RAID1 -> add 3rd disk (reject existing sig without -force, allow with -force) -> balance -> remove devid 1.
	t.Run("AddAndRemoveDevID1WithSuperblockWipe", func(t *testing.T) {
		mems := makeMemVol(t, 2, 64, BlockGroupRAID1, BlockGroupRAID1)
		fs, err := OpenMulti(toDevSlice(mems))
		if err != nil {
			t.Fatalf("OpenMulti: %v", err)
		}
		data := bytes.Repeat([]byte("LIFECYCLE_ADD_RM_"), 16384)
		if err := fs.WriteFile("/data.bin", data, 0o644); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
		_ = fs.Sync()

		// Unconditionally reject re-adding an existing live member even with -force!
		if _, err := fs.AddDevice(mems[0], "d1.img", true); err == nil {
			t.Fatalf("expected AddDevice -force to reject an existing live member")
		}
		var d1Magic [8]byte
		_, _ = mems[0].ReadAt(d1Magic[:], SuperblockOffset0+0x40)
		if !bytes.Equal(d1Magic[:], SuperblockMagic[:]) {
			t.Fatalf("existing member superblock corrupted after rejected AddDevice -force")
		}

		// Create 3rd device pre-populated with NTFS signature -> AddDevice without -force MUST fail closed!
		dev3 := blockdev.NewMemoryDevice(make([]byte, 64*1024*1024), 4096, false)
		var ntfsSig [512]byte
		copy(ntfsSig[3:11], "NTFS    ")
		_, _ = dev3.WriteAt(ntfsSig[:], 0)
		if _, err := fs.AddDevice(dev3, "d3.img", false); err == nil {
			t.Fatalf("expected AddDevice without -force to reject NTFS signature")
		}

		// With force=true -> succeeds!
		addRep, err := fs.AddDevice(dev3, "d3.img", true)
		if err != nil {
			t.Fatalf("AddDevice -force failed: %v", err)
		}
		if addRep.DevID != 3 || addRep.NumDevices != 3 || addRep.TotalBytes != 3*64*1024*1024 {
			t.Fatalf("unexpected AddDevice report: %+v", addRep)
		}

		// Remove devid=1 (forces SYSTEM + METADATA + DATA relocation to devid=2,3!).
		rmRep, err := fs.RemoveDevice(1, false)
		if err != nil {
			t.Fatalf("RemoveDevice(1) failed: %v", err)
		}
		if rmRep.NumDevices != 2 || !rmRep.SuperblocksWiped || rmRep.ChunksRelocated == 0 {
			t.Fatalf("unexpected RemoveDevice report: %+v", rmRep)
		}

		// Verify removed devid=1 superblock magic was wiped!
		var magic [8]byte
		_, _ = mems[0].ReadAt(magic[:], SuperblockOffset0+0x40)
		if bytes.Equal(magic[:], SuperblockMagic[:]) {
			t.Fatalf("expected removed device superblock magic to be wiped")
		}

		// Cannot remove another device while RAID1 chunks exist (remaining=1 < minDevs=2).
		if _, err := fs.RemoveDevice(2, false); err == nil {
			t.Fatalf("expected RemoveDevice to fail when remaining devices < RAID1 minimum (2)")
		}
		_ = fs.Close()

		// Re-open ONLY remaining 2 devices (mems[1], dev3) non-degraded & full check -data!
		fs2, err := OpenMulti([]blockdev.Device{mems[1], dev3})
		if err != nil {
			t.Fatalf("reopen remaining 2 devices: %v", err)
		}
		defer fs2.Close()
		chk, err := fs2.Check(CheckOptions{CheckData: true})
		if err != nil || chk.Remaining != 0 {
			t.Fatalf("check -data after device remove failed: err=%v rep=%+v", err, chk)
		}
		got, err := fs2.ReadFile("/data.bin")
		if err != nil || !bytes.Equal(got, data) {
			t.Fatalf("data.bin mismatch after device remove")
		}
	})

	// Part B: 3-disk RAID1 -> remove 1 physical disk (simulate failure) -> degraded RO read -> device remove missing -> healthy 2-disk RAID1!
	t.Run("ThreeDiskRaid1_MissingRescue", func(t *testing.T) {
		mems := makeMemVol(t, 3, 64, BlockGroupRAID1, BlockGroupRAID1)
		fs, err := OpenMulti(toDevSlice(mems))
		if err != nil {
			t.Fatalf("OpenMulti 3-disk RAID1: %v", err)
		}
		payload := bytes.Repeat([]byte("RESCUE_3DISK_RAID1_"), 32768)
		wantSum := sha256.Sum256(payload)
		if err := fs.WriteFile("/important.bin", payload, 0o644); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
		if err := fs.Close(); err != nil {
			t.Fatalf("Close: %v", err)
		}

		// Simulate loss of disk 3 (mems[2]) — open degraded-rw for `device remove missing`.
		survivors := []blockdev.Device{mems[0], mems[1]}
		opts := DefaultFSOptions()
		opts.Degraded = true
		opts.DegradedRW = true
		dfs, err := OpenMultiWithFSOptions(survivors, opts)
		if err != nil {
			t.Fatalf("open degraded-rw for missing removal: %v", err)
		}
		targetID, isMissing, err := dfs.ResolveDeviceTarget("missing")
		if err != nil || !isMissing || targetID != 3 {
			t.Fatalf("ResolveDeviceTarget(missing) = (%d, %v, %v), want (3, true, nil)", targetID, isMissing, err)
		}
		rmRep, err := dfs.RemoveDevice(targetID, isMissing)
		if err != nil {
			t.Fatalf("RemoveDevice(missing): %v", err)
		}
		if rmRep.NumDevices != 2 || rmRep.SuperblocksWiped {
			t.Fatalf("unexpected missing remove report: %+v", rmRep)
		}
		if err := dfs.Close(); err != nil {
			t.Fatalf("Close after remove missing: %v", err)
		}

		// Re-open survivors WITHOUT -degraded! Must mount cleanly as healthy 2-disk RAID1!
		hfs, err := OpenMulti(survivors)
		if err != nil {
			t.Fatalf("healthy reopen after remove missing failed: %v", err)
		}
		defer hfs.Close()
		if hfs.Degraded() {
			t.Fatalf("volume should no longer be degraded after remove missing")
		}
		chk, err := hfs.Check(CheckOptions{CheckData: true})
		if err != nil || chk.Remaining != 0 {
			t.Fatalf("healthy check -data failed: err=%v rep=%+v", err, chk)
		}
		got, err := hfs.ReadFile("/important.bin")
		if err != nil || sha256.Sum256(got) != wantSum {
			t.Fatalf("important.bin SHA-256 mismatch after missing rescue")
		}
	})
}
