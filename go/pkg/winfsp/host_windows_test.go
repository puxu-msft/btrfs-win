//go:build windows

package winfsp

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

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
		iface.Read == 0 || iface.Write == 0 || iface.ReadDirectory == 0 ||
		iface.Rename == 0 || iface.CanDelete == 0 || iface.Cleanup == 0 ||
		iface.DispatcherStopped == 0 {
		t.Fatalf("expected all core WinFsp callback slots to be initialized")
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

	resolved, fi, err := h.resolveCaseInsensitive(`\DIR1\DIR2\DIR3\DEEP.TXT`)
	if err != nil {
		t.Fatalf("case-insensitive lookup failed: %v", err)
	}
	if resolved != "/dir1/dir2/dir3/deep.txt" || !fi.IsRegular() {
		t.Fatalf("unexpected resolved=%q fi=%+v", resolved, fi)
	}

	// Missing leaf inside existing parent -> STATUS_OBJECT_NAME_NOT_FOUND
	_, _, err = h.resolveCaseInsensitive(`\dir1\no_such_file.txt`)
	if got := mapWinFspErr(err); got != StatusObjectNameNotFound {
		t.Fatalf("missing leaf status = 0x%08x, want STATUS_OBJECT_NAME_NOT_FOUND (0x%08x)", got, StatusObjectNameNotFound)
	}

	// Missing intermediate parent -> STATUS_OBJECT_PATH_NOT_FOUND
	_, _, err = h.resolveCaseInsensitive(`\no_such_dir\file.txt`)
	if got := mapWinFspErr(err); got != StatusObjectPathNotFound {
		t.Fatalf("missing parent status = 0x%08x, want STATUS_OBJECT_PATH_NOT_FOUND (0x%08x)", got, StatusObjectPathNotFound)
	}
}
