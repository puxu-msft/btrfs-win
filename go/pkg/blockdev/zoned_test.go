package blockdev

import (
	"bytes"
	"encoding/binary"
	"errors"
	"path/filepath"
	"testing"
)

func TestEmulatedZonedStrictHardwareSemantics(t *testing.T) {
	const (
		zoneSize   = 64 * 1024
		sectorSize = 4096
		numZones   = 6
		totalBytes = zoneSize * numZones
	)
	dir := t.TempDir()
	imgPath := filepath.Join(dir, "hmsmr.img")
	dev, err := CreateEmulatedZoned(imgPath, totalBytes, EmulatedZonedOptions{
		Model:          ZonedModelHostManaged,
		ZoneSize:       zoneSize,
		SectorSize:     sectorSize,
		ConvZones:      1, // zone 0 conventional, zones 1..5 SWR
		MaxOpenZones:   2,
		MaxActiveZones: 3,
	})
	if err != nil {
		t.Fatalf("CreateEmulatedZoned: %v", err)
	}

	// 1. Conventional zone 0 permits random writes anywhere inside zone 0.
	buf4k := bytes.Repeat([]byte{0xAB}, sectorSize)
	if _, err := dev.WriteAt(buf4k, 16*1024); err != nil {
		t.Fatalf("conv random write failed: %v", err)
	}
	if _, err := dev.WriteAt(buf4k, 0); err != nil {
		t.Fatalf("conv write at 0 failed: %v", err)
	}
	// Straddling from conventional zone 0 into SWR zone 1 must fail.
	buf8k := make([]byte, 8192)
	if _, err := dev.WriteAt(buf8k, zoneSize-sectorSize); !errors.Is(err, ErrZoneBoundaryViolation) {
		t.Fatalf("expected ErrZoneBoundaryViolation straddling conv->swr, got %v", err)
	}

	// 2. SWR zone 1 strict write-pointer checks:
	z1 := int64(zoneSize)
	// Unaligned offset
	if _, err := dev.WriteAt(buf4k, z1+512); !errors.Is(err, ErrZoneUnalignedWrite) {
		t.Fatalf("expected ErrZoneUnalignedWrite for unaligned offset, got %v", err)
	}
	// Unaligned length
	if _, err := dev.WriteAt(make([]byte, 512), z1); !errors.Is(err, ErrZoneUnalignedWrite) {
		t.Fatalf("expected ErrZoneUnalignedWrite for unaligned length, got %v", err)
	}
	// Offset != WP (1 sector ahead!)
	if _, err := dev.WriteAt(buf4k, z1+sectorSize); !errors.Is(err, ErrZoneUnalignedWrite) {
		t.Fatalf("expected ErrZoneUnalignedWrite for off != wp, got %v", err)
	}
	// Valid sequential write at wp
	p1 := bytes.Repeat([]byte{0x11}, sectorSize)
	if _, err := dev.WriteAt(p1, z1); err != nil {
		t.Fatalf("valid write at z1 wp failed: %v", err)
	}
	// Re-writing behind WP must fail immediately!
	if _, err := dev.WriteAt(p1, z1); !errors.Is(err, ErrZoneUnalignedWrite) {
		t.Fatalf("expected ErrZoneUnalignedWrite overwriting behind wp, got %v", err)
	}

	// 3. URSWRZ: reading spanning written + unwritten beyond WP returns written data + zeroes.
	rd := bytes.Repeat([]byte{0xFF}, 8192)
	if _, err := dev.ReadAt(rd, z1); err != nil {
		t.Fatalf("ReadAt URSWRZ failed: %v", err)
	}
	if !bytes.Equal(rd[:sectorSize], p1) {
		t.Fatalf("written portion mismatch")
	}
	if !bytes.Equal(rd[sectorSize:], make([]byte, sectorSize)) {
		t.Fatalf("unwritten portion beyond wp was not zero-filled")
	}

	// 4. ZoneAppend atomically writes at wp and returns actual offset.
	p2 := bytes.Repeat([]byte{0x22}, sectorSize)
	writtenOff, err := dev.ZoneAppend(uint64(z1), p2)
	if err != nil {
		t.Fatalf("ZoneAppend failed: %v", err)
	}
	if writtenOff != uint64(z1+sectorSize) {
		t.Fatalf("ZoneAppend off=0x%x want 0x%x", writtenOff, z1+sectorSize)
	}

	// 5. MaxOpenZones = 2 enforcement: zone 1 is already open; open zone 2 -> OK; zone 3 -> ErrZoneResourceLimit!
	z2 := uint64(2 * zoneSize)
	z3 := uint64(3 * zoneSize)
	z4 := uint64(4 * zoneSize)
	if _, err := dev.WriteAt(p1, int64(z2)); err != nil {
		t.Fatalf("write z2 failed: %v", err)
	}
	if _, err := dev.WriteAt(p1, int64(z3)); !errors.Is(err, ErrZoneResourceLimit) {
		t.Fatalf("expected ErrZoneResourceLimit opening 3rd zone (MaxOpen=2), got %v", err)
	}
	// Close zone 2 -> frees an open slot, now zone 3 succeeds (active count becomes 3 == MaxActiveZones).
	if err := dev.CloseZone(z2); err != nil {
		t.Fatalf("CloseZone z2: %v", err)
	}
	if _, err := dev.WriteAt(p1, int64(z3)); err != nil {
		t.Fatalf("write z3 after CloseZone z2 failed: %v", err)
	}
	// Close zone 3 -> open=1 (z1), active=3 (z1,z2,z3). Opening z4 must fail MaxActiveZones=3!
	if err := dev.CloseZone(z3); err != nil {
		t.Fatalf("CloseZone z3: %v", err)
	}
	if err := dev.OpenZone(z4); !errors.Is(err, ErrZoneResourceLimit) {
		t.Fatalf("expected ErrZoneResourceLimit for MaxActiveZones=3, got %v", err)
	}
	// FinishZone z3 -> transitions to Full (releases active slot!) and rejects writes!
	if err := dev.FinishZone(z3); err != nil {
		t.Fatalf("FinishZone z3: %v", err)
	}
	if _, err := dev.WriteAt(p1, int64(z3)); !errors.Is(err, ErrZoneReadOnlyOrOffline) {
		t.Fatalf("expected ErrZoneReadOnlyOrOffline writing full z3, got %v", err)
	}
	// Now z4 can open and write!
	if _, err := dev.WriteAt(p1, int64(z4)); err != nil {
		t.Fatalf("write z4 after FinishZone z3 failed: %v", err)
	}

	// 6. Cross-zone write boundary violation on SWR zone 4.
	big := make([]byte, zoneSize)
	if _, err := dev.WriteAt(big, int64(z4+sectorSize)); !errors.Is(err, ErrZoneBoundaryViolation) {
		t.Fatalf("expected ErrZoneBoundaryViolation crossing end of z4, got %v", err)
	}

	// 7. ResetZone clears WP to Start and zeroes data.
	if err := dev.ResetZone(uint64(z1)); err != nil {
		t.Fatalf("ResetZone z1: %v", err)
	}
	zrep, err := dev.ReportZones(uint64(z1), 1)
	if err != nil || len(zrep) != 1 || zrep[0].Condition != ZoneCondEmpty || zrep[0].WritePointer != uint64(z1) {
		t.Fatalf("unexpected z1 state after ResetZone: %+v err=%v", zrep, err)
	}
	rdZero := bytes.Repeat([]byte{0xEE}, sectorSize)
	if _, err := dev.ReadAt(rdZero, z1); err != nil {
		t.Fatalf("ReadAt after ResetZone: %v", err)
	}
	if !bytes.Equal(rdZero, make([]byte, sectorSize)) {
		t.Fatalf("expected zeroes after ResetZone")
	}

	// 8. Persistence across Close -> blockdev.Open auto-detect via <path>.zoned.json sidecar!
	if err := dev.Sync(); err != nil {
		t.Fatalf("Sync: %v", err)
	}
	if err := dev.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	reopened, err := Open(imgPath, false)
	if err != nil {
		t.Fatalf("Open(imgPath) auto-sidecar: %v", err)
	}
	defer reopened.Close()
	zd, ok := AsZoned(reopened)
	if !ok {
		t.Fatalf("reopened device did not auto-detect as ZonedDevice")
	}
	allZones, err := zd.ReportZones(0, 0)
	if err != nil || len(allZones) != numZones {
		t.Fatalf("ReportZones after reopen: len=%d err=%v", len(allZones), err)
	}
	if allZones[0].Type != ZoneTypeConventional || allZones[1].Condition != ZoneCondEmpty ||
		allZones[2].Condition != ZoneCondClosed || allZones[3].Condition != ZoneCondFull ||
		allZones[4].WritePointer != z4+sectorSize {
		t.Fatalf("zone state mismatch after reopen: %+v", allZones)
	}
	// Verify write-pointer enforcement persists after reopen!
	if _, err := reopened.WriteAt(p1, int64(z4)); !errors.Is(err, ErrZoneUnalignedWrite) {
		t.Fatalf("expected ErrZoneUnalignedWrite after reopen, got %v", err)
	}
}

func TestScsiZbcCodecRoundTrips(t *testing.T) {
	// 1. Path parser
	addr, ok, err := ParseScsiAddressPath(`\\.\Scsi2:0:1:3`)
	if err != nil || !ok || addr.PortPath != `\\.\Scsi2:` || addr.PathID != 0 || addr.TargetID != 1 || addr.Lun != 3 {
		t.Fatalf("ParseScsiAddressPath unexpected: %+v ok=%v err=%v", addr, ok, err)
	}
	if _, ok, err := ParseScsiAddressPath(`\\.\PhysicalDrive0`); err != nil || ok {
		t.Fatalf("PhysicalDrive0 should not parse as ScsiN:p:t:l: ok=%v err=%v", ok, err)
	}
	if _, ok, err := ParseScsiAddressPath(`\\.\Scsi2:bad`); err == nil || !ok {
		t.Fatalf("malformed Scsi path should return error: ok=%v err=%v", ok, err)
	}

	// 2. CDB byte-level verification
	inq := BuildInquiryCDB(96)
	if inq != [6]byte{0x12, 0x00, 0x00, 0x00, 96, 0x00} {
		t.Fatalf("INQUIRY CDB mismatch: %x", inq)
	}
	vpdB1 := BuildInquiryVPDCDB(0xB1, 64)
	if vpdB1 != [6]byte{0x12, 0x01, 0xB1, 0x00, 64, 0x00} {
		t.Fatalf("VPD B1 CDB mismatch: %x", vpdB1)
	}
	rc16 := BuildReadCapacity16CDB(32)
	if rc16[0] != 0x9E || rc16[1] != 0x10 || binary.BigEndian.Uint32(rc16[10:14]) != 32 {
		t.Fatalf("READ CAPACITY(16) CDB mismatch: %x", rc16)
	}
	rz := BuildReportZonesCDB(0x0000_0000_0008_0000, 4096, 0x01, true)
	if rz[0] != 0x95 || rz[1] != 0x00 ||
		binary.BigEndian.Uint64(rz[2:10]) != 0x80000 ||
		binary.BigEndian.Uint32(rz[10:14]) != 4096 ||
		rz[14] != 0x81 {
		t.Fatalf("REPORT ZONES CDB mismatch: %x", rz)
	}
	for _, tc := range []struct {
		name string
		cdb  [16]byte
		sa   uint8
	}{
		{"CLOSE", BuildCloseZoneCDB(0x1000, false), 0x01},
		{"FINISH", BuildFinishZoneCDB(0x1000, false), 0x02},
		{"OPEN", BuildOpenZoneCDB(0x1000, false), 0x03},
		{"RESET", BuildResetWritePointerCDB(0x1000, true), 0x04},
	} {
		if tc.cdb[0] != 0x94 || tc.cdb[1] != tc.sa || binary.BigEndian.Uint64(tc.cdb[2:10]) != 0x1000 {
			t.Fatalf("%s ZONE CDB mismatch: %x", tc.name, tc.cdb)
		}
	}
	if BuildResetWritePointerCDB(0, true)[14] != 0x01 {
		t.Fatalf("RESET ALL bit missing")
	}
	r16 := BuildRead16CDB(0x123456, 8)
	if r16[0] != 0x88 || binary.BigEndian.Uint64(r16[2:10]) != 0x123456 || binary.BigEndian.Uint32(r16[10:14]) != 8 {
		t.Fatalf("READ(16) CDB mismatch: %x", r16)
	}
	w16 := BuildWrite16CDB(0x123456, 8, true)
	if w16[0] != 0x8A || w16[1] != 0x08 || binary.BigEndian.Uint64(w16[2:10]) != 0x123456 || binary.BigEndian.Uint32(w16[10:14]) != 8 {
		t.Fatalf("WRITE(16) CDB mismatch: %x", w16)
	}

	// 3. Response decoding (INQUIRY, VPD 0xB1, VPD 0xB6, READ CAPACITY(16), REPORT ZONES)
	inqResp := make([]byte, 36)
	inqResp[0] = 0x14 // Host-Managed ZBC
	copy(inqResp[8:16], "HGST    ")
	copy(inqResp[16:32], "HSH721414AL4200 ")
	copy(inqResp[32:36], "A220")
	parsedInq, err := ParseScsiInquiry(inqResp)
	if err != nil || parsedInq.PeripheralDeviceType != ScsiPdtHostManaged || parsedInq.Vendor != "HGST" {
		t.Fatalf("ParseScsiInquiry failed: %+v err=%v", parsedInq, err)
	}

	b1Resp := make([]byte, 64)
	b1Resp[1] = 0xB1
	b1Resp[8] = 0x10 // ZONED = 01b (host-aware)
	parsedB1, err := ParseVpdB1(b1Resp)
	if err != nil || parsedB1.ZonedField != 1 {
		t.Fatalf("ParseVpdB1 failed: %+v err=%v", parsedB1, err)
	}

	b6Resp := make([]byte, 64)
	b6Resp[1] = 0xB6
	b6Resp[4] = 0x01 // URSWRZ=1
	binary.BigEndian.PutUint32(b6Resp[16:20], 128)
	parsedB6, err := ParseVpdB6(b6Resp)
	if err != nil || !parsedB6.URSWRZ || parsedB6.MaxOpenSWR != 128 {
		t.Fatalf("ParseVpdB6 failed: %+v err=%v", parsedB6, err)
	}

	rcResp := make([]byte, 32)
	binary.BigEndian.PutUint64(rcResp[0:8], 65535) // 65536 blocks * 4096 = 256 MiB
	binary.BigEndian.PutUint32(rcResp[8:12], 4096)
	parsedRC, err := ParseReadCapacity16(rcResp)
	if err != nil || parsedRC.TotalBytes() != 256*1024*1024 || parsedRC.LogicalBlockLength != 4096 {
		t.Fatalf("ParseReadCapacity16 failed: %+v err=%v", parsedRC, err)
	}

	rzResp := make([]byte, ScsiReportZonesHeaderSize+2*ScsiReportZonesDescSize)
	binary.BigEndian.PutUint32(rzResp[0:4], 2*ScsiReportZonesDescSize)
	rzResp[4] = 0x02 // SAME=2
	binary.BigEndian.PutUint64(rzResp[8:16], 65535)
	// Desc 0: Conventional, NotWP, start=0, len=4096 blocks (16 MiB)
	d0 := rzResp[64:128]
	d0[0] = 0x01
	d0[1] = 0x00
	binary.BigEndian.PutUint64(d0[8:16], 4096)
	binary.BigEndian.PutUint64(d0[16:24], 0)
	// Desc 1: SWR, ImpOpen (0x2), start=4096, len=4096, wp=4100 (16 MiB + 16 KiB)
	d1 := rzResp[128:192]
	d1[0] = 0x02
	d1[1] = 0x20
	binary.BigEndian.PutUint64(d1[8:16], 4096)
	binary.BigEndian.PutUint64(d1[16:24], 4096)
	binary.BigEndian.PutUint64(d1[24:32], 4100)
	parsedRZ, err := ParseReportZones(rzResp, 4096)
	if err != nil || len(parsedRZ.Zones) != 2 {
		t.Fatalf("ParseReportZones failed: %+v err=%v", parsedRZ, err)
	}
	if parsedRZ.Zones[0].Type != ZoneTypeConventional || parsedRZ.Zones[0].Length != 16*1024*1024 {
		t.Fatalf("zone 0 mismatch: %+v", parsedRZ.Zones[0])
	}
	if parsedRZ.Zones[1].Type != ZoneTypeSeqWriteRequired || parsedRZ.Zones[1].Condition != ZoneCondImplicitOpen ||
		parsedRZ.Zones[1].Start != 16*1024*1024 || parsedRZ.Zones[1].WritePointer != 16*1024*1024+16*1024 {
		t.Fatalf("zone 1 mismatch: %+v", parsedRZ.Zones[1])
	}

	// 4. SCSI Sense decoding & typed error mapping (Fixed + Descriptor format)
	fixedUnaligned := make([]byte, 18)
	fixedUnaligned[0] = 0x70
	fixedUnaligned[2] = 0x05 // ILLEGAL REQUEST
	fixedUnaligned[12] = 0x21
	fixedUnaligned[13] = 0x04 // UNALIGNED WRITE COMMAND
	if err := MapScsiSenseError("WRITE(16)", ScsiStatusCheckCondition, fixedUnaligned); !errors.Is(err, ErrZoneUnalignedWrite) {
		t.Fatalf("expected ErrZoneUnalignedWrite for fixed sense 05/21/04, got %v", err)
	}

	descResources := []byte{0x72, 0x05, 0x55, 0x0E} // INSUFFICIENT ZONE RESOURCES
	if err := MapScsiSenseError("OPEN ZONE", ScsiStatusCheckCondition, descResources); !errors.Is(err, ErrZoneResourceLimit) {
		t.Fatalf("expected ErrZoneResourceLimit for descriptor sense 05/55/0E, got %v", err)
	}

	descBoundary := []byte{0x72, 0x05, 0x21, 0x05}
	if err := MapScsiSenseError("WRITE(16)", ScsiStatusCheckCondition, descBoundary); !errors.Is(err, ErrZoneBoundaryViolation) {
		t.Fatalf("expected ErrZoneBoundaryViolation for descriptor sense 05/21/05, got %v", err)
	}

	descWP := []byte{0x72, 0x07, 0x27, 0x00}
	if err := MapScsiSenseError("WRITE(16)", ScsiStatusCheckCondition, descWP); !errors.Is(err, ErrZoneReadOnlyOrOffline) {
		t.Fatalf("expected ErrZoneReadOnlyOrOffline for descriptor sense 07/27/00, got %v", err)
	}
}
