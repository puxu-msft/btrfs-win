//go:build windows

package vhdx

import (
	"encoding/binary"
	"os"

	"golang.org/x/sys/windows"
)

const (
	fsctlSetSparse   = 0x000900c4 // CTL_CODE(FILE_DEVICE_FILE_SYSTEM, 49, METHOD_BUFFERED, FILE_SPECIAL_ACCESS)
	fsctlSetZeroData = 0x000980c8 // CTL_CODE(FILE_DEVICE_FILE_SYSTEM, 50, METHOD_BUFFERED, FILE_WRITE_DATA)
)

// punchSparseHoleLocked punches a zeroed sparse range via FSCTL_SET_ZERO_DATA ONLY if the file
// is already marked FILE_ATTRIBUTE_SPARSE_FILE. We deliberately do NOT set FILE_ATTRIBUTE_SPARSE_FILE
// on regular VHDX files during Discard because Windows vhdmp.sys / Mount-DiskImage / Hyper-V reject
// sparse VHDX containers with 0xC03A001A (ERROR_VHD_SPARSE_HEADER_UNSUPPORTED). Physical space
// reclamation for standard VHDX files is performed by vhdx.Compact.
func (d *Device) punchSparseHoleLocked(f *os.File, off, length int64) {
	if f == nil || length <= 0 {
		return
	}
	h := windows.Handle(f.Fd())
	if !d.sparseTried {
		d.sparseTried = true
		var fi windows.ByHandleFileInformation
		if err := windows.GetFileInformationByHandle(h, &fi); err == nil {
			d.sparseOK = (fi.FileAttributes & windows.FILE_ATTRIBUTE_SPARSE_FILE) != 0
		}
	}
	if !d.sparseOK {
		return
	}
	var inBuf [16]byte
	binary.LittleEndian.PutUint64(inBuf[0:8], uint64(off))
	binary.LittleEndian.PutUint64(inBuf[8:16], uint64(off+length))
	var returned uint32
	_ = windows.DeviceIoControl(h, fsctlSetZeroData, &inBuf[0], uint32(len(inBuf)), nil, 0, &returned, nil)
}

// clearSparseFlag removes FILE_ATTRIBUTE_SPARSE_FILE via FSCTL_SET_SPARSE(SetSparse=0)
// once Compact has eliminated all sparse holes, restoring native Windows Mount-DiskImage compatibility.
func clearSparseFlag(f *os.File) {
	if f == nil {
		return
	}
	h := windows.Handle(f.Fd())
	var setSparse [1]byte // FILE_SET_SPARSE_BUFFER { SetSparse = FALSE }
	var returned uint32
	_ = windows.DeviceIoControl(h, fsctlSetSparse, &setSparse[0], 1, nil, 0, &returned, nil)
}
