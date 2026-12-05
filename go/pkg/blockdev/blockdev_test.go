package blockdev

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestFileDeviceReadWrite(t *testing.T) {
	dir := t.TempDir()
	img := filepath.Join(dir, "disk.img")
	if err := os.WriteFile(img, make([]byte, 8192), 0o600); err != nil {
		t.Fatal(err)
	}

	dev, err := Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()

	if dev.Size() != 8192 {
		t.Fatalf("size = %d, want 8192", dev.Size())
	}

	payload := []byte("btrfs-blockdev-test")
	if n, err := dev.WriteAt(payload, 4096); err != nil || n != len(payload) {
		t.Fatalf("WriteAt failed: n=%d err=%v", n, err)
	}
	if err := dev.Sync(); err != nil {
		t.Fatalf("Sync failed: %v", err)
	}

	got := make([]byte, len(payload))
	if n, err := dev.ReadAt(got, 4096); err != nil || n != len(payload) {
		t.Fatalf("ReadAt failed: n=%d err=%v", n, err)
	}
	if !bytes.Equal(got, payload) {
		t.Fatalf("got %q, want %q", got, payload)
	}

	if _, err := dev.ReadAt(got, 8190); !errors.Is(err, ErrOutOfBounds) {
		t.Fatalf("expected ErrOutOfBounds, got %v", err)
	}

	roDev, err := Open(img, true)
	if err != nil {
		t.Fatal(err)
	}
	defer roDev.Close()
	if _, err := roDev.WriteAt(payload, 0); !errors.Is(err, ErrReadOnly) {
		t.Fatalf("expected ErrReadOnly, got %v", err)
	}
}
