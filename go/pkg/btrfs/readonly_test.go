package btrfs

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

type goldenManifest struct {
	Images map[string]goldenImage `json:"images"`
}

type goldenImage struct {
	File       string            `json:"file"`
	Superblock map[string]string `json:"superblock"`
	Subvolumes []string          `json:"subvolumes"`
	Entries    []goldenEntry     `json:"entries"`
}

type goldenEntry struct {
	Path   string `json:"path"`
	Type   string `json:"type"`
	Size   uint64 `json:"size"`
	SHA256 string `json:"sha256"`
	Target string `json:"target"`
	Mode   uint32 `json:"mode"`
	NLink  uint32 `json:"nlink"`
	Ino    uint64 `json:"ino"`
}

func fixturesDir(t *testing.T) string {
	t.Helper()
	// go/pkg/btrfs -> ../../../tests/fixtures
	dir := filepath.Join("..", "..", "..", "tests", "fixtures")
	if _, err := os.Stat(filepath.Join(dir, "manifest.json")); err != nil {
		t.Skipf("golden fixtures not generated yet (%v); run tests/golden.ps1 -Action generate", err)
	}
	return dir
}

func TestReadOnlyGoldenFixtures(t *testing.T) {
	dir := fixturesDir(t)
	raw, err := os.ReadFile(filepath.Join(dir, "manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
	var manifest goldenManifest
	if err := json.Unmarshal(raw, &manifest); err != nil {
		t.Fatal(err)
	}

	for name, spec := range manifest.Images {
		name, spec := name, spec
		t.Run(name, func(t *testing.T) {
			imgPath := filepath.Join(dir, spec.File)
			dev, err := blockdev.Open(imgPath, true)
			if err != nil {
				t.Fatalf("open blockdev: %v", err)
			}
			defer dev.Close()

			fs, err := Open(dev)
			if err != nil {
				t.Fatalf("Open(%s): %v", name, err)
			}
			defer fs.Close()

			// 1. Verify entire filesystem (all tree blocks + csums + compressed extents)
			rep, err := fs.Verify()
			if err != nil {
				t.Fatalf("Verify(%s): %v", name, err)
			}
			if rep.TreeBlocksChecked == 0 {
				t.Fatalf("expected TreeBlocksChecked > 0")
			}

			// 2. StatFS & BlockGroups
			stfs, err := fs.StatFS()
			if err != nil {
				t.Fatalf("StatFS: %v", err)
			}
			if stfs.TotalBytes == 0 || stfs.SectorSize == 0 || stfs.NodeSize == 0 {
				t.Fatalf("invalid StatFS: %+v", stfs)
			}
			bgs, err := fs.BlockGroups()
			if err != nil {
				t.Fatalf("BlockGroups: %v", err)
			}
			if len(bgs) == 0 {
				t.Fatalf("expected non-empty BlockGroups")
			}

			// 3. Subvolumes count check
			svs, err := fs.ListSubvolumes()
			if err != nil {
				t.Fatalf("ListSubvolumes: %v", err)
			}
			if len(svs) != len(spec.Subvolumes) {
				t.Fatalf("subvolumes count = %d, want %d (got=%+v want=%v)", len(svs), len(spec.Subvolumes), svs, spec.Subvolumes)
			}

			// 4. Recursively walk from "/" and verify exact directory tree matches manifest!
			actualPaths := make(map[string]bool)
			var walk func(rel string)
			walk = func(rel string) {
				p := "/" + rel
				entries, err := fs.ReadDir(p)
				if err != nil {
					t.Fatalf("ReadDir(%q): %v", p, err)
				}
				for _, e := range entries {
					child := e.Name
					if rel != "" {
						child = rel + "/" + e.Name
					}
					actualPaths[child] = true
					if e.FileType == FTDir || e.IsSubvol {
						walk(child)
					}
				}
			}
			walk("")

			expectedPaths := make(map[string]bool, len(spec.Entries))
			for _, ent := range spec.Entries {
				expectedPaths[ent.Path] = true
				if !actualPaths[ent.Path] {
					t.Errorf("missing path in ReadDir walk: %s", ent.Path)
				}

				fi, err := fs.Stat("/" + ent.Path)
				if err != nil {
					t.Errorf("Stat(%q): %v", ent.Path, err)
					continue
				}

				switch ent.Type {
				case "dir":
					if !fi.IsDir() {
						t.Errorf("%s: expected dir, mode=0%o", ent.Path, fi.Mode)
					}
				case "symlink":
					if !fi.IsSymlink() {
						t.Errorf("%s: expected symlink, mode=0%o", ent.Path, fi.Mode)
					}
					target, err := fs.ReadLink("/" + ent.Path)
					if err != nil {
						t.Errorf("ReadLink(%q): %v", ent.Path, err)
					} else if target != ent.Target {
						t.Errorf("ReadLink(%q) = %q, want %q", ent.Path, target, ent.Target)
					}
				case "file":
					if !fi.IsRegular() {
						t.Errorf("%s: expected regular file, mode=0%o", ent.Path, fi.Mode)
					}
					if fi.Size != ent.Size {
						t.Errorf("%s: size = %d, want %d", ent.Path, fi.Size, ent.Size)
					}
					if ent.NLink > 0 && fi.NLink != ent.NLink {
						t.Errorf("%s: nlink = %d, want %d", ent.Path, fi.NLink, ent.NLink)
					}
					data, err := fs.ReadFile("/" + ent.Path)
					if err != nil {
						t.Errorf("ReadFile(%q): %v", ent.Path, err)
						continue
					}
					if uint64(len(data)) != ent.Size {
						t.Errorf("%s: len(ReadFile) = %d, want %d", ent.Path, len(data), ent.Size)
					}
					sum := sha256.Sum256(data)
					gotHex := hex.EncodeToString(sum[:])
					if gotHex != ent.SHA256 {
						t.Errorf("%s: sha256 = %s, want %s", ent.Path, gotHex, ent.SHA256)
					}

					// Test unaligned mid-file ReadAt on larger files
					if len(data) >= 10000 {
						off := int64(4093)
						buf := make([]byte, 5000)
						n, err := fs.ReadAt("/"+ent.Path, buf, off)
						if err != nil && !errors.Is(err, io.EOF) {
							t.Errorf("ReadAt(%q, off=%d): %v", ent.Path, off, err)
						} else if !bytes.Equal(buf[:n], data[off:off+int64(n)]) {
							t.Errorf("ReadAt(%q, off=%d) mismatch", ent.Path, off)
						}
					}
				}
			}

			for p := range actualPaths {
				if !expectedPaths[p] {
					t.Errorf("unexpected extra path discovered in walk: %s", p)
				}
			}
		})
	}
}

func TestDUPMirrorRecoveryAndCorruptDetection(t *testing.T) {
	dir := fixturesDir(t)
	raw, err := os.ReadFile(filepath.Join(dir, "default_crc32c.img"))
	if err != nil {
		t.Fatal(err)
	}

	// Copy image to memory device so we can corrupt specific bytes.
	mem := blockdev.NewMemoryDevice(append([]byte(nil), raw...), 512, false)
	fs, err := Open(mem)
	if err != nil {
		t.Fatal(err)
	}

	// Corrupt primary superblock magic/csum -> Open should fall back to backup superblock at 64 MiB.
	buf := make([]byte, 16)
	_, _ = mem.ReadAt(buf, SuperblockOffset0+0x40)
	corrupt := make([]byte, 16)
	_, _ = mem.WriteAt(corrupt, SuperblockOffset0+0x40)

	fs2, err := Open(mem)
	if err != nil {
		t.Fatalf("expected backup superblock fallback at 64 MiB, got error: %v", err)
	}
	if fs2.Superblock().Bytenr != SuperblockOffset1 {
		t.Fatalf("expected backup superblock at 0x%x, got 0x%x", SuperblockOffset1, fs2.Superblock().Bytenr)
	}
	// Restore primary superblock.
	_, _ = mem.WriteAt(buf, SuperblockOffset0+0x40)

	// Find a DUP metadata chunk and corrupt stripe 0 of the root tree block -> ReadLogical must fall back to stripe 1!
	offsets, err := fs.chunks.MapPhysical(fs.sb.Root, uint64(fs.sb.NodeSize))
	if err != nil {
		t.Fatal(err)
	}
	if len(offsets) == 2 {
		orig := make([]byte, 64)
		_, _ = mem.ReadAt(orig, offsets[0]+128)
		bad := make([]byte, 64)
		for i := range bad {
			bad[i] = orig[i] ^ 0xff
		}
		_, _ = mem.WriteAt(bad, offsets[0]+128)

		fs3, err := Open(mem)
		if err != nil {
			t.Fatalf("expected DUP mirror recovery on stripe 0 corruption, got: %v", err)
		}
		if _, err := fs3.ReadFile("/small.txt"); err != nil {
			t.Fatalf("ReadFile after DUP stripe 0 corruption failed: %v", err)
		}
		_ = fs3.Close()

		// Verify RW read-time self-healing restored stripe 0!
		healed := make([]byte, 64)
		_, _ = mem.ReadAt(healed, offsets[0]+128)
		if !bytes.Equal(healed, orig) {
			t.Fatalf("expected RW self-healing to restore corrupted DUP stripe 0")
		}

		// Now corrupt BOTH stripe 0 and stripe 1 -> must detect checksum error!
		_, _ = mem.WriteAt(bad, offsets[0]+128)
		_, _ = mem.WriteAt(bad, offsets[1]+128)
		if _, err := Open(mem); err == nil {
			t.Fatalf("expected checksum error when both DUP stripes are corrupted")
		}
	}
}

func TestUnsupportedChunkProfileError(t *testing.T) {
	cm := NewChunkMap(1)
	cm.Add(ChunkItem{
		Logical:    0x1000000,
		Length:     0x1000000,
		Type:       BlockGroupData | BlockGroupRAID5,
		NumStripes: 3,
		Stripes:    []Stripe{{DevID: 1, Offset: 0}, {DevID: 2, Offset: 0}, {DevID: 3, Offset: 0}},
	})
	_, err := cm.MapPhysical(0x1000000, 4096)
	if !errors.Is(err, ErrUnsupportedProfile) {
		t.Fatalf("expected ErrUnsupportedProfile, got %v", err)
	}
}
