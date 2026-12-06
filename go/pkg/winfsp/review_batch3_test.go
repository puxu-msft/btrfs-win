//go:build windows

package winfsp

import (
	"bytes"
	"encoding/binary"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf16"
	"unsafe"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func openTestBtrfs(t *testing.T) (*btrfs.FS, blockdev.Device) {
	t.Helper()
	p := filepath.Join(t.TempDir(), "wfs3.img")
	if _, err := btrfs.PrepareAndFormatPaths([]string{p}, 64<<20, false, false, true, btrfs.DefaultMkfsOptions()); err != nil {
		t.Fatal(err)
	}
	dev, err := blockdev.Open(p, false)
	if err != nil {
		t.Fatal(err)
	}
	fs, err := btrfs.Open(dev)
	if err != nil {
		dev.Close()
		t.Fatal(err)
	}
	return fs, dev
}

// TestBatch3_WinFspSecurityAndEdgeCases verifies WFS-01, WFS-02, WFS-03, WFS-04, WFS-05, WFS-06,
// WFS-10, WFS-12, and WFS-13.
func TestBatch3_WinFspSecurityAndEdgeCases(t *testing.T) {
	// WFS-13: Reject UNC prefixes exceeding 191 UTF-16 code units.
	longShare := `\btrfs\` + strings.Repeat("a", 190)
	if _, err := NormalizeUncPrefix(longShare); err == nil {
		t.Fatalf("WFS-13: expected NormalizeUncPrefix to reject >191 UTF-16 code units")
	}

	// WFS-12: Reject non-zero EA flags (FILE_NEED_EA=0x80) instead of silently dropping them.
	fs, dev := openTestBtrfs(t)
	defer dev.Close()
	defer fs.Close()

	if err := ValidateEAsForFS(fs, []EAEntry{{Name: "NEED", Value: []byte("v"), Flags: 0x80}}); !errors.Is(err, btrfs.ErrUnsupported) {
		t.Fatalf("WFS-12: expected ErrUnsupported for FILE_NEED_EA flag, got %v", err)
	}

	// WFS-10: DecodeSymlinkReparseData prefers SubstituteName over PrintName & preserves directory bit 0x10.
	subU16 := utf16.Encode([]rune(`real\target.txt`))
	prtU16 := utf16.Encode([]rune(`display\only.txt`))
	rbuf := make([]byte, 20+len(subU16)*2+len(prtU16)*2)
	binary.LittleEndian.PutUint32(rbuf[0:4], IoReparseTagSymlink)
	binary.LittleEndian.PutUint16(rbuf[4:6], uint16(12+len(subU16)*2+len(prtU16)*2))
	binary.LittleEndian.PutUint16(rbuf[8:10], 0)
	binary.LittleEndian.PutUint16(rbuf[10:12], uint16(len(subU16)*2))
	binary.LittleEndian.PutUint16(rbuf[12:14], uint16(len(subU16)*2))
	binary.LittleEndian.PutUint16(rbuf[14:16], uint16(len(prtU16)*2))
	binary.LittleEndian.PutUint32(rbuf[16:20], SymlinkFlagRelative)
	for i, c := range subU16 {
		binary.LittleEndian.PutUint16(rbuf[20+i*2:], c)
	}
	for i, c := range prtU16 {
		binary.LittleEndian.PutUint16(rbuf[20+len(subU16)*2+i*2:], c)
	}
	if decoded, err := DecodeSymlinkReparseData(rbuf); err != nil || decoded != "real/target.txt" {
		t.Fatalf("WFS-10: expected SubstituteName 'real/target.txt', got (%q, %v)", decoded, err)
	}
	if attr, ok := ParseDosAttrib([]byte("0x10")); !ok || (attr&FileAttributeDirectory) == 0 {
		t.Fatalf("WFS-10: ParseDosAttrib stripped FileAttributeDirectory (0x10): got 0x%x ok=%v", attr, ok)
	}

	// WFS-03: Reject ConvertToSymlink on a non-empty regular file (must NOT discard existing data!).
	if err := fs.WriteFile("/nonempty.txt", []byte("precious-data"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.ConvertToSymlink("/nonempty.txt", "other.txt"); !errors.Is(err, btrfs.ErrNotEmpty) {
		t.Fatalf("WFS-03: expected ErrNotEmpty converting non-empty file to symlink, got %v", err)
	}
	if data, err := fs.ReadFile("/nonempty.txt"); err != nil || string(data) != "precious-data" {
		t.Fatalf("WFS-03: data lost after rejected ConvertToSymlink: %q %v", string(data), err)
	}

	// WFS-04: Snapshot nested subvolume boundary MUST stay an empty stub in ResolveExact & LookupDirEntryByName!
	if _, err := fs.SubvolCreate("/outer"); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.SubvolCreate("/outer/nested"); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/outer/nested/secret.txt", []byte("live-only"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.SubvolSnapshot("/outer", "/outer_snap", true); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := fs.ResolveExact("/outer_snap/nested/secret.txt"); !errors.Is(err, btrfs.ErrNotFound) {
		t.Fatalf("WFS-04: ResolveExact crossed into live nested subvolume from snapshot! err=%v", err)
	}
	snapFI, err := fs.Stat("/outer_snap")
	if err != nil {
		t.Fatal(err)
	}
	entry, fiStub, err := fs.LookupDirEntryByName(snapFI.SubvolID, snapFI.Ino, "nested", true)
	if err != nil || !entry.IsSubvol || fiStub.SubvolID != snapFI.SubvolID {
		t.Fatalf("WFS-04: LookupDirEntryByName did not keep snapshot nested placeholder as stub: entry=%+v fi=%+v err=%v", entry, fiStub, err)
	}

	// WFS-01: RemoveKeepOrphan keeps NLink==0 orphan alive until ReleaseOrphanInode; new file gets distinct inode!
	if err := fs.WriteFile("/orphan_target.bin", []byte("orphan-bytes-alive"), 0o644); err != nil {
		t.Fatal(err)
	}
	origFI, err := fs.Stat("/orphan_target.bin")
	if err != nil {
		t.Fatal(err)
	}
	svID, orphanIno, kept, err := fs.RemoveKeepOrphan("/orphan_target.bin", true)
	if err != nil || !kept || orphanIno != origFI.Ino {
		t.Fatalf("WFS-01: RemoveKeepOrphan failed: sv=%d ino=%d kept=%v err=%v", svID, orphanIno, kept, err)
	}
	// Creating a brand-new file at the same name MUST NOT reuse orphanIno!
	newFI, err := fs.CreateFileReturnInfo("/orphan_target.bin", 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if newFI.Ino == orphanIno {
		t.Fatalf("WFS-01 regression: newly created file reused live orphan inode %d!", orphanIno)
	}
	// Open orphan handle can still read and write its own isolated inode!
	buf := make([]byte, 18)
	if n, err := fs.ReadAtByIno(svID, orphanIno, buf, 0); err != nil || string(buf[:n]) != "orphan-bytes-alive" {
		t.Fatalf("WFS-01: orphan readback failed: %q %v", string(buf[:n]), err)
	}
	if err := fs.ReleaseOrphanInode(svID, orphanIno); err != nil {
		t.Fatalf("WFS-01: ReleaseOrphanInode failed: %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if rep, err := fs.Check(btrfs.CheckOptions{CheckData: true}); err != nil || rep.Remaining != 0 {
		t.Fatalf("WFS-01: Check failed after ReleaseOrphanInode: err=%v rep=%+v", err, rep)
	}

	// WFS-02, WFS-05, WFS-06 via Host callbacks!
	sdBytes, err := buildDefaultSD()
	if err != nil {
		t.Fatal(err)
	}
	const fakeFsPtr uintptr = 0x55667788
	h := &Host{
		fs:         fs,
		dev:        dev,
		opts:       MountOptions{EnableACL: true},
		sectorSize: 4096,
		defaultSD:  sdBytes,
		handles:    make(map[uintptr]*openHandle),
		nodesByIno: make(map[nodeKey]*openHandle),
	}
	activeHosts.Store(fakeFsPtr, h)
	defer activeHosts.Delete(fakeFsPtr)

	// WFS-05: Corrupt security.NTACL must fail closed (StatusAccessDenied), NOT fall back to defaultSD!
	if err := fs.WriteFile("/acl_corrupt.txt", []byte("secret"), 0o644); err != nil {
		t.Fatal(err)
	}
	aclFI, err := fs.Stat("/acl_corrupt.txt")
	if err != nil {
		t.Fatal(err)
	}
	if err := fs.SetXattrByIno(aclFI.SubvolID, aclFI.Ino, NtAclXattrName, []byte("corrupt-sd")); err != nil {
		t.Fatal(err)
	}
	if _, st := h.effectiveSDBytes(aclFI.SubvolID, aclFI.Ino); st != StatusAccessDenied {
		t.Fatalf("WFS-05 regression: corrupt security.NTACL returned 0x%08x instead of StatusAccessDenied", st)
	}

	// WFS-02: OverwriteEx with invalid/unsupported EA flags MUST NOT truncate the existing file!
	if err := fs.WriteFile("/keep_on_bad_ea.txt", []byte("must-not-truncate"), 0o644); err != nil {
		t.Fatal(err)
	}
	keepFI, err := fs.Stat("/keep_on_bad_ea.txt")
	if err != nil {
		t.Fatal(err)
	}
	keepCtx := h.allocHandle("/keep_on_bad_ea.txt", keepFI, "", winAccessReadMask|winAccessWriteMask)
	badEA := EncodeSingleEA(EAEntry{Name: "BAD", Value: []byte("x"), Flags: 0x80})
	var outFI FileInfo
	st := cbOverwriteEx(fakeFsPtr, keepCtx, uintptr(FileAttributeNormal), 1, 0, uintptr(unsafe.Pointer(&badEA[0])), uintptr(len(badEA)), uintptr(unsafe.Pointer(&outFI)))
	if uint32(st) == StatusSuccess {
		t.Fatalf("WFS-02: expected cbOverwriteEx with unsupported EA flag to fail")
	}
	if got, err := fs.ReadFile("/keep_on_bad_ea.txt"); err != nil || string(got) != "must-not-truncate" {
		t.Fatalf("WFS-02 regression: OverwriteEx truncated file despite failing EA! got=%q err=%v", string(got), err)
	}

	// WFS-06: cbControl MUST reject clone on read-only target handle AND reject path-clone under -acl!
	roTargetCtx := h.allocHandle("/acl_corrupt.txt", aclFI, "", winFileReadData) // read-only handle (NO write access!)
	var bytesOut uint32
	dupReq := DuplicateExtentsData{FileHandle: uint64(keepCtx), ByteCount: 4096}
	st = cbControl(fakeFsPtr, roTargetCtx, uintptr(FsctlDuplicateExtentsToFile), uintptr(unsafe.Pointer(&dupReq)), unsafe.Sizeof(dupReq), 0, 0, uintptr(unsafe.Pointer(&bytesOut)))
	if uint32(st) != StatusAccessDenied {
		t.Fatalf("WFS-06: expected StatusAccessDenied cloning into read-only target handle, got 0x%08x", uint32(st))
	}
	srcPathU16 := utf16.Encode([]rune(`\keep_on_bad_ea.txt`))
	req := make([]byte, 28+len(srcPathU16)*2)
	binary.LittleEndian.PutUint32(req[24:28], uint32(len(srcPathU16)*2))
	for i, c := range srcPathU16 {
		binary.LittleEndian.PutUint16(req[28+i*2:], c)
	}
	st = cbControl(fakeFsPtr, keepCtx, uintptr(IoctlBtrfsCloneRange), uintptr(unsafe.Pointer(&req[0])), uintptr(len(req)), 0, 0, uintptr(unsafe.Pointer(&bytesOut)))
	if uint32(st) != StatusAccessDenied {
		t.Fatalf("WFS-06: expected StatusAccessDenied for path-based IoctlBtrfsCloneRange under -acl, got 0x%08x", uint32(st))
	}
	_ = bytes.Equal(nil, nil)
}
