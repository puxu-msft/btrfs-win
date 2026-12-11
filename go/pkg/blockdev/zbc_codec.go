package blockdev

import (
	"encoding/binary"
	"fmt"
	"strconv"
	"strings"
)

// T10 SCSI SPC-5 / SBC-4 / ZBC-2 opcodes and service actions.
const (
	ScsiOpInquiry         uint8 = 0x12
	ScsiOpRead16          uint8 = 0x88
	ScsiOpWrite16         uint8 = 0x8A
	ScsiOpSyncCache16     uint8 = 0x91
	ScsiOpZbcOut          uint8 = 0x94
	ScsiOpZbcIn           uint8 = 0x95
	ScsiOpServiceActionIn uint8 = 0x9E

	ScsiSaReadCapacity16 uint8 = 0x10
	ScsiSaReportZones    uint8 = 0x00
	ScsiSaCloseZone      uint8 = 0x01
	ScsiSaFinishZone     uint8 = 0x02
	ScsiSaOpenZone       uint8 = 0x03
	ScsiSaResetWP        uint8 = 0x04

	ScsiVpdBlockDeviceChars      uint8 = 0xB1
	ScsiVpdZonedBlockDeviceChars uint8 = 0xB6

	ScsiPdtDirectAccess uint8 = 0x00
	ScsiPdtHostManaged  uint8 = 0x14

	ScsiStatusGood           uint8 = 0x00
	ScsiStatusCheckCondition uint8 = 0x02

	ScsiReportZonesHeaderSize = 64
	ScsiReportZonesDescSize   = 64
)

// ScsiAddress identifies a LUN addressed through a Windows SCSI miniport (\\.\ScsiN:path:target:lun).
type ScsiAddress struct {
	PortPath string // e.g. \\.\Scsi2:
	PathID   uint8
	TargetID uint8
	Lun      uint8
}

// ParseScsiAddressPath parses \\.\ScsiN:path:target:lun (case-insensitive prefix).
// Returns ok=false for non-SCSI paths such as \\.\PhysicalDrive0 or regular files.
func ParseScsiAddressPath(path string) (ScsiAddress, bool, error) {
	if !strings.HasPrefix(path, `\\.\`) {
		return ScsiAddress{}, false, nil
	}
	rest := path[4:]
	if len(rest) < 5 || !strings.EqualFold(rest[:4], "scsi") {
		return ScsiAddress{}, false, nil
	}
	parts := strings.Split(rest, ":")
	if len(parts) != 4 {
		return ScsiAddress{}, true, fmt.Errorf("blockdev zbc: invalid SCSI path %q (expected \\\\.\\ScsiN:path:target:lun)", path)
	}
	if _, err := strconv.ParseUint(parts[0][4:], 10, 16); err != nil {
		return ScsiAddress{}, true, fmt.Errorf("blockdev zbc: invalid SCSI port %q in %q", parts[0], path)
	}
	pID, err := strconv.ParseUint(parts[1], 10, 8)
	if err != nil {
		return ScsiAddress{}, true, fmt.Errorf("blockdev zbc: invalid SCSI path ID %q in %q", parts[1], path)
	}
	tID, err := strconv.ParseUint(parts[2], 10, 8)
	if err != nil {
		return ScsiAddress{}, true, fmt.Errorf("blockdev zbc: invalid SCSI target ID %q in %q", parts[2], path)
	}
	lun, err := strconv.ParseUint(parts[3], 10, 8)
	if err != nil {
		return ScsiAddress{}, true, fmt.Errorf("blockdev zbc: invalid SCSI LUN %q in %q", parts[3], path)
	}
	return ScsiAddress{
		PortPath: `\\.\` + parts[0] + `:`,
		PathID:   uint8(pID),
		TargetID: uint8(tID),
		Lun:      uint8(lun),
	}, true, nil
}

// IsScsiAddressPath reports whether path starts with \\.\Scsi...
func IsScsiAddressPath(path string) bool {
	if !strings.HasPrefix(path, `\\.\`) {
		return false
	}
	rest := path[4:]
	return len(rest) >= 5 && strings.EqualFold(rest[:4], "scsi")
}

// --- SCSI CDB Encoders ---

func BuildInquiryCDB(allocLen uint16) [6]byte {
	var cdb [6]byte
	cdb[0] = ScsiOpInquiry
	binary.BigEndian.PutUint16(cdb[3:5], allocLen)
	return cdb
}

func BuildInquiryVPDCDB(pageCode uint8, allocLen uint16) [6]byte {
	var cdb [6]byte
	cdb[0] = ScsiOpInquiry
	cdb[1] = 0x01 // EVPD=1
	cdb[2] = pageCode
	binary.BigEndian.PutUint16(cdb[3:5], allocLen)
	return cdb
}

func BuildReadCapacity16CDB(allocLen uint32) [16]byte {
	var cdb [16]byte
	cdb[0] = ScsiOpServiceActionIn
	cdb[1] = ScsiSaReadCapacity16
	binary.BigEndian.PutUint32(cdb[10:14], allocLen)
	return cdb
}

func BuildReportZonesCDB(startLBA uint64, allocLen uint32, reportingOptions uint8, partial bool) [16]byte {
	var cdb [16]byte
	cdb[0] = ScsiOpZbcIn
	cdb[1] = ScsiSaReportZones
	binary.BigEndian.PutUint64(cdb[2:10], startLBA)
	binary.BigEndian.PutUint32(cdb[10:14], allocLen)
	opt := reportingOptions & 0x3F
	if partial {
		opt |= 0x80
	}
	cdb[14] = opt
	return cdb
}

func BuildZbcOutCDB(serviceAction uint8, zoneStartLBA uint64, all bool) [16]byte {
	var cdb [16]byte
	cdb[0] = ScsiOpZbcOut
	cdb[1] = serviceAction & 0x1F
	binary.BigEndian.PutUint64(cdb[2:10], zoneStartLBA)
	if all {
		cdb[14] = 0x01
	}
	return cdb
}

func BuildOpenZoneCDB(zoneStartLBA uint64, all bool) [16]byte {
	return BuildZbcOutCDB(ScsiSaOpenZone, zoneStartLBA, all)
}

func BuildCloseZoneCDB(zoneStartLBA uint64, all bool) [16]byte {
	return BuildZbcOutCDB(ScsiSaCloseZone, zoneStartLBA, all)
}

func BuildFinishZoneCDB(zoneStartLBA uint64, all bool) [16]byte {
	return BuildZbcOutCDB(ScsiSaFinishZone, zoneStartLBA, all)
}

func BuildResetWritePointerCDB(zoneStartLBA uint64, all bool) [16]byte {
	return BuildZbcOutCDB(ScsiSaResetWP, zoneStartLBA, all)
}

func BuildRead16CDB(lba uint64, numBlocks uint32) [16]byte {
	var cdb [16]byte
	cdb[0] = ScsiOpRead16
	binary.BigEndian.PutUint64(cdb[2:10], lba)
	binary.BigEndian.PutUint32(cdb[10:14], numBlocks)
	return cdb
}

func BuildWrite16CDB(lba uint64, numBlocks uint32, fua bool) [16]byte {
	var cdb [16]byte
	cdb[0] = ScsiOpWrite16
	if fua {
		cdb[1] = 0x08
	}
	binary.BigEndian.PutUint64(cdb[2:10], lba)
	binary.BigEndian.PutUint32(cdb[10:14], numBlocks)
	return cdb
}

func BuildSyncCache16CDB() [16]byte {
	var cdb [16]byte
	cdb[0] = ScsiOpSyncCache16
	return cdb
}

// --- SCSI Response Decoders ---

type ScsiInquiryData struct {
	PeripheralDeviceType uint8
	Vendor               string
	Product              string
	Revision             string
}

func ParseScsiInquiry(buf []byte) (ScsiInquiryData, error) {
	if len(buf) < 36 {
		return ScsiInquiryData{}, fmt.Errorf("blockdev zbc: short INQUIRY response (%d < 36)", len(buf))
	}
	return ScsiInquiryData{
		PeripheralDeviceType: buf[0] & 0x1F,
		Vendor:               strings.TrimSpace(string(buf[8:16])),
		Product:              strings.TrimSpace(string(buf[16:32])),
		Revision:             strings.TrimSpace(string(buf[32:36])),
	}, nil
}

// ScsiVpdB1 holds decoded VPD page 0xB1 (Block Device Characteristics).
type ScsiVpdB1 struct {
	ZonedField uint8 // 0=not reported, 1=host-aware, 2=device-managed
}

func ParseVpdB1(buf []byte) (ScsiVpdB1, error) {
	if len(buf) < 12 {
		return ScsiVpdB1{}, fmt.Errorf("blockdev zbc: short VPD 0xB1 response (%d < 12)", len(buf))
	}
	if buf[1] != ScsiVpdBlockDeviceChars {
		return ScsiVpdB1{}, fmt.Errorf("blockdev zbc: unexpected VPD page 0x%02x (want 0xB1)", buf[1])
	}
	return ScsiVpdB1{
		ZonedField: (buf[8] >> 4) & 0x03,
	}, nil
}

// ScsiVpdB6 holds decoded VPD page 0xB6 (Zoned Block Device Characteristics).
type ScsiVpdB6 struct {
	URSWRZ             bool
	OptimalOpenSWP     uint32
	OptimalNonSeqSWP   uint32
	MaxOpenSWR         uint32 // 0xFFFFFFFF means unlimited
}

func ParseVpdB6(buf []byte) (ScsiVpdB6, error) {
	if len(buf) < 20 {
		return ScsiVpdB6{}, fmt.Errorf("blockdev zbc: short VPD 0xB6 response (%d < 20)", len(buf))
	}
	if buf[1] != ScsiVpdZonedBlockDeviceChars {
		return ScsiVpdB6{}, fmt.Errorf("blockdev zbc: unexpected VPD page 0x%02x (want 0xB6)", buf[1])
	}
	return ScsiVpdB6{
		URSWRZ:           (buf[4] & 0x01) != 0,
		OptimalOpenSWP:   binary.BigEndian.Uint32(buf[8:12]),
		OptimalNonSeqSWP: binary.BigEndian.Uint32(buf[12:16]),
		MaxOpenSWR:       binary.BigEndian.Uint32(buf[16:20]),
	}, nil
}

// ScsiReadCapacity16 holds decoded READ CAPACITY(16) fields.
type ScsiReadCapacity16 struct {
	LastLBA            uint64
	LogicalBlockLength uint32
	RCBasis            uint8
}

func (rc ScsiReadCapacity16) TotalBytes() uint64 {
	return (rc.LastLBA + 1) * uint64(rc.LogicalBlockLength)
}

func ParseReadCapacity16(buf []byte) (ScsiReadCapacity16, error) {
	if len(buf) < 16 {
		return ScsiReadCapacity16{}, fmt.Errorf("blockdev zbc: short READ CAPACITY(16) response (%d < 16)", len(buf))
	}
	lbl := binary.BigEndian.Uint32(buf[8:12])
	if lbl < 512 || (lbl&(lbl-1)) != 0 {
		return ScsiReadCapacity16{}, fmt.Errorf("blockdev zbc: invalid logical block length %d", lbl)
	}
	return ScsiReadCapacity16{
		LastLBA:            binary.BigEndian.Uint64(buf[0:8]),
		LogicalBlockLength: lbl,
		RCBasis:            (buf[12] >> 4) & 0x03,
	}, nil
}

// ScsiReportZonesResult holds the decoded header and zone descriptors from REPORT ZONES.
type ScsiReportZonesResult struct {
	ZoneListLength uint32
	Same           uint8
	MaximumLBA     uint64
	Zones          []ZoneInfo
}

func ParseReportZones(buf []byte, logicalBlockBytes uint32) (ScsiReportZonesResult, error) {
	if len(buf) < ScsiReportZonesHeaderSize {
		return ScsiReportZonesResult{}, fmt.Errorf("blockdev zbc: short REPORT ZONES header (%d < 64)", len(buf))
	}
	if logicalBlockBytes == 0 {
		return ScsiReportZonesResult{}, fmt.Errorf("blockdev zbc: zero logical block length")
	}
	listLen := binary.BigEndian.Uint32(buf[0:4])
	same := buf[4] & 0x0F
	maxLBA := binary.BigEndian.Uint64(buf[8:16])

	avail := len(buf) - ScsiReportZonesHeaderSize
	if int(listLen) < avail {
		avail = int(listLen)
	}
	nrDescs := avail / ScsiReportZonesDescSize
	zones := make([]ZoneInfo, nrDescs)
	blk := uint64(logicalBlockBytes)
	for i := 0; i < nrDescs; i++ {
		desc := buf[ScsiReportZonesHeaderSize+i*ScsiReportZonesDescSize : ScsiReportZonesHeaderSize+(i+1)*ScsiReportZonesDescSize]
		zt := ZoneType(desc[0] & 0x0F)
		zc := ZoneCondition((desc[1] >> 4) & 0x0F)
		zLenLBA := binary.BigEndian.Uint64(desc[8:16])
		zStartLBA := binary.BigEndian.Uint64(desc[16:24])
		zWpLBA := binary.BigEndian.Uint64(desc[24:32])

		start := zStartLBA * blk
		length := zLenLBA * blk
		wp := zWpLBA * blk
		if zt == ZoneTypeConventional {
			wp = start + length
		} else if zc == ZoneCondFull {
			wp = start + length
		}
		zones[i] = ZoneInfo{
			Start:        start,
			Length:       length,
			Capacity:     length,
			WritePointer: wp,
			Type:         zt,
			Condition:    zc,
		}
	}
	return ScsiReportZonesResult{
		ZoneListLength: listLen,
		Same:           same,
		MaximumLBA:     maxLBA,
		Zones:          zones,
	}, nil
}

// --- SCSI Sense Decoder ---

type ScsiSense struct {
	ResponseCode uint8
	SenseKey     uint8
	ASC          uint8
	ASCQ         uint8
}

func (s ScsiSense) String() string {
	return fmt.Sprintf("SK=0x%02x ASC=0x%02x ASCQ=0x%02x", s.SenseKey, s.ASC, s.ASCQ)
}

// ParseScsiSense decodes both Fixed (0x70/0x71) and Descriptor (0x72/0x73) SCSI sense buffers.
func ParseScsiSense(buf []byte) (ScsiSense, bool) {
	if len(buf) < 4 {
		return ScsiSense{}, false
	}
	code := buf[0] & 0x7F
	switch code {
	case 0x70, 0x71: // Fixed format
		if len(buf) < 14 {
			return ScsiSense{}, false
		}
		return ScsiSense{
			ResponseCode: code,
			SenseKey:     buf[2] & 0x0F,
			ASC:          buf[12],
			ASCQ:         buf[13],
		}, true
	case 0x72, 0x73: // Descriptor format
		return ScsiSense{
			ResponseCode: code,
			SenseKey:     buf[1] & 0x0F,
			ASC:          buf[2],
			ASCQ:         buf[3],
		}, true
	default:
		return ScsiSense{}, false
	}
}

// MapScsiSenseError maps SCSI Check Condition status + sense data to typed blockdev ZBC errors.
func MapScsiSenseError(op string, scsiStatus uint8, senseBuf []byte) error {
	if scsiStatus == ScsiStatusGood {
		return nil
	}
	s, ok := ParseScsiSense(senseBuf)
	if !ok {
		return fmt.Errorf("blockdev zbc: %s failed with SCSI status 0x%02x", op, scsiStatus)
	}
	if s.SenseKey == 0x05 { // ILLEGAL REQUEST
		switch {
		case s.ASC == 0x21 && s.ASCQ == 0x04:
			return fmt.Errorf("%w: %s (%s UNALIGNED WRITE COMMAND)", ErrZoneUnalignedWrite, op, s)
		case s.ASC == 0x21 && s.ASCQ == 0x05:
			return fmt.Errorf("%w: %s (%s WRITE BOUNDARY VIOLATION)", ErrZoneBoundaryViolation, op, s)
		case s.ASC == 0x21 && s.ASCQ == 0x06:
			return fmt.Errorf("%w: %s (%s ATTEMPT TO READ INVALID DATA)", ErrZoneReadOnlyOrOffline, op, s)
		case s.ASC == 0x55 && s.ASCQ == 0x0E:
			return fmt.Errorf("%w: %s (%s INSUFFICIENT ZONE RESOURCES)", ErrZoneResourceLimit, op, s)
		}
	}
	if s.SenseKey == 0x07 && s.ASC == 0x27 { // DATA PROTECT / WRITE PROTECTED
		return fmt.Errorf("%w: %s (%s WRITE PROTECTED)", ErrZoneReadOnlyOrOffline, op, s)
	}
	return fmt.Errorf("blockdev zbc: %s failed: SCSI status=0x%02x %s", op, scsiStatus, s)
}
