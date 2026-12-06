//go:build windows

package vhdx

import (
	"encoding/binary"
	"fmt"
	"os"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	fsctlSetSparse            = 0x000900c4 // CTL_CODE(FILE_DEVICE_FILE_SYSTEM, 49, METHOD_BUFFERED, FILE_SPECIAL_ACCESS)
	fsctlSetZeroData          = 0x000980c8 // CTL_CODE(FILE_DEVICE_FILE_SYSTEM, 50, METHOD_BUFFERED, FILE_WRITE_DATA)
	fsctlQueryAllocatedRanges = 0x000940cf // CTL_CODE(FILE_DEVICE_FILE_SYSTEM, 51, METHOD_NEITHER, FILE_READ_DATA)
)

type fileAllocatedRangeBuffer struct {
	FileOffset int64
	Length     int64
}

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

// clearSparseFlag materializes every remaining unallocated sparse hole in [0, fileSize)
// (including holes inside live allocated blocks), clears FILE_ATTRIBUTE_SPARSE_FILE via
// FSCTL_SET_SPARSE(SetSparse=0), and verifies the sparse attribute is actually cleared so
// Windows native Mount-DiskImage / vhdmp.sys can attach the compacted VHDX.
func clearSparseFlag(f *os.File, fileSize int64) error {
	if f == nil {
		return nil
	}
	h := windows.Handle(f.Fd())
	var fi windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(h, &fi); err != nil {
		return fmt.Errorf("vhdx: query file attributes before clearing sparse flag: %w", err)
	}
	if (fi.FileAttributes & windows.FILE_ATTRIBUTE_SPARSE_FILE) == 0 {
		return nil
	}

	const chunkSz = 1024 * 1024
	var zeroBuf []byte
	fillHole := func(start, end int64) error {
		if end <= start {
			return nil
		}
		if zeroBuf == nil {
			zeroBuf = make([]byte, chunkSz)
		}
		for pos := start; pos < end; {
			n := end - pos
			if n > chunkSz {
				n = chunkSz
			}
			if _, err := f.WriteAt(zeroBuf[:n], pos); err != nil {
				return fmt.Errorf("vhdx: materialize sparse hole [0x%x, 0x%x): %w", pos, pos+n, err)
			}
			pos += n
		}
		return nil
	}

	var cur int64
	var outRanges [64]fileAllocatedRangeBuffer
	for cur < fileSize {
		query := fileAllocatedRangeBuffer{FileOffset: cur, Length: fileSize - cur}
		var returned uint32
		err := windows.DeviceIoControl(
			h,
			fsctlQueryAllocatedRanges,
			(*byte)(unsafe.Pointer(&query)),
			uint32(unsafe.Sizeof(query)),
			(*byte)(unsafe.Pointer(&outRanges[0])),
			uint32(unsafe.Sizeof(outRanges)),
			&returned,
			nil,
		)
		moreData := err == windows.ERROR_MORE_DATA
		if err != nil && !moreData {
			return fmt.Errorf("vhdx: FSCTL_QUERY_ALLOCATED_RANGES failed: %w", err)
		}
		count := int(returned) / int(unsafe.Sizeof(fileAllocatedRangeBuffer{}))
		if count == 0 {
			if err := fillHole(cur, fileSize); err != nil {
				return err
			}
			break
		}
		for i := 0; i < count; i++ {
			r := outRanges[i]
			if r.FileOffset > cur {
				if err := fillHole(cur, r.FileOffset); err != nil {
					return err
				}
			}
			nextCur := r.FileOffset + r.Length
			if nextCur > cur {
				cur = nextCur
			}
		}
		if !moreData && cur < fileSize {
			if err := fillHole(cur, fileSize); err != nil {
				return err
			}
			break
		}
	}
	if err := f.Sync(); err != nil {
		return err
	}

	var setSparse [1]byte // FILE_SET_SPARSE_BUFFER { SetSparse = FALSE }
	var returned uint32
	if err := windows.DeviceIoControl(h, fsctlSetSparse, &setSparse[0], 1, nil, 0, &returned, nil); err != nil {
		return fmt.Errorf("vhdx: FSCTL_SET_SPARSE(0) failed: %w", err)
	}
	if err := windows.GetFileInformationByHandle(h, &fi); err != nil {
		return fmt.Errorf("vhdx: verify sparse flag cleared: %w", err)
	}
	if (fi.FileAttributes & windows.FILE_ATTRIBUTE_SPARSE_FILE) != 0 {
		return fmt.Errorf("vhdx: FILE_ATTRIBUTE_SPARSE_FILE remained set after compact")
	}
	return nil
}
