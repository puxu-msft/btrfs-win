package btrfs

import (
	"bytes"
	"errors"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

func TestOnlineMaintenance_BusyAndCancelAndScrubRepair(t *testing.T) {
	p := filepath.Join(t.TempDir(), "maint_core.img")
	opts := DefaultMkfsOptions()
	opts.DataProfile = BlockGroupDUP
	opts.HasDataProfile = true
	opts.MetadataProfile = BlockGroupDUP
	opts.HasMetadataProfile = true
	if _, err := PrepareAndFormatPaths([]string{p}, 96<<20, false, false, true, opts); err != nil {
		t.Fatal(err)
	}
	dev, err := blockdev.Open(p, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()

	fs, err := Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	payload := bytes.Repeat([]byte("SCRUB-DUP-REPAIR-DATA-BLOCK-9876"), 2048) // 64 KiB
	for i := 0; i < 8; i++ {
		if err := fs.WriteFile(fmt.Sprintf("/f_%d.bin", i), payload, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Corrupt one physical replica of /f_0.bin's data extent to verify online scrub -repair heals it!
	fi, err := fs.Stat("/f_0.bin")
	if err != nil {
		t.Fatal(err)
	}
	var diskBytenr uint64
	svRoot := fs.subvols[fi.SubvolID].Bytenr
	if err := fs.ScanRange(svRoot,
		DiskKey{ObjectID: fi.Ino, Type: ExtentDataKey, Offset: 0},
		DiskKey{ObjectID: fi.Ino, Type: ExtentDataKey, Offset: ^uint64(0)},
		func(item LeafItem) error {
			fe, perr := ParseFileExtent(item.Key.Offset, item.Data)
			if perr == nil && fe.Type == FileExtentReg && fe.DiskBytenr != 0 && diskBytenr == 0 {
				diskBytenr = fe.DiskBytenr
			}
			return nil
		}); err != nil || diskBytenr == 0 {
		t.Fatalf("failed to find data extent for /f_0.bin: diskBytenr=%d err=%v", diskBytenr, err)
	}
	segs, err := fs.chunks.MapSegments(diskBytenr, 4096)
	if err != nil || len(segs) == 0 || len(segs[0].Targets) < 2 {
		t.Fatalf("expected DUP >=2 replicas, got %+v err=%v", segs, err)
	}
	corruptTarget := segs[0].Targets[1]
	var orig [4096]byte
	if _, err := dev.ReadAt(orig[:], corruptTarget.Offset); err != nil {
		t.Fatal(err)
	}
	corrupted := orig
	corrupted[0] ^= 0xFF
	corrupted[1024] ^= 0xAA
	if _, err := dev.WriteAt(corrupted[:], corruptTarget.Offset); err != nil {
		t.Fatal(err)
	}
	if err := dev.Sync(); err != nil {
		t.Fatal(err)
	}

	// 1. Pre-cancelled ScrubWithControl / BalanceWithControl / DiscardWithControl immediately return ErrMaintenanceCancelled.
	preCancel := make(chan struct{})
	close(preCancel)
	if _, err := fs.ScrubWithControl(false, preCancel, nil); !errors.Is(err, ErrMaintenanceCancelled) {
		t.Fatalf("expected ErrMaintenanceCancelled from pre-cancelled ScrubWithControl, got %v", err)
	}
	if _, err := fs.BalanceWithControl(BalanceOptions{HasDataConvert: true, DataProfile: 0}, preCancel, nil); !errors.Is(err, ErrMaintenanceCancelled) {
		t.Fatalf("expected ErrMaintenanceCancelled from pre-cancelled BalanceWithControl, got %v", err)
	}
	if _, err := fs.DiscardWithControl(preCancel, nil); !errors.Is(err, ErrMaintenanceCancelled) {
		t.Fatalf("expected ErrMaintenanceCancelled from pre-cancelled DiscardWithControl, got %v", err)
	}

	// 2. Online read-only scrub detects the corrupted replica without mutating disk.
	if _, err := fs.Maintenance().Start(MaintenanceStartRequest{Type: MaintTypeScrub, Repair: false}, "test"); err != nil {
		t.Fatal(err)
	}
	// Immediate concurrent Start while running must return ErrMaintenanceBusy (or succeed only if already done).
	if _, busyErr := fs.Maintenance().Start(MaintenanceStartRequest{Type: MaintTypeDiscard}, "test"); busyErr != nil && !errors.Is(busyErr, ErrMaintenanceBusy) {
		t.Fatalf("expected nil or ErrMaintenanceBusy, got %v", busyErr)
	}
	deadline := time.Now().Add(20 * time.Second)
	var roRes MaintenanceStatus
	for time.Now().Before(deadline) {
		roRes = fs.Maintenance().Status(MaintTypeScrub)
		if roRes.State != MaintStateRunning {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if roRes.State != MaintStateCompleted || roRes.Scrub == nil || roRes.Scrub.DataErrors == 0 || roRes.Scrub.Repaired != 0 {
		t.Fatalf("expected RO scrub to detect error without repairing: %+v", roRes)
	}

	// Wait until idle (in case discard started after fast scrub).
	for time.Now().Before(deadline) {
		if !fs.Maintenance().IsRunning() {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	// 3. Online scrub -repair heals the corrupted replica cleanly!
	if _, err := fs.Maintenance().Start(MaintenanceStartRequest{Type: MaintTypeScrub, Repair: true}, "test"); err != nil {
		t.Fatal(err)
	}
	var repRes MaintenanceStatus
	for time.Now().Before(deadline) {
		repRes = fs.Maintenance().Status(MaintTypeScrub)
		if repRes.State != MaintStateRunning {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if repRes.State != MaintStateCompleted || repRes.Scrub == nil || repRes.Scrub.Repaired == 0 || repRes.Scrub.Unrepairable != 0 {
		t.Fatalf("expected scrub -repair to heal mirror: %+v", repRes)
	}

	// 4. Subsequent check -data must pass with 0 errors!
	if rep, err := fs.Check(CheckOptions{CheckData: true}); err != nil || rep.Remaining != 0 {
		t.Fatalf("Check(-data) failed after online scrub -repair: err=%v rep=%+v", err, rep)
	}
}
