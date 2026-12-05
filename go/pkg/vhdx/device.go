package vhdx

import (
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"os"
	"path/filepath"
	"strings"
	"sync"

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
	batEntries  []uint64
	fileEndOff  int64
	minDataOff  int64
	leaveAlloc  bool

	// Header state for GUID rotation and metadata log management.
	headerBuf        [4096]byte
	headerSeq        uint64
	activeHeaderSlot int // 0 -> 0x10000, 1 -> 0x20000
	fileWriteGUID    [16]byte
	dataWriteGUID    [16]byte
	logGUID          [16]byte
	logVersion       uint16
	logOffset        uint64
	logLength        uint32
	writeGUIDRotated bool
	logReplayed      bool

	// Read-only dirty log sector overlay (nil in common clean case -> zero hot-path overhead).
	logOverlay map[int64][]byte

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
	flags := os.O_RDWR
	if readOnly {
		flags = os.O_RDONLY
	}
	f, err := os.OpenFile(path, flags, 0)
	if err != nil {
		return nil, fmt.Errorf("vhdx: open %q: %w", path, err)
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

	// 1. Parse both VHDX headers (0x10000 & 0x20000), validate CRC32C and Version == 1.
	var bestSeq uint64
	var hasHeader bool
	var bestSlot int
	var bestHdr [4096]byte
	var badVersionErr error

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
		ver := binary.LittleEndian.Uint16(hdrBuf[66:68])
		if ver != 1 {
			badVersionErr = fmt.Errorf("vhdx: unsupported header version %d in %q (expected 1)", ver, path)
			continue
		}
		seq := binary.LittleEndian.Uint64(hdrBuf[8:16])
		if !hasHeader || seq > bestSeq {
			bestSeq = seq
			bestSlot = slot
			bestHdr = hdrBuf
			hasHeader = true
		}
	}
	if !hasHeader {
		closeOnErr()
		if badVersionErr != nil {
			return nil, badVersionErr
		}
		return nil, fmt.Errorf("vhdx: no valid VHDX header found in %q", path)
	}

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
	}
	copy(d.fileWriteGUID[:], bestHdr[16:32])
	copy(d.dataWriteGUID[:], bestHdr[32:48])
	copy(d.logGUID[:], bestHdr[48:64])

	fileSize := st.Size()

	// 2. [MS-VHDX] §4.3 Log Replay when LogGuid != 0.
	var zeroGUID [16]byte
	if d.logGUID != zeroGUID {
		if d.logVersion != 0 {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: unsupported log version %d in %q", d.logVersion, path)
		}
		if d.logLength < vhdxMiB || d.logLength%vhdxMiB != 0 || d.logOffset < vhdxMiB || d.logOffset%vhdxMiB != 0 {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: invalid log region (offset=0x%x length=%d) in %q", d.logOffset, d.logLength, path)
		}
		if int64(d.logOffset)+int64(d.logLength) > fileSize {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: log region exceeds file size in %q", path)
		}
		logBuf := make([]byte, d.logLength)
		if _, err := f.ReadAt(logBuf, int64(d.logOffset)); err != nil {
			closeOnErr()
			return nil, fmt.Errorf("vhdx: read log region: %w", err)
		}
		seq, err := findActiveLogSequence(logBuf, d.logGUID)
		if err != nil {
			closeOnErr()
			return nil, err
		}
		if readOnly {
			if len(seq) > 0 {
				d.logOverlay = buildReadOnlyLogOverlay(seq)
				d.logReplayed = true
			}
		} else {
			if len(seq) > 0 {
				fileSize, err = replayLogToDisk(f, seq, fileSize)
				if err != nil {
					closeOnErr()
					return nil, err
				}
				d.logReplayed = true
			}
			// Clear LogGuid in both headers and sync per [MS-VHDX] §4.3.3.
			if err := d.writeHeadersWithLogGUIDLocked(zeroGUID); err != nil {
				closeOnErr()
				return nil, fmt.Errorf("vhdx: clear LogGuid after replay: %w", err)
			}
		}
	}

	// 3. Parse Region Table (0x30000 / 0x40000) with strict IsRequired enforcement.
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
			rOff := int64(binary.LittleEndian.Uint64(regBuf[base+16 : base+24]))
			rLen := binary.LittleEndian.Uint32(regBuf[base+24 : base+28])
			rReq := binary.LittleEndian.Uint32(regBuf[base+28 : base+32])

			if end := rOff + int64(rLen); end > minDataOff {
				minDataOff = end
			}
			switch g {
			case guidRegionBAT:
				batOff = rOff
				batLen = rLen
			case guidRegionMetadata:
				metaOff = rOff
				metaLen = rLen
			default:
				if (rReq & 1) != 0 {
					closeOnErr()
					return nil, fmt.Errorf("vhdx: unknown required region %s in %q", formatWindowsGUID(g), path)
				}
			}
		}
		regFound = true
		break
	}
	if !regFound || batOff == 0 || metaOff == 0 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: missing BAT or Metadata region in %q", path)
	}

	// 4. Parse Metadata Table with strict IsRequired enforcement on unknown items.
	if metaLen < 65536 {
		metaLen = 65536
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
			if uint64(itemOff)+uint64(itemLen) > uint64(len(metaBuf)) {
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

	if blockSize == 0 || virtualSize == 0 || logicalSectorSize == 0 {
		closeOnErr()
		return nil, fmt.Errorf("vhdx: incomplete metadata (blockSize=%d virtualSize=%d sectorSize=%d)",
			blockSize, virtualSize, logicalSectorSize)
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

	chunkRatio := (uint64(1<<23) * uint64(logicalSectorSize)) / blockSize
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

	if rem := minDataOff % vhdxMiB; rem != 0 {
		minDataOff += vhdxMiB - rem
	}
	fileEnd := fileSize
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
	if err != nil && n < len(p) {
		// Allow reads into log-extended regions that were not yet truncated on disk during RO overlay.
		clear(p[n:])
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

// ensureWriteGUIDRotatedLocked rotates FileWriteGuid and DataWriteGuid once before the first
// user-visible modification after RW open ([MS-VHDX] §3.1.1). Subsequent writes pay zero cost.
func (d *Device) ensureWriteGUIDRotatedLocked() error {
	if d.writeGUIDRotated {
		return nil
	}
	fg, err := randomGUID()
	if err != nil {
		return err
	}
	dg, err := randomGUID()
	if err != nil {
		return err
	}
	copy(d.headerBuf[16:32], fg[:])
	copy(d.headerBuf[32:48], dg[:])
	d.fileWriteGUID = fg
	d.dataWriteGUID = dg
	if err := d.writeHeadersLocked(); err != nil {
		return err
	}
	d.writeGUIDRotated = true
	return nil
}

func (d *Device) payloadBATIndex(blockIdx uint64) uint64 {
	return blockIdx + (blockIdx / d.chunkRatio)
}

func (d *Device) ReadAt(p []byte, off int64) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if off < 0 || off+int64(len(p)) > d.virtualSize {
		return 0, fmt.Errorf("%w: vhdx read off=%d len=%d size=%d", blockdev.ErrOutOfBounds, off, len(p), d.virtualSize)
	}

	d.mu.RLock()
	defer d.mu.RUnlock()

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
		case batStateZero:
			clear(p[done : done+int(n)])
		case batStateNotPresent, batStateUndefined, batStateUnmapped:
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
	if off < 0 || off+int64(len(p)) > d.virtualSize {
		return 0, fmt.Errorf("%w: vhdx write off=%d len=%d size=%d", blockdev.ErrOutOfBounds, off, len(p), d.virtualSize)
	}

	d.mu.Lock()
	defer d.mu.Unlock()

	if err := d.ensureWriteGUIDRotatedLocked(); err != nil {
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
			allZero := true
			for _, b := range slice {
				if b != 0 {
					allZero = false
					break
				}
			}
			if allZero {
				done += int(n)
				continue
			}

			physBlkOff := d.fileEndOff
			newEnd := physBlkOff + int64(d.blockSize)
			if err := d.file.Truncate(newEnd); err != nil {
				return done, fmt.Errorf("vhdx: grow file for block %d: %w", blkIdx, err)
			}
			d.fileEndOff = newEnd
			if _, err := d.file.WriteAt(slice, physBlkOff+int64(inBlk)); err != nil {
				return done, err
			}
			newEntry := (uint64(physBlkOff/vhdxMiB) << 20) | batStateFullyPresent
			if err := d.writeBATEntryLocked(batIdx, newEntry); err != nil {
				return done, err
			}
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

func (d *Device) Size() int64     { return d.virtualSize }
func (d *Device) SectorSize() int { return d.sectorSize }
func (d *Device) ReadOnly() bool  { return d.readOnly }

func (d *Device) Sync() error {
	if d.readOnly {
		return nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.file.Sync()
}

func (d *Device) Discard(off, length int64) error {
	if d.readOnly {
		return blockdev.ErrReadOnly
	}
	if length <= 0 {
		return nil
	}
	if off < 0 || off+length > d.virtualSize {
		return fmt.Errorf("%w: vhdx discard off=%d len=%d size=%d", blockdev.ErrOutOfBounds, off, length, d.virtualSize)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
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
			if err := d.ensureWriteGUIDRotatedLocked(); err != nil {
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
	if d.parent != nil {
		if err := d.parent.Close(); err != nil {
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
