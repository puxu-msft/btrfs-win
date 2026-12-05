//go:build windows

package vhdx

import (
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	virtualStorageTypeDeviceVHDX = 3

	createVirtualDiskVersion2              = 2
	createVirtualDiskFlagNone              = 0x00000000
	createVirtualDiskFlagFullPhysicalAlloc = 0x00000001
	virtualDiskAccessCreate                = 0x00100000
	openVirtualDiskVersion2                = 2
	openVirtualDiskFlagNone                = 0x00000000
	attachVirtualDiskVersion1              = 1
	attachVirtualDiskFlagReadOnly          = 0x00000001
	attachVirtualDiskFlagNoDriveLetter     = 0x00000002
	detachVirtualDiskFlagNone              = 0x00000000
)

// VIRTUAL_STORAGE_TYPE_VENDOR_MICROSOFT = {EC984AEC-A0F9-47e9-901F-71415A66345B}
var vendorMicrosoftGUID = [16]byte{
	0xec, 0x4a, 0x98, 0xec, 0xf9, 0xa0, 0xe9, 0x47,
	0x90, 0x1f, 0x71, 0x41, 0x5a, 0x66, 0x34, 0x5b,
}

type virtualStorageType struct {
	DeviceID uint32
	VendorID [16]byte
}

// CREATE_VIRTUAL_DISK_PARAMETERS (Version 2) x64 layout (128 bytes).
// Version (uint32 @ 0) + 4B pad + Version2 union (@ 8):
//   UniqueId (16B @ 8), MaximumSize (8B @ 24), BlockSizeInBytes (4B @ 32),
//   SectorSizeInBytes (4B @ 36), PhysicalSectorSizeInBytes (4B @ 40), pad (4B @ 44),
//   ParentPath (8B @ 48), SourcePath (8B @ 56), OpenFlags (4B @ 64),
//   ParentVirtualStorageType (20B @ 68), SourceVirtualStorageType (20B @ 88),
//   ResiliencyGuid (16B @ 108), tail pad (4B @ 124) -> total 128 bytes.
type createVirtualDiskParamsV2 struct {
	raw [128]byte
}

type openVirtualDiskParamsV2 struct {
	Version        uint32
	GetInfoOnly    int32
	ReadOnly       int32
	ResiliencyGuid [16]byte
}

type attachVirtualDiskParamsV1 struct {
	Version  uint32
	Reserved uint32
}

var (
	virtDiskOnce sync.Once
	virtDiskDLL  *windows.DLL
	virtDiskErr  error
	procCreateVD *windows.Proc
	procOpenVD   *windows.Proc
	procAttachVD *windows.Proc
	procDetachVD *windows.Proc
	procGetPath  *windows.Proc
)

func loadVirtDisk() error {
	virtDiskOnce.Do(func() {
		d, err := windows.LoadDLL("virtdisk.dll")
		if err != nil {
			virtDiskErr = fmt.Errorf("vhdx: failed to load virtdisk.dll: %w", err)
			return
		}
		virtDiskDLL = d
		var e error
		if procCreateVD, e = d.FindProc("CreateVirtualDisk"); e != nil {
			virtDiskErr = e
			return
		}
		if procOpenVD, e = d.FindProc("OpenVirtualDisk"); e != nil {
			virtDiskErr = e
			return
		}
		if procAttachVD, e = d.FindProc("AttachVirtualDisk"); e != nil {
			virtDiskErr = e
			return
		}
		if procDetachVD, e = d.FindProc("DetachVirtualDisk"); e != nil {
			virtDiskErr = e
			return
		}
		if procGetPath, e = d.FindProc("GetVirtualDiskPhysicalPath"); e != nil {
			virtDiskErr = e
			return
		}
	})
	return virtDiskErr
}

// Create creates a Windows-native VHDX file at path with sizeBytes virtual capacity via virtdisk.dll.
// When fixed is false (default), creates a dynamic VHDX; when fixed is true, allocates full physical space.
func Create(path string, sizeBytes uint64, fixed bool, overwrite bool) error {
	if sizeBytes < 4*1024*1024 {
		return fmt.Errorf("vhdx: minimum virtual disk size is 4 MiB (got %d)", sizeBytes)
	}
	const oneMiB = 1024 * 1024
	if sizeBytes%oneMiB != 0 {
		sizeBytes = ((sizeBytes + oneMiB - 1) / oneMiB) * oneMiB
	}
	if err := loadVirtDisk(); err != nil {
		return err
	}
	absPath, err := filepath.Abs(path)
	if err != nil {
		return err
	}
	if _, err := os.Stat(absPath); err == nil {
		if !overwrite {
			return fmt.Errorf("vhdx: %q already exists (pass -force to overwrite)", absPath)
		}
		if err := os.Remove(absPath); err != nil {
			return fmt.Errorf("vhdx: remove existing %q: %w", absPath, err)
		}
	}

	p16, err := windows.UTF16PtrFromString(absPath)
	if err != nil {
		return err
	}
	vst := virtualStorageType{
		DeviceID: virtualStorageTypeDeviceVHDX,
		VendorID: vendorMicrosoftGUID,
	}

	blockSize := uint32(2 * oneMiB)
	if sizeBytes >= 1024*oneMiB {
		blockSize = 32 * oneMiB
	}

	var params createVirtualDiskParamsV2
	binary.LittleEndian.PutUint32(params.raw[0:4], createVirtualDiskVersion2)
	binary.LittleEndian.PutUint64(params.raw[24:32], sizeBytes)
	binary.LittleEndian.PutUint32(params.raw[32:36], blockSize)
	binary.LittleEndian.PutUint32(params.raw[36:40], 512)
	binary.LittleEndian.PutUint32(params.raw[40:44], 4096)

	flags := uintptr(createVirtualDiskFlagNone)
	if fixed {
		flags = uintptr(createVirtualDiskFlagFullPhysicalAlloc)
	}

	var handle windows.Handle
	r1, _, _ := procCreateVD.Call(
		uintptr(unsafe.Pointer(&vst)),
		uintptr(unsafe.Pointer(p16)),
		0, // Must be VIRTUAL_DISK_ACCESS_NONE (0) for CREATE_VIRTUAL_DISK_VERSION_2
		0,
		flags,
		0,
		uintptr(unsafe.Pointer(&params.raw[0])),
		0,
		uintptr(unsafe.Pointer(&handle)),
	)
	if r1 != 0 {
		return fmt.Errorf("vhdx: CreateVirtualDisk(%q, %d bytes, fixed=%v) failed: win32=%d (%w)",
			absPath, sizeBytes, fixed, r1, windows.Errno(r1))
	}
	_ = windows.CloseHandle(handle)
	return nil
}

// CreateDifferencing creates a Windows-native differencing VHDX (.avhdx/.vhdx) backed by parentPath
// via virtdisk.dll (CREATE_VIRTUAL_DISK_VERSION_2). Parent capacity, block size, and sector sizes are inherited.
func CreateDifferencing(parentPath, childPath string, overwrite bool) error {
	if err := loadVirtDisk(); err != nil {
		return err
	}
	absParent, err := filepath.Abs(parentPath)
	if err != nil {
		return err
	}
	if _, err := os.Stat(absParent); err != nil {
		return fmt.Errorf("vhdx: parent %q not accessible: %w", absParent, err)
	}
	absChild, err := filepath.Abs(childPath)
	if err != nil {
		return err
	}
	if _, err := os.Stat(absChild); err == nil {
		if !overwrite {
			return fmt.Errorf("vhdx: %q already exists (pass -force to overwrite)", absChild)
		}
		if err := os.Remove(absChild); err != nil {
			return fmt.Errorf("vhdx: remove existing %q: %w", absChild, err)
		}
	}

	parent16, err := windows.UTF16PtrFromString(absParent)
	if err != nil {
		return err
	}
	child16, err := windows.UTF16PtrFromString(absChild)
	if err != nil {
		return err
	}
	vst := virtualStorageType{
		DeviceID: virtualStorageTypeDeviceVHDX,
		VendorID: vendorMicrosoftGUID,
	}

	var params createVirtualDiskParamsV2
	binary.LittleEndian.PutUint32(params.raw[0:4], createVirtualDiskVersion2)
	binary.LittleEndian.PutUint64(params.raw[48:56], uint64(uintptr(unsafe.Pointer(parent16))))
	binary.LittleEndian.PutUint32(params.raw[68:72], virtualStorageTypeDeviceVHDX)
	copy(params.raw[72:88], vendorMicrosoftGUID[:])

	var handle windows.Handle
	r1, _, _ := procCreateVD.Call(
		uintptr(unsafe.Pointer(&vst)),
		uintptr(unsafe.Pointer(child16)),
		0,
		0,
		uintptr(createVirtualDiskFlagNone),
		0,
		uintptr(unsafe.Pointer(&params.raw[0])),
		0,
		uintptr(unsafe.Pointer(&handle)),
	)
	// Keep parent16 alive until CreateVirtualDisk returns since its raw pointer lives in params.raw[48:56].
	runtime.KeepAlive(parent16)
	if r1 != 0 {
		return fmt.Errorf("vhdx: CreateVirtualDisk differencing (%q -> %q) failed: win32=%d (%w)",
			absChild, absParent, r1, windows.Errno(r1))
	}
	_ = windows.CloseHandle(handle)
	return nil
}

// Attach mounts a VHDX file through the Windows virtual disk driver (requires Administrator privileges)
// and returns its physical drive path (e.g. \\.\PhysicalDriveN) along with a detach cleanup function.
func Attach(path string, readOnly bool) (string, func() error, error) {
	if err := loadVirtDisk(); err != nil {
		return "", nil, err
	}
	absPath, err := filepath.Abs(path)
	if err != nil {
		return "", nil, err
	}
	p16, err := windows.UTF16PtrFromString(absPath)
	if err != nil {
		return "", nil, err
	}
	vst := virtualStorageType{
		DeviceID: virtualStorageTypeDeviceVHDX,
		VendorID: vendorMicrosoftGUID,
	}
	var openParams openVirtualDiskParamsV2
	openParams.Version = openVirtualDiskVersion2
	if readOnly {
		openParams.ReadOnly = 1
	}

	var handle windows.Handle
	r1, _, _ := procOpenVD.Call(
		uintptr(unsafe.Pointer(&vst)),
		uintptr(unsafe.Pointer(p16)),
		0,
		uintptr(openVirtualDiskFlagNone),
		uintptr(unsafe.Pointer(&openParams)),
		uintptr(unsafe.Pointer(&handle)),
	)
	if r1 != 0 {
		return "", nil, fmt.Errorf("vhdx: OpenVirtualDisk(%q) failed: win32=%d (%w)", absPath, r1, windows.Errno(r1))
	}

	attachFlags := uintptr(attachVirtualDiskFlagNoDriveLetter)
	if readOnly {
		attachFlags |= attachVirtualDiskFlagReadOnly
	}
	ap := attachVirtualDiskParamsV1{Version: attachVirtualDiskVersion1}
	r1, _, _ = procAttachVD.Call(
		uintptr(handle),
		0,
		attachFlags,
		0,
		uintptr(unsafe.Pointer(&ap)),
		0,
	)
	if r1 != 0 {
		_ = windows.CloseHandle(handle)
		return "", nil, fmt.Errorf("vhdx: AttachVirtualDisk(%q) failed (Administrator privilege required): win32=%d (%w)",
			absPath, r1, windows.Errno(r1))
	}

	var pathBuf [512]uint16
	bufBytes := uint32(len(pathBuf) * 2)
	r1, _, _ = procGetPath.Call(
		uintptr(handle),
		uintptr(unsafe.Pointer(&bufBytes)),
		uintptr(unsafe.Pointer(&pathBuf[0])),
	)
	if r1 != 0 {
		_, _, _ = procDetachVD.Call(uintptr(handle), detachVirtualDiskFlagNone, 0)
		_ = windows.CloseHandle(handle)
		return "", nil, fmt.Errorf("vhdx: GetVirtualDiskPhysicalPath(%q) failed: win32=%d (%w)", absPath, r1, windows.Errno(r1))
	}

	physPath := windows.UTF16ToString(pathBuf[:])
	detach := func() error {
		r, _, _ := procDetachVD.Call(uintptr(handle), detachVirtualDiskFlagNone, 0)
		cerr := windows.CloseHandle(handle)
		if r != 0 {
			return fmt.Errorf("vhdx: DetachVirtualDisk(%q) failed: win32=%d (%w)", absPath, r, windows.Errno(r))
		}
		return cerr
	}
	return physPath, detach, nil
}
