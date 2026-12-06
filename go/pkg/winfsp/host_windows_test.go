//go:build windows

package winfsp

import (
	"bytes"
	"encoding/binary"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"unicode/utf16"
	"unsafe"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func TestWinFspDLLNameByArch(t *testing.T) {
	got := winfspDLLName()
	want := "winfsp-x64.dll"
	if runtime.GOARCH == "arm64" {
		want = "winfsp-a64.dll"
	}
	if got != want {
		t.Fatalf("winfspDLLName() = %q, want %q on GOARCH=%s", got, want, runtime.GOARCH)
	}
}

func TestBuildDefaultSDAndCallbacksInit(t *testing.T) {
	sd, err := buildDefaultSD()
	if err != nil {
		t.Fatalf("buildDefaultSD failed: %v", err)
	}
	if len(sd) < 20 {
		t.Fatalf("security descriptor unexpectedly short: %d bytes", len(sd))
	}

	iface := initCallbacks()
	if iface.GetVolumeInfo == 0 || iface.Open == 0 || iface.Create == 0 ||
		iface.CreateEx == 0 || iface.GetEa == 0 || iface.SetEa == 0 ||
		iface.Read == 0 || iface.Write == 0 || iface.ReadDirectory == 0 ||
		iface.Rename == 0 || iface.CanDelete == 0 || iface.Cleanup == 0 ||
		iface.Control == 0 || iface.DispatcherStopped == 0 {
		t.Fatalf("expected all core WinFsp callback slots (including CreateEx, GetEa, SetEa, Control) to be initialized")
	}
}

func TestControlReflinkIoctls(t *testing.T) {
	srcImg := filepath.Join("..", "..", "..", "tests", "fixtures", "rw_base_default.img")
	if _, err := os.Stat(srcImg); err != nil {
		t.Skipf("golden fixture not present: %v", err)
	}
	dstImg := filepath.Join(t.TempDir(), "ctl_reflink.img")
	inF, err := os.Open(srcImg)
	if err != nil {
		t.Fatal(err)
	}
	outF, err := os.Create(dstImg)
	if err != nil {
		_ = inF.Close()
		t.Fatal(err)
	}
	_, err = io.Copy(outF, inF)
	_ = inF.Close()
	_ = outF.Close()
	if err != nil {
		t.Fatal(err)
	}

	dev, err := blockdev.Open(dstImg, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := btrfs.Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	payload := bytes.Repeat([]byte("WINFSP_REFLINK_CONTROL_PAYLOAD_"), 2048)[:32768]
	if err := fs.WriteFile("/src.bin", payload, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.CreateFile("/dst.bin", 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.CreateFile("/dst_dup.bin", 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	srcFI, err := fs.Stat("/src.bin")
	if err != nil {
		t.Fatal(err)
	}
	dstFI, err := fs.Stat("/dst.bin")
	if err != nil {
		t.Fatal(err)
	}
	dstDupFI, err := fs.Stat("/dst_dup.bin")
	if err != nil {
		t.Fatal(err)
	}

	const fakeFsPtr uintptr = 0x12345678
	h := &Host{
		fs:         fs,
		dev:        dev,
		sectorSize: 4096,
		handles:    make(map[uintptr]*openHandle),
		nodesByIno: make(map[nodeKey]*openHandle),
	}
	activeHosts.Store(fakeFsPtr, h)
	defer activeHosts.Delete(fakeFsPtr)

	srcCtx := h.allocHandle("/src.bin", srcFI, "", winAccessReadMask)
	dstCtx := h.allocHandle("/dst.bin", dstFI, "", winAccessReadMask|winAccessWriteMask)
	dstDupCtx := h.allocHandle("/dst_dup.bin", dstDupFI, "", winAccessReadMask|winAccessWriteMask)

	// 1. Test IoctlBtrfsCloneRange (path-based WinFsp-forwardable IOCTL)
	srcU16 := utf16.Encode([]rune(`\src.bin`))
	req := make([]byte, 28+len(srcU16)*2)
	binary.LittleEndian.PutUint64(req[0:8], 0)
	binary.LittleEndian.PutUint64(req[8:16], 0)
	binary.LittleEndian.PutUint64(req[16:24], uint64(len(payload)))
	binary.LittleEndian.PutUint32(req[24:28], uint32(len(srcU16)*2))
	for i, u := range srcU16 {
		binary.LittleEndian.PutUint16(req[28+i*2:28+i*2+2], u)
	}
	var bytesOut uint32
	st := cbControl(fakeFsPtr, dstCtx, uintptr(IoctlBtrfsCloneRange), uintptr(unsafe.Pointer(&req[0])), uintptr(len(req)), 0, 0, uintptr(unsafe.Pointer(&bytesOut)))
	if uint32(st) != StatusSuccess {
		t.Fatalf("cbControl(IoctlBtrfsCloneRange) = 0x%08x, want STATUS_SUCCESS", uint32(st))
	}

	// 2. Test FsctlDuplicateExtentsToFile (0x00098344) via FileHandle -> FileContext
	dupReq := DuplicateExtentsData{
		FileHandle:       uint64(srcCtx),
		SourceFileOffset: 4096,
		TargetFileOffset: 0,
		ByteCount:        16384,
	}
	st = cbControl(fakeFsPtr, dstDupCtx, uintptr(FsctlDuplicateExtentsToFile), uintptr(unsafe.Pointer(&dupReq)), unsafe.Sizeof(dupReq), 0, 0, uintptr(unsafe.Pointer(&bytesOut)))
	if uint32(st) != StatusSuccess {
		t.Fatalf("cbControl(FsctlDuplicateExtentsToFile) = 0x%08x, want STATUS_SUCCESS", uint32(st))
	}

	gotDst, err := fs.ReadFile("/dst.bin")
	if err != nil || !bytes.Equal(gotDst, payload) {
		t.Fatalf("/dst.bin content mismatch after IoctlBtrfsCloneRange")
	}
	gotDup, err := fs.ReadFile("/dst_dup.bin")
	if err != nil || !bytes.Equal(gotDup, payload[4096:4096+16384]) {
		t.Fatalf("/dst_dup.bin content mismatch after FsctlDuplicateExtentsToFile")
	}
	eSrc, _ := fs.FileExtents("/src.bin")
	eDst, _ := fs.FileExtents("/dst.bin")
	if len(eSrc) == 0 || len(eDst) == 0 || eSrc[0].DiskBytenr != eDst[0].DiskBytenr {
		t.Fatalf("expected zero-copy shared DiskBytenr via cbControl")
	}
}

func TestResolveCaseInsensitiveAndPathStatus(t *testing.T) {
	imgPath := filepath.Join("..", "..", "..", "tests", "fixtures", "default_crc32c.img")
	if _, err := os.Stat(imgPath); err != nil {
		t.Skipf("golden fixture not present: %v", err)
	}
	dev, err := blockdev.Open(imgPath, true)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := btrfs.Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	h := &Host{fs: fs, dev: dev, sectorSize: 4096}

	resolved, fi, err := h.resolvePath(`\DIR1\DIR2\DIR3\DEEP.TXT`)
	if err != nil {
		t.Fatalf("case-insensitive lookup failed: %v", err)
	}
	if resolved != "/dir1/dir2/dir3/deep.txt" || !fi.IsRegular() {
		t.Fatalf("unexpected resolved=%q fi=%+v", resolved, fi)
	}

	// Missing leaf inside existing parent -> STATUS_OBJECT_NAME_NOT_FOUND
	_, _, err = h.resolvePath(`\dir1\no_such_file.txt`)
	if got := mapWinFspErr(err); got != StatusObjectNameNotFound {
		t.Fatalf("missing leaf status = 0x%08x, want STATUS_OBJECT_NAME_NOT_FOUND (0x%08x)", got, StatusObjectNameNotFound)
	}

	// Missing intermediate parent -> STATUS_OBJECT_PATH_NOT_FOUND
	_, _, err = h.resolvePath(`\no_such_dir\file.txt`)
	if got := mapWinFspErr(err); got != StatusObjectPathNotFound {
		t.Fatalf("missing parent status = 0x%08x, want STATUS_OBJECT_PATH_NOT_FOUND (0x%08x)", got, StatusObjectPathNotFound)
	}
}
