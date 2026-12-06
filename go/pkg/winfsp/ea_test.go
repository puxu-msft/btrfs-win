package winfsp

import (
	"bytes"
	"encoding/binary"
	"path/filepath"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func TestDosAttribTextAndSambaNDR(t *testing.T) {
	// 1. Format and parse standard text hex ("0x%x")
	want := FileAttributeReadOnly | FileAttributeHidden | FileAttributeSystem | FileAttributeArchive
	encoded := FormatDosAttrib(want)
	if string(encoded) != "0x27" {
		t.Fatalf("FormatDosAttrib(0x27) = %q, want %q", string(encoded), "0x27")
	}
	got, ok := ParseDosAttrib(encoded)
	if !ok || got != want {
		t.Fatalf("ParseDosAttrib(%q) = (0x%x, %v), want (0x%x, true)", string(encoded), got, ok, want)
	}
	// NUL-terminated uppercase hex text
	if got2, ok2 := ParseDosAttrib([]byte("0X22\x00")); !ok2 || got2 != (FileAttributeHidden|FileAttributeArchive) {
		t.Fatalf("ParseDosAttrib(0X22\\0) = (0x%x, %v)", got2, ok2)
	}
	// Zero text ("0x0") explicitly clears all DOS attributes
	if got0, ok0 := ParseDosAttrib([]byte("0x0")); !ok0 || got0 != 0 {
		t.Fatalf("ParseDosAttrib(0x0) = (0x%x, %v)", got0, ok0)
	}

	// 2. Samba NDR v4 binary blob (empty NUL attrib_hex -> align2 -> version=4 -> switch=4 -> align4 -> valid_flags=1 -> attrib=0x26)
	ndrV4 := make([]byte, 32)
	ndrV4[0] = 0x00 // empty attrib_hex
	binary.LittleEndian.PutUint16(ndrV4[2:4], 4)
	binary.LittleEndian.PutUint16(ndrV4[4:6], 4)
	binary.LittleEndian.PutUint32(ndrV4[8:12], sambaDosInfoAttrBit)
	binary.LittleEndian.PutUint32(ndrV4[12:16], FileAttributeHidden|FileAttributeSystem|FileAttributeArchive)
	gotV4, okV4 := ParseDosAttrib(ndrV4)
	if !okV4 || gotV4 != (FileAttributeHidden|FileAttributeSystem|FileAttributeArchive) {
		t.Fatalf("ParseDosAttrib(Samba NDR v4) = (0x%x, %v), want 0x26", gotV4, okV4)
	}

	// 3. Samba NDR v3 binary blob with valid_flags=0 should be ignored if attrib_hex is empty
	ndrV3Invalid := make([]byte, 24)
	ndrV3Invalid[0] = 0x00
	binary.LittleEndian.PutUint16(ndrV3Invalid[2:4], 3)
	binary.LittleEndian.PutUint16(ndrV3Invalid[4:6], 3)
	binary.LittleEndian.PutUint32(ndrV3Invalid[8:12], 0) // XATTR_DOSINFO_ATTRIB not set
	binary.LittleEndian.PutUint32(ndrV3Invalid[12:16], FileAttributeHidden)
	if _, ok := ParseDosAttrib(ndrV3Invalid); ok {
		t.Fatalf("expected ParseDosAttrib to reject v3 NDR without XATTR_DOSINFO_ATTRIB flag")
	}
}

func TestEABufferAndBtrfsXattrBridge(t *testing.T) {
	imgPath := filepath.Join(t.TempDir(), "ea_bridge.img")
	opts := btrfs.DefaultMkfsOptions()
	opts.Label = "ea-test"
	if _, err := btrfs.PrepareAndFormatPaths([]string{imgPath}, 64*1024*1024, false, false, true, opts); err != nil {
		t.Fatal(err)
	}

	dev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := btrfs.Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	fi, err := fs.CreateFileReturnInfo("/.dotfile", 0o644)
	if err != nil {
		t.Fatal(err)
	}

	// Default HideDotFiles=false: dotfile is NOT hidden; HideDotFiles=true: dotfile IS hidden.
	var fspFI FileInfo
	FillFileInfoWithXattrs(&fspFI, fi, 4096, false, nil)
	if fspFI.FileAttributes&FileAttributeHidden != 0 {
		t.Fatalf("dotfile should NOT be hidden when hideDotFiles=false")
	}
	FillFileInfoWithXattrs(&fspFI, fi, 4096, true, nil)
	if fspFI.FileAttributes&FileAttributeHidden == 0 {
		t.Fatalf("dotfile MUST be hidden when hideDotFiles=true")
	}

	// Persist user.DOSATTRIB + pre-existing lowercase user.linuxkey xattr.
	if err := fs.SetXattrByIno(fi.SubvolID, fi.Ino, DosAttribXattrName, FormatDosAttrib(FileAttributeHidden|FileAttributeSystem|FileAttributeArchive)); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetXattrByIno(fi.SubvolID, fi.Ino, "user.linuxkey", []byte("orig-val")); err != nil {
		t.Fatal(err)
	}

	// Encode a multi-entry FILE_FULL_EA_INFORMATION chain:
	// 1) new mixed-case EA "MyTag" -> stored uppercase "user.MYTAG"
	// 2) case-insensitive update "LINUXKEY" -> updates existing "user.linuxkey"
	e1 := EncodeSingleEA(EAEntry{Name: "MyTag", Value: []byte("hello-ea")})
	e1Aligned := (len(e1) + 3) &^ 3
	e2 := EncodeSingleEA(EAEntry{Name: "LINUXKEY", Value: []byte("updated-val")})
	chain := make([]byte, e1Aligned+len(e2))
	copy(chain, e1)
	binary.LittleEndian.PutUint32(chain[0:4], uint32(e1Aligned))
	copy(chain[e1Aligned:], e2)

	parsed, err := ParseFullEABuffer(chain)
	if err != nil || len(parsed) != 2 {
		t.Fatalf("ParseFullEABuffer failed: len=%d err=%v", len(parsed), err)
	}
	if err := ApplyEAsToFS(fs, fi.SubvolID, fi.Ino, parsed); err != nil {
		t.Fatalf("ApplyEAsToFS failed: %v", err)
	}

	pairs, err := fs.ListXattrsWithValuesByIno(fi.SubvolID, fi.Ino)
	if err != nil {
		t.Fatal(err)
	}
	visible := VisibleEAsFromXattrs(pairs)
	if len(visible) != 2 {
		t.Fatalf("expected 2 visible EAs (user.DOSATTRIB hidden), got %+v", visible)
	}
	for _, v := range visible {
		if v.Name == "DOSATTRIB" {
			t.Fatalf("user.DOSATTRIB leaked into visible EA list!")
		}
	}

	// Verify exact packed EA size: (5 + 5 + 8) + (5 + 8 + 11) = 18 + 24 = 42
	wantPacked := uint32((5 + len("MYTAG") + len("hello-ea")) + (5 + len("linuxkey") + len("updated-val")))
	FillFileInfoWithXattrs(&fspFI, fi, 4096, false, pairs)
	if fspFI.EaSize != wantPacked {
		t.Fatalf("EaSize = %d, want %d", fspFI.EaSize, wantPacked)
	}
	if fspFI.FileAttributes != (FileAttributeHidden | FileAttributeSystem | FileAttributeArchive) {
		t.Fatalf("FileAttributes = 0x%x, want 0x26", fspFI.FileAttributes)
	}

	// Verify Linux-side xattr names (uppercase new EA + updated existing EA).
	valNew, err := fs.GetXattr("/.dotfile", "user.MYTAG")
	if err != nil || !bytes.Equal(valNew, []byte("hello-ea")) {
		t.Fatalf("GetXattr(user.MYTAG) = %q err=%v", string(valNew), err)
	}
	valUpd, err := fs.GetXattr("/.dotfile", "user.linuxkey")
	if err != nil || !bytes.Equal(valUpd, []byte("updated-val")) {
		t.Fatalf("GetXattr(user.linuxkey) = %q err=%v", string(valUpd), err)
	}

	// Delete EA with EaValueLength == 0 (case-insensitive "mytag")
	if err := ApplyEAsToFS(fs, fi.SubvolID, fi.Ino, []EAEntry{{Name: "mytag", Value: nil}}); err != nil {
		t.Fatalf("delete EA failed: %v", err)
	}
	if _, err := fs.GetXattr("/.dotfile", "user.MYTAG"); err == nil {
		t.Fatalf("expected user.MYTAG to be deleted")
	}

	// Modifying DOSATTRIB directly via EA must be rejected.
	if err := ApplyEAsToFS(fs, fi.SubvolID, fi.Ino, []EAEntry{{Name: "dosattrib", Value: []byte("0x0")}}); err == nil {
		t.Fatalf("expected DOSATTRIB mutation via EA to be rejected")
	}
}
