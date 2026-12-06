package btrfs

import (
	"bytes"
	"fmt"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestPhase7NativeMkfsAllLayoutsAgainstLinux618(t *testing.T) {
	payload := deterministicPayload("p7_native_mkfs_data", 192*1024)
	var compBuf bytes.Buffer
	for i := 0; compBuf.Len() < 160*1024; i++ {
		fmt.Fprintf(&compBuf, "NATIVE_MKFS_ZSTD_ROW_%05d_NNNNNNNNNNNNNNNNNNNNNNNNNNNN\n", i)
	}
	compData := compBuf.Bytes()[:160*1024]

	cases := []struct {
		name        string
		numDevs     int
		sizeMiB     uint64
		csum        string
		dataProf    string
		metaProf    string
		features    string
		mountKernel bool
		expectQuota bool
	}{
		{"single_default_crc32c", 1, 128, "crc32c", "", "", "", true, false},
		{"single_xxhash", 1, 128, "xxhash", "", "", "", true, false},
		{"single_sha256", 1, 128, "sha256", "", "", "", true, false},
		{"single_blake2", 1, 128, "blake2", "", "", "", true, false},
		{"single_bgt", 1, 128, "crc32c", "", "", "block-group-tree", true, false},
		{"single_squota", 1, 128, "crc32c", "", "", "squota", true, true},
		{"single_mixed_bg", 1, 64, "crc32c", "", "", "mixed-bg", true, false},
		{"multi_2dev_raid1", 2, 128, "crc32c", "raid1", "raid1", "", true, false},
		{"multi_2dev_raid0_raid1", 2, 128, "crc32c", "raid0", "raid1", "", true, false},
		{"multi_4dev_raid10_raid1c3", 4, 128, "crc32c", "raid10", "raid1c3", "", true, false},
		{"multi_2dev_rst", 2, 128, "crc32c", "raid0", "raid1", "raid-stripe-tree", false, false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			paths := make([]string, tc.numDevs)
			for i := 0; i < tc.numDevs; i++ {
				paths[i] = filepath.Join(dir, fmt.Sprintf("d%d.img", i+1))
			}

			opts := DefaultMkfsOptions()
			opts.Label = "mkfs-" + tc.name
			var err error
			opts.CsumType, err = ParseCsumType(tc.csum)
			if err != nil {
				t.Fatal(err)
			}
			if tc.dataProf != "" {
				opts.DataProfile, err = ParseBlockGroupProfile(tc.dataProf)
				if err != nil {
					t.Fatal(err)
				}
				opts.HasDataProfile = true
			}
			if tc.metaProf != "" {
				opts.MetadataProfile, err = ParseBlockGroupProfile(tc.metaProf)
				if err != nil {
					t.Fatal(err)
				}
				opts.HasMetadataProfile = true
			}
			if err := ParseMkfsFeatures(tc.features, &opts); err != nil {
				t.Fatal(err)
			}

			rep, err := PrepareAndFormatPaths(paths, tc.sizeMiB*1024*1024, false, false, true, opts)
			if err != nil {
				t.Fatalf("PrepareAndFormatPaths(%s): %v", tc.name, err)
			}
			if rep.NumDevices != tc.numDevs {
				t.Fatalf("NumDevices=%d want %d", rep.NumDevices, tc.numDevs)
			}

			// Step 1: Verify freshly formatted empty volume passes Linux btrfs check BEFORE any Go writes
			// (runs native btrfs check on Linux runners or WSL2 on Windows when available).
			if canRunLinuxBtrfsCheck() {
				outEmpty := verifyMultiDevWSL(t, paths, map[string]string{}, tc.mountKernel, false)
				if tc.expectQuota && outEmpty != "" && (!strings.Contains(outEmpty, "checking quota groups") || strings.Contains(outEmpty, "checking quota groups skipped")) {
					t.Fatalf("expected checking quota groups on squota volume, got:\n%s", outEmpty)
				}
			}

			// Step 2: Open with Go engine, write regular + zstd compressed + subvol + snapshot, verify & close!
			fs, devs := openPool(t, paths, false)
			if err := fs.Mkdir("/app", 0o755); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFile("/app/raw.bin", payload, 0o644); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFileWithOptions("/app/comp.bin", compData, 0o644, WriteOptions{HasCompress: true, Compress: CompressZstd}); err != nil {
				t.Fatal(err)
			}
			if _, err := fs.SubvolCreate("/sv"); err != nil {
				t.Fatal(err)
			}
			if err := fs.WriteFile("/sv/item.bin", payload[:64*1024], 0o644); err != nil {
				t.Fatal(err)
			}
			if _, err := fs.SubvolSnapshot("/sv", "/sv_snap", true); err != nil {
				t.Fatal(err)
			}
			if _, err := fs.Verify(); err != nil {
				t.Fatalf("Go Verify after writes: %v", err)
			}
			closePool(t, fs, devs)

			// Step 3: Verify populated volume passes Linux btrfs check (+ kernel mount when root/WSL2 available)!
			if canRunLinuxBtrfsCheck() {
				expected := map[string]string{
					"/app/raw.bin":      sha256Hex(payload),
					"/app/comp.bin":     sha256Hex(compData),
					"/sv/item.bin":      sha256Hex(payload[:64*1024]),
					"/sv_snap/item.bin": sha256Hex(payload[:64*1024]),
				}
				outPop := verifyMultiDevWSL(t, paths, expected, tc.mountKernel, tc.mountKernel)
				if tc.expectQuota && outPop != "" && (!strings.Contains(outPop, "checking quota groups") || strings.Contains(outPop, "checking quota groups skipped")) {
					t.Fatalf("expected checking quota groups after writes on squota volume, got:\n%s", outPop)
				}
			} else {
				t.Logf("WSL2/native btrfs-progs unavailable; verified %s with Go engine fs.Verify()", tc.name)
			}
		})
	}
}

func TestPhase7NativeMkfsVHDXRoundtrip(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("native VHDX creation requires Windows")
	}
	dir := t.TempDir()
	vhdxPath := filepath.Join(dir, "btrfs_native.vhdx")
	opts := DefaultMkfsOptions()
	opts.Label = "win-vhdx"
	if _, err := PrepareAndFormatPaths([]string{vhdxPath}, 128*1024*1024, true, false, true, opts); err != nil {
		t.Fatalf("PrepareAndFormatPaths(vhdx): %v", err)
	}

	payload := deterministicPayload("vhdx_btrfs_file", 128*1024)
	fs, devs := openPool(t, []string{vhdxPath}, false)
	if err := fs.WriteFile("/from_vhdx.bin", payload, 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.SubvolCreate("/sv_vhdx"); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/sv_vhdx/hello.txt", []byte("hello-from-windows-vhdx\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	closePool(t, fs, devs)

	// Re-open RO via transparent VHDX detection and verify!
	fsRO, devsRO := openPool(t, []string{vhdxPath}, true)
	got, err := fsRO.ReadFile("/from_vhdx.bin")
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("readback from VHDX failed: err=%v", err)
	}
	if _, err := fsRO.Verify(); err != nil {
		t.Fatalf("Verify on VHDX failed: %v", err)
	}
	closePool(t, fsRO, devsRO)
}
