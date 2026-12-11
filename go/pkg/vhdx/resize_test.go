package vhdx

import (
	"bytes"
	"path/filepath"
	"runtime"
	"testing"
)

func TestVhdxResizeGrowShrinkAndLog(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	dir := t.TempDir()
	p := filepath.Join(dir, "dyn.vhdx")
	if err := Create(p, 64*vhdxMiB, false, true); err != nil {
		t.Fatalf("Create dynamic vhdx: %v", err)
	}

	// Write marker at 4 MiB and 40 MiB.
	dev, err := OpenDevice(p, false)
	if err != nil {
		t.Fatalf("OpenDevice: %v", err)
	}
	lowData := bytes.Repeat([]byte("LOW_BLK_"), 512)
	highData := bytes.Repeat([]byte("HIGHBLK_"), 512)
	if _, err := dev.WriteAt(lowData, 4*vhdxMiB); err != nil {
		t.Fatalf("WriteAt low: %v", err)
	}
	if _, err := dev.WriteAt(highData, 40*vhdxMiB); err != nil {
		t.Fatalf("WriteAt high: %v", err)
	}
	if err := dev.Sync(); err != nil {
		t.Fatalf("Sync: %v", err)
	}
	_ = dev.Close()

	// 1. Grow 64 MiB -> 160 MiB with -vhdx-log enabled.
	rep, err := Resize(p, 160*vhdxMiB, ResizeOptions{EnableWriteLog: true})
	if err != nil {
		t.Fatalf("Resize grow with log: %v", err)
	}
	if rep.OldVirtualSize != 64*vhdxMiB || rep.NewVirtualSize != 160*vhdxMiB || rep.BatRelocated {
		t.Fatalf("unexpected grow report: %+v", rep)
	}

	// Verify old data preserved & newly grown region [128 MiB] writable.
	dev, err = OpenDevice(p, false)
	if err != nil {
		t.Fatalf("OpenDevice after grow: %v", err)
	}
	if dev.Size() != 160*vhdxMiB {
		t.Fatalf("Size() = %d want %d", dev.Size(), 160*vhdxMiB)
	}
	got := make([]byte, len(lowData))
	if _, err := dev.ReadAt(got, 4*vhdxMiB); err != nil || !bytes.Equal(got, lowData) {
		t.Fatalf("low data mismatch after grow")
	}
	if _, err := dev.ReadAt(got, 40*vhdxMiB); err != nil || !bytes.Equal(got, highData) {
		t.Fatalf("high data mismatch after grow")
	}
	tailData := bytes.Repeat([]byte("TAILNEW_"), 512)
	if _, err := dev.WriteAt(tailData, 128*vhdxMiB); err != nil {
		t.Fatalf("WriteAt tail: %v", err)
	}
	if err := dev.Sync(); err != nil {
		t.Fatalf("Sync tail: %v", err)
	}
	_ = dev.Close()

	// 2. Attempt shrink below allocated block at 128 MiB -> MUST fail closed!
	if _, err := Resize(p, 96*vhdxMiB, ResizeOptions{}); err == nil {
		t.Fatalf("expected shrink to fail when allocated block exists at 128 MiB")
	}

	// 3. Safe shrink to 144 MiB (above allocated 128 MiB block, tail unallocated) -> succeeds!
	rep2, err := Resize(p, 144*vhdxMiB, ResizeOptions{EnableWriteLog: true})
	if err != nil {
		t.Fatalf("safe shrink to 144 MiB failed: %v", err)
	}
	if rep2.NewVirtualSize != 144*vhdxMiB {
		t.Fatalf("unexpected shrink report: %+v", rep2)
	}

	dev, err = OpenDevice(p, true)
	if err != nil {
		t.Fatalf("OpenDevice RO after shrink: %v", err)
	}
	if dev.Size() != 144*vhdxMiB {
		t.Fatalf("Size() after shrink = %d want %d", dev.Size(), 144*vhdxMiB)
	}
	if _, err := dev.ReadAt(got, 128*vhdxMiB); err != nil || !bytes.Equal(got, tailData) {
		t.Fatalf("tail data mismatch after safe shrink")
	}
	_ = dev.Close()
}

func TestVhdxResizeRelocatesBatBeyond1MiB(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	dir := t.TempDir()
	p := filepath.Join(dir, "batreloc.vhdx")
	// 64 MiB dynamic VHDX uses 2 MiB blocks & 1 MiB BAT (covers up to 256 GiB).
	if err := Create(p, 64*vhdxMiB, false, true); err != nil {
		t.Fatalf("Create: %v", err)
	}
	dev, err := OpenDevice(p, false)
	if err != nil {
		t.Fatalf("OpenDevice: %v", err)
	}
	marker := bytes.Repeat([]byte("RELOCBAT"), 512)
	if _, err := dev.WriteAt(marker, 2*vhdxMiB); err != nil {
		t.Fatalf("WriteAt: %v", err)
	}
	_ = dev.Sync()
	_ = dev.Close()

	// Grow to 300 GiB -> exceeds 1 MiB BAT capacity, must relocate BAT to 2 MiB region!
	const target uint64 = 300 * 1024 * vhdxMiB
	rep, err := Resize(p, target, ResizeOptions{EnableWriteLog: true})
	if err != nil {
		t.Fatalf("Resize 300 GiB with BAT relocation failed: %v", err)
	}
	if !rep.BatRelocated {
		t.Fatalf("expected BatRelocated=true for 300 GiB @ 2 MiB block size")
	}

	dev, err = OpenDevice(p, false)
	if err != nil {
		t.Fatalf("OpenDevice after BAT relocation: %v", err)
	}
	defer dev.Close()
	if uint64(dev.Size()) != target {
		t.Fatalf("Size() = %d want %d", dev.Size(), target)
	}
	got := make([]byte, len(marker))
	if _, err := dev.ReadAt(got, 2*vhdxMiB); err != nil || !bytes.Equal(got, marker) {
		t.Fatalf("marker mismatch after BAT relocation")
	}
	// Write and read at 280 GiB (strictly inside relocated BAT upper half!).
	farOff := int64(280 * 1024 * vhdxMiB)
	farMarker := bytes.Repeat([]byte("FAR280GB"), 512)
	if _, err := dev.WriteAt(farMarker, farOff); err != nil {
		t.Fatalf("WriteAt 280 GiB: %v", err)
	}
	if err := dev.Sync(); err != nil {
		t.Fatalf("Sync 280 GiB: %v", err)
	}
	if _, err := dev.ReadAt(got, farOff); err != nil || !bytes.Equal(got, farMarker) {
		t.Fatalf("far marker mismatch at 280 GiB")
	}
}
