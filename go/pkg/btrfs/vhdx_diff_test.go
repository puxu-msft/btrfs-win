package btrfs

import (
	"bytes"
	"crypto/sha256"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/vhdx"
)

func TestBtrfsOnDifferencingVHDX(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	tmp := t.TempDir()
	basePath := filepath.Join(tmp, "btrfs-base.vhdx")
	childPath := filepath.Join(tmp, "btrfs-child.avhdx")

	// 1. Format base.vhdx with native Btrfs mkfs and write initial file.
	opts := DefaultMkfsOptions()
	opts.Label = "vhdx-diff-base"
	if _, err := PrepareAndFormatPaths([]string{basePath}, 128*1024*1024, true, false, true, opts); err != nil {
		t.Fatalf("mkfs base.vhdx: %v", err)
	}
	baseDevs, err := OpenDevices(basePath, "", false)
	if err != nil {
		t.Fatal(err)
	}
	baseFS, err := OpenMulti(baseDevs)
	if err != nil {
		t.Fatal(err)
	}
	origContent := []byte("original-base-content-for-differencing-vhdx-test\n")
	if err := baseFS.WriteFile("/base.txt", origContent, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := baseFS.Close(); err != nil {
		t.Fatal(err)
	}
	for _, d := range baseDevs {
		_ = d.Close()
	}

	rawBaseBefore, err := os.ReadFile(basePath)
	if err != nil {
		t.Fatal(err)
	}
	baseHashBefore := sha256.Sum256(rawBaseBefore)

	// 2. Create child.avhdx differencing disk on top of base.vhdx.
	if err := vhdx.CreateDifferencing(basePath, childPath, true); err != nil {
		t.Fatalf("CreateDifferencing: %v", err)
	}

	// 3. Mutate Btrfs filesystem ONLY via child.avhdx: overwrite /base.txt, write 256 KiB file, create snapshot.
	childDevs, err := OpenDevices(childPath, "", false)
	if err != nil {
		t.Fatalf("OpenDevices child.avhdx: %v", err)
	}
	childFS, err := OpenMulti(childDevs)
	if err != nil {
		t.Fatalf("OpenMulti child.avhdx: %v", err)
	}
	updatedContent := []byte("updated-in-child-differencing-vhdx!\n")
	bigChild := bytes.Repeat([]byte("CHILD-DIFF-BLOCK-DATA-0123456789"), 8192) // 256 KiB
	if err := childFS.WriteFile("/base.txt", updatedContent, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := childFS.WriteFile("/child_256k.bin", bigChild, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := childFS.SubvolSnapshot("/", "/snap_child", true); err != nil {
		t.Fatal(err)
	}
	if err := childFS.Close(); err != nil {
		t.Fatal(err)
	}
	for _, d := range childDevs {
		_ = d.Close()
	}

	// 4. Verify base.vhdx is byte-for-byte untouched!
	rawBaseAfter, err := os.ReadFile(basePath)
	if err != nil {
		t.Fatal(err)
	}
	if sha256.Sum256(rawBaseAfter) != baseHashBefore {
		t.Fatalf("base.vhdx was modified when writing to child.avhdx!")
	}

	// 5. Reopen base.vhdx RO: still sees original content and no child files.
	baseRODevs, err := OpenDevices(basePath, "", true)
	if err != nil {
		t.Fatal(err)
	}
	baseRO, err := OpenMulti(baseRODevs)
	if err != nil {
		t.Fatal(err)
	}
	if rep, err := baseRO.Verify(); err != nil {
		t.Fatalf("base Verify failed: %v (rep=%+v)", err, rep)
	}
	gotBase, err := baseRO.ReadFile("/base.txt")
	if err != nil || !bytes.Equal(gotBase, origContent) {
		t.Fatalf("base /base.txt mismatch: got=%q err=%v", string(gotBase), err)
	}
	if _, err := baseRO.ReadFile("/child_256k.bin"); err == nil {
		t.Fatalf("base.vhdx unexpectedly sees child file")
	}
	_ = baseRO.Close()
	for _, d := range baseRODevs {
		_ = d.Close()
	}

	// 6. Reopen child.avhdx RO: sees updated content, big file, snapshot, and passes full Btrfs Verify!
	childRODevs, err := OpenDevices(childPath, "", true)
	if err != nil {
		t.Fatal(err)
	}
	childRO, err := OpenMulti(childRODevs)
	if err != nil {
		t.Fatal(err)
	}
	rep, err := childRO.Verify()
	if err != nil {
		t.Fatalf("child.avhdx Btrfs Verify failed: %v", err)
	}
	t.Logf("child.avhdx Verify OK: roots=%d tree_blocks=%d files=%d data_sectors=%d",
		rep.RootsChecked, rep.TreeBlocksChecked, rep.FilesChecked, rep.DataSectorsChecked)
	gotUpd, err := childRO.ReadFile("/base.txt")
	if err != nil || !bytes.Equal(gotUpd, updatedContent) {
		t.Fatalf("child /base.txt mismatch: got=%q err=%v", string(gotUpd), err)
	}
	gotBig, err := childRO.ReadFile("/child_256k.bin")
	if err != nil || !bytes.Equal(gotBig, bigChild) {
		t.Fatalf("child /child_256k.bin mismatch: len=%d err=%v", len(gotBig), err)
	}
	_ = childRO.Close()
	for _, d := range childRODevs {
		_ = d.Close()
	}
}
