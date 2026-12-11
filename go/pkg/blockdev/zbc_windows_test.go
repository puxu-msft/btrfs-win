//go:build windows

package blockdev

import (
	"testing"
	"unsafe"
)

func TestWindowsScsiPassThroughDirectLayout(t *testing.T) {
	if unsafe.Sizeof(uintptr(0)) == 8 {
		var req scsiPassThroughDirectWithBuf
		if sz := unsafe.Sizeof(req.Sptd); sz != 56 {
			t.Fatalf("64-bit SCSI_PASS_THROUGH_DIRECT size=%d, want 56", sz)
		}
		if off := unsafe.Offsetof(req.Sptd.DataBuffer); off != 24 {
			t.Fatalf("64-bit DataBuffer offset=%d, want 24", off)
		}
		if off := unsafe.Offsetof(req.Sptd.SenseInfoOffset); off != 32 {
			t.Fatalf("64-bit SenseInfoOffset offset=%d, want 32", off)
		}
		if off := unsafe.Offsetof(req.Sptd.Cdb); off != 36 {
			t.Fatalf("64-bit Cdb offset=%d, want 36", off)
		}
		if off := unsafe.Offsetof(req.Sense); off != 56 {
			t.Fatalf("64-bit Sense offset=%d, want 56", off)
		}
	}
}
