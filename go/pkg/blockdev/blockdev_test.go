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

func TestFileDeviceConcurrentReadAt(t *testing.T) {
	dir := t.TempDir()
	img := filepath.Join(dir, "concurrent.img")
	raw := make([]byte, 256*1024)
	for i := range raw {
		raw[i] = byte((i * 31) ^ (i >> 8))
	}
	if err := os.WriteFile(img, raw, 0o600); err != nil {
		t.Fatal(err)
	}

	dev, err := Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()

	// Verify write-then-concurrent-read visibility across pooled handles.
	patch := []byte("CONCURRENT_VISIBLE_PATCH")
	if _, err := dev.WriteAt(patch, 4096); err != nil {
		t.Fatal(err)
	}
	copy(raw[4096:], patch)

	errCh := make(chan error, 16)
	for g := 0; g < 16; g++ {
		go func(id int) {
			buf := make([]byte, 4096)
			for i := 0; i < 64; i++ {
				off := int64(((id*17 + i*13) % 64) * 4096)
				if _, err := dev.ReadAt(buf, off); err != nil {
					errCh <- err
					return
				}
				if !bytes.Equal(buf, raw[off:off+4096]) {
					errCh <- errors.New("concurrent read data mismatch")
					return
				}
			}
			errCh <- nil
		}(g)
	}
	for g := 0; g < 16; g++ {
		if err := <-errCh; err != nil {
			t.Fatal(err)
		}
	}
}

func TestDiscardMemoryAndFile(t *testing.T) {
	buf := bytes.Repeat([]byte{0xAB}, 16384)
	mem := NewMemoryDevice(buf, 512, false)
	if err := mem.Discard(4096, 4096); err != nil {
		t.Fatalf("MemoryDevice.Discard: %v", err)
	}
	got := make([]byte, 16384)
	if _, err := mem.ReadAt(got, 0); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got[:4096], bytes.Repeat([]byte{0xAB}, 4096)) ||
		!bytes.Equal(got[4096:8192], make([]byte, 4096)) ||
		!bytes.Equal(got[8192:], bytes.Repeat([]byte{0xAB}, 8192)) {
		t.Fatalf("MemoryDevice.Discard did not zero exact target slice")
	}

	dir := t.TempDir()
	img := filepath.Join(dir, "sparse.img")
	if err := os.WriteFile(img, bytes.Repeat([]byte{0xCD}, 256*1024), 0o600); err != nil {
		t.Fatal(err)
	}
	dev, err := Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	if err := dev.Discard(65536, 65536); err != nil {
		t.Fatalf("FileDevice.Discard: %v", err)
	}
	head := make([]byte, 4096)
	mid := make([]byte, 65536)
	tail := make([]byte, 4096)
	_, _ = dev.ReadAt(head, 0)
	_, _ = dev.ReadAt(mid, 65536)
	_, _ = dev.ReadAt(tail, 131072)
	if !bytes.Equal(head, bytes.Repeat([]byte{0xCD}, 4096)) || !bytes.Equal(tail, bytes.Repeat([]byte{0xCD}, 4096)) {
		t.Fatalf("FileDevice.Discard corrupted bytes outside discard range")
	}
	// On NTFS sparse punch zeros mid; on non-sparse filesystems Discard is a safe no-op.
	if err := dev.Discard(0, 512*1024); !errors.Is(err, ErrOutOfBounds) {
		t.Fatalf("expected ErrOutOfBounds on over-size discard, got %v", err)
	}
}

