package winfsp

import (
	"testing"
	"time"
	"unsafe"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

// TestWinFspABILayout verifies exact WinFsp 2.x x64 struct sizes and field offsets
// matching the STATIC_ASSERT declarations in winfsp/fsctl.h and winfsp/winfsp.h.
func TestWinFspABILayout(t *testing.T) {
	if got := unsafe.Sizeof(VolumeParams{}); got != 504 {
		t.Fatalf("sizeof(VolumeParams) = %d, want 504", got)
	}
	if got := unsafe.Offsetof(VolumeParams{}.Flags); got != 0x24 {
		t.Fatalf("offsetof(VolumeParams.Flags) = 0x%x, want 0x24", got)
	}
	if got := unsafe.Offsetof(VolumeParams{}.Prefix); got != 0x28 {
		t.Fatalf("offsetof(VolumeParams.Prefix) = 0x%x, want 0x28", got)
	}
	if got := unsafe.Offsetof(VolumeParams{}.FileSystemName); got != 0x1a8 {
		t.Fatalf("offsetof(VolumeParams.FileSystemName) = 0x%x, want 0x1a8", got)
	}
	if got := unsafe.Offsetof(VolumeParams{}.FlagsV1); got != 456 {
		t.Fatalf("offsetof(VolumeParams.FlagsV1) = %d, want 456 (sizeof V0)", got)
	}

	if got := unsafe.Sizeof(VolumeInfo{}); got != 88 {
		t.Fatalf("sizeof(VolumeInfo) = %d, want 88", got)
	}
	if got := unsafe.Offsetof(VolumeInfo{}.VolumeLabelLength); got != 16 {
		t.Fatalf("offsetof(VolumeInfo.VolumeLabelLength) = %d, want 16", got)
	}
	if got := unsafe.Offsetof(VolumeInfo{}.VolumeLabel); got != 18 {
		t.Fatalf("offsetof(VolumeInfo.VolumeLabel) = %d, want 18", got)
	}

	if got := unsafe.Sizeof(FileInfo{}); got != 72 {
		t.Fatalf("sizeof(FileInfo) = %d, want 72", got)
	}
	if got := unsafe.Offsetof(FileInfo{}.AllocationSize); got != 8 {
		t.Fatalf("offsetof(FileInfo.AllocationSize) = %d, want 8", got)
	}
	if got := unsafe.Offsetof(FileInfo{}.IndexNumber); got != 56 {
		t.Fatalf("offsetof(FileInfo.IndexNumber) = %d, want 56", got)
	}

	if unsafe.Sizeof(uintptr(0)) == 8 {
		if got := unsafe.Sizeof(OpenFileInfo{}); got != 88 {
			t.Fatalf("sizeof(OpenFileInfo) = %d, want 88", got)
		}
		if got := unsafe.Offsetof(OpenFileInfo{}.NormalizedName); got != 72 {
			t.Fatalf("offsetof(OpenFileInfo.NormalizedName) = %d, want 72", got)
		}
		if got := unsafe.Offsetof(OpenFileInfo{}.NormalizedNameSize); got != 80 {
			t.Fatalf("offsetof(OpenFileInfo.NormalizedNameSize) = %d, want 80", got)
		}
	}

	if got := unsafe.Sizeof(DirInfoHeader{}); got != 104 {
		t.Fatalf("sizeof(DirInfoHeader) = %d, want 104", got)
	}
	if got := unsafe.Offsetof(DirInfoHeader{}.FileInfo); got != 8 {
		t.Fatalf("offsetof(DirInfoHeader.FileInfo) = %d, want 8", got)
	}
	if got := unsafe.Offsetof(DirInfoHeader{}.Padding); got != 80 {
		t.Fatalf("offsetof(DirInfoHeader.Padding) = %d, want 80", got)
	}

	if got := unsafe.Sizeof(StreamInfoHeader{}); got != 24 {
		t.Fatalf("sizeof(StreamInfoHeader) = %d, want 24", got)
	}
	if got := unsafe.Offsetof(StreamInfoHeader{}.StreamSize); got != 8 {
		t.Fatalf("offsetof(StreamInfoHeader.StreamSize) = %d, want 8", got)
	}
	if got := unsafe.Offsetof(StreamInfoHeader{}.StreamAllocationSize); got != 16 {
		t.Fatalf("offsetof(StreamInfoHeader.StreamAllocationSize) = %d, want 16", got)
	}

	if unsafe.Sizeof(uintptr(0)) == 8 {
		if got := unsafe.Sizeof(FileSystemInterface{}); got != 64*8 {
			t.Fatalf("sizeof(FileSystemInterface) = %d, want %d", got, 64*8)
		}
		if got := unsafe.Offsetof(FileSystemInterface{}.ReadDirectory); got != 18*8 {
			t.Fatalf("offsetof(FileSystemInterface.ReadDirectory) = %d, want %d", got, 18*8)
		}
		if got := unsafe.Offsetof(FileSystemInterface{}.Control); got != 25*8 {
			t.Fatalf("offsetof(FileSystemInterface.Control) = %d, want %d", got, 25*8)
		}
		if got := unsafe.Offsetof(FileSystemInterface{}.DispatcherStopped); got != 32*8 {
			t.Fatalf("offsetof(FileSystemInterface.DispatcherStopped) = %d, want %d", got, 32*8)
		}
		if got := unsafe.Sizeof(DuplicateExtentsData{}); got != 32 {
			t.Fatalf("sizeof(DuplicateExtentsData) = %d, want 32", got)
		}
		if got := unsafe.Sizeof(BtrfsCloneRangeHeader{}); got != 32 {
			// 3*8 + 4 + 4 tail alignment padding = 32
			t.Fatalf("sizeof(BtrfsCloneRangeHeader) = %d, want 32", got)
		}

		// WinBtrfs v1.10 (maharmstone/btrfs src/btrfsioctl.h) & Windows FILE_LEVEL_TRIM x64 ABI assertions.
		if got := unsafe.Sizeof(BtrfsBalanceOpts{}); got != SizeofBtrfsBalanceOpts {
			t.Fatalf("sizeof(BtrfsBalanceOpts) = %d, want %d", got, SizeofBtrfsBalanceOpts)
		}
		if got := unsafe.Offsetof(BtrfsBalanceOpts{}.UsageStart); got != 76 {
			t.Fatalf("offsetof(BtrfsBalanceOpts.UsageStart) = %d, want 76", got)
		}
		if got := unsafe.Offsetof(BtrfsBalanceOpts{}.Convert); got != 80 {
			t.Fatalf("offsetof(BtrfsBalanceOpts.Convert) = %d, want 80", got)
		}
		if got := unsafe.Sizeof(BtrfsStartBalance{}); got != SizeofBtrfsStartBalance {
			t.Fatalf("sizeof(BtrfsStartBalance) = %d, want %d", got, SizeofBtrfsStartBalance)
		}
		if got := unsafe.Sizeof(BtrfsQueryBalance{}); got != SizeofBtrfsQueryBalance {
			t.Fatalf("sizeof(BtrfsQueryBalance) = %d, want %d", got, SizeofBtrfsQueryBalance)
		}
		if got := unsafe.Offsetof(BtrfsQueryBalance{}.DataOpts); got != 32 {
			t.Fatalf("offsetof(BtrfsQueryBalance.DataOpts) = %d, want 32", got)
		}
		if got := unsafe.Offsetof(BtrfsQueryBalance{}.MetadataOpts); got != 120 {
			t.Fatalf("offsetof(BtrfsQueryBalance.MetadataOpts) = %d, want 120", got)
		}
		if got := unsafe.Offsetof(BtrfsQueryBalance{}.SystemOpts); got != 208 {
			t.Fatalf("offsetof(BtrfsQueryBalance.SystemOpts) = %d, want 208", got)
		}
		if got := unsafe.Sizeof(BtrfsQueryScrubHeader{}); got != OffsetofBtrfsQueryScrubErrs {
			t.Fatalf("sizeof(BtrfsQueryScrubHeader) = %d, want %d", got, OffsetofBtrfsQueryScrubErrs)
		}
		if got := unsafe.Sizeof(BtrfsScrubError{}); got != SizeofBtrfsScrubError {
			t.Fatalf("sizeof(BtrfsScrubError) = %d, want %d", got, SizeofBtrfsScrubError)
		}
		if got := unsafe.Sizeof(BtrfsQueryScrub{}); got != SizeofBtrfsQueryScrub {
			t.Fatalf("sizeof(BtrfsQueryScrub) = %d, want %d", got, SizeofBtrfsQueryScrub)
		}
		if got := unsafe.Offsetof(BtrfsQueryScrub{}.Errors); got != OffsetofBtrfsQueryScrubErrs {
			t.Fatalf("offsetof(BtrfsQueryScrub.Errors) = %d, want %d", got, OffsetofBtrfsQueryScrubErrs)
		}
		if got := unsafe.Sizeof(FileLevelTrimHeader{}); got != SizeofFileLevelTrimHeader {
			t.Fatalf("sizeof(FileLevelTrimHeader) = %d, want %d", got, SizeofFileLevelTrimHeader)
		}
		if got := unsafe.Sizeof(FileLevelTrimRange{}); got != SizeofFileLevelTrimRange {
			t.Fatalf("sizeof(FileLevelTrimRange) = %d, want %d", got, SizeofFileLevelTrimRange)
		}
		if got := unsafe.Sizeof(FileLevelTrimOutput{}); got != SizeofFileLevelTrimOutput {
			t.Fatalf("sizeof(FileLevelTrimOutput) = %d, want %d", got, SizeofFileLevelTrimOutput)
		}
	}
}

func TestTimeAndPathHelpers(t *testing.T) {
	now := time.Date(2026, 12, 4, 10, 20, 30, 123456700, time.UTC)
	ft := TimeToFileTime(now)
	rt := FileTimeToTime(ft)
	if !rt.Equal(now) {
		t.Fatalf("FILETIME roundtrip mismatch: got %v want %v", rt, now)
	}
	if !FileTimeToTime(0).IsZero() || !FileTimeToTime(^uint64(0)).IsZero() {
		t.Fatalf("expected zero time for WinFsp sentinel FILETIME values")
	}

	cases := map[string]string{
		`\`:             "/",
		`\a\b\c.txt`:    "/a/b/c.txt",
		`\dir\`:         "/dir",
		`relative\file`: "/relative/file",
	}
	for in, want := range cases {
		if got := WinPathToBtrfs(in); got != want {
			t.Errorf("WinPathToBtrfs(%q) = %q, want %q", in, got, want)
		}
	}

	if MapErrorToNTSTATUS(btrfs.ErrNotFound) != StatusObjectNameNotFound {
		t.Fatalf("wrong NTSTATUS for ErrNotFound")
	}
	if MapErrorToNTSTATUS(btrfs.ErrNotEmpty) != StatusDirectoryNotEmpty {
		t.Fatalf("wrong NTSTATUS for ErrNotEmpty")
	}
}
