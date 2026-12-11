package vhdx

import (
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

var (
	vhdxCRC32CTable = crc32.MakeTable(crc32.Castagnoli)

	guidRegionBAT = [16]byte{
		0x66, 0x77, 0xc2, 0x2d, 0x23, 0xf6, 0x00, 0x42,
		0x9d, 0x64, 0x11, 0x5e, 0x9b, 0xfd, 0x4a, 0x08,
	}
	guidRegionMetadata = [16]byte{
		0x06, 0xa2, 0x7c, 0x8b, 0x90, 0x47, 0x9a, 0x4b,
		0xb8, 0xfe, 0x57, 0x5f, 0x05, 0x0f, 0x88, 0x6e,
	}

	guidMetaFileParameters = [16]byte{
		0x37, 0x67, 0xa1, 0xca, 0x36, 0xfa, 0x43, 0x4d,
		0xb3, 0xb6, 0x33, 0xf0, 0xaa, 0x44, 0xe7, 0x6b,
	}
	guidMetaVirtualDiskSize = [16]byte{
		0x24, 0x42, 0xa5, 0x2f, 0x1b, 0xcd, 0x76, 0x48,
		0xb2, 0x11, 0x5d, 0xbe, 0xd8, 0x3b, 0xf4, 0xb8,
	}
	// Page 83 Data (Virtual Disk ID): {BECA12AB-B2E6-4523-93EF-C309E000C746}
	guidMetaPage83Data = [16]byte{
		0xab, 0x12, 0xca, 0xbe, 0xe6, 0xb2, 0x23, 0x45,
		0x93, 0xef, 0xc3, 0x09, 0xe0, 0x00, 0xc7, 0x46,
	}
	guidMetaLogicalSectorSize = [16]byte{
		0x1d, 0xbf, 0x41, 0x81, 0x6f, 0xa9, 0x09, 0x47,
		0xba, 0x47, 0xf2, 0x33, 0xa8, 0xfa, 0xab, 0x5f,
	}
	// Physical Sector Size: {CDA348C7-445D-4471-9CC9-E9885251C556}
	guidMetaPhysicalSectorSize = [16]byte{
		0xc7, 0x48, 0xa3, 0xcd, 0x5d, 0x44, 0x71, 0x44,
		0x9c, 0xc9, 0xe9, 0x88, 0x52, 0x51, 0xc5, 0x56,
	}
	// Parent Locator: {A8D35F2D-B30B-454D-ABF7-D3D84834AB0C}
	guidMetaParentLocator = [16]byte{
		0x2d, 0x5f, 0xd3, 0xa8, 0x0b, 0xb3, 0x4d, 0x45,
		0xab, 0xf7, 0xd3, 0xd8, 0x48, 0x34, 0xab, 0x0c,
	}
)

const (
	vhdxFileSig   = "vhdxfile"
	vhdxHeaderSig = "head"
	vhdxRegionSig = "regi"
	vhdxMetaSig   = "metadata"

	batStateNotPresent       uint64 = 0
	batStateUndefined        uint64 = 1
	batStateZero             uint64 = 2
	batStateUnmapped         uint64 = 3
	batStateFullyPresent     uint64 = 6
	batStatePartiallyPresent uint64 = 7

	sbStateNotPresent uint64 = 0
	sbStatePresent    uint64 = 6

	metaFlagIsUser        uint32 = 0x1
	metaFlagIsVirtualDisk uint32 = 0x2
	metaFlagIsRequired    uint32 = 0x4

	vhdxMiB = 1024 * 1024
)

// OpenOptions controls optional [MS-VHDX] behaviors when opening a VHDX container.
// Zero-overhead compliance features (strict parsing, GUID rotation, log replay, differencing disks,
// sparse discard) are always enabled; write-heavy metadata log journaling is opt-in (default false).
type OpenOptions struct {
	EnableWriteLog bool
}

// DiskInfo exposes parsed [MS-VHDX] header and metadata state for inspection and testing.
type DiskInfo struct {
	VirtualSize          int64
	BlockSize            uint64
	SectorSize           int
	HeaderSequence       uint64
	FileWriteGUID        [16]byte
	DataWriteGUID        [16]byte
	LogGUID              [16]byte
	LogOffset            uint64
	LogLength            uint32
	LeaveBlocksAllocated bool
	HasParent            bool
	LogReplayed          bool
}

// IsVHDXPath reports whether path has a .vhdx or .avhdx extension.
func IsVHDXPath(path string) bool {
	ext := filepath.Ext(path)
	return strings.EqualFold(ext, ".vhdx") || strings.EqualFold(ext, ".avhdx")
}

// HasVHDXSignature checks if the file at path starts with the 8-byte "vhdxfile" signature.
func HasVHDXSignature(path string) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	var sig [8]byte
	if _, err := f.ReadAt(sig[:], 0); err != nil {
		return false
	}
	return string(sig[:]) == vhdxFileSig
}

// Device exposes a standard Microsoft VHDX 1.0 file (fixed, dynamic, or differencing .avhdx)
// directly as a blockdev.Device without requiring Administrator privileges or OS disk attachment.
type Device struct {
	mu          sync.RWMutex
	file        *os.File
	readOnly    bool
	virtualSize int64
	blockSize   uint64
	sectorSize  int
	chunkRatio  uint64
	batFileOff  int64
	batLen      uint32
	metaFileOff int64
	metaLen     uint32
	vdsItemOff  uint32 // offset of VirtualDiskSize 8-byte value inside metadata region
	regTableBuf [65536]byte
	batEntries  []uint64
	fileEndOff  int64
	minDataOff  int64
	leaveAlloc  bool

	// Header state for GUID rotation and metadata log management.
	headerBuf       [4096]byte
	headerSeq       uint64
	activeHeaderSlot int // 0 -> 0x10000, 1 -> 0x20000
	fileWriteGUID   [16]byte
	dataWriteGUID   [16]byte
	logGUID         [16]byte
	logVersion      uint16
	logOffset       uint64
	logLength       uint32
	fileGUIDRotated bool
	dataGUIDRotated bool
	dataGUIDReady   atomic.Bool // lock-free fast-path indicator for concurrent RLock writes to already-allocated blocks
	logReplayed     bool
	ioBroken        bool
	ioBrokenErr     error

	// Deferred batched BAT publication for standalone dynamic VHDX allocations.
	pendingBat map[uint64]struct{}

	// Zero-allocation atomic metrics for VHDX I/O, BAT batching, sync barriers, and lock waits.
	metrics blockdev.VhdxMetrics

	// Read-only dirty log sector overlay (nil in common clean case -> zero hot-path overhead).
	logOverlay       map[int64][]byte
	logOverlayMaxEnd int64
	actualFileSize   int64

	// Opt-in [MS-VHDX] metadata write log journaling (default false).
	enableWriteLog bool
	logSeq         uint64
	logWritePos    uint32

	// Differencing VHDX parent chain & sector bitmap cache (unused when !hasParent).
	hasParent bool
	parent    *Device
	sbMu      sync.RWMutex
	sbCache   map[uint64][]byte

	// Sparse punch state (Windows FSCTL_SET_SPARSE / FSCTL_SET_ZERO_DATA).
	sparseTried bool
	sparseOK    bool

	// Optional test hook recording differencing write/sync/BAT ordering (nil in production).
	diffOrderHook func(step string)
}

// VhdxMetrics returns the zero-allocation atomic metrics struct for this VHDX device.
func (d *Device) VhdxMetrics() *blockdev.VhdxMetrics { return &d.metrics }

// WriteLogEnabled reports whether [MS-VHDX] metadata write-log journaling is active on this device.
func (d *Device) WriteLogEnabled() bool { return d.enableWriteLog }

// PendingBatCount returns the number of newly allocated dynamic blocks awaiting batched BAT publication.
func (d *Device) PendingBatCount() int {
	d.mu.RLock()
	n := len(d.pendingBat)
	d.mu.RUnlock()
	return n
}

// ChainPaths returns the file paths of this VHDX and every opened parent VHDX in its differencing chain.
func (d *Device) ChainPaths() []string {
	var paths []string
	for cur := d; cur != nil; cur = cur.parent {
		if cur.file != nil {
			paths = append(paths, cur.file.Name())
		}
	}
	return paths
}

// OpenDevice opens a VHDX 1.0 container file as a blockdev.Device using default options.
func OpenDevice(path string, readOnly bool) (*Device, error) {
	return OpenDeviceWithOptions(path, readOnly, OpenOptions{})
}

// OpenDeviceWithOptions opens a VHDX 1.0 container file with explicit OpenOptions.
func OpenDeviceWithOptions(path string, readOnly bool, opts OpenOptions) (*Device, error) {
	return openDeviceInternal(path, readOnly, opts, 0)
}

func headerSlotOffset(slot int) int64 {
	if slot == 0 {
		return 0x10000
	}
	return 0x20000
}

func openDeviceInternal(path string, readOnly bool, opts OpenOptions, depth int) (*Device, error) {
	f, err := openVhdxFile(path, readOnly)
	if err != nil {
		return nil, err
	}
	closeOnErr := func() { _ = f.Close() }

	st, err := f.Stat()
	if err != nil {
		closeOnErr()
		return nil, err
	}
	if st.Size() < vhdxMiB {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: file %q too small (%d bytes)", path, st.Size())
	}

	var sig [8]byte
	if _, err := f.ReadAt(sig[:], 0); err != nil || string(sig[:]) != vhdxFileSig {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: invalid signature in %q", path)
	}

	// 1. Parse both VHDX headers (0x10000 & 0x20000) per [MS-VHDX] §2.2.2:
	// First select the unique active header strictly by signature, CRC32C, and highest SequenceNumber
	// (rejecting equal SequenceNumbers when both slots are CRC-valid), THEN validate Version == 1!
	type parsedHdrSlot struct {
		slot int
		seq  uint64
		buf  [4096]byte
	}
	var validSlots []parsedHdrSlot

	for slot := 0; slot < 2; slot++ {
		off := headerSlotOffset(slot)
		var hdrBuf [4096]byte
		if _, err := f.ReadAt(hdrBuf[:], off); err != nil {
			continue
		}
		if string(hdrBuf[0:4]) != vhdxHeaderSig {
			continue
		}
		storedCRC := binary.LittleEndian.Uint32(hdrBuf[4:8])
		binary.LittleEndian.PutUint32(hdrBuf[4:8], 0)
		if crc32.Checksum(hdrBuf[:], vhdxCRC32CTable) != storedCRC {
			continue
		}
		binary.LittleEndian.PutUint32(hdrBuf[4:8], storedCRC)
		seq := binary.LittleEndian.Uint64(hdrBuf[8:16])
		validSlots = append(validSlots, parsedHdrSlot{slot: slot, seq: seq, buf: hdrBuf})
	}
	if len(validSlots) == 0 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: no valid VHDX header found in %q", path)
	}
	var chosen parsedHdrSlot
	if len(validSlots) == 1 {
		chosen = validSlots[0]
	} else {
		if validSlots[0].seq == validSlots[1].seq {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: both VHDX headers in %q have identical SequenceNumber %d (ambiguous active header)", path, validSlots[0].seq)
		}
		if validSlots[0].seq > validSlots[1].seq {
			chosen = validSlots[0]
		} else {
			chosen = validSlots[1]
		}
	}
	activeVer := binary.LittleEndian.Uint16(chosen.buf[66:68])
	if activeVer != 1 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: unsupported active header version %d in %q (expected 1)", activeVer, path)
	}
	bestSlot := chosen.slot
	bestSeq := chosen.seq
	bestHdr := chosen.buf

	fileSize := st.Size()
	d := &Device{
		file:             f,
		readOnly:         readOnly,
		headerBuf:        bestHdr,
		headerSeq:        bestSeq,
		activeHeaderSlot: bestSlot,
		logVersion:       binary.LittleEndian.Uint16(bestHdr[64:66]),
		logLength:        binary.LittleEndian.Uint32(bestHdr[68:72]),
		logOffset:        binary.LittleEndian.Uint64(bestHdr[72:80]),
		enableWriteLog:   !readOnly && opts.EnableWriteLog,
		actualFileSize:   fileSize,
	}
	d.metrics.EffectiveWriteLog.Store(d.enableWriteLog)
	copy(d.fileWriteGUID[:], bestHdr[16:32])
	copy(d.dataWriteGUID[:], bestHdr[32:48])
	copy(d.logGUID[:], bestHdr[48:64])

	// 2. [MS-VHDX] §4.3 Log validation & overlay preparation when LogGuid != 0.
	// Validate the active sequence, FlushedFileOffset, and target geometry BEFORE mutating disk!
	var zeroGUID [16]byte
	var pendingReplaySeq []*parsedLogEntry
	effectiveFileSize := fileSize
	if d.logGUID != zeroGUID {
		if d.logVersion != 0 {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: unsupported log version %d in %q", d.logVersion, path)
		}
		if d.logLength < vhdxMiB || d.logLength%vhdxMiB != 0 || d.logOffset < vhdxMiB || d.logOffset%vhdxMiB != 0 {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: invalid log region (offset=0x%x length=%d) in %q", d.logOffset, d.logLength, path)
		}
		if d.logOffset > uint64(fileSize) || uint64(d.logLength) > uint64(fileSize)-d.logOffset {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: log region exceeds file size in %q", path)
		}
		logBuf := make([]byte, d.logLength)
		if _, err := f.ReadAt(logBuf, int64(d.logOffset)); err != nil {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: read log region: %w", err)
		}
		seq, maxEnd, err := findActiveLogSequence(logBuf, d.logGUID, fileSize)
		if err != nil {
			closeOnErr()
			return nil, err
		}
		// Build candidate in-memory overlay first (shared validation for BOTH RO and RW!)
		d.logOverlay = buildReadOnlyLogOverlay(seq)
		d.logOverlayMaxEnd = maxEnd
		if maxEnd > effectiveFileSize {
			effectiveFileSize = maxEnd
		}
		d.logReplayed = true
		if !readOnly {
			pendingReplaySeq = seq
		}
	}

	// 3. Parse Region Table (0x30000 / 0x40000) with strict alignment, bounds, non-overlap & IsRequired enforcement.
	type fileExtent struct {
		start int64
		end   int64
		name  string
	}
	var metaExtents []fileExtent
	metaExtents = append(metaExtents, fileExtent{start: 0, end: vhdxMiB, name: "header/region"})
	if d.logLength > 0 {
		if d.logLength < vhdxMiB || d.logLength%vhdxMiB != 0 || d.logOffset < vhdxMiB || d.logOffset%vhdxMiB != 0 ||
			d.logOffset > uint64(effectiveFileSize) || uint64(d.logLength) > uint64(effectiveFileSize)-d.logOffset {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: invalid log region geometry (off=0x%x len=%d file=%d)", d.logOffset, d.logLength, effectiveFileSize)
		}
		metaExtents = append(metaExtents, fileExtent{start: int64(d.logOffset), end: int64(d.logOffset) + int64(d.logLength), name: "log"})
	}

	var batOff, metaOff int64
	var batLen, metaLen uint32
	minDataOff := int64(vhdxMiB)
	if d.logOffset >= vhdxMiB && d.logLength >= vhdxMiB {
		if end := int64(d.logOffset) + int64(d.logLength); end > minDataOff {
			minDataOff = end
		}
	}

	var regBuf [65536]byte
	regFound := false
	for _, off := range []int64{0x30000, 0x40000} {
		if _, err := d.readRawAtLocked(regBuf[:], off); err != nil {
			continue
		}
		if string(regBuf[0:4]) != vhdxRegionSig {
			continue
		}
		storedCRC := binary.LittleEndian.Uint32(regBuf[4:8])
		binary.LittleEndian.PutUint32(regBuf[4:8], 0)
		if crc32.Checksum(regBuf[:], vhdxCRC32CTable) != storedCRC {
			continue
		}
		entryCount := binary.LittleEndian.Uint32(regBuf[8:12])
		if entryCount > 2047 {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: region table entry count %d exceeds 2047", entryCount)
		}
		for i := uint32(0); i < entryCount && int(16+(i+1)*32) <= len(regBuf); i++ {
			base := 16 + i*32
			var g [16]byte
			copy(g[:], regBuf[base:base+16])
			rOffU64 := binary.LittleEndian.Uint64(regBuf[base+16 : base+24])
			rLen := binary.LittleEndian.Uint32(regBuf[base+24 : base+28])
			rReq := binary.LittleEndian.Uint32(regBuf[base+28 : base+32])

			if rOffU64 < vhdxMiB || rOffU64%vhdxMiB != 0 || rLen == 0 || rLen%vhdxMiB != 0 ||
				rOffU64 > uint64(effectiveFileSize) || uint64(rLen) > uint64(effectiveFileSize)-rOffU64 {
				closeOnErr()
				return nil, fmt.Errorf("vhdx: region[%d] invalid bounds/alignment (off=0x%x len=%d file=%d)", i, rOffU64, rLen, effectiveFileSize)
			}
			rOff := int64(rOffU64)
			rEnd := rOff + int64(rLen)
			metaExtents = append(metaExtents, fileExtent{start: rOff, end: rEnd, name: fmt.Sprintf("region[%d]", i)})
			if rEnd > minDataOff {
				minDataOff = rEnd
			}
			switch g {
			case guidRegionBAT:
				if batOff != 0 {
					closeOnErr()
					return nil, fmt.Errorf("vhdx: duplicate BAT region in %q", path)
				}
				batOff = rOff
				batLen = rLen
			case guidRegionMetadata:
				if metaOff != 0 {
					closeOnErr()
					return nil, fmt.Errorf("vhdx: duplicate Metadata region in %q", path)
				}
				metaOff = rOff
				metaLen = rLen
			default:
				if (rReq & 1) != 0 {
					closeOnErr()
					return nil, fmt.Errorf("vhdx: unknown required region %s in %q", formatWindowsGUID(g), path)
				}
			}
		}
		d.regTableBuf = regBuf
		regFound = true
		break
	}
	if !regFound || batOff == 0 || metaOff == 0 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: missing BAT or Metadata region in %q", path)
	}
	// Verify all container metadata/log/BAT regions are pairwise disjoint.
	sort.Slice(metaExtents, func(i, j int) bool { return metaExtents[i].start < metaExtents[j].start })
	for i := 1; i < len(metaExtents); i++ {
		if metaExtents[i].start < metaExtents[i-1].end {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: overlapping container regions %s [0x%x,0x%x) and %s [0x%x,0x%x)",
				metaExtents[i-1].name, metaExtents[i-1].start, metaExtents[i-1].end,
				metaExtents[i].name, metaExtents[i].start, metaExtents[i].end)
		}
	}

	// 4. Parse Metadata Table with strict IsRequired enforcement on unknown items.
	if metaLen < 65536 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: metadata region too small (%d)", metaLen)
	}
	metaBuf := make([]byte, metaLen)
	if _, err := d.readRawAtLocked(metaBuf, metaOff); err != nil {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: read metadata region: %w", err)
	}
	if string(metaBuf[0:8]) != vhdxMetaSig {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: invalid metadata table signature in %q", path)
	}
	metaCount := binary.LittleEndian.Uint16(metaBuf[10:12])
	if metaCount > 2047 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: metadata entry count %d exceeds 2047", metaCount)
	}

	var blockSize uint64
	var virtualSize uint64
	var vdsItemOff uint32
	var logicalSectorSize uint32 = 512
	var leaveAlloc bool
	var hasParent bool
	var parentLocBytes []byte

	for i := uint16(0); i < metaCount && int(32+(int(i)+1)*32) <= len(metaBuf); i++ {
		base := 32 + int(i)*32
		var g [16]byte
		copy(g[:], metaBuf[base:base+16])
		itemOff := binary.LittleEndian.Uint32(metaBuf[base+16 : base+20])
		itemLen := binary.LittleEndian.Uint32(metaBuf[base+20 : base+24])
		itemFlags := binary.LittleEndian.Uint32(metaBuf[base+24 : base+28])

		var val []byte
		if itemLen > 0 {
			if uint64(itemOff) < 65536 || uint64(itemOff)+uint64(itemLen) > uint64(len(metaBuf)) {
				closeOnErr()
				return nil, fmt.Errorf("vhdx: metadata item[%d] out of region bounds", i)
			}
			val = metaBuf[itemOff : itemOff+itemLen]
		}

		switch g {
		case guidMetaFileParameters:
			if len(val) >= 8 {
				blockSize = uint64(binary.LittleEndian.Uint32(val[0:4]))
				flagsVal := binary.LittleEndian.Uint32(val[4:8])
				leaveAlloc = (flagsVal & 1) != 0
				hasParent = (flagsVal & 2) != 0
			}
		case guidMetaVirtualDiskSize:
			if len(val) >= 8 {
				virtualSize = binary.LittleEndian.Uint64(val[0:8])
				vdsItemOff = itemOff
			}
		case guidMetaLogicalSectorSize:
			if len(val) >= 4 {
				logicalSectorSize = binary.LittleEndian.Uint32(val[0:4])
			}
		case guidMetaPage83Data, guidMetaPhysicalSectorSize:
			// Recognized standard [MS-VHDX] metadata items.
		case guidMetaParentLocator:
			parentLocBytes = append([]byte(nil), val...)
		default:
			if (itemFlags & metaFlagIsRequired) != 0 {
				closeOnErr()
				return nil, fmt.Errorf("vhdx: unknown required metadata item %s in %q", formatWindowsGUID(g), path)
			}
		}
	}

	// Strict [MS-VHDX] §2.6 geometry validation before deriving chunkRatio or reading BAT!
	const maxVhdxBlockSize uint64 = 256 * vhdxMiB
	const maxVhdxVirtualSize uint64 = 64 << 40 // 64 TiB per [MS-VHDX]
	if blockSize < vhdxMiB || blockSize > maxVhdxBlockSize || (blockSize&(blockSize-1)) != 0 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: invalid BlockSize %d (must be power of 2 in 1 MiB..256 MiB)", blockSize)
	}
	if logicalSectorSize != 512 && logicalSectorSize != 4096 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: invalid LogicalSectorSize %d (must be 512 or 4096)", logicalSectorSize)
	}
	if virtualSize == 0 || virtualSize > maxVhdxVirtualSize || virtualSize%uint64(logicalSectorSize) != 0 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: invalid VirtualDiskSize %d (sectorSize=%d)", virtualSize, logicalSectorSize)
	}
	chunkRatio := (uint64(1<<23) * uint64(logicalSectorSize)) / blockSize
	if chunkRatio == 0 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: derived ChunkRatio is 0 (blockSize=%d sectorSize=%d)", blockSize, logicalSectorSize)
	}

	// 5. Open parent disk chain if HasParent == true.
	var parentDev *Device
	if hasParent {
		if len(parentLocBytes) == 0 {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: differencing VHDX %q is missing Parent Locator metadata", path)
		}
		pl, err := parseParentLocator(parentLocBytes)
		if err != nil {
			closeOnErr()
			return nil, err
		}
		parentDev, err = openParentVHDX(path, pl, depth)
		if err != nil {
			closeOnErr()
			return nil, err
		}
	}

	totalPayloadBlocks := (virtualSize + blockSize - 1) / blockSize
	var totalBATEntries uint64
	if hasParent {
		sbBlocks := (totalPayloadBlocks + chunkRatio - 1) / chunkRatio
		totalBATEntries = sbBlocks * (chunkRatio + 1)
	} else {
		totalBATEntries = totalPayloadBlocks
		if totalPayloadBlocks > 0 {
			totalBATEntries = totalPayloadBlocks + (totalPayloadBlocks-1)/chunkRatio
		}
	}
	if uint64(batLen) < totalBATEntries*8 {
		if parentDev != nil {
			_ = parentDev.Close()
		}
		closeOnErr()
		return nil, fmt.Errorf("vhdx: BAT region too small (%d < %d)", batLen, totalBATEntries*8)
	}

	batRaw := make([]byte, totalBATEntries*8)
	if _, err := d.readRawAtLocked(batRaw, batOff); err != nil {
		if parentDev != nil {
			_ = parentDev.Close()
		}
		closeOnErr()
		return nil, fmt.Errorf("vhdx: read BAT: %w", err)
	}
	batEntries := make([]uint64, totalBATEntries)
	for i := uint64(0); i < totalBATEntries; i++ {
		batEntries[i] = binary.LittleEndian.Uint64(batRaw[i*8 : (i+1)*8])
	}

	// 6. Validate EVERY BAT entry state, file offset alignment/bounds, and full extent non-overlap map!
	allExtents := make([]fileExtent, 0, len(metaExtents)+int(totalBATEntries))
	allExtents = append(allExtents, metaExtents...)
	isSectorBitmapIdx := func(idx uint64) bool {
		return (idx % (chunkRatio + 1)) == chunkRatio
	}
	for i := uint64(0); i < totalBATEntries; i++ {
		entry := batEntries[i]
		state := entry & 0x7
		physMiB := entry >> 20
		if physMiB > uint64(effectiveFileSize)/vhdxMiB {
			if parentDev != nil {
				_ = parentDev.Close()
			}
			closeOnErr()
			return nil, fmt.Errorf("vhdx: BAT[%d] FileOffsetMB %d overflows file size %d", i, physMiB, effectiveFileSize)
		}
		physOff := int64(physMiB * vhdxMiB)

		if isSectorBitmapIdx(i) {
			switch state {
			case sbStateNotPresent:
				// valid
			case sbStatePresent:
				if physOff < vhdxMiB || vhdxMiB > effectiveFileSize-physOff {
					if parentDev != nil {
						_ = parentDev.Close()
					}
					closeOnErr()
					return nil, fmt.Errorf("vhdx: sector bitmap BAT[%d] out of file bounds (off=0x%x file=%d)", i, physOff, effectiveFileSize)
				}
				allExtents = append(allExtents, fileExtent{start: physOff, end: physOff + vhdxMiB, name: fmt.Sprintf("sb[%d]", i)})
			default:
				if parentDev != nil {
					_ = parentDev.Close()
				}
				closeOnErr()
				return nil, fmt.Errorf("vhdx: invalid sector bitmap BAT[%d] state %d", i, state)
			}
			continue
		}

		switch state {
		case batStateNotPresent, batStateUndefined, batStateZero, batStateUnmapped:
			// No allocated file extent required.
		case batStateFullyPresent, batStatePartiallyPresent:
			if state == batStatePartiallyPresent {
				if !hasParent {
					if parentDev != nil {
						_ = parentDev.Close()
					}
					closeOnErr()
					return nil, fmt.Errorf("vhdx: BAT[%d] PARTIALLY_PRESENT on non-differencing VHDX", i)
				}
				chunkIdx := i / (chunkRatio + 1)
				sbIdx := chunkIdx*(chunkRatio+1) + chunkRatio
				if sbIdx >= totalBATEntries || (batEntries[sbIdx]&0x7) != sbStatePresent {
					if parentDev != nil {
						_ = parentDev.Close()
					}
					closeOnErr()
					return nil, fmt.Errorf("vhdx: BAT[%d] PARTIALLY_PRESENT missing present sector bitmap BAT[%d]", i, sbIdx)
				}
			}
			if physOff < vhdxMiB || int64(blockSize) > effectiveFileSize-physOff {
				if parentDev != nil {
					_ = parentDev.Close()
				}
				closeOnErr()
				return nil, fmt.Errorf("vhdx: payload BAT[%d] out of file bounds (off=0x%x block=%d file=%d)", i, physOff, blockSize, effectiveFileSize)
			}
			allExtents = append(allExtents, fileExtent{start: physOff, end: physOff + int64(blockSize), name: fmt.Sprintf("blk[%d]", i)})
		default:
			if parentDev != nil {
				_ = parentDev.Close()
			}
			closeOnErr()
			return nil, fmt.Errorf("vhdx: unsupported payload BAT[%d] state %d", i, state)
		}
	}
	sort.Slice(allExtents, func(i, j int) bool { return allExtents[i].start < allExtents[j].start })
	for i := 1; i < len(allExtents); i++ {
		if allExtents[i].start < allExtents[i-1].end {
			if parentDev != nil {
				_ = parentDev.Close()
			}
			closeOnErr()
			return nil, fmt.Errorf("vhdx: overlapping VHDX extents %s [0x%x,0x%x) and %s [0x%x,0x%x)",
				allExtents[i-1].name, allExtents[i-1].start, allExtents[i-1].end,
				allExtents[i].name, allExtents[i].start, allExtents[i].end)
		}
	}

	// 7. Only AFTER the candidate overlay/geometry/extent map passed 100% validation do we replay
	// the dirty log to disk on RW open (rotating FileWriteGuid first, never corrupting DataWriteGuid).
	if len(pendingReplaySeq) > 0 {
		if err := d.ensureFileWriteGUIDRotatedLocked(); err != nil {
			if parentDev != nil {
				_ = parentDev.Close()
			}
			closeOnErr()
			return nil, err
		}
		newSize, err := replayLogToDisk(f, pendingReplaySeq, fileSize)
		if err != nil {
			if parentDev != nil {
				_ = parentDev.Close()
			}
			closeOnErr()
			return nil, err
		}
		fileSize = newSize
		d.actualFileSize = fileSize
		d.logOverlay = nil
		d.logOverlayMaxEnd = 0
		if err := d.writeHeadersWithLogGUIDLocked(zeroGUID); err != nil {
			if parentDev != nil {
				_ = parentDev.Close()
			}
			closeOnErr()
			return nil, fmt.Errorf("vhdx: clear LogGuid after replay: %w", err)
		}
	}

	if rem := minDataOff % vhdxMiB; rem != 0 {
		minDataOff += vhdxMiB - rem
	}
	fileEnd := effectiveFileSize
	if fileSize > fileEnd {
		fileEnd = fileSize
	}
	if rem := fileEnd % vhdxMiB; rem != 0 {
		fileEnd += vhdxMiB - rem
	}
	if fileEnd < minDataOff {
		fileEnd = minDataOff
	}

	d.virtualSize = int64(virtualSize)
	d.blockSize = blockSize
	d.sectorSize = int(logicalSectorSize)
	d.chunkRatio = chunkRatio
	d.batFileOff = batOff
	d.batLen = batLen
	d.metaFileOff = metaOff
	d.metaLen = metaLen
	d.vdsItemOff = vdsItemOff
	d.batEntries = batEntries
	d.fileEndOff = fileEnd
	d.minDataOff = minDataOff
	d.leaveAlloc = leaveAlloc
	d.hasParent = hasParent
	d.parent = parentDev
	if hasParent {
		d.sbCache = make(map[uint64][]byte)
	}
	return d, nil
}

// Info returns a snapshot of the VHDX header and metadata properties.
func (d *Device) Info() DiskInfo {
	d.mu.RLock()
	defer d.mu.RUnlock()
	return DiskInfo{
		VirtualSize:          d.virtualSize,
		BlockSize:            d.blockSize,
		SectorSize:           d.sectorSize,
		HeaderSequence:       d.headerSeq,
		FileWriteGUID:        d.fileWriteGUID,
		DataWriteGUID:        d.dataWriteGUID,
		LogGUID:              d.logGUID,
		LogOffset:            d.logOffset,
		LogLength:            d.logLength,
		LeaveBlocksAllocated: d.leaveAlloc,
		HasParent:            d.hasParent,
		LogReplayed:          d.logReplayed,
	}
}

// readRawAtLocked reads directly from d.file, transparently applying d.logOverlay when non-nil.
// When d.logOverlay == nil (all clean VHDX files), this is a direct single ReadAt with zero overhead.
func (d *Device) readRawAtLocked(p []byte, off int64) (int, error) {
	if d.logOverlay == nil {
		return d.file.ReadAt(p, off)
	}
	n, err := d.file.ReadAt(p, off)
	if err != nil {
		// Only permit io.EOF beyond current on-disk file size when within the log-extended LastFileOffset.
		if errors.Is(err, io.EOF) && off >= 0 && off+int64(len(p)) <= d.logOverlayMaxEnd {
			clear(p[n:])
		} else {
			return n, err
		}
	}
	secStart := off &^ int64(vhdxLogSectorSize-1)
	endOff := off + int64(len(p))
	for sec := secStart; sec < endOff; sec += vhdxLogSectorSize {
		ov, ok := d.logOverlay[sec]
		if !ok {
			continue
		}
		lo := max(off, sec)
		hi := min(endOff, sec+vhdxLogSectorSize)
		dstStart := lo - off
		dstEnd := hi - off
		if ov == nil {
			clear(p[dstStart:dstEnd])
		} else {
			copy(p[dstStart:dstEnd], ov[lo-sec:hi-sec])
		}
	}
	return len(p), nil
}

// writeHeadersLocked writes d.headerBuf to both header slots (0x10000 and 0x20000) with strictly
// increasing SequenceNumber and updated CRC32C per [MS-VHDX] §3.1.1, syncing after each slot.
func (d *Device) writeHeadersLocked() error {
	otherSlot := 1 - d.activeHeaderSlot
	for _, slot := range []int{otherSlot, d.activeHeaderSlot} {
		d.headerSeq++
		binary.LittleEndian.PutUint64(d.headerBuf[8:16], d.headerSeq)
		binary.LittleEndian.PutUint32(d.headerBuf[4:8], 0)
		crc := crc32.Checksum(d.headerBuf[:], vhdxCRC32CTable)
		binary.LittleEndian.PutUint32(d.headerBuf[4:8], crc)
		if _, err := d.file.WriteAt(d.headerBuf[:], headerSlotOffset(slot)); err != nil {
			return fmt.Errorf("vhdx: write header slot %d: %w", slot, err)
		}
		if err := d.file.Sync(); err != nil {
			return fmt.Errorf("vhdx: sync header slot %d: %w", slot, err)
		}
		d.activeHeaderSlot = slot
	}
	return nil
}

func (d *Device) writeHeadersWithLogGUIDLocked(logGUID [16]byte) error {
	copy(d.headerBuf[48:64], logGUID[:])
	binary.LittleEndian.PutUint16(d.headerBuf[64:66], 0) // LogVersion = 0
	d.logGUID = logGUID
	return d.writeHeadersLocked()
}

// ensureFileWriteGUIDRotatedLocked rotates FileWriteGuid ONLY (preserving DataWriteGuid) before
// non-data physical file modifications such as RW log replay or Compact ([MS-VHDX] §3.1.1).
func (d *Device) ensureFileWriteGUIDRotatedLocked() error {
	if d.fileGUIDRotated {
		return nil
	}
	fg, err := randomGUID()
	if err != nil {
		return err
	}
	copy(d.headerBuf[16:32], fg[:])
	d.fileWriteGUID = fg
	if err := d.writeHeadersLocked(); err != nil {
		return err
	}
	d.fileGUIDRotated = true
	return nil
}

// ensureDataWriteGUIDRotatedLocked rotates FileWriteGuid (if not yet rotated) and DataWriteGuid
// once before the first user-visible virtual disk data modification ([MS-VHDX] §3.1.1).
func (d *Device) ensureDataWriteGUIDRotatedLocked() error {
	if d.dataGUIDRotated {
		return nil
	}
	if !d.fileGUIDRotated {
		fg, err := randomGUID()
		if err != nil {
			return err
		}
		copy(d.headerBuf[16:32], fg[:])
		d.fileWriteGUID = fg
	}
	dg, err := randomGUID()
	if err != nil {
		return err
	}
	copy(d.headerBuf[32:48], dg[:])
	d.dataWriteGUID = dg
	if err := d.writeHeadersLocked(); err != nil {
		return err
	}
	d.fileGUIDRotated = true
	d.dataGUIDRotated = true
	d.dataGUIDReady.Store(true)
	return nil
}

func (d *Device) payloadBATIndex(blockIdx uint64) uint64 {
	return blockIdx + (blockIdx / d.chunkRatio)
}

var batRunPool = sync.Pool{
	New: func() any {
		b := make([]byte, 512*8)
		return &b
	},
}

func isAllZeroSlice(b []byte) bool {
	// Fast word-at-a-time scan reduces loop overhead by 8x on large buffers.
	i := 0
	for ; i+8 <= len(b); i += 8 {
		if binary.LittleEndian.Uint64(b[i:i+8]) != 0 {
			return false
		}
	}
	for ; i < len(b); i++ {
		if b[i] != 0 {
			return false
		}
	}
	return true
}

func (d *Device) ReadAt(p []byte, off int64) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	nReq := int64(len(p))
	if off < 0 || off > d.virtualSize || nReq > d.virtualSize-off {
		return 0, fmt.Errorf("%w: vhdx read off=%d len=%d size=%d", blockdev.ErrOutOfBounds, off, len(p), d.virtualSize)
	}

	lockT0 := time.Now()
	d.mu.RLock()
	if wait := time.Since(lockT0).Nanoseconds(); wait > 0 {
		d.metrics.RwLockWaitNs.Add(wait)
	}
	defer d.mu.RUnlock()

	d.metrics.ReadCalls.Add(1)
	d.metrics.ReadBytes.Add(nReq)

	done := 0
	for done < len(p) {
		curOff := uint64(off + int64(done))
		blkIdx := curOff / d.blockSize
		inBlk := curOff % d.blockSize
		n := min(uint64(len(p)-done), d.blockSize-inBlk)

		entry := d.batEntries[d.payloadBATIndex(blkIdx)]
		state := entry & 0x7
		switch state {
		case batStateFullyPresent:
			physBlkOff := int64((entry >> 20) << 20)
			if _, err := d.readRawAtLocked(p[done:done+int(n)], physBlkOff+int64(inBlk)); err != nil {
				return done, err
			}
		case batStateZero, batStateUnmapped:
			// Per [MS-VHDX] §2.5.1.1: PAYLOAD_BLOCK_UNMAPPED returns zeros (never falls back to parent!).
			clear(p[done : done+int(n)])
		case batStateNotPresent, batStateUndefined:
			if d.hasParent {
				if _, err := d.parent.ReadAt(p[done:done+int(n)], int64(curOff)); err != nil {
					return done, err
				}
			} else {
				clear(p[done : done+int(n)])
			}
		case batStatePartiallyPresent:
			if !d.hasParent {
				return done, fmt.Errorf("vhdx: BAT_STATE_PARTIALLY_PRESENT on non-differencing VHDX (block %d)", blkIdx)
			}
			physBlkOff := int64((entry >> 20) << 20)
			if err := d.readPartiallyPresentLocked(p[done:done+int(n)], curOff, physBlkOff); err != nil {
				return done, err
			}
		default:
			return done, fmt.Errorf("vhdx: unsupported BAT state %d for block %d", state, blkIdx)
		}
		done += int(n)
	}
	return done, nil
}

func (d *Device) WriteAt(p []byte, off int64) (int, error) {
	if d.readOnly {
		return 0, blockdev.ErrReadOnly
	}
	if len(p) == 0 {
		return 0, nil
	}
	nReq := int64(len(p))
	if off < 0 || off > d.virtualSize || nReq > d.virtualSize-off {
		return 0, fmt.Errorf("%w: vhdx write off=%d len=%d size=%d", blockdev.ErrOutOfBounds, off, len(p), d.virtualSize)
	}

	// Concurrent fast path for already-allocated standalone dynamic/fixed blocks:
	// Once GUIDs are rotated, multiple goroutines can write concurrently to distinct already-present blocks
	// under RLock via OS positioned WriteAt without serializing on the global VHDX write lock!
	if !d.hasParent && d.dataGUIDReady.Load() {
		lockT0 := time.Now()
		d.mu.RLock()
		if wait := time.Since(lockT0).Nanoseconds(); wait > 0 {
			d.metrics.RwLockWaitNs.Add(wait)
		}
		if d.ioBroken {
			err := d.ioBrokenErr
			d.mu.RUnlock()
			return 0, err
		}
		allPresent := true
		for check := 0; check < len(p); {
			curOff := uint64(off + int64(check))
			blkIdx := curOff / d.blockSize
			inBlk := curOff % d.blockSize
			n := min(uint64(len(p)-check), d.blockSize-inBlk)
			if (d.batEntries[d.payloadBATIndex(blkIdx)] & 0x7) != batStateFullyPresent {
				allPresent = false
				break
			}
			check += int(n)
		}
		if allPresent {
			d.metrics.WriteCalls.Add(1)
			d.metrics.WriteBytes.Add(nReq)
			done := 0
			var writeErr error
			for done < len(p) {
				curOff := uint64(off + int64(done))
				blkIdx := curOff / d.blockSize
				inBlk := curOff % d.blockSize
				n := min(uint64(len(p)-done), d.blockSize-inBlk)
				entry := d.batEntries[d.payloadBATIndex(blkIdx)]
				physBlkOff := int64((entry >> 20) << 20)
				if _, err := d.file.WriteAt(p[done:done+int(n)], physBlkOff+int64(inBlk)); err != nil {
					writeErr = err
					break
				}
				done += int(n)
			}
			d.mu.RUnlock()
			return done, writeErr
		}
		d.mu.RUnlock()
	}

	lockT0 := time.Now()
	d.mu.Lock()
	if wait := time.Since(lockT0).Nanoseconds(); wait > 0 {
		d.metrics.RwLockWaitNs.Add(wait)
	}
	defer d.mu.Unlock()
	if d.ioBroken {
		return 0, d.ioBrokenErr
	}

	d.metrics.WriteCalls.Add(1)
	d.metrics.WriteBytes.Add(nReq)

	if err := d.ensureDataWriteGUIDRotatedLocked(); err != nil {
		return 0, err
	}

	done := 0
	for done < len(p) {
		curOff := uint64(off + int64(done))
		blkIdx := curOff / d.blockSize
		inBlk := curOff % d.blockSize
		n := min(uint64(len(p)-done), d.blockSize-inBlk)
		slice := p[done : done+int(n)]

		if d.hasParent {
			if err := d.writeDiffBlockLocked(slice, curOff, blkIdx, inBlk); err != nil {
				return done, err
			}
			done += int(n)
			continue
		}

		batIdx := d.payloadBATIndex(blkIdx)
		entry := d.batEntries[batIdx]
		state := entry & 0x7

		if state != batStateFullyPresent {
			// Standalone dynamic VHDX allocation path: extend file & write payload now,
			// deferring BAT publication until Sync()/Discard()/Compact()/Close() so all blocks allocated
			// in a transaction share ONE payload Sync barrier -> ONE coalesced BAT write -> ONE BAT Sync barrier.
			// On crash before Sync(), on-disk BAT remains NotPresent so BAT never points to unflushed payload.
			if isAllZeroSlice(slice) {
				done += int(n)
				continue
			}

			physBlkOff := d.fileEndOff
			newEnd := physBlkOff + int64(d.blockSize)
			slT0 := time.Now()
			if err := d.file.Truncate(newEnd); err != nil {
				return done, fmt.Errorf("vhdx: grow file for block %d: %w", blkIdx, err)
			}
			d.metrics.SetLengthNs.Add(time.Since(slT0).Nanoseconds())
			d.fileEndOff = newEnd
			if _, err := d.file.WriteAt(slice, physBlkOff+int64(inBlk)); err != nil {
				return done, err
			}
			newEntry := (uint64(physBlkOff/vhdxMiB) << 20) | batStateFullyPresent
			d.batEntries[batIdx] = newEntry
			if d.pendingBat == nil {
				d.pendingBat = make(map[uint64]struct{}, 16)
			}
			d.pendingBat[batIdx] = struct{}{}
			d.metrics.BlocksAllocated.Add(1)
		} else {
			physBlkOff := int64((entry >> 20) << 20)
			if _, err := d.file.WriteAt(slice, physBlkOff+int64(inBlk)); err != nil {
				return done, err
			}
		}
		done += int(n)
	}
	return done, nil
}

// flushPendingBatLocked publishes all deferred dynamic BAT entries in a single coalesced batch:
// Barrier 1: Sync all newly allocated payload blocks and file extension BEFORE publishing BAT.
// Then write coalesced BAT runs (or single journaled transaction when enableWriteLog is true) and Barrier 2: Sync.
func (d *Device) flushPendingBatLocked() error {
	count := len(d.pendingBat)
	if count == 0 {
		return nil
	}
	if d.file == nil {
		return nil
	}
	if d.ioBroken {
		return d.ioBrokenErr
	}

	// Barrier 1: Flush all newly allocated payload blocks and file length extension BEFORE publishing BAT.
	allocT0 := time.Now()
	if err := d.file.Sync(); err != nil {
		return fmt.Errorf("vhdx: sync allocated payload blocks: %w", err)
	}
	d.metrics.AllocFlushNs.Add(time.Since(allocT0).Nanoseconds())

	batT0 := time.Now()
	sorted := make([]uint64, 0, count)
	for idx := range d.pendingBat {
		sorted = append(sorted, idx)
	}
	if len(sorted) > 1 {
		sort.Slice(sorted, func(i, j int) bool { return sorted[i] < sorted[j] })
	}

	if !d.enableWriteLog {
		var eb [8]byte
		bufPtr := batRunPool.Get().(*[]byte)
		runBuf := *bufPtr
		defer batRunPool.Put(bufPtr)

		i := 0
		for i < len(sorted) {
			firstIdx := sorted[i]
			run := 1
			for i+run < len(sorted) && sorted[i+run] == firstIdx+uint64(run) && run < 512 {
				run++
			}
			if run == 1 {
				binary.LittleEndian.PutUint64(eb[:], d.batEntries[firstIdx])
				if _, err := d.file.WriteAt(eb[:], d.batFileOff+int64(firstIdx)*8); err != nil {
					return fmt.Errorf("vhdx: write BAT[%d]: %w", firstIdx, err)
				}
			} else {
				for k := 0; k < run; k++ {
					binary.LittleEndian.PutUint64(runBuf[k*8:(k+1)*8], d.batEntries[firstIdx+uint64(k)])
				}
				if _, err := d.file.WriteAt(runBuf[:run*8], d.batFileOff+int64(firstIdx)*8); err != nil {
					return fmt.Errorf("vhdx: write BAT[%d..%d]: %w", firstIdx, firstIdx+uint64(run-1), err)
				}
			}
			i += run
		}

		// Barrier 2: Flush published BAT entries to disk.
		if err := d.file.Sync(); err != nil {
			return fmt.Errorf("vhdx: sync published BAT: %w", err)
		}
	} else {
		// Merge all pending BAT entries by 4 KiB sector and commit via a single MS-VHDX journal transaction.
		secMap := make(map[int64]*logDataUpdate, len(sorted))
		secOrder := make([]int64, 0, len(sorted))
		for _, batIdx := range sorted {
			entryOff := d.batFileOff + int64(batIdx)*8
			secOff := entryOff &^ int64(vhdxLogSectorSize-1)
			u, ok := secMap[secOff]
			if !ok {
				var sec [vhdxLogSectorSize]byte
				if _, err := d.file.ReadAt(sec[:], secOff); err != nil {
					return fmt.Errorf("vhdx: read BAT sector 0x%x: %w", secOff, err)
				}
				u = &logDataUpdate{fileOffset: secOff, sectorData: sec}
				secMap[secOff] = u
				secOrder = append(secOrder, secOff)
			}
			inSec := entryOff - secOff
			binary.LittleEndian.PutUint64(u.sectorData[inSec:inSec+8], d.batEntries[batIdx])
		}
		updates := make([]logDataUpdate, len(secOrder))
		for i, off := range secOrder {
			updates[i] = *secMap[off]
		}
		if err := d.writeJournaledSectorsLocked(updates); err != nil {
			return err
		}
	}

	d.metrics.BatFlushNs.Add(time.Since(batT0).Nanoseconds())
	d.metrics.BatEntriesPublished.Add(int64(count))
	d.metrics.BatBatchFlushes.Add(1)
	clear(d.pendingBat)
	return nil
}

func (d *Device) Size() int64     { return d.virtualSize }
func (d *Device) SectorSize() int { return d.sectorSize }
func (d *Device) ReadOnly() bool  { return d.readOnly }

func (d *Device) Sync() error {
	if d.readOnly {
		return nil
	}
	lockT0 := time.Now()
	d.mu.Lock()
	if wait := time.Since(lockT0).Nanoseconds(); wait > 0 {
		d.metrics.RwLockWaitNs.Add(wait)
	}
	defer d.mu.Unlock()
	if d.file == nil {
		return nil
	}
	syncT0 := time.Now()
	var err error
	if len(d.pendingBat) > 0 {
		err = d.flushPendingBatLocked()
	} else {
		err = d.file.Sync()
	}
	syncDt := time.Since(syncT0).Nanoseconds()
	d.metrics.SyncCalls.Add(1)
	d.metrics.SyncNs.Add(syncDt)
	d.metrics.SyncLatency.RecordNs(syncDt)
	return err
}

func (d *Device) Discard(off, length int64) error {
	if d.readOnly {
		return blockdev.ErrReadOnly
	}
	if length <= 0 {
		return nil
	}
	if off < 0 || off > d.virtualSize || length > d.virtualSize-off {
		return fmt.Errorf("%w: vhdx discard off=%d len=%d size=%d", blockdev.ErrOutOfBounds, off, length, d.virtualSize)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.ioBroken {
		return d.ioBrokenErr
	}
	if len(d.pendingBat) > 0 {
		if err := d.flushPendingBatLocked(); err != nil {
			return err
		}
	}
	if d.leaveAlloc {
		return nil
	}
	start := uint64(off)
	end := uint64(off + length)
	firstFull := ((start + d.blockSize - 1) / d.blockSize) * d.blockSize
	for pos := firstFull; pos+d.blockSize <= end; pos += d.blockSize {
		blkIdx := pos / d.blockSize
		batIdx := d.payloadBATIndex(blkIdx)
		entry := d.batEntries[batIdx]
		state := entry & 0x7
		hasAlloc := state == batStateFullyPresent || state == batStatePartiallyPresent
		if hasAlloc || (d.hasParent && state != batStateZero) {
			if err := d.ensureDataWriteGUIDRotatedLocked(); err != nil {
				return err
			}
			physBlkOff := int64((entry >> 20) << 20)
			if err := d.writeBATEntryLocked(batIdx, batStateZero); err != nil {
				return err
			}
			if hasAlloc && physBlkOff >= d.minDataOff {
				d.punchSparseHoleLocked(d.file, physBlkOff, int64(d.blockSize))
			}
		}
	}
	return nil
}

func (d *Device) Close() error {
	d.mu.Lock()
	defer d.mu.Unlock()
	var firstErr error
	if d.file != nil && !d.readOnly && len(d.pendingBat) > 0 {
		if err := d.flushPendingBatLocked(); err != nil {
			firstErr = err
		}
	}
	if d.parent != nil {
		if err := d.parent.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
		d.parent = nil
	}
	if d.file == nil {
		return firstErr
	}
	err := d.file.Close()
	d.file = nil
	if err != nil && !errors.Is(err, os.ErrClosed) && firstErr == nil {
		firstErr = err
	}
	return firstErr
}
