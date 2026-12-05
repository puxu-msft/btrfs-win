package vhdx

import (
	"bytes"
	"path/filepath"
	"runtime"
	"testing"
)

func TestCreateAndOpenDynamicAndFixedVHDX(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("virtdisk.dll VHDX creation only runs on Windows")
	}
	for _, fixed := range []bool{false, true} {
		name := "dynamic"
		if fixed {
			name = "fixed"
		}
		t.Run(name, func(t *testing.T) {
			p := filepath.Join(t.TempDir(), name+".vhdx")
			const diskSize = 64 * 1024 * 1024
			if err := Create(p, diskSize, fixed, true); err != nil {
				t.Fatalf("vhdx.Create(%s): %v", name, err)
			}
			if !HasVHDXSignature(p) {
				t.Fatalf("expected vhdxfile signature in %s", p)
			}

			dev, err := OpenDevice(p, false)
			if err != nil {
				t.Fatalf("OpenDevice(%s): %v", name, err)
			}
			if dev.Size() != diskSize {
				t.Fatalf("Size = %d, want %d", dev.Size(), diskSize)
			}

			z := make([]byte, 8192)
			if _, err := dev.ReadAt(z, 65536); err != nil {
				t.Fatal(err)
			}
			for i, b := range z {
				if b != 0 {
					t.Fatalf("expected zero at %d, got %d", i, b)
				}
			}

			payload := make([]byte, 16384)
			for i := range payload {
				payload[i] = byte((i*17 + 3) & 0xff)
			}
			off := int64(2*1024*1024 - 4096)
			if _, err := dev.WriteAt(payload, off); err != nil {
				t.Fatalf("WriteAt cross-block: %v", err)
			}
			if err := dev.Sync(); err != nil {
				t.Fatal(err)
			}
			if err := dev.Close(); err != nil {
				t.Fatal(err)
			}

			ro, err := OpenDevice(p, true)
			if err != nil {
				t.Fatalf("reopen RO: %v", err)
			}
			got := make([]byte, len(payload))
			if _, err := ro.ReadAt(got, off); err != nil {
				t.Fatalf("ReadAt RO: %v", err)
			}
			if !bytes.Equal(got, payload) {
				t.Fatalf("VHDX roundtrip mismatch across block boundary")
			}
			_ = ro.Close()
		})
	}
}
