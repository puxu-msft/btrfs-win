//go:build windows

package webui

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

type vsFixedFileInfo struct {
	Signature        uint32
	StrucVersion     uint32
	FileVersionMS    uint32
	FileVersionLS    uint32
	ProductVersionMS uint32
	ProductVersionLS uint32
}

const (
	ioctlVolumeGetVolumeDiskExtents = 0x00560000
	ioctlDiskGetPartitionInfoEx     = 0x00070048
	ioctlDiskGetDriveLayoutEx       = 0x00070050
	ioctlDiskGetLengthInfo          = 0x0007405C
	ioctlStorageQueryProperty       = 0x002D1400

	partitionStyleMBR = 0
	partitionStyleGPT = 1

	partitionInfoExSize   = 144
	driveLayoutHeaderSize = 48
)

// EFI System Partition GUID {C12A7328-F81F-11D2-BA4B-00A0C93EC93B} in Windows mixed-endian binary format.
var efiSystemPartitionGUID = [16]byte{
	0x28, 0x73, 0x2A, 0xC1,
	0x1F, 0xF8,
	0xD2, 0x11,
	0xBA, 0x4B,
	0x00, 0xA0, 0xC9, 0x3E, 0xC9, 0x3B,
}

var (
	modVersionDLL               = windows.NewLazySystemDLL("version.dll")
	procGetFileVersionInfoSizeW = modVersionDLL.NewProc("GetFileVersionInfoSizeW")
	procGetFileVersionInfoW     = modVersionDLL.NewProc("GetFileVersionInfoW")
	procVerQueryValueW          = modVersionDLL.NewProc("VerQueryValueW")
)

func detectWinFsp() (bool, string) {
	dllName := "winfsp-x64.dll"
	if runtime.GOARCH == "arm64" {
		dllName = "winfsp-a64.dll"
	}
	candidates := []string{}
	for _, spec := range []struct {
		subkey string
		access uint32
	}{
		{`SOFTWARE\WOW6432Node\WinFsp`, registry.QUERY_VALUE},
		{`SOFTWARE\WinFsp`, registry.QUERY_VALUE | registry.WOW64_32KEY},
		{`SOFTWARE\WinFsp`, registry.QUERY_VALUE},
	} {
		if k, err := registry.OpenKey(registry.LOCAL_MACHINE, spec.subkey, spec.access); err == nil {
			installDir, _, err := k.GetStringValue("InstallDir")
			_ = k.Close()
			if err == nil && installDir != "" {
				candidates = append(candidates, filepath.Join(installDir, "bin", dllName))
			}
		}
	}
	candidates = append(candidates,
		filepath.Join(`C:\Program Files (x86)\WinFsp\bin`, dllName),
		filepath.Join(`C:\Program Files\WinFsp\bin`, dllName),
	)

	var dllPath string
	for _, c := range candidates {
		if _, err := os.Stat(c); err == nil {
			dllPath = c
			break
		}
	}
	if dllPath == "" {
		if d, err := windows.LoadDLL(dllName); err == nil {
			_ = d.Release()
			return true, "installed"
		}
		return false, ""
	}
	ver := queryFileVersion(dllPath)
	if ver == "" {
		ver = "installed"
	}
	return true, ver
}

func queryFileVersion(dllPath string) string {
	pathPtr, err := windows.UTF16PtrFromString(dllPath)
	if err != nil {
		return ""
	}
	var handle uint32
	sz, _, _ := procGetFileVersionInfoSizeW.Call(uintptr(unsafe.Pointer(pathPtr)), uintptr(unsafe.Pointer(&handle)))
	if sz == 0 || sz > 4<<20 {
		return ""
	}
	buf := make([]byte, sz)
	r1, _, _ := procGetFileVersionInfoW.Call(
		uintptr(unsafe.Pointer(pathPtr)),
		0,
		uintptr(len(buf)),
		uintptr(unsafe.Pointer(&buf[0])),
	)
	if r1 == 0 {
		return ""
	}
	rootPtr, _ := windows.UTF16PtrFromString(`\`)
	var fixed *vsFixedFileInfo
	var fixedLen uint32
	r2, _, _ := procVerQueryValueW.Call(
		uintptr(unsafe.Pointer(&buf[0])),
		uintptr(unsafe.Pointer(rootPtr)),
		uintptr(unsafe.Pointer(&fixed)),
		uintptr(unsafe.Pointer(&fixedLen)),
	)
	if r2 == 0 || fixed == nil || fixedLen < 16 || fixed.Signature != 0xFEEF04BD {
		runtime.KeepAlive(buf)
		return ""
	}
	ms := fixed.FileVersionMS
	ls := fixed.FileVersionLS
	runtime.KeepAlive(buf)
	return fmt.Sprintf("%d.%d.%d.%d", ms>>16, ms&0xFFFF, ls>>16, ls&0xFFFF)
}

func enumerateFreeDriveLetters() []string {
	mask, err := windows.GetLogicalDrives()
	if err != nil {
		mask = 0
	}
	var free []string
	// Suggest from D:..Z: (skipping A:, B:, C:)
	for i := 3; i < 26; i++ {
		if mask&(1<<uint(i)) == 0 {
			free = append(free, fmt.Sprintf("%c:", 'A'+i))
		}
	}
	return free
}

type volumeExtentInfo struct {
	diskNumber   int
	partNumber   int
	offset       uint64
	length       uint64
	driveLetter  string
	fileSystem   string
	isSystemHint bool
}

func systemDriveLetter() string {
	sysDrive := strings.ToUpper(strings.TrimSpace(os.Getenv("SystemDrive")))
	if sysDrive == "" {
		return "C:"
	}
	if len(sysDrive) == 1 {
		return sysDrive + ":"
	}
	return sysDrive[:2]
}

func openDeviceHandle(path string, access uint32) (windows.Handle, error) {
	p, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return windows.InvalidHandle, err
	}
	return windows.CreateFile(
		p,
		access,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE,
		nil,
		windows.OPEN_EXISTING,
		0,
		0,
	)
}

func enumerateLogicalVolumes(sysDrive string) (byDisk map[int][]volumeExtentInfo, sysVolFS string, sysVolSize uint64) {
	byDisk = make(map[int][]volumeExtentInfo)
	mask, err := windows.GetLogicalDrives()
	if err != nil {
		return byDisk, "", 0
	}
	for i := 0; i < 26; i++ {
		if mask&(1<<uint(i)) == 0 {
			continue
		}
		drive := fmt.Sprintf("%c:", 'A'+i)
		rootPath := drive + `\`
		rootPtr, err := windows.UTF16PtrFromString(rootPath)
		if err != nil {
			continue
		}
		dtype := windows.GetDriveType(rootPtr)
		if dtype != windows.DRIVE_FIXED && dtype != windows.DRIVE_REMOVABLE {
			continue
		}

		var fsBuf [64]uint16
		var fsName string
		if err := windows.GetVolumeInformation(rootPtr, nil, 0, nil, nil, nil, &fsBuf[0], uint32(len(fsBuf))); err == nil {
			fsName = windows.UTF16ToString(fsBuf[:])
		}
		var totalBytes uint64
		_ = windows.GetDiskFreeSpaceEx(rootPtr, nil, &totalBytes, nil)

		isSys := strings.EqualFold(drive, sysDrive)
		if isSys {
			sysVolFS = fsName
			sysVolSize = totalBytes
		}

		h, err := openDeviceHandle(`\\.\`+drive, 0)
		if err != nil {
			continue
		}
		partNum, partSysHint := queryVolumePartitionInfo(h)
		extents := queryVolumeDiskExtents(h)
		_ = windows.CloseHandle(h)

		for _, ext := range extents {
			exLen := ext.length
			if exLen == 0 {
				exLen = totalBytes
			}
			byDisk[ext.diskNumber] = append(byDisk[ext.diskNumber], volumeExtentInfo{
				diskNumber:   ext.diskNumber,
				partNumber:   partNum,
				offset:       ext.offset,
				length:       exLen,
				driveLetter:  drive,
				fileSystem:   fsName,
				isSystemHint: isSys || partSysHint,
			})
		}
	}
	return byDisk, sysVolFS, sysVolSize
}

type rawDiskExtent struct {
	diskNumber int
	offset     uint64
	length     uint64
}

func queryVolumeDiskExtents(h windows.Handle) []rawDiskExtent {
	buf := make([]byte, 512)
	for attempt := 0; attempt < 4; attempt++ {
		var returned uint32
		err := windows.DeviceIoControl(
			h,
			ioctlVolumeGetVolumeDiskExtents,
			nil,
			0,
			&buf[0],
			uint32(len(buf)),
			&returned,
			nil,
		)
		if err == nil {
			if returned < 8 {
				return nil
			}
			count := int(binary.LittleEndian.Uint32(buf[0:4]))
			maxCount := int(returned-8) / 24
			if count > maxCount {
				count = maxCount
			}
			out := make([]rawDiskExtent, 0, count)
			for i := 0; i < count; i++ {
				base := 8 + i*24
				diskNum := int(binary.LittleEndian.Uint32(buf[base : base+4]))
				off := binary.LittleEndian.Uint64(buf[base+8 : base+16])
				length := binary.LittleEndian.Uint64(buf[base+16 : base+24])
				out = append(out, rawDiskExtent{diskNumber: diskNum, offset: off, length: length})
			}
			return out
		}
		if errors.Is(err, windows.ERROR_MORE_DATA) || errors.Is(err, windows.ERROR_INSUFFICIENT_BUFFER) {
			need := len(buf) * 2
			if len(buf) >= 4 {
				if cnt := int(binary.LittleEndian.Uint32(buf[0:4])); cnt > 0 && cnt <= 4096 {
					need = 8 + cnt*24
				}
			}
			if need <= len(buf) {
				need = len(buf) * 2
			}
			buf = make([]byte, need)
			continue
		}
		return nil
	}
	return nil
}

func queryVolumePartitionInfo(h windows.Handle) (partNumber int, isBootOrEFI bool) {
	var buf [partitionInfoExSize]byte
	var returned uint32
	if err := windows.DeviceIoControl(
		h,
		ioctlDiskGetPartitionInfoEx,
		nil,
		0,
		&buf[0],
		uint32(len(buf)),
		&returned,
		nil,
	); err != nil || returned < 48 {
		return 0, false
	}
	style := binary.LittleEndian.Uint32(buf[0:4])
	partNum := int(binary.LittleEndian.Uint32(buf[24:28]))
	if style == partitionStyleGPT && returned >= 48 && bytes.Equal(buf[32:48], efiSystemPartitionGUID[:]) {
		isBootOrEFI = true
	} else if style == partitionStyleMBR && buf[33] != 0 {
		isBootOrEFI = true
	}
	return partNum, isBootOrEFI
}

func storageBusTypeName(bus uint32) string {
	switch bus {
	case 1:
		return "SCSI"
	case 2:
		return "ATAPI"
	case 3:
		return "ATA"
	case 4:
		return "1394"
	case 5:
		return "SSA"
	case 6:
		return "Fibre Channel"
	case 7:
		return "USB"
	case 8:
		return "RAID"
	case 9:
		return "iSCSI"
	case 10:
		return "SAS"
	case 11:
		return "SATA"
	case 12:
		return "SD"
	case 13:
		return "MMC"
	case 14:
		return "Virtual"
	case 15:
		return "File Backed Virtual"
	case 16:
		return "Spaces"
	case 17:
		return "NVMe"
	case 18:
		return "SCM"
	case 19:
		return "UFS"
	default:
		return "Unknown"
	}
}

func readNullTermASCII(buf []byte, off uint32) string {
	if off == 0 || off == 0xFFFFFFFF || int(off) >= len(buf) {
		return ""
	}
	sub := buf[off:]
	if idx := bytes.IndexByte(sub, 0); idx >= 0 {
		sub = sub[:idx]
	}
	return strings.TrimSpace(string(sub))
}

func queryStorageDeviceProperty(h windows.Handle) (friendlyName, busType string) {
	var inBuf [12]byte // PropertyId=StorageDeviceProperty(0), QueryType=PropertyStandardQuery(0)
	outBuf := make([]byte, 1024)
	var returned uint32
	if err := windows.DeviceIoControl(
		h,
		ioctlStorageQueryProperty,
		&inBuf[0],
		uint32(len(inBuf)),
		&outBuf[0],
		uint32(len(outBuf)),
		&returned,
		nil,
	); err != nil || returned < 36 {
		return "", "Unknown"
	}
	data := outBuf[:returned]
	vendorOff := binary.LittleEndian.Uint32(data[12:16])
	productOff := binary.LittleEndian.Uint32(data[16:20])
	bus := binary.LittleEndian.Uint32(data[28:32])

	vendor := readNullTermASCII(data, vendorOff)
	product := readNullTermASCII(data, productOff)
	switch {
	case vendor != "" && product != "":
		if strings.HasPrefix(strings.ToLower(product), strings.ToLower(vendor)) {
			friendlyName = product
		} else {
			friendlyName = vendor + " " + product
		}
	case product != "":
		friendlyName = product
	default:
		friendlyName = vendor
	}
	return friendlyName, storageBusTypeName(bus)
}

func queryDiskLengthInfo(h windows.Handle) (uint64, bool) {
	var outBuf [8]byte
	var returned uint32
	if err := windows.DeviceIoControl(
		h,
		ioctlDiskGetLengthInfo,
		nil,
		0,
		&outBuf[0],
		uint32(len(outBuf)),
		&returned,
		nil,
	); err != nil || returned < 8 {
		return 0, false
	}
	return binary.LittleEndian.Uint64(outBuf[0:8]), true
}

func queryDriveLayoutEx(h windows.Handle, diskNum int, volExtents []volumeExtentInfo, sysDrive string) (parts []DiskPartition, isSys, isBoot, ok bool) {
	bufSize := 16 * 1024
	for attempt := 0; attempt < 6; attempt++ {
		buf := make([]byte, bufSize)
		var returned uint32
		err := windows.DeviceIoControl(
			h,
			ioctlDiskGetDriveLayoutEx,
			nil,
			0,
			&buf[0],
			uint32(len(buf)),
			&returned,
			nil,
		)
		if err != nil {
			if errors.Is(err, windows.ERROR_INSUFFICIENT_BUFFER) || errors.Is(err, windows.ERROR_MORE_DATA) {
				bufSize *= 2
				continue
			}
			return nil, false, false, false
		}
		if returned < driveLayoutHeaderSize {
			return nil, false, false, false
		}
		partCount := int(binary.LittleEndian.Uint32(buf[4:8]))
		maxEntries := int(returned-driveLayoutHeaderSize) / partitionInfoExSize
		if partCount > maxEntries {
			partCount = maxEntries
		}

		parts = make([]DiskPartition, 0, partCount)
		for i := 0; i < partCount; i++ {
			base := driveLayoutHeaderSize + i*partitionInfoExSize
			entry := buf[base : base+partitionInfoExSize]
			style := binary.LittleEndian.Uint32(entry[0:4])
			startOff := binary.LittleEndian.Uint64(entry[8:16])
			partLen := binary.LittleEndian.Uint64(entry[16:24])
			partNum := int(binary.LittleEndian.Uint32(entry[24:28]))

			if partLen == 0 {
				continue
			}
			if style == partitionStyleGPT && bytes.Equal(entry[32:48], efiSystemPartitionGUID[:]) {
				isSys = true
				isBoot = true
			} else if style == partitionStyleMBR && entry[33] != 0 {
				isSys = true
				isBoot = true
			}
			if partNum <= 0 {
				continue
			}

			var dl, fsName string
			for _, ve := range volExtents {
				if (ve.partNumber > 0 && ve.partNumber == partNum) ||
					(ve.offset == startOff && (ve.length == 0 || ve.length == partLen)) {
					dl = ve.driveLetter
					fsName = ve.fileSystem
					if ve.isSystemHint || strings.EqualFold(dl, sysDrive) {
						isSys = true
						isBoot = true
					}
					break
				}
			}

			parts = append(parts, DiskPartition{
				Number:      partNum,
				DevicePath:  fmt.Sprintf(`\\.\Harddisk%dPartition%d`, diskNum, partNum),
				DriveLetter: dl,
				FileSystem:  fsName,
				SizeBytes:   partLen,
				Offset:      startOff,
			})
		}
		sort.Slice(parts, func(i, j int) bool { return parts[i].Number < parts[j].Number })
		return parts, isSys, isBoot, true
	}
	return nil, false, false, false
}

func enumeratePhysicalDisksNative() (disks []PhysicalDisk, authoritativeDisks []PhysicalDisk, authoritative bool) {
	sysDrive := systemDriveLetter()
	volByDisk, sysVolFS, sysVolSize := enumerateLogicalVolumes(sysDrive)

	diskSet := make(map[int]struct{}, 32)
	for i := 0; i < 32; i++ {
		diskSet[i] = struct{}{}
	}
	for dn := range volByDisk {
		if dn >= 0 {
			diskSet[dn] = struct{}{}
		}
	}
	diskNums := make([]int, 0, len(diskSet))
	for dn := range diskSet {
		diskNums = append(diskNums, dn)
	}
	sort.Ints(diskNums)

	disks = make([]PhysicalDisk, 0, len(volByDisk)+4)
	authoritativeDisks = make([]PhysicalDisk, 0, len(volByDisk)+4)
	anySystemAuthoritative := false

	for _, dn := range diskNums {
		devPath := fmt.Sprintf(`\\.\PhysicalDrive%d`, dn)
		volExtents := volByDisk[dn]

		hasReadAccess := false
		h, err := openDeviceHandle(devPath, windows.GENERIC_READ)
		if err == nil {
			hasReadAccess = true
		} else if errors.Is(err, windows.ERROR_ACCESS_DENIED) {
			h, err = openDeviceHandle(devPath, 0)
		}
		if err != nil {
			// If logical volumes mapped onto this disk number, synthesize a non-authoritative entry.
			if len(volExtents) == 0 {
				continue
			}
			disks = append(disks, buildDiskFromVolumes(dn, devPath, "", "Unknown", volExtents, sysDrive))
			continue
		}

		friendlyName, busType := queryStorageDeviceProperty(h)
		var sizeBytes uint64
		var sizeOK bool
		var parts []DiskPartition
		var isSys, isBoot, layoutOK bool

		if hasReadAccess {
			sizeBytes, sizeOK = queryDiskLengthInfo(h)
			parts, isSys, isBoot, layoutOK = queryDriveLayoutEx(h, dn, volExtents, sysDrive)
		}
		_ = windows.CloseHandle(h)

		for _, ve := range volExtents {
			if ve.isSystemHint || strings.EqualFold(ve.driveLetter, sysDrive) {
				isSys = true
				isBoot = true
			}
		}

		if !layoutOK {
			d := buildDiskFromVolumes(dn, devPath, friendlyName, busType, volExtents, sysDrive)
			if sizeOK && sizeBytes > d.SizeBytes {
				d.SizeBytes = sizeBytes
			}
			if isSys {
				d.IsSystem = true
			}
			if isBoot {
				d.IsBoot = true
			}
			disks = append(disks, d)
			continue
		}

		if !sizeOK {
			for _, pt := range parts {
				if end := pt.Offset + pt.SizeBytes; end > sizeBytes {
					sizeBytes = end
				}
			}
		}
		if parts == nil {
			parts = []DiskPartition{}
		}
		disk := PhysicalDisk{
			Number:       dn,
			DevicePath:   devPath,
			FriendlyName: friendlyName,
			BusType:      busType,
			SizeBytes:    sizeBytes,
			IsSystem:     isSys,
			IsBoot:       isBoot,
			Partitions:   parts,
		}
		disks = append(disks, disk)
		authoritativeDisks = append(authoritativeDisks, disk)
		if isSys || isBoot {
			anySystemAuthoritative = true
		}
	}

	// Fallback if restricted sandbox blocked all disk handles: still surface system volume safely.
	if len(disks) == 0 {
		disks = append(disks, PhysicalDisk{
			Number:       0,
			DevicePath:   `\\.\PhysicalDrive0`,
			FriendlyName: "Windows System Disk",
			BusType:      "Unknown",
			SizeBytes:    sysVolSize,
			IsSystem:     true,
			IsBoot:       true,
			Partitions: []DiskPartition{{
				Number:      1,
				DevicePath:  `\\.\Harddisk0Partition1`,
				DriveLetter: sysDrive,
				FileSystem:  sysVolFS,
				SizeBytes:   sysVolSize,
				Offset:      0,
			}},
		})
	}

	return disks, authoritativeDisks, anySystemAuthoritative && len(authoritativeDisks) > 0
}

func buildDiskFromVolumes(dn int, devPath, friendlyName, busType string, volExtents []volumeExtentInfo, sysDrive string) PhysicalDisk {
	parts := make([]DiskPartition, 0, len(volExtents))
	var maxEnd uint64
	var isSys, isBoot bool
	for _, ve := range volExtents {
		if ve.isSystemHint || strings.EqualFold(ve.driveLetter, sysDrive) {
			isSys = true
			isBoot = true
		}
		if end := ve.offset + ve.length; end > maxEnd {
			maxEnd = end
		}
		partDevPath := ""
		if ve.partNumber > 0 {
			partDevPath = fmt.Sprintf(`\\.\Harddisk%dPartition%d`, dn, ve.partNumber)
		}
		parts = append(parts, DiskPartition{
			Number:      ve.partNumber,
			DevicePath:  partDevPath,
			DriveLetter: ve.driveLetter,
			FileSystem:  ve.fileSystem,
			SizeBytes:   ve.length,
			Offset:      ve.offset,
		})
	}
	sort.Slice(parts, func(i, j int) bool {
		if parts[i].Offset != parts[j].Offset {
			return parts[i].Offset < parts[j].Offset
		}
		return parts[i].Number < parts[j].Number
	})
	return PhysicalDisk{
		Number:       dn,
		DevicePath:   devPath,
		FriendlyName: friendlyName,
		BusType:      busType,
		SizeBytes:    maxEnd,
		IsSystem:     isSys,
		IsBoot:       isBoot,
		Partitions:   parts,
	}
}

func queryPhysicalDisks() ([]PhysicalDisk, error) {
	disks, _, _ := enumeratePhysicalDisksNative()
	return disks, nil
}

func queryPhysicalDisksAuthoritative() ([]PhysicalDisk, error) {
	_, authDisks, authoritative := enumeratePhysicalDisksNative()
	if !authoritative {
		return nil, fmt.Errorf("failed to obtain authoritative physical disk partition layouts via Win32 IOCTLs (administrator privileges required)")
	}
	return authDisks, nil
}
