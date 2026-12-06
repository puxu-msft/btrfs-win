package blockdev

import (
	"encoding/binary"
	"hash/crc32"
	"math"
	"testing"
)

type memSectorDev struct {
	buf        []byte
	sectorSize int
}

func (m *memSectorDev) ReadAt(p []byte, off int64) (int, error) {
	if off < 0 || int64(len(p)) > int64(len(m.buf))-off {
		return 0, ErrOutOfBounds
	}
	return copy(p, m.buf[off:]), nil
}
func (m *memSectorDev) WriteAt(p []byte, off int64) (int, error) {
	if off < 0 || int64(len(p)) > int64(len(m.buf))-off {
		return 0, ErrOutOfBounds
	}
	return copy(m.buf[off:], p), nil
}
func (m *memSectorDev) Size() int64               { return int64(len(m.buf)) }
func (m *memSectorDev) SectorSize() int           { return m.sectorSize }
func (m *memSectorDev) ReadOnly() bool            { return false }
func (m *memSectorDev) Sync() error               { return nil }
func (m *memSectorDev) Discard(_, _ int64) error  { return nil }
func (m *memSectorDev) Close() error              { return nil }

func TestBatch2_SliceOverflowAnd4KnMBRAndBackupGPT(t *testing.T) {
	// 1. Overflow-safe bounds checks on SliceDevice (signed int64 wrap must be rejected!)
	base := &memSectorDev{buf: make([]byte, 4*1024*1024), sectorSize: 512}
	if _, err := NewSliceDevice(base, math.MaxInt64-10, 100); err == nil {
		t.Fatalf("expected NewSliceDevice to reject int64 overflow")
	}
	sl, err := NewSliceDevice(base, 4096, 65536)
	if err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 16)
	if _, err := sl.ReadAt(buf, math.MaxInt64-4); err == nil {
		t.Fatalf("expected SliceDevice.ReadAt to reject int64 overflow offset")
	}
	if _, err := sl.WriteAt(buf, math.MaxInt64-4); err == nil {
		t.Fatalf("expected SliceDevice.WriteAt to reject int64 overflow offset")
	}
	if err := sl.Discard(math.MaxInt64-4, 100); err == nil {
		t.Fatalf("expected SliceDevice.Discard to reject int64 overflow")
	}

	// 2. 4Kn native logical sector size MBR (LBA * 4096!)
	dev4k := &memSectorDev{buf: make([]byte, 8*1024*1024), sectorSize: 4096}
	dev4k.buf[510] = 0x55
	dev4k.buf[511] = 0xAA
	// Partition 1: startLBA=256 (1 MiB in 4Kn), numSectors=512 (2 MiB in 4Kn)
	e := dev4k.buf[446 : 446+16]
	e[4] = 0x83
	binary.LittleEndian.PutUint32(e[8:12], 256)
	binary.LittleEndian.PutUint32(e[12:16], 512)
	// Place Btrfs magic at 256*4096 + 0x10040
	copy(dev4k.buf[256*4096+0x10040:], btrfsMagicBytes)

	pt, err := ScanPartitions(dev4k)
	if err != nil {
		t.Fatal(err)
	}
	if pt.Scheme != "mbr" || pt.SectorSize != 4096 || len(pt.Partitions) != 1 {
		t.Fatalf("4Kn MBR scan mismatch: %+v", pt)
	}
	if pt.Partitions[0].StartOffset != 256*4096 || pt.Partitions[0].Length != 512*4096 || !pt.Partitions[0].IsBtrfs {
		t.Fatalf("4Kn MBR partition geometry mismatch: %+v", pt.Partitions[0])
	}

	// 3. Backup GPT fallback when Primary GPT at LBA 1 is corrupted!
	devGPT := &memSectorDev{buf: make([]byte, 4*1024*1024), sectorSize: 512}
	totalLBAs := uint64(len(devGPT.buf) / 512)
	backupHdrLBA := totalLBAs - 1
	backupEntriesLBA := totalLBAs - 33

	// Build 128 entries (16 KiB = 32 LBAs)
	entries := make([]byte, 128*128)
	entries[0] = 0x0F // non-zero type GUID
	binary.LittleEndian.PutUint64(entries[32:40], 2048) // firstLBA = 1 MiB
	binary.LittleEndian.PutUint64(entries[40:48], 6143) // lastLBA = 3 MiB - 512
	copy(devGPT.buf[backupEntriesLBA*512:], entries)
	copy(devGPT.buf[2048*512+0x10040:], btrfsMagicBytes)

	// Build valid Backup GPT header at last LBA (while leaving primary LBA 1 corrupted/zeroed!)
	hdr := make([]byte, 92)
	copy(hdr[0:8], gptSignature)
	binary.LittleEndian.PutUint32(hdr[8:12], 0x00010000)
	binary.LittleEndian.PutUint32(hdr[12:16], 92)
	binary.LittleEndian.PutUint64(hdr[24:32], backupHdrLBA)       // MyLBA
	binary.LittleEndian.PutUint64(hdr[32:40], 1)                  // AlternateLBA
	binary.LittleEndian.PutUint64(hdr[40:48], 34)                 // FirstUsableLBA
	binary.LittleEndian.PutUint64(hdr[48:56], backupEntriesLBA-1) // LastUsableLBA
	binary.LittleEndian.PutUint64(hdr[72:80], backupEntriesLBA)   // PartitionEntryLBA
	binary.LittleEndian.PutUint32(hdr[80:84], 128)
	binary.LittleEndian.PutUint32(hdr[84:88], 128)
	binary.LittleEndian.PutUint32(hdr[88:92], crc32.ChecksumIEEE(entries))
	binary.LittleEndian.PutUint32(hdr[16:20], crc32.ChecksumIEEE(hdr))
	copy(devGPT.buf[backupHdrLBA*512:], hdr)

	ptG, err := ScanPartitions(devGPT)
	if err != nil {
		t.Fatal(err)
	}
	if ptG.Scheme != "gpt" || len(ptG.Partitions) != 1 || !ptG.Partitions[0].IsBtrfs || ptG.Partitions[0].StartOffset != 2048*512 {
		t.Fatalf("Backup GPT fallback failed: %+v", ptG)
	}

	// 4. Reject GPT partition outside usable LBA range or overlapping another partition
	binary.LittleEndian.PutUint64(entries[128+0:128+8], 0xAA) // second partition overlapping first
	binary.LittleEndian.PutUint64(entries[128+32:128+40], 4096)
	binary.LittleEndian.PutUint64(entries[128+40:128+48], 6000)
	copy(devGPT.buf[backupEntriesLBA*512:], entries)
	binary.LittleEndian.PutUint32(hdr[88:92], crc32.ChecksumIEEE(entries))
	binary.LittleEndian.PutUint32(hdr[16:20], 0)
	binary.LittleEndian.PutUint32(hdr[16:20], crc32.ChecksumIEEE(hdr))
	copy(devGPT.buf[backupHdrLBA*512:], hdr)

	ptOverlap, err := ScanPartitions(devGPT)
	if err != nil {
		t.Fatal(err)
	}
	if ptOverlap.Scheme == "gpt" {
		t.Fatalf("expected overlapping GPT partitions to be rejected, got %+v", ptOverlap)
	}
}
