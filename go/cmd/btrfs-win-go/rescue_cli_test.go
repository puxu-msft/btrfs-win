package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func TestRescueZeroLogCLIGuardsAndExecution(t *testing.T) {
	dir := t.TempDir()
	img := filepath.Join(dir, "cli_rescue.img")
	mkOpts := btrfs.DefaultMkfsOptions()
	mkOpts.Label = "cli-zero-log"
	if _, err := btrfs.PrepareAndFormatPaths([]string{img}, 128*1024*1024, false, false, true, mkOpts); err != nil {
		t.Fatalf("mkfs: %v", err)
	}

	// Stamp a corrupt log_root onto all superblock mirrors.
	dev, err := blockdev.Open(img, false)
	if err != nil {
		t.Fatal(err)
	}
	sbBuf := make([]byte, btrfs.SuperblockSize)
	if _, err := dev.ReadAt(sbBuf, btrfs.SuperblockOffset0); err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	sb, err := btrfs.ParseSuperblock(sbBuf, btrfs.SuperblockOffset0)
	if err != nil {
		_ = dev.Close()
		t.Fatal(err)
	}
	sb.LogRoot = 0xdeadbeef000
	sb.LogRootTransID = sb.Generation + 1
	sb.LogRootLevel = 1
	for _, off := range btrfs.SuperblockOffsets {
		if off+btrfs.SuperblockSize > dev.Size() {
			continue
		}
		raw, err := sb.Marshal(uint64(off))
		if err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
		if _, err := dev.WriteAt(raw, off); err != nil {
			_ = dev.Close()
			t.Fatal(err)
		}
	}
	_ = dev.Sync()
	_ = dev.Close()

	hashOf := func(p string) string {
		b, rerr := os.ReadFile(p)
		if rerr != nil {
			t.Fatal(rerr)
		}
		h := sha256.Sum256(b)
		return hex.EncodeToString(h[:])
	}
	beforeHash := hashOf(img)

	// 1. Missing double confirmation -> non-zero error, warning printed, zero bytes changed.
	var outBuf, errBuf bytes.Buffer
	if err := cmdRescueWithStreams([]string{"zero-log", "-confirm", img}, &outBuf, &errBuf); err == nil {
		t.Fatalf("expected error when -i-understand-data-loss is missing")
	}
	if !strings.Contains(errBuf.String(), "0xdeadbeef000") || !strings.Contains(errBuf.String(), "-i-understand-data-loss") {
		t.Fatalf("expected warning with log_root and usage, got stderr:\n%s", errBuf.String())
	}
	if hashOf(img) != beforeHash {
		t.Fatalf("image modified despite missing confirmation")
	}

	// 2. Dry-run -> succeeds, prints preview, zero bytes changed.
	outBuf.Reset()
	errBuf.Reset()
	if err := cmdRescueWithStreams([]string{"zero-log", "-dry-run", img}, &outBuf, &errBuf); err != nil {
		t.Fatalf("dry-run failed: %v", err)
	}
	if !strings.Contains(outBuf.String(), "dry-run") || !strings.Contains(outBuf.String(), "0xdeadbeef000") {
		t.Fatalf("unexpected dry-run stdout:\n%s", outBuf.String())
	}
	if hashOf(img) != beforeHash {
		t.Fatalf("dry-run modified image")
	}

	// 3. Confirmed double-flag execution -> clears log_root across all mirrors.
	outBuf.Reset()
	errBuf.Reset()
	if err := cmdRescueWithStreams([]string{"zero-log", "-confirm", "-i-understand-data-loss", img}, &outBuf, &errBuf); err != nil {
		t.Fatalf("confirmed zero-log failed: %v", err)
	}
	if !strings.Contains(outBuf.String(), "Status:") || !strings.Contains(outBuf.String(), "cleared") {
		t.Fatalf("unexpected cleared stdout:\n%s", outBuf.String())
	}

	// 4. Second invocation -> clean no-op without modifying disk.
	afterHash := hashOf(img)
	outBuf.Reset()
	errBuf.Reset()
	if err := cmdRescueWithStreams([]string{"zero-log", img}, &outBuf, &errBuf); err != nil {
		t.Fatalf("second zero-log failed: %v", err)
	}
	if !strings.Contains(outBuf.String(), "no-op") {
		t.Fatalf("expected no-op output, got:\n%s", outBuf.String())
	}
	if hashOf(img) != afterHash {
		t.Fatalf("no-op modified image")
	}
}
