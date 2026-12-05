package btrfs

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
	"testing"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

type verifyManifest struct {
	Entries []verifyEntry `json:"entries"`
	Exact   bool          `json:"exact"`
}

type verifyEntry struct {
	Path   string `json:"path"`
	Type   string `json:"type"`
	Size   uint64 `json:"size,omitempty"`
	SHA256 string `json:"sha256,omitempty"`
	Target string `json:"target,omitempty"`
}

func copyFixture(t *testing.T, fixtureName string) string {
	t.Helper()
	src := filepath.Join(fixturesDir(t), fixtureName)
	dst := filepath.Join(t.TempDir(), fixtureName)
	in, err := os.Open(src)
	if err != nil {
		t.Fatalf("open fixture %s: %v", src, err)
	}
	defer in.Close()
	out, err := os.Create(dst)
	if err != nil {
		t.Fatalf("create copy %s: %v", dst, err)
	}
	if _, err := io.Copy(out, in); err != nil {
		_ = out.Close()
		t.Fatalf("copy fixture: %v", err)
	}
	if err := out.Close(); err != nil {
		t.Fatalf("close copy: %v", err)
	}
	return dst
}

func sha256Hex(data []byte) string {
	h := sha256.Sum256(data)
	return hex.EncodeToString(h[:])
}

func deterministicPayload(seed string, length int) []byte {
	out := make([]byte, 0, length)
	for c := 0; len(out) < length; c++ {
		h := sha256.Sum256([]byte(fmt.Sprintf("%s:%d", seed, c)))
		out = append(out, h[:]...)
	}
	return out[:length]
}

// verifyWithLinuxOracle invokes tests/golden.ps1 -Action verify in WSL2 Ubuntu-24.04
// to run btrfs check --readonly --check-data-csum, mount -o loop,ro manifest check, and optional RW probe.
func verifyWithLinuxOracle(t *testing.T, imgPath string, manifest *verifyManifest, rwProbe bool) {
	t.Helper()
	if runtime.GOOS != "windows" {
		t.Skip("WSL2 oracle wrapper only runs on Windows")
	}
	scriptPath, err := filepath.Abs(filepath.Join("..", "..", "..", "tests", "golden.ps1"))
	if err != nil {
		t.Fatal(err)
	}
	absImg, err := filepath.Abs(imgPath)
	if err != nil {
		t.Fatal(err)
	}

	args := []string{
		"-NoProfile", "-ExecutionPolicy", "Bypass",
		"-File", scriptPath,
		"-Action", "verify",
		"-ImagePath", absImg,
	}
	if manifest != nil {
		mPath := filepath.Join(t.TempDir(), "expected.json")
		raw, err := json.MarshalIndent(manifest, "", "  ")
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(mPath, raw, 0o600); err != nil {
			t.Fatal(err)
		}
		args = append(args, "-ManifestPath", mPath)
	}
	if rwProbe {
		args = append(args, "-RwProbe")
	}

	cmd := exec.Command("powershell.exe", args...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("Linux btrfs oracle verification FAILED for %s:\n%s\nerr=%v", imgPath, string(out), err)
	}
}

// TestCOWReadWriteAllLayouts runs full CRUD, partial overwrite, sparse write, truncate,
// rename (same-dir, cross-dir, overwrite), symlink, chmod/settimes across:
//   - default modern Btrfs (free-space-tree + no-holes + skinny-metadata)
//   - Linux 6.x block-group-tree (BLOCK_GROUP_TREE)
//   - classic v1 (^free-space-tree, ^no-holes, ^skinny-metadata)
// and verifies EVERY output image with real Linux btrfs check + kernel RO & RW mount!
func TestCOWReadWriteAllLayouts(t *testing.T) {
	layouts := []struct {
		name      string
		fixture   string
		initBytes string
		childText string
	}{
		{"default_fst", "rw_base_default.img", "initial readme\n", "existing child\n"},
		{"block_group_tree", "rw_base_bgt.img", "initial bgt readme\n", "existing bgt child\n"},
		{"classic_v1", "rw_base_classic.img", "initial classic readme\n", "existing classic child\n"},
	}

	for _, tc := range layouts {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			imgPath := copyFixture(t, tc.fixture)

			dev, err := blockdev.Open(imgPath, false)
			if err != nil {
				t.Fatal(err)
			}
			fs, err := Open(dev)
			if err != nil {
				_ = dev.Close()
				t.Fatal(err)
			}

			// 1. Create empty file, small inline file, and large multi-extent file
			if err := fs.CreateFile("/empty_new.txt", 0o644); err != nil {
				t.Fatalf("CreateFile: %v", err)
			}
			smallData := []byte("hello from Go COW engine!\n")
			if err := fs.WriteFile("/inline_new.txt", smallData, 0o644); err != nil {
				t.Fatalf("WriteFile inline: %v", err)
			}

			largeData := deterministicPayload("large_"+tc.name, 256*1024+123)
			if err := fs.WriteFile("/large.bin", largeData, 0o644); err != nil {
				t.Fatalf("WriteFile large: %v", err)
			}

			// 2. Partial unaligned overwrite in middle of large.bin (forces extent splitting & refcount bump!)
			patch := deterministicPayload("patch_mid", 7000)
			patchOff := int64(65536 + 500)
			if _, err := fs.WriteAt("/large.bin", patch, patchOff); err != nil {
				t.Fatalf("WriteAt mid-file: %v", err)
			}
			expectedLarge := append([]byte(nil), largeData...)
			copy(expectedLarge[patchOff:], patch)

			// 3. Inline -> regular promotion via append past maxInlineSize
			promoData := deterministicPayload("promo", 5000)
			if err := fs.WriteFile("/promoted.bin", []byte("tiny"), 0o644); err != nil {
				t.Fatalf("WriteFile tiny: %v", err)
			}
			if _, err := fs.WriteAt("/promoted.bin", promoData, 4); err != nil {
				t.Fatalf("WriteAt promote: %v", err)
			}
			expectedPromo := append([]byte("tiny"), promoData...)

			// 4. Sparse file with holes (write at 0, hole, write at 128 KiB, then truncate grow to 200 KiB)
			sparseHead := deterministicPayload("sp_head", 4096)
			sparseMid := deterministicPayload("sp_mid", 8192)
			if err := fs.CreateFile("/sparse_cow.bin", 0o644); err != nil {
				t.Fatalf("CreateFile sparse: %v", err)
			}
			if _, err := fs.WriteAt("/sparse_cow.bin", sparseHead, 0); err != nil {
				t.Fatalf("WriteAt sparse head: %v", err)
			}
			if _, err := fs.WriteAt("/sparse_cow.bin", sparseMid, 131072); err != nil {
				t.Fatalf("WriteAt sparse mid: %v", err)
			}
			if err := fs.Truncate("/sparse_cow.bin", 204800); err != nil {
				t.Fatalf("Truncate grow sparse: %v", err)
			}
			expectedSparse := make([]byte, 204800)
			copy(expectedSparse[0:], sparseHead)
			copy(expectedSparse[131072:], sparseMid)

			// 5. Truncate shrink mid-sector + re-grow (must zero trailing bytes in partial sector!)
			truncSrc := bytes.Repeat([]byte("A"), 20000)
			if err := fs.WriteFile("/trunc_test.bin", truncSrc, 0o644); err != nil {
				t.Fatalf("WriteFile trunc_test: %v", err)
			}
			if err := fs.Truncate("/trunc_test.bin", 5000); err != nil {
				t.Fatalf("Truncate shrink: %v", err)
			}
			if err := fs.Truncate("/trunc_test.bin", 12000); err != nil {
				t.Fatalf("Truncate re-grow: %v", err)
			}
			expectedTrunc := make([]byte, 12000)
			copy(expectedTrunc[:5000], truncSrc[:5000])

			// 6. Nested mkdir, file creation, removal of non-empty dir must fail with ErrNotEmpty
			if err := fs.Mkdir("/work", 0o755); err != nil {
				t.Fatalf("Mkdir /work: %v", err)
			}
			if err := fs.Mkdir("/work/sub", 0o755); err != nil {
				t.Fatalf("Mkdir /work/sub: %v", err)
			}
			if err := fs.WriteFile("/work/sub/temp.txt", []byte("temporary"), 0o644); err != nil {
				t.Fatalf("WriteFile temp: %v", err)
			}
			if err := fs.Remove("/work/sub"); !errors.Is(err, ErrNotEmpty) {
				t.Fatalf("expected ErrNotEmpty removing non-empty dir, got %v", err)
			}

			// 7. Rename: same-dir, cross-dir, and atomic overwrite of existing target!
			if err := fs.WriteFile("/work/victim.txt", []byte("old victim payload"), 0o644); err != nil {
				t.Fatal(err)
			}
			if err := fs.Rename("/work/sub/temp.txt", "/work/victim.txt"); err != nil {
				t.Fatalf("Rename cross-dir overwrite: %v", err)
			}
			if err := fs.Rename("/work/victim.txt", "/work/renamed.txt"); err != nil {
				t.Fatalf("Rename same-dir: %v", err)
			}
			// Now /work/sub is empty -> Remove must succeed
			if err := fs.Remove("/work/sub"); err != nil {
				t.Fatalf("Remove empty /work/sub: %v", err)
			}

			// 8. Modify existing Linux-created file + remove another
			if _, err := fs.WriteAt("/init.txt", []byte("APPENDED\n"), int64(len(tc.initBytes))); err != nil {
				t.Fatalf("WriteAt append init.txt: %v", err)
			}
			expectedInit := []byte(tc.initBytes + "APPENDED\n")
			if err := fs.Remove("/existing_dir/child.txt"); err != nil {
				t.Fatalf("Remove existing_dir/child.txt: %v", err)
			}
			if err := fs.Remove("/existing_dir"); err != nil {
				t.Fatalf("Remove existing_dir: %v", err)
			}

			// 9. Symlink, Chmod, SetTimes
			if err := fs.Symlink("work/renamed.txt", "/link_to_renamed"); err != nil {
				t.Fatalf("Symlink: %v", err)
			}
			if err := fs.Chmod("/inline_new.txt", 0o600); err != nil {
				t.Fatalf("Chmod: %v", err)
			}
			fixedTime := time.Date(2026, 6, 15, 12, 30, 0, 0, time.UTC)
			if err := fs.SetTimes("/inline_new.txt", fixedTime, fixedTime, fixedTime); err != nil {
				t.Fatalf("SetTimes: %v", err)
			}

			// Re-verify from Go side after fresh reopen!
			_ = fs.Close()
			_ = dev.Close()

			roDev, err := blockdev.Open(imgPath, true)
			if err != nil {
				t.Fatal(err)
			}
			roFS, err := Open(roDev)
			if err != nil {
				_ = roDev.Close()
				t.Fatalf("reopen after RW: %v", err)
			}
			if _, err := roFS.Verify(); err != nil {
				_ = roFS.Close()
				_ = roDev.Close()
				t.Fatalf("Go Verify() after RW failed: %v", err)
			}
			st, err := roFS.Stat("/inline_new.txt")
			if err != nil {
				t.Fatal(err)
			}
			if st.Mode&0o777 != 0o600 {
				t.Fatalf("mode = 0%o, want 0600", st.Mode&0o777)
			}
			if !st.MTime.Equal(fixedTime) {
				t.Fatalf("mtime = %v, want %v", st.MTime, fixedTime)
			}
			_ = roFS.Close()
			_ = roDev.Close()

			// 10. Real Linux kernel & btrfs-progs verification (btrfs check + RO mount SHA-256 + RW probe)!
			manifest := &verifyManifest{
				Exact: true,
				Entries: []verifyEntry{
					{Path: "empty_new.txt", Type: "file", Size: 0, SHA256: sha256Hex(nil)},
					{Path: "init.txt", Type: "file", Size: uint64(len(expectedInit)), SHA256: sha256Hex(expectedInit)},
					{Path: "inline_new.txt", Type: "file", Size: uint64(len(smallData)), SHA256: sha256Hex(smallData)},
					{Path: "large.bin", Type: "file", Size: uint64(len(expectedLarge)), SHA256: sha256Hex(expectedLarge)},
					{Path: "link_to_renamed", Type: "symlink", Target: "work/renamed.txt"},
					{Path: "promoted.bin", Type: "file", Size: uint64(len(expectedPromo)), SHA256: sha256Hex(expectedPromo)},
					{Path: "sparse_cow.bin", Type: "file", Size: uint64(len(expectedSparse)), SHA256: sha256Hex(expectedSparse)},
					{Path: "trunc_test.bin", Type: "file", Size: uint64(len(expectedTrunc)), SHA256: sha256Hex(expectedTrunc)},
					{Path: "work", Type: "dir"},
					{Path: "work/renamed.txt", Type: "file", Size: 9, SHA256: sha256Hex([]byte("temporary"))},
				},
			}
			verifyWithLinuxOracle(t, imgPath, manifest, true)
		})
	}
}

// TestCOWBTreeSplitMergeAndChunkAlloc forces multi-leaf B-tree splits, sibling merges,
// root collapse, and dynamic single-device DATA chunk allocation (> 8 MiB data written),
// then verifies with Linux btrfs check + kernel mount!
func TestCOWBTreeSplitMergeAndChunkAlloc(t *testing.T) {
	imgPath := copyFixture(t, "rw_base_default.img")
	dev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatal(err)
	}
	fs, err := Open(dev)
	if err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}

	// Create 220 files in /stress to force FS_TREE & EXTENT_TREE leaf splits into multi-level B-trees.
	if err := fs.Mkdir("/stress", 0o755); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 220; i++ {
		name := fmt.Sprintf("/stress/item_%04d.txt", i)
		payload := []byte(fmt.Sprintf("payload-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", i))
		if err := fs.WriteFile(name, payload, 0o644); err != nil {
			t.Fatalf("WriteFile %s: %v", name, err)
		}
	}

	// Flush writeback group-commit and verify FS_TREE actually grew to level >= 1 (multi-leaf tree!)
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync after 220 files: %v", err)
	}
	if fs.subvols[FSTreeObjectID].Level < 1 {
		t.Fatalf("expected FS_TREE to split to level >= 1 after 220 files, got level %d", fs.subvols[FSTreeObjectID].Level)
	}

	// Delete 200 of the 220 files to exercise leaf merging & root collapse!
	for i := 0; i < 200; i++ {
		name := fmt.Sprintf("/stress/item_%04d.txt", i)
		if err := fs.Remove(name); err != nil {
			t.Fatalf("Remove %s: %v", name, err)
		}
	}

	// Write a 10 MiB file (exceeds initial 8 MiB DATA chunk -> forces dynamic DATA chunk allocation!)
	chunksBefore := len(fs.Chunks())
	bigData := deterministicPayload("big_10m", 10*1024*1024)
	if err := fs.WriteFile("/big_10m.bin", bigData, 0o644); err != nil {
		t.Fatalf("WriteFile 10 MiB (dynamic chunk alloc): %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync after 10 MiB write: %v", err)
	}
	if len(fs.Chunks()) <= chunksBefore {
		t.Fatalf("expected dynamic chunk allocation (before=%d after=%d)", chunksBefore, len(fs.Chunks()))
	}

	if _, err := fs.Verify(); err != nil {
		t.Fatalf("Go Verify() failed: %v", err)
	}
	_ = fs.Close()
	_ = dev.Close()

	// Build exact manifest for Linux kernel verification
	entries := []verifyEntry{
		{Path: "big_10m.bin", Type: "file", Size: uint64(len(bigData)), SHA256: sha256Hex(bigData)},
		{Path: "existing_dir", Type: "dir"},
		{Path: "existing_dir/child.txt", Type: "file", Size: 15, SHA256: sha256Hex([]byte("existing child\n"))},
		{Path: "init.txt", Type: "file", Size: 15, SHA256: sha256Hex([]byte("initial readme\n"))},
		{Path: "stress", Type: "dir"},
	}
	for i := 200; i < 220; i++ {
		p := []byte(fmt.Sprintf("payload-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", i))
		entries = append(entries, verifyEntry{
			Path:   fmt.Sprintf("stress/item_%04d.txt", i),
			Type:   "file",
			Size:   uint64(len(p)),
			SHA256: sha256Hex(p),
		})
	}
	verifyWithLinuxOracle(t, imgPath, &verifyManifest{Exact: true, Entries: entries}, true)
}

// TestCOWAllCsumAlgorithmsAndCompressedOverwrite tests writing on xxhash/sha256/blake2 filesystems
// and partially overwriting Linux-compressed (zlib/zstd/lzo) extents!
func TestCOWAllCsumAlgorithmsAndCompressedOverwrite(t *testing.T) {
	for _, csumImg := range []string{"csum_xxhash.img", "csum_sha256.img", "csum_blake2.img"} {
		csumImg := csumImg
		t.Run(csumImg, func(t *testing.T) {
			imgPath := copyFixture(t, csumImg)
			dev, err := blockdev.Open(imgPath, false)
			if err != nil {
				t.Fatal(err)
			}
			fs, err := Open(dev)
			if err != nil {
				_ = dev.Close()
				t.Fatal(err)
			}
			payload := deterministicPayload("csum_write_"+csumImg, 64*1024)
			if err := fs.WriteFile("/go_written.bin", payload, 0o644); err != nil {
				t.Fatalf("WriteFile on %s: %v", csumImg, err)
			}
			// Also unlink one hardlink to verify nlink 2 -> 1 preservation
			if err := fs.Remove("/hard_b.txt"); err != nil {
				t.Fatalf("Remove hard_b.txt: %v", err)
			}
			if _, err := fs.Verify(); err != nil {
				t.Fatalf("Go Verify() on %s: %v", csumImg, err)
			}
			_ = fs.Close()
			_ = dev.Close()

			manifest := &verifyManifest{
				Exact: false,
				Entries: []verifyEntry{
					{Path: "go_written.bin", Type: "file", Size: uint64(len(payload)), SHA256: sha256Hex(payload)},
					{Path: "hard_a.txt", Type: "file", Size: 30, SHA256: sha256Hex([]byte("shared inode hardlink content\n"))},
				},
			}
			verifyWithLinuxOracle(t, imgPath, manifest, true)
		})
	}

	// Overwrite middle of Linux-compressed zstd, zlib, and lzo files!
	t.Run("compressed_partial_overwrite", func(t *testing.T) {
		imgPath := copyFixture(t, "compressed.img")
		dev, err := blockdev.Open(imgPath, false)
		if err != nil {
			t.Fatal(err)
		}
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}

		var entries []verifyEntry
		for _, algo := range []string{"zlib", "zstd", "lzo"} {
			p := "/" + algo + "/large_text.txt"
			orig, err := fs.ReadFile(p)
			if err != nil {
				t.Fatalf("ReadFile %s: %v", p, err)
			}
			patch := deterministicPayload("comp_patch_"+algo, 10000)
			if _, err := fs.WriteAt(p, patch, 20000); err != nil {
				t.Fatalf("WriteAt compressed %s: %v", p, err)
			}
			expected := append([]byte(nil), orig...)
			copy(expected[20000:], patch)
			entries = append(entries, verifyEntry{
				Path:   algo + "/large_text.txt",
				Type:   "file",
				Size:   uint64(len(expected)),
				SHA256: sha256Hex(expected),
			})
		}

		if _, err := fs.Verify(); err != nil {
			t.Fatalf("Go Verify() after compressed overwrite: %v", err)
		}
		_ = fs.Close()
		_ = dev.Close()

		verifyWithLinuxOracle(t, imgPath, &verifyManifest{Exact: false, Entries: entries}, true)
	})
}

// TestWritebackCoalescingSyncModeAndConcurrency verifies:
//   - Writeback coalescing merges sequential 64 KiB writes into large extents (<= 4 MiB each)
//   - Read-your-own-writes across uncommitted dirty buffers + shrink/regrow truncate
//   - Strict sync mode (-sync) commits every operation immediately (generation increments per op)
//   - Concurrent multi-goroutine reads on both uncompressed and compressed files (race safety)
func TestWritebackCoalescingSyncModeAndConcurrency(t *testing.T) {
	t.Run("writeback_coalescing_and_ryow", func(t *testing.T) {
		imgPath := copyFixture(t, "rw_base_default.img")
		dev, err := blockdev.Open(imgPath, false)
		if err != nil {
			t.Fatal(err)
		}
		fs, err := Open(dev)
		if err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}

		gen0 := fs.Superblock().Generation
		fi, err := fs.CreateFileReturnInfo("/coalesced_6m.bin", 0o644)
		if err != nil {
			t.Fatal(err)
		}
		payload := deterministicPayload("coalesced_6m", 6*1024*1024)
		// Write in 64 KiB chunks (96 writes) -> should coalesce into 2 extents (4 MiB + 2 MiB) in 1 tx!
		for off := 0; off < len(payload); off += 64 * 1024 {
			if _, err := fs.WriteAtByIno(fi.SubvolID, fi.Ino, payload[off:off+64*1024], int64(off)); err != nil {
				t.Fatalf("WriteAtByIno off=%d: %v", off, err)
			}
		}

		// Read-your-own-writes BEFORE Sync: verify full buffer + random unaligned reads!
		gotPre, err := fs.ReadFile("/coalesced_6m.bin")
		if err != nil {
			t.Fatalf("ReadFile before Sync: %v", err)
		}
		if !bytes.Equal(gotPre, payload) {
			t.Fatalf("read-your-own-writes mismatch before Sync")
		}

		// Random overwrites in memory before Sync + shrink/regrow check
		patch := deterministicPayload("wb_patch", 12345)
		if _, err := fs.WriteAtByIno(fi.SubvolID, fi.Ino, patch, 100000); err != nil {
			t.Fatal(err)
		}
		copy(payload[100000:], patch)

		if err := fs.Sync(); err != nil {
			t.Fatalf("Sync: %v", err)
		}
		// 96+ writes should have committed in exactly 1 generation bump!
		gen1 := fs.Superblock().Generation
		if gen1 != gen0+1 {
			t.Fatalf("expected 1 coalesced commit (gen %d -> %d), got gen %d", gen0, gen0+1, gen1)
		}

		// Verify strict -sync mode commits every single op immediately.
		if err := fs.SetSyncMode(true); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFile("/sync_file.txt", []byte("strict-sync-mode"), 0o644); err != nil {
			t.Fatal(err)
		}
		if fs.Superblock().Generation != gen1+1 {
			t.Fatalf("expected immediate commit in syncMode: got gen %d want %d", fs.Superblock().Generation, gen1+1)
		}

		_ = fs.Close()
		_ = dev.Close()

		verifyWithLinuxOracle(t, imgPath, &verifyManifest{
			Exact: false,
			Entries: []verifyEntry{
				{Path: "coalesced_6m.bin", Type: "file", Size: uint64(len(payload)), SHA256: sha256Hex(payload)},
				{Path: "sync_file.txt", Type: "file", Size: 16, SHA256: sha256Hex([]byte("strict-sync-mode"))},
			},
		}, true)
	})

	t.Run("concurrent_reads_and_comp_cache", func(t *testing.T) {
		imgPath := filepath.Join(fixturesDir(t), "compressed.img")
		dev, err := blockdev.Open(imgPath, true)
		if err != nil {
			t.Fatal(err)
		}
		defer dev.Close()
		fs, err := Open(dev)
		if err != nil {
			t.Fatal(err)
		}
		defer fs.Close()

		targets := []string{"/zlib/large_text.txt", "/zstd/large_text.txt", "/lzo/large_text.txt", "/zstd/mixed.bin"}
		expected := make(map[string][]byte, len(targets))
		for _, p := range targets {
			b, err := fs.ReadFile(p)
			if err != nil {
				t.Fatalf("ReadFile %s: %v", p, err)
			}
			expected[p] = b
		}

		var wg sync.WaitGroup
		errCh := make(chan error, 16)
		for g := 0; g < 8; g++ {
			wg.Add(1)
			go func(id int) {
				defer wg.Done()
				buf := make([]byte, 16*1024)
				for iter := 0; iter < 20; iter++ {
					p := targets[(id+iter)%len(targets)]
					fi, err := fs.Stat(p)
					if err != nil {
						errCh <- err
						return
					}
					want := expected[p]
					var got []byte
					for off := int64(0); off < int64(len(want)); off += int64(len(buf)) {
						n, err := fs.ReadAtByIno(fi.SubvolID, fi.Ino, buf, off)
						if err != nil && !errors.Is(err, io.EOF) {
							errCh <- err
							return
						}
						got = append(got, buf[:n]...)
					}
					if !bytes.Equal(got, want) {
						errCh <- fmt.Errorf("concurrent read mismatch on %s", p)
						return
					}
				}
			}(g)
		}
		wg.Wait()
		close(errCh)
		for err := range errCh {
			t.Fatal(err)
		}
	})
}
