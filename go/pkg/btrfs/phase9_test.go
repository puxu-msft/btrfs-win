package btrfs

import (
	"bytes"
	"path/filepath"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
)

func TestPhase9HelpersLabelSubvolExactSymlink(t *testing.T) {
	dir := t.TempDir()
	img := filepath.Join(dir, "p9.img")
	opts := DefaultMkfsOptions()
	opts.Label = "ORIGLBL"
	if _, err := PrepareAndFormatPaths([]string{img}, 128<<20, false, false, true, opts); err != nil {
		t.Fatalf("PrepareAndFormatPaths: %v", err)
	}

	devs, err := OpenDevicesFull(img, "", false, vhdx.OpenOptions{}, 0)
	if err != nil {
		t.Fatalf("OpenDevicesFull: %v", err)
	}
	closeDevs := func(ds []blockdev.Device) {
		for _, d := range ds {
			_ = d.Close()
		}
	}
	fs, err := OpenMulti(devs)
	if err != nil {
		closeDevs(devs)
		t.Fatalf("OpenMulti: %v", err)
	}
	defer func() {
		_ = fs.Close()
		closeDevs(devs)
	}()

	// 1. SetVolumeLabel persists across reopen
	if err := fs.SetVolumeLabel("NEWLABEL"); err != nil {
		t.Fatalf("SetVolumeLabel: %v", err)
	}
	sb1 := fs.Superblock()
	if got := sb1.LabelString(); got != "NEWLABEL" {
		t.Fatalf("LabelString = %q, want NEWLABEL", got)
	}

	// 2. Case-sensitive ResolveExact & LookupDirEntryByName
	if err := fs.CreateFile("/CaseFile.txt", 0o644); err != nil {
		t.Fatalf("CreateFile CaseFile: %v", err)
	}
	if err := fs.CreateFile("/casefile.txt", 0o644); err != nil {
		t.Fatalf("CreateFile casefile: %v", err)
	}
	if _, err := fs.WriteAt("/CaseFile.txt", []byte("UPPER"), 0); err != nil {
		t.Fatalf("WriteAt UPPER: %v", err)
	}
	if _, err := fs.WriteAt("/casefile.txt", []byte("lower"), 0); err != nil {
		t.Fatalf("WriteAt lower: %v", err)
	}
	if p, _, _, err := fs.ResolveExact("/CaseFile.txt"); err != nil || p != "/CaseFile.txt" {
		t.Fatalf("ResolveExact CaseFile: %q %v", p, err)
	}
	if _, _, _, err := fs.ResolveExact("/CASEFILE.TXT"); err == nil {
		t.Fatalf("ResolveExact should reject mismatched case")
	}
	rootFI, err := fs.Stat("/")
	if err != nil {
		t.Fatalf("Stat /: %v", err)
	}
	if entry, _, err := fs.LookupDirEntryByName(rootFI.SubvolID, rootFI.Ino, "casefile.txt", true); err != nil || entry.Name != "casefile.txt" {
		t.Fatalf("LookupDirEntryByName exact: %+v %v", entry, err)
	}
	if _, _, err := fs.LookupDirEntryByName(rootFI.SubvolID, rootFI.Ino, "CASEFILE.TXT", true); err == nil {
		t.Fatalf("LookupDirEntryByName exact should fail for uppercase")
	}
	if entry, _, err := fs.LookupDirEntryByName(rootFI.SubvolID, rootFI.Ino, "CASEFILE.TXT", false); err != nil || entry.Name == "" {
		t.Fatalf("LookupDirEntryByName case-insensitive: %+v %v", entry, err)
	}

	// 3. ConvertToSymlink & ConvertSymlinkToFile
	if err := fs.CreateFile("/mylink", 0o644); err != nil {
		t.Fatalf("CreateFile mylink: %v", err)
	}
	if err := fs.ConvertToSymlink("/mylink", "CaseFile.txt"); err != nil {
		t.Fatalf("ConvertToSymlink: %v", err)
	}
	fi, err := fs.Stat("/mylink")
	if err != nil || !fi.IsSymlink() {
		t.Fatalf("expected symlink after ConvertToSymlink: %+v %v", fi, err)
	}
	if tgt, err := fs.ReadLinkByIno(fi.SubvolID, fi.Ino); err != nil || tgt != "CaseFile.txt" {
		t.Fatalf("ReadLinkByIno = %q %v", tgt, err)
	}
	if err := fs.ConvertSymlinkToFile("/mylink"); err != nil {
		t.Fatalf("ConvertSymlinkToFile: %v", err)
	}
	if fi2, err := fs.Stat("/mylink"); err != nil || fi2.IsSymlink() {
		t.Fatalf("expected regular file after ConvertSymlinkToFile: %+v %v", fi2, err)
	}

	// 4. Create subvolume @work and mount it as root via SetMountRootSubvol
	svID, err := fs.SubvolCreate("/@work")
	if err != nil {
		t.Fatalf("SubvolCreate @work: %v", err)
	}
	if err := fs.CreateFile("/@work/inside.txt", 0o644); err != nil {
		t.Fatalf("CreateFile inside: %v", err)
	}
	if _, err := fs.WriteAt("/@work/inside.txt", []byte("subvol-data"), 0); err != nil {
		t.Fatalf("WriteAt inside: %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync: %v", err)
	}

	// Reopen, verify label persisted and SetMountRootSubvol isolates @work
	_ = fs.Close()
	closeDevs(devs)

	devs2, err := OpenDevicesFull(img, "", false, vhdx.OpenOptions{}, 0)
	if err != nil {
		t.Fatalf("reopen devs: %v", err)
	}
	fs2, err := OpenMulti(devs2)
	if err != nil {
		closeDevs(devs2)
		t.Fatalf("reopen fs: %v", err)
	}
	defer func() {
		_ = fs2.Close()
		closeDevs(devs2)
	}()
	sb2 := fs2.Superblock()
	if got := sb2.LabelString(); got != "NEWLABEL" {
		t.Fatalf("reopened LabelString = %q, want NEWLABEL", got)
	}
	resolvedID, err := fs2.ResolveSubvolSpec("@work")
	if err != nil || resolvedID != svID {
		t.Fatalf("ResolveSubvolSpec(@work) = (%d, %v), want %d", resolvedID, err, svID)
	}
	if err := fs2.SetMountRootSubvol(resolvedID); err != nil {
		t.Fatalf("SetMountRootSubvol: %v", err)
	}
	data, err := fs2.ReadFile("/inside.txt")
	if err != nil || !bytes.Equal(data, []byte("subvol-data")) {
		t.Fatalf("ReadFile /inside.txt in @work root: %q %v", string(data), err)
	}
	if _, err := fs2.Stat("/CaseFile.txt"); err == nil {
		t.Fatalf("top-level file /CaseFile.txt must NOT be visible when mounted at @work")
	}

	// Verify offline check passes with 0 errors
	rep, err := fs2.Check(CheckOptions{CheckData: true})
	if err != nil || rep.Remaining != 0 {
		t.Fatalf("Check after phase9 mutations: err=%v rep=%+v", err, rep)
	}
}
