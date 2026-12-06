package blockdev

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"math"
	"sort"
	"strings"
	"unicode/utf16"
)

const (
	btrfsSBMagicOff = 0x10040
	btrfsSBSize     = 4096
	btrfsSBOffset0  = 0x10000
)

var (
	btrfsMagicBytes = []byte{'_', 'B', 'H', 'R', 'f', 'S', '_', 'M'}
	gptSignature    = []byte("EFI PART")
)

// PartitionInfo describes a single GPT, MBR, or raw unpartitioned volume span on a block device.
type PartitionInfo struct {
	Index       int      // 1-based partition index
	Scheme      string   // "gpt" | "mbr" | "raw"
	StartOffset int64    // byte offset from start of base device
	Length      int64    // byte length of partition
	TypeGUID    [16]byte // GPT partition type GUID (zero for MBR/raw)
	MBRType     uint8    // MBR type byte (0 for GPT/raw)
	Name        string   // GPT partition name (if present)
	IsBtrfs     bool     // true if Btrfs superblock magic "_BHRfS_M" found at StartOffset + 0x10040
	Label       string   // Btrfs volume label (when IsBtrfs is true)
	FSID        string   // Btrfs FSID UUID string (when IsBtrfs is true)
}

// PartitionTable summarizes the partition scheme and discovered partitions on a block device.
type PartitionTable struct {
	Scheme     string          // "gpt" | "mbr" | "raw" | "none"
	SectorSize int             // LBA size used for parsing (512 or 4096)
	Partitions []PartitionInfo
}

// HasBtrfsMagicAt reports whether dev contains the Btrfs superblock magic at baseOffset + 0x10040.
func HasBtrfsMagicAt(dev Device, baseOffset int64) bool {
	if dev == nil || baseOffset < 0 {
		return false
	}
	devSize := dev.Size()
	const need = btrfsSBMagicOff + 8
	if devSize < need || baseOffset > devSize-need {
		return false
	}
	var magic [8]byte
	if _, err := dev.ReadAt(magic[:], baseOffset+btrfsSBMagicOff); err != nil {
		return false
	}
	return bytes.Equal(magic[:], btrfsMagicBytes)
}

func probeBtrfsInfo(dev Device, baseOffset, length int64) (isBtrfs bool, label, fsid string) {
	const need = btrfsSBOffset0 + btrfsSBSize
	devSize := dev.Size()
	if length < need || baseOffset < 0 || devSize < need || baseOffset > devSize-need || length > devSize-baseOffset {
		return false, "", ""
	}
	var sb [btrfsSBSize]byte
	if _, err := dev.ReadAt(sb[:], baseOffset+btrfsSBOffset0); err != nil {
		return false, "", ""
	}
	if !bytes.Equal(sb[0x40:0x48], btrfsMagicBytes) {
		return false, "", ""
	}
	u := sb[0x20:0x30]
	fsid = fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", u[0:4], u[4:6], u[6:8], u[8:10], u[10:16])
	rawLabel := sb[0x12b:0x22b]
	if idx := bytes.IndexByte(rawLabel, 0); idx >= 0 {
		rawLabel = rawLabel[:idx]
	}
	label = string(rawLabel)
	return true, label, fsid
}

// ScanPartitions inspects dev for GPT (primary or backup header, honoring native 512B/4Kn LBA size)
// or MBR partition tables and probes each partition for a Btrfs superblock at offset +0x10040.
// If no partition table exists and offset 0 directly holds a Btrfs filesystem, returns a single "raw" partition.
func ScanPartitions(dev Device) (PartitionTable, error) {
	if dev == nil {
		return PartitionTable{}, fmt.Errorf("blockdev: nil device")
	}
	devSize := dev.Size()
	nativeSS := int64(dev.SectorSize())
	if nativeSS != 512 && nativeSS != 4096 {
		nativeSS = 512
	}
	if devSize < 512 {
		return PartitionTable{Scheme: "none", SectorSize: int(nativeSS)}, nil
	}

	// Probe native logical sector size first, then fallback to the other standard LBA size (512 vs 4096).
	lbaCandidates := []int64{512, 4096}
	if nativeSS == 4096 {
		lbaCandidates = []int64{4096, 512}
	}

	// 1. Try GPT (primary header at LBA 1, falling back to backup header at last LBA per UEFI §5.3).
	for _, lbaSize := range lbaCandidates {
		if tbl, ok := tryParseGPT(dev, devSize, lbaSize); ok {
			return tbl, nil
		}
	}

	// 2. Try traditional MBR primary partition table in sector 0 using native logical sector size.
	if tbl, ok := tryParseMBR(dev, devSize, nativeSS); ok {
		return tbl, nil
	}

	// 3. No partition table: check if raw device offset 0 directly contains Btrfs.
	if isBtrfs, label, fsid := probeBtrfsInfo(dev, 0, devSize); isBtrfs {
		return PartitionTable{
			Scheme:     "raw",
			SectorSize: int(nativeSS),
			Partitions: []PartitionInfo{
				{
					Index:       1,
					Scheme:      "raw",
					StartOffset: 0,
					Length:      devSize,
					IsBtrfs:     true,
					Label:       label,
					FSID:        fsid,
				},
			},
		}, nil
	}

	return PartitionTable{Scheme: "none", SectorSize: int(nativeSS)}, nil
}

func tryParseGPT(dev Device, devSize, lbaSize int64) (PartitionTable, bool) {
	if lbaSize <= 0 || devSize < lbaSize*3 {
		return PartitionTable{}, false
	}
	totalLBAs := uint64(devSize) / uint64(lbaSize)
	if totalLBAs < 3 {
		return PartitionTable{}, false
	}
	// Try primary GPT header at LBA 1 first; if invalid/corrupt, fall back to backup GPT header at last LBA.
	for _, hdrLBA := range []uint64{1, totalLBAs - 1} {
		if tbl, ok := tryParseGPTAtLBA(dev, devSize, lbaSize, totalLBAs, hdrLBA); ok {
			return tbl, true
		}
	}
	return PartitionTable{}, false
}

func tryParseGPTAtLBA(dev Device, devSize, lbaSize int64, totalLBAs, expectedMyLBA uint64) (PartitionTable, bool) {
	hdrOffU64 := expectedMyLBA * uint64(lbaSize)
	if hdrOffU64 > uint64(devSize)-uint64(lbaSize) {
		return PartitionTable{}, false
	}
	hdr := make([]byte, lbaSize)
	if _, err := dev.ReadAt(hdr, int64(hdrOffU64)); err != nil {
		return PartitionTable{}, false
	}
	if !bytes.Equal(hdr[0:8], gptSignature) {
		return PartitionTable{}, false
	}
	hdrSize := binary.LittleEndian.Uint32(hdr[12:16])
	if hdrSize < 92 || int64(hdrSize) > lbaSize {
		return PartitionTable{}, false
	}
	storedCRC := binary.LittleEndian.Uint32(hdr[16:20])
	hdrCopy := make([]byte, hdrSize)
	copy(hdrCopy, hdr[:hdrSize])
	binary.LittleEndian.PutUint32(hdrCopy[16:20], 0)
	if crc32.ChecksumIEEE(hdrCopy) != storedCRC {
		return PartitionTable{}, false
	}

	myLBA := binary.LittleEndian.Uint64(hdr[24:32])
	firstUsableLBA := binary.LittleEndian.Uint64(hdr[40:48])
	lastUsableLBA := binary.LittleEndian.Uint64(hdr[48:56])
	entriesLBA := binary.LittleEndian.Uint64(hdr[72:80])
	numEntries := binary.LittleEndian.Uint32(hdr[80:84])
	entrySize := binary.LittleEndian.Uint32(hdr[84:88])
	entriesCRC := binary.LittleEndian.Uint32(hdr[88:92])

	// Validate header LBA self-consistency and usable LBA range per UEFI §5.3.2.
	if myLBA != expectedMyLBA {
		return PartitionTable{}, false
	}
	if firstUsableLBA < 2 || lastUsableLBA < firstUsableLBA || lastUsableLBA >= totalLBAs {
		return PartitionTable{}, false
	}
	if entrySize < 128 || entrySize > 4096 || (entrySize%8) != 0 || numEntries == 0 || numEntries > 4096 {
		return PartitionTable{}, false
	}

	// Overflow-safe entries table byte bounds verification before multiplication.
	entriesBytesU64 := uint64(numEntries) * uint64(entrySize)
	if entriesLBA > totalLBAs || entriesBytesU64 > uint64(devSize) {
		return PartitionTable{}, false
	}
	entriesOffU64 := entriesLBA * uint64(lbaSize)
	if entriesOffU64 > uint64(devSize)-entriesBytesU64 {
		return PartitionTable{}, false
	}
	entriesBuf := make([]byte, entriesBytesU64)
	if _, err := dev.ReadAt(entriesBuf, int64(entriesOffU64)); err != nil {
		return PartitionTable{}, false
	}
	if crc32.ChecksumIEEE(entriesBuf) != entriesCRC {
		return PartitionTable{}, false
	}

	var zeroGUID [16]byte
	type partRange struct{ start, end uint64 }
	var seenRanges []partRange
	var parts []PartitionInfo
	uLba := uint64(lbaSize)
	uDevSize := uint64(devSize)

	for i := uint32(0); i < numEntries; i++ {
		e := entriesBuf[uint64(i)*uint64(entrySize) : uint64(i+1)*uint64(entrySize)]
		var typeGUID [16]byte
		copy(typeGUID[:], e[0:16])
		if typeGUID == zeroGUID {
			continue
		}
		firstLBA := binary.LittleEndian.Uint64(e[32:40])
		lastLBA := binary.LittleEndian.Uint64(e[40:48])
		// Enforce usable LBA bounds and overflow-safe sector count before byte conversion.
		if firstLBA < firstUsableLBA || lastLBA > lastUsableLBA || lastLBA < firstLBA {
			return PartitionTable{}, false
		}
		if lastLBA-firstLBA == math.MaxUint64 {
			return PartitionTable{}, false
		}
		lbaCount := (lastLBA - firstLBA) + 1
		if firstLBA > uDevSize/uLba {
			return PartitionTable{}, false
		}
		startOffU64 := firstLBA * uLba
		if lbaCount > (uDevSize-startOffU64)/uLba {
			return PartitionTable{}, false
		}
		lenU64 := lbaCount * uLba
		if startOffU64 > math.MaxInt64 || lenU64 == 0 || lenU64 > math.MaxInt64 || startOffU64 > uint64(math.MaxInt64)-lenU64 {
			return PartitionTable{}, false
		}
		seenRanges = append(seenRanges, partRange{start: firstLBA, end: lastLBA})

		startOff := int64(startOffU64)
		length := int64(lenU64)
		name := decodeUTF16LEName(e[56:128])
		isBtrfs, label, fsid := probeBtrfsInfo(dev, startOff, length)
		parts = append(parts, PartitionInfo{
			Index:       int(i) + 1,
			Scheme:      "gpt",
			StartOffset: startOff,
			Length:      length,
			TypeGUID:    typeGUID,
			Name:        name,
			IsBtrfs:     isBtrfs,
			Label:       label,
			FSID:        fsid,
		})
	}

	// Reject overlapping GPT partition entries per UEFI §5.3.3.
	sort.Slice(seenRanges, func(i, j int) bool { return seenRanges[i].start < seenRanges[j].start })
	for i := 1; i < len(seenRanges); i++ {
		if seenRanges[i].start <= seenRanges[i-1].end {
			return PartitionTable{}, false
		}
	}

	return PartitionTable{
		Scheme:     "gpt",
		SectorSize: int(lbaSize),
		Partitions: parts,
	}, true
}

func tryParseMBR(dev Device, devSize, lbaSize int64) (PartitionTable, bool) {
	if lbaSize <= 0 || devSize < 512 {
		return PartitionTable{}, false
	}
	var mbr [512]byte
	if _, err := dev.ReadAt(mbr[:], 0); err != nil {
		return PartitionTable{}, false
	}
	if mbr[510] != 0x55 || mbr[511] != 0xAA {
		return PartitionTable{}, false
	}

	uLba := uint64(lbaSize)
	uDevSize := uint64(devSize)
	type partRange struct{ start, end uint64 }
	var seenRanges []partRange
	var parts []PartitionInfo
	for i := 0; i < 4; i++ {
		e := mbr[446+i*16 : 446+(i+1)*16]
		ptype := e[4]
		startLBA := uint64(binary.LittleEndian.Uint32(e[8:12]))
		numSectors := uint64(binary.LittleEndian.Uint32(e[12:16]))
		if ptype == 0 || ptype == 0xEE || numSectors == 0 || startLBA == 0 {
			continue
		}
		if startLBA > uDevSize/uLba {
			return PartitionTable{}, false
		}
		startOffU64 := startLBA * uLba
		if numSectors > (uDevSize-startOffU64)/uLba {
			return PartitionTable{}, false
		}
		lenU64 := numSectors * uLba
		if startOffU64 > math.MaxInt64 || lenU64 == 0 || lenU64 > math.MaxInt64 {
			return PartitionTable{}, false
		}
		seenRanges = append(seenRanges, partRange{start: startLBA, end: startLBA + numSectors - 1})

		startOff := int64(startOffU64)
		length := int64(lenU64)
		isBtrfs, label, fsid := probeBtrfsInfo(dev, startOff, length)
		parts = append(parts, PartitionInfo{
			Index:       i + 1,
			Scheme:      "mbr",
			StartOffset: startOff,
			Length:      length,
			MBRType:     ptype,
			IsBtrfs:     isBtrfs,
			Label:       label,
			FSID:        fsid,
		})
	}
	if len(parts) == 0 {
		return PartitionTable{}, false
	}
	sort.Slice(seenRanges, func(i, j int) bool { return seenRanges[i].start < seenRanges[j].start })
	for i := 1; i < len(seenRanges); i++ {
		if seenRanges[i].start <= seenRanges[i-1].end {
			return PartitionTable{}, false
		}
	}
	return PartitionTable{
		Scheme:     "mbr",
		SectorSize: int(lbaSize),
		Partitions: parts,
	}, true
}

func decodeUTF16LEName(b []byte) string {
	u := make([]uint16, len(b)/2)
	for i := range u {
		u[i] = binary.LittleEndian.Uint16(b[i*2 : i*2+2])
		if u[i] == 0 {
			u = u[:i]
			break
		}
	}
	return strings.TrimSpace(string(utf16.Decode(u)))
}

// SliceDevice presents a bounded byte range [offset, offset+length) of a base Device
// as an independent blockdev.Device without modifying pkg/btrfs internals.
type SliceDevice struct {
	base       Device
	offset     int64
	length     int64
	sectorSize int
}

// NewSliceDevice wraps [offset, offset+length) of base as a Device using overflow-safe bounds checks.
// Closing the returned SliceDevice closes base.
func NewSliceDevice(base Device, offset, length int64) (*SliceDevice, error) {
	if base == nil {
		return nil, fmt.Errorf("blockdev: nil base device")
	}
	baseSize := base.Size()
	if offset < 0 || length <= 0 || offset > baseSize || length > baseSize-offset {
		return nil, fmt.Errorf("%w: slice offset=%d len=%d exceeds base size %d", ErrOutOfBounds, offset, length, baseSize)
	}
	ss := base.SectorSize()
	if ss <= 0 {
		ss = 512
	}
	return &SliceDevice{
		base:       base,
		offset:     offset,
		length:     length,
		sectorSize: ss,
	}, nil
}

// Unwrap returns the underlying base Device (e.g. for file identity / VHDX chain inspection).
func (s *SliceDevice) Unwrap() Device { return s.base }

func (s *SliceDevice) ReadAt(p []byte, off int64) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	n := int64(len(p))
	if off < 0 || off > s.length || n > s.length-off {
		return 0, fmt.Errorf("%w: slice read off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), s.length)
	}
	return s.base.ReadAt(p, s.offset+off)
}

func (s *SliceDevice) WriteAt(p []byte, off int64) (int, error) {
	if s.base.ReadOnly() {
		return 0, ErrReadOnly
	}
	if len(p) == 0 {
		return 0, nil
	}
	n := int64(len(p))
	if off < 0 || off > s.length || n > s.length-off {
		return 0, fmt.Errorf("%w: slice write off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), s.length)
	}
	return s.base.WriteAt(p, s.offset+off)
}

func (s *SliceDevice) Size() int64     { return s.length }
func (s *SliceDevice) SectorSize() int { return s.sectorSize }
func (s *SliceDevice) ReadOnly() bool  { return s.base.ReadOnly() }
func (s *SliceDevice) Sync() error     { return s.base.Sync() }

func (s *SliceDevice) Discard(off, length int64) error {
	if s.base.ReadOnly() {
		return ErrReadOnly
	}
	if length <= 0 {
		return nil
	}
	if off < 0 || off > s.length || length > s.length-off {
		return fmt.Errorf("%w: slice discard off=%d len=%d size=%d", ErrOutOfBounds, off, length, s.length)
	}
	return s.base.Discard(s.offset+off, length)
}

func (s *SliceDevice) Close() error {
	return s.base.Close()
}
