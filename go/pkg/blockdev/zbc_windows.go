//go:build windows

package blockdev

import (
	"fmt"
	"sync"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	// IOCTL_SCSI_PASS_THROUGH_DIRECT = CTL_CODE(IOCTL_SCSI_BASE=0x04, 0x0405, METHOD_BUFFERED=0, FILE_READ_ACCESS|FILE_WRITE_ACCESS=3)
	ioctlScsiPassThroughDirect = 0x0004D014

	scsiIoctlDataOut         uint8 = 0
	scsiIoctlDataIn          uint8 = 1
	scsiIoctlDataUnspecified uint8 = 2

	zbcSenseSize   = 64
	zbcDefaultTO   = 30 // seconds
	zbcMaxTransfer = 512 * 1024
)

// scsiPassThroughDirect mirrors Win32 SCSI_PASS_THROUGH_DIRECT (ntddscsi.h) on 64-bit Windows.
type scsiPassThroughDirect struct {
	Length             uint16
	ScsiStatus         uint8
	PathId             uint8
	TargetId           uint8
	Lun                uint8
	CdbLength          uint8
	SenseInfoLength    uint8
	DataIn             uint8
	_pad0              [3]uint8
	DataTransferLength uint32
	TimeOutValue       uint32
	_pad1              uint32 // 8-byte alignment for DataBuffer pointer on 64-bit Windows
	DataBuffer         uintptr
	SenseInfoOffset    uint32
	Cdb                [16]uint8
	_pad2              uint32 // trailing alignment to 56 bytes on 64-bit Windows
}

type scsiPassThroughDirectWithBuf struct {
	Sptd  scsiPassThroughDirect
	Sense [zbcSenseSize]uint8
}

// WindowsZbcDevice provides direct SCSI ZBC passthrough via IOCTL_SCSI_PASS_THROUGH_DIRECT
// for both Host-Managed SMR LUNs (\\.\ScsiN:path:target:lun) and Host-Aware SMR drives (\\.\PhysicalDriveN).
type WindowsZbcDevice struct {
	mu         sync.Mutex
	handle     windows.Handle
	addr       ScsiAddress
	hasAddr    bool
	size       int64
	sectorSize int
	readOnly   bool
	info       ZonedInfo
	vendor     string
	product    string
}

// OpenWindowsZbc opens a Windows SCSI ZBC device (\\.\ScsiN:path:target:lun or \\.\PhysicalDriveN)
// and probes its ZBC geometry via INQUIRY, VPD 0xB1/0xB6, READ CAPACITY(16), and REPORT ZONES.
func OpenWindowsZbc(path string, readOnly bool) (*WindowsZbcDevice, error) {
	addr, isScsi, err := ParseScsiAddressPath(path)
	if err != nil {
		return nil, err
	}
	openPath := path
	if isScsi {
		openPath = addr.PortPath
	}

	pathPtr, err := windows.UTF16PtrFromString(openPath)
	if err != nil {
		return nil, fmt.Errorf("blockdev zbc: invalid path %q: %w", path, err)
	}
	// IOCTL_SCSI_PASS_THROUGH_DIRECT requires GENERIC_READ | GENERIC_WRITE even for read-only SCSI commands.
	access := uint32(windows.GENERIC_READ | windows.GENERIC_WRITE)
	share := uint32(windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE)
	h, err := windows.CreateFile(pathPtr, access, share, nil, windows.OPEN_EXISTING, 0, 0)
	if err != nil {
		return nil, fmt.Errorf("blockdev zbc: CreateFile %q: %w", openPath, err)
	}

	dev := &WindowsZbcDevice{
		handle:   h,
		addr:     addr,
		hasAddr:  isScsi,
		readOnly: readOnly,
	}
	if err := dev.probeZbcGeometry(); err != nil {
		_ = windows.CloseHandle(h)
		dev.handle = windows.InvalidHandle
		return nil, err
	}
	return dev, nil
}

func (d *WindowsZbcDevice) execScsiLocked(op string, cdb []byte, dataIn uint8, dataBuf []byte) error {
	if d.handle == windows.InvalidHandle {
		return fmt.Errorf("blockdev zbc: device closed")
	}
	var req scsiPassThroughDirectWithBuf
	req.Sptd.Length = uint16(unsafe.Sizeof(req.Sptd))
	if d.hasAddr {
		req.Sptd.PathId = d.addr.PathID
		req.Sptd.TargetId = d.addr.TargetID
		req.Sptd.Lun = d.addr.Lun
	}
	req.Sptd.CdbLength = uint8(len(cdb))
	req.Sptd.SenseInfoLength = zbcSenseSize
	req.Sptd.DataIn = dataIn
	req.Sptd.DataTransferLength = uint32(len(dataBuf))
	req.Sptd.TimeOutValue = zbcDefaultTO
	req.Sptd.SenseInfoOffset = uint32(unsafe.Offsetof(req.Sense))
	if len(dataBuf) > 0 {
		req.Sptd.DataBuffer = uintptr(unsafe.Pointer(&dataBuf[0]))
	}
	copy(req.Sptd.Cdb[:], cdb)

	var returned uint32
	reqBytes := uint32(unsafe.Sizeof(req))
	err := windows.DeviceIoControl(
		d.handle,
		ioctlScsiPassThroughDirect,
		(*byte)(unsafe.Pointer(&req)),
		reqBytes,
		(*byte)(unsafe.Pointer(&req)),
		reqBytes,
		&returned,
		nil,
	)
	if err != nil {
		return fmt.Errorf("blockdev zbc: %s DeviceIoControl failed: %w", op, err)
	}
	return MapScsiSenseError(op, req.Sptd.ScsiStatus, req.Sense[:])
}

func (d *WindowsZbcDevice) probeZbcGeometry() error {
	d.mu.Lock()
	defer d.mu.Unlock()

	// 1. Standard INQUIRY
	inqBuf := make([]byte, 96)
	inqCDB := BuildInquiryCDB(uint16(len(inqBuf)))
	if err := d.execScsiLocked("INQUIRY", inqCDB[:], scsiIoctlDataIn, inqBuf); err != nil {
		return err
	}
	inq, err := ParseScsiInquiry(inqBuf)
	if err != nil {
		return err
	}
	d.vendor = inq.Vendor
	d.product = inq.Product

	model := ZonedModelNone
	if inq.PeripheralDeviceType == ScsiPdtHostManaged {
		model = ZonedModelHostManaged
	} else if inq.PeripheralDeviceType == ScsiPdtDirectAccess {
		vpdB1Buf := make([]byte, 64)
		vpdB1CDB := BuildInquiryVPDCDB(ScsiVpdBlockDeviceChars, uint16(len(vpdB1Buf)))
		if err := d.execScsiLocked("INQUIRY(VPD 0xB1)", vpdB1CDB[:], scsiIoctlDataIn, vpdB1Buf); err == nil {
			if b1, perr := ParseVpdB1(vpdB1Buf); perr == nil && b1.ZonedField == 0x01 {
				model = ZonedModelHostAware
			}
		}
	}
	if model == ZonedModelNone {
		return fmt.Errorf("%w: PDT=0x%02x vendor=%q product=%q is not a ZBC zoned device",
			ErrNotZoned, inq.PeripheralDeviceType, inq.Vendor, inq.Product)
	}

	// 2. VPD 0xB6 (Zoned Block Device Characteristics) — best-effort for max_open_zones
	var maxOpen uint32
	vpdB6Buf := make([]byte, 64)
	vpdB6CDB := BuildInquiryVPDCDB(ScsiVpdZonedBlockDeviceChars, uint16(len(vpdB6Buf)))
	if err := d.execScsiLocked("INQUIRY(VPD 0xB6)", vpdB6CDB[:], scsiIoctlDataIn, vpdB6Buf); err == nil {
		if b6, perr := ParseVpdB6(vpdB6Buf); perr == nil && b6.MaxOpenSWR != 0xFFFFFFFF {
			maxOpen = b6.MaxOpenSWR
		}
	}

	// 3. READ CAPACITY(16)
	rcBuf := make([]byte, 32)
	rcCDB := BuildReadCapacity16CDB(uint32(len(rcBuf)))
	if err := d.execScsiLocked("READ CAPACITY(16)", rcCDB[:], scsiIoctlDataIn, rcBuf); err != nil {
		return err
	}
	rc, err := ParseReadCapacity16(rcBuf)
	if err != nil {
		return err
	}
	d.sectorSize = int(rc.LogicalBlockLength)
	d.size = int64(rc.TotalBytes())

	// 4. REPORT ZONES (first zone to establish uniform zone size & count)
	rzBuf := make([]byte, ScsiReportZonesHeaderSize+ScsiReportZonesDescSize*64)
	rzCDB := BuildReportZonesCDB(0, uint32(len(rzBuf)), 0, true)
	if err := d.execScsiLocked("REPORT ZONES", rzCDB[:], scsiIoctlDataIn, rzBuf); err != nil {
		return err
	}
	rz, err := ParseReportZones(rzBuf, rc.LogicalBlockLength)
	if err != nil || len(rz.Zones) == 0 {
		return fmt.Errorf("blockdev zbc: REPORT ZONES returned no zones (err=%v)", err)
	}
	zoneSize := rz.Zones[0].Length
	if zoneSize == 0 || (zoneSize&(zoneSize-1)) != 0 {
		return fmt.Errorf("blockdev zbc: non-power-of-2 zone size %d", zoneSize)
	}
	nrZones := uint32(uint64(d.size) / zoneSize)
	if uint64(d.size)%zoneSize != 0 {
		nrZones++
	}

	d.info = ZonedInfo{
		Model:          model,
		ZoneSize:       zoneSize,
		NumZones:       nrZones,
		MaxOpenZones:   maxOpen,
		MaxActiveZones: 0,
		Emulated:       false,
	}
	return nil
}

func (d *WindowsZbcDevice) ZonedInfo() ZonedInfo { return d.info }
func (d *WindowsZbcDevice) Size() int64          { return d.size }
func (d *WindowsZbcDevice) SectorSize() int      { return d.sectorSize }
func (d *WindowsZbcDevice) ReadOnly() bool       { return d.readOnly }

func (d *WindowsZbcDevice) ReportZones(startByte uint64, maxZones uint32) ([]ZoneInfo, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if maxZones == 0 || maxZones > d.info.NumZones {
		maxZones = d.info.NumZones
	}
	var out []ZoneInfo
	curLBA := startByte / uint64(d.sectorSize)
	maxLBA := uint64(d.size) / uint64(d.sectorSize)
	const batchZones = 512
	buf := make([]byte, ScsiReportZonesHeaderSize+ScsiReportZonesDescSize*batchZones)

	for uint32(len(out)) < maxZones && curLBA < maxLBA {
		want := maxZones - uint32(len(out))
		if want > batchZones {
			want = batchZones
		}
		allocLen := uint32(ScsiReportZonesHeaderSize + ScsiReportZonesDescSize*want)
		cdb := BuildReportZonesCDB(curLBA, allocLen, 0, true)
		if err := d.execScsiLocked("REPORT ZONES", cdb[:], scsiIoctlDataIn, buf[:allocLen]); err != nil {
			return out, err
		}
		res, err := ParseReportZones(buf[:allocLen], uint32(d.sectorSize))
		if err != nil {
			return out, err
		}
		if len(res.Zones) == 0 {
			break
		}
		for _, z := range res.Zones {
			if uint32(len(out)) >= maxZones {
				break
			}
			out = append(out, z)
		}
		last := res.Zones[len(res.Zones)-1]
		curLBA = (last.Start + last.Length) / uint64(d.sectorSize)
	}
	return out, nil
}

func (d *WindowsZbcDevice) execZoneMgmt(op string, sa uint8, zoneStart uint64) error {
	if d.readOnly {
		return ErrReadOnly
	}
	if zoneStart%d.info.ZoneSize != 0 {
		return fmt.Errorf("%w: zone start 0x%x not aligned to zone size 0x%x", ErrZoneUnalignedWrite, zoneStart, d.info.ZoneSize)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	cdb := BuildZbcOutCDB(sa, zoneStart/uint64(d.sectorSize), false)
	return d.execScsiLocked(op, cdb[:], scsiIoctlDataUnspecified, nil)
}

func (d *WindowsZbcDevice) ResetZone(zoneStart uint64) error {
	return d.execZoneMgmt("RESET WRITE POINTER", ScsiSaResetWP, zoneStart)
}

func (d *WindowsZbcDevice) OpenZone(zoneStart uint64) error {
	return d.execZoneMgmt("OPEN ZONE", ScsiSaOpenZone, zoneStart)
}

func (d *WindowsZbcDevice) CloseZone(zoneStart uint64) error {
	return d.execZoneMgmt("CLOSE ZONE", ScsiSaCloseZone, zoneStart)
}

func (d *WindowsZbcDevice) FinishZone(zoneStart uint64) error {
	return d.execZoneMgmt("FINISH ZONE", ScsiSaFinishZone, zoneStart)
}

func (d *WindowsZbcDevice) ReadAt(p []byte, off int64) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if off < 0 || off+int64(len(p)) > d.size {
		return 0, fmt.Errorf("%w: read off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), d.size)
	}
	d.mu.Lock()
	defer d.mu.Unlock()

	ss := int64(d.sectorSize)
	alignedOff := (off / ss) * ss
	end := off + int64(len(p))
	alignedEnd := ((end + ss - 1) / ss) * ss
	totalAligned := alignedEnd - alignedOff

	bounce := allocAligned(int(min(totalAligned, int64(zbcMaxTransfer))), d.sectorSize)
	done := int64(0)
	for done < totalAligned {
		step := min(totalAligned-done, int64(len(bounce)))
		lba := uint64((alignedOff + done) / ss)
		blks := uint32(step / ss)
		cdb := BuildRead16CDB(lba, blks)
		if err := d.execScsiLocked("READ(16)", cdb[:], scsiIoctlDataIn, bounce[:step]); err != nil {
			return 0, err
		}
		chunkStart := alignedOff + done
		chunkEnd := chunkStart + step
		ovStart := max(chunkStart, off)
		ovEnd := min(chunkEnd, end)
		if ovEnd > ovStart {
			copy(p[ovStart-off:ovEnd-off], bounce[ovStart-chunkStart:ovEnd-chunkStart])
		}
		done += step
	}
	return len(p), nil
}

func (d *WindowsZbcDevice) WriteAt(p []byte, off int64) (int, error) {
	if d.readOnly {
		return 0, ErrReadOnly
	}
	if len(p) == 0 {
		return 0, nil
	}
	if off < 0 || off+int64(len(p)) > d.size {
		return 0, fmt.Errorf("%w: write off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), d.size)
	}
	ss := int64(d.sectorSize)
	if off%ss != 0 || int64(len(p))%ss != 0 {
		return 0, fmt.Errorf("%w: ZBC WRITE(16) off=%d len=%d not aligned to sector size %d", ErrZoneUnalignedWrite, off, len(p), ss)
	}
	d.mu.Lock()
	defer d.mu.Unlock()

	bounce := allocAligned(min(len(p), zbcMaxTransfer), d.sectorSize)
	done := 0
	for done < len(p) {
		step := min(len(p)-done, len(bounce))
		copy(bounce[:step], p[done:done+step])
		lba := uint64((off + int64(done)) / ss)
		blks := uint32(int64(step) / ss)
		cdb := BuildWrite16CDB(lba, blks, false)
		if err := d.execScsiLocked("WRITE(16)", cdb[:], scsiIoctlDataOut, bounce[:step]); err != nil {
			return done, err
		}
		done += step
	}
	return len(p), nil
}

func (d *WindowsZbcDevice) ZoneAppend(zoneStart uint64, data []byte) (uint64, error) {
	if d.readOnly {
		return 0, ErrReadOnly
	}
	zones, err := d.ReportZones(zoneStart, 1)
	if err != nil {
		return 0, err
	}
	if len(zones) == 0 || zones[0].Start != zoneStart {
		return 0, fmt.Errorf("%w: zone 0x%x not found", ErrOutOfBounds, zoneStart)
	}
	wp := zones[0].WritePointer
	if _, err := d.WriteAt(data, int64(wp)); err != nil {
		return 0, err
	}
	return wp, nil
}

func (d *WindowsZbcDevice) Sync() error {
	if d.readOnly {
		return nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	cdb := BuildSyncCache16CDB()
	return d.execScsiLocked("SYNCHRONIZE CACHE(16)", cdb[:], scsiIoctlDataUnspecified, nil)
}

func (d *WindowsZbcDevice) Discard(off, length int64) error {
	// ZBC SWR zones are reclaimed via ResetZone rather than sub-zone UNMAP.
	return nil
}

func (d *WindowsZbcDevice) Close() error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.handle == windows.InvalidHandle {
		return nil
	}
	err := windows.CloseHandle(d.handle)
	d.handle = windows.InvalidHandle
	return err
}
