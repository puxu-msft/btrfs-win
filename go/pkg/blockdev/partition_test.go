package blockdev

import (
	"bytes"
	"encoding/binary"
	"hash/crc32"
	"os"
	"path/filepath"
	"testing"
	"unicode/utf16"
)

func buildGPTDiskFile(t *testing.T, totalMiB int64, parts []struct {
	name     string
	startMiB int64
	sizeMiB  int64
	putBtrfs bool
	label    string
}) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "gpt_disk.img")
	f, err := os.Create(p)
	if err != nil {
		t.Fatal(err)
	}
	totalBytes := totalMiB * 1024 * 1024
	if err := f.Truncate(totalBytes); err != nil {
		_ = f.Close()
		t.Fatal(err)
	}

	// Protective MBR at LBA 0
	var mbr [512]byte
	mbr[446+4] = 0xEE
	binary.LittleEndian.PutUint32(mbr[446+8:446+12], 1)
	binary.LittleEndian.PutUint32(mbr[446+12:446+16], uint32(totalBytes/512-1))
	mbr[510] = 0x55
	mbr[511] = 0xAA
	if _, err := f.WriteAt(mbr[:], 0); err != nil {
		t.Fatal(err)
	}

	// GPT Partition Entries at LBA 2 (128 entries * 128 bytes = 16 KiB)
	const numEntries = 128
	const entrySize = 128
	entries := make([]byte, numEntries*entrySize)
	linuxFSGUID := [16]byte{0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4}
	for i, pt := range parts {
		e := entries[i*entrySize : (i+1)*entrySize]
		copy(e[0:16], linuxFSGUID[:])
		e[16] = byte(i + 1)
		firstLBA := uint64((pt.startMiB * 1024 * 1024) / 512)
		lastLBA := uint64(((pt.startMiB+pt.sizeMiB)*1024*1024)/512 - 1)
		binary.LittleEndian.PutUint64(e[32:40], firstLBA)
		binary.LittleEndian.PutUint64(e[40:48], lastLBA)
		u16 := utf16.Encode([]rune(pt.name))
		for j, r := range u16 {
			if j*2+2 <= 72 {
				binary.LittleEndian.PutUint16(e[56+j*2:56+j*2+2], r)
			}
		}
		if pt.putBtrfs {
			sbOff := pt.startMiB*1024*1024 + 0x10000
			var sb [4096]byte
			copy(sb[0x20:0x30], []byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, byte(i + 1)})
			copy(sb[0x40:0x48], btrfsMagicBytes)
			copy(sb[0x12b:0x22b], pt.label)
			if _, err := f.WriteAt(sb[:], sbOff); err != nil {
				t.Fatal(err)
			}
		}
	}
	if _, err := f.WriteAt(entries, 2*512); err != nil {
		t.Fatal(err)
	}

	// Primary GPT Header at LBA 1
	var hdr [512]byte
	copy(hdr[0:8], gptSignature)
	binary.LittleEndian.PutUint32(hdr[8:12], 0x00010000)
	binary.LittleEndian.PutUint32(hdr[12:16], 92)
	binary.LittleEndian.PutUint64(hdr[24:32], 1)
	binary.LittleEndian.PutUint64(hdr[32:40], uint64(totalBytes/512-1))
	binary.LittleEndian.PutUint64(hdr[40:48], 34)
	binary.LittleEndian.PutUint64(hdr[48:56], uint64(totalBytes/512-34))
	binary.LittleEndian.PutUint64(hdr[72:80], 2)
	binary.LittleEndian.PutUint32(hdr[80:84], numEntries)
	binary.LittleEndian.PutUint32(hdr[84:88], entrySize)
	binary.LittleEndian.PutUint32(hdr[88:92], crc32.ChecksumIEEE(entries))
	binary.LittleEndian.PutUint32(hdr[16:20], crc32.ChecksumIEEE(hdr[:92]))
	if _, err := f.WriteAt(hdr[:], 512); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestScanGPTPartitionsAndSliceDevice(t *testing.T) {
	diskPath := buildGPTDiskFile(t, 20, []struct {
		name     string
		startMiB int64
		sizeMiB  int64
		putBtrfs bool
		label    string
	}{
		{name: "EFI", startMiB: 1, sizeMiB: 4, putBtrfs: false},
		{name: "BtrfsData", startMiB: 5, sizeMiB: 12, putBtrfs: true, label: "gpt-btrfs"},
	})

	dev, err := Open(diskPath, false)
	if err != nil {
		t.Fatal(err)
	}
	tbl, err := ScanPartitions(dev)
	if err != nil {
		_ = dev.Close()
		t.Fatalf("ScanPartitions(GPT): %v", err)
	}
	if tbl.Scheme != "gpt" || len(tbl.Partitions) != 2 {
		_ = dev.Close()
		t.Fatalf("unexpected GPT table: %+v", tbl)
	}
	if tbl.Partitions[0].Index != 1 || tbl.Partitions[0].IsBtrfs || tbl.Partitions[0].Name != "EFI" {
		_ = dev.Close()
		t.Fatalf("unexpected part 1: %+v", tbl.Partitions[0])
	}
	p2 := tbl.Partitions[1]
	if p2.Index != 2 || !p2.IsBtrfs || p2.Name != "BtrfsData" || p2.Label != "gpt-btrfs" || p2.StartOffset != 5*1024*1024 || p2.Length != 12*1024*1024 {
		_ = dev.Close()
		t.Fatalf("unexpected part 2: %+v", p2)
	}

	slice, err := NewSliceDevice(dev, p2.StartOffset, p2.Length)
	if err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	defer slice.Close()

	// SliceDevice must read Btrfs magic at relative offset 0x10040, enforce bounds, and translate writes.
	var magic [8]byte
	if _, err := slice.ReadAt(magic[:], 0x10040); err != nil || !bytes.Equal(magic[:], btrfsMagicBytes) {
		t.Fatalf("slice ReadAt magic failed: got=%q err=%v", string(magic[:]), err)
	}
	if _, err := slice.ReadAt(magic[:], p2.Length-4); err == nil {
		t.Fatalf("expected ErrOutOfBounds reading past slice end")
	}
	want := []byte("slice-write-check")
	if _, err := slice.WriteAt(want, 4096); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(want))
	if _, err := slice.ReadAt(got, 4096); err != nil || !bytes.Equal(got, want) {
		t.Fatalf("slice roundtrip mismatch: got=%q err=%v", string(got), err)
	}
}

func TestScanMBRPartitions(t *testing.T) {
	p := filepath.Join(t.TempDir(), "mbr_disk.img")
	f, err := os.Create(p)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(16 * 1024 * 1024); err != nil {
		t.Fatal(err)
	}
	var mbr [512]byte
	// Part 1: FAT32 at 1 MiB, 4 MiB
	mbr[446+4] = 0x0C
	binary.LittleEndian.PutUint32(mbr[446+8:446+12], 2048)
	binary.LittleEndian.PutUint32(mbr[446+12:446+16], 8192)
	// Part 2: Linux at 5 MiB, 8 MiB with Btrfs magic
	mbr[446+16+4] = 0x83
	binary.LittleEndian.PutUint32(mbr[446+16+8:446+16+12], 10240)
	binary.LittleEndian.PutUint32(mbr[446+16+12:446+16+16], 16384)
	mbr[510] = 0x55
	mbr[511] = 0xAA
	if _, err := f.WriteAt(mbr[:], 0); err != nil {
		t.Fatal(err)
	}
	var sb [4096]byte
	copy(sb[0x40:0x48], btrfsMagicBytes)
	copy(sb[0x12b:0x22b], "mbr-btrfs")
	if _, err := f.WriteAt(sb[:], 5*1024*1024+0x10000); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()

	dev, err := Open(p, true)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	tbl, err := ScanPartitions(dev)
	if err != nil {
		t.Fatal(err)
	}
	if tbl.Scheme != "mbr" || len(tbl.Partitions) != 2 || tbl.Partitions[0].IsBtrfs || !tbl.Partitions[1].IsBtrfs || tbl.Partitions[1].Label != "mbr-btrfs" {
		t.Fatalf("unexpected MBR table: %+v", tbl)
	}
}
