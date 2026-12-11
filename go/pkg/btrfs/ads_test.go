package btrfs

import (
	"bytes"
	"path/filepath"
	"strings"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

func createTestAdsVolume(t *testing.T) (string, *FS, blockdev.Device) {
	t.Helper()
	img := filepath.Join(t.TempDir(), "ads_test.img")
	opts := DefaultMkfsOptions()
	opts.Label = "ADSTEST"
	if _, err := PrepareAndFormatPaths([]string{img}, 128*1024*1024, false, false, true, opts); err != nil {
		t.Fatalf("PrepareAndFormatPaths: %v", err)
	}
	dev, err := blockdev.OpenFile(img, false)
	if err != nil {
		t.Fatalf("OpenFile: %v", err)
	}
	fs, err := Open(dev)
	if err != nil {
		_ = dev.Close()
		t.Fatalf("Open: %v", err)
	}
	return img, fs, dev
}

func TestAdsInspectAndRoundTripMigrationWithReadOnlySnapshot(t *testing.T) {
	img, fs, dev := createTestAdsVolume(t)
	defer func() {
		if fs != nil {
			_ = fs.Close()
		}
		if dev != nil {
			_ = dev.Close()
		}
	}()

	// Populate root subvol (5) with default-layout ADS + all 4 WinBtrfs reserved keys + empty stream.
	if err := fs.WriteFile("/doc.txt", []byte("hello"), 0o644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if err := fs.SetXattr("/doc.txt", "user.ads.Zone.Identifier", []byte("[ZoneTransfer]\r\nZoneId=3\r\n")); err != nil {
		t.Fatalf("SetXattr Zone.Identifier: %v", err)
	}
	if err := fs.SetXattr("/doc.txt", "user.ads.EmptyStream", []byte{}); err != nil {
		t.Fatalf("SetXattr EmptyStream: %v", err)
	}
	if err := fs.SetXattr("/doc.txt", "user.DOSATTRIB", []byte("0x22")); err != nil {
		t.Fatalf("SetXattr DOSATTRIB: %v", err)
	}
	if err := fs.SetXattr("/doc.txt", "user.EA", []byte("ea-blob")); err != nil {
		t.Fatalf("SetXattr EA: %v", err)
	}
	if err := fs.SetXattr("/doc.txt", "user.reparse", []byte("rp-blob")); err != nil {
		t.Fatalf("SetXattr reparse: %v", err)
	}
	if err := fs.SetXattr("/doc.txt", "user.casesensitive", []byte("1")); err != nil {
		t.Fatalf("SetXattr casesensitive: %v", err)
	}
	if err := fs.SetXattr("/doc.txt", "security.NTACL", []byte("acl-bytes")); err != nil {
		t.Fatalf("SetXattr NTACL: %v", err)
	}

	// Create writable child subvolume + read-only snapshot of it.
	if _, err := fs.SubvolCreate("/work"); err != nil {
		t.Fatalf("SubvolCreate: %v", err)
	}
	if err := fs.WriteFile("/work/note.txt", []byte("subvol-data"), 0o644); err != nil {
		t.Fatalf("WriteFile /work/note.txt: %v", err)
	}
	if err := fs.SetXattr("/work/note.txt", "user.ads.Author", []byte("alice")); err != nil {
		t.Fatalf("SetXattr Author: %v", err)
	}
	if _, err := fs.SubvolSnapshot("/work", "/snap_ro", true); err != nil {
		t.Fatalf("SubvolSnapshot RO: %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync: %v", err)
	}

	// 1. Inspect before migration.
	insp, err := fs.InspectAdsLayout()
	if err != nil {
		t.Fatalf("InspectAdsLayout: %v", err)
	}
	if insp.SubvolumesScanned != 3 || insp.WritableSubvolumes != 2 || insp.ReadOnlySubvolumes != 1 {
		t.Fatalf("unexpected subvol counts: %+v", insp)
	}
	if insp.DefaultStreams != 4 || insp.WinBtrfsStreams != 0 || insp.ReservedUserXattrs != 4 || insp.DetectedLayout != "default" {
		t.Fatalf("unexpected initial inspect report: %+v", insp)
	}

	// 2. Dry-run migrate to winbtrfs must not modify disk or generation.
	genBefore := fs.Superblock().Generation
	dryRep, err := fs.MigrateAdsLayout(AdsMigrateOptions{
		TargetLayout: AdsLayoutWinBtrfs,
		DryRun:       true,
		Conflict:     AdsConflictError,
	})
	if err != nil {
		t.Fatalf("dry-run migrate: %v", err)
	}
	if dryRep.Committed || dryRep.Migrated != 3 || dryRep.ReadOnlySubvolsSkipped != 1 {
		t.Fatalf("unexpected dry-run report: %+v", dryRep)
	}
	if fs.Superblock().Generation != genBefore {
		t.Fatalf("dry-run changed superblock generation (%d -> %d)", genBefore, fs.Superblock().Generation)
	}

	// 3. Apply migrate default -> winbtrfs.
	mig1, err := fs.MigrateAdsLayout(AdsMigrateOptions{
		TargetLayout: AdsLayoutWinBtrfs,
		DryRun:       false,
		Conflict:     AdsConflictError,
	})
	if err != nil {
		t.Fatalf("migrate to winbtrfs: %v", err)
	}
	if !mig1.Committed || mig1.Migrated != 3 || mig1.ReadOnlySubvolsSkipped != 1 || mig1.ReservedPreserved != 4 {
		t.Fatalf("unexpected migrate->winbtrfs report: %+v", mig1)
	}

	// Verify writable subvols migrated, reserved keys preserved, and RO snapshot untouched!
	if v, err := fs.GetXattr("/doc.txt", "user.Zone.Identifier"); err != nil || string(v) != "[ZoneTransfer]\r\nZoneId=3\r\n" {
		t.Fatalf("expected user.Zone.Identifier, got %q err=%v", string(v), err)
	}
	if v, err := fs.GetXattr("/doc.txt", "user.EmptyStream"); err != nil || len(v) != 0 {
		t.Fatalf("expected empty user.EmptyStream, got len=%d err=%v", len(v), err)
	}
	if _, err := fs.GetXattr("/doc.txt", "user.ads.Zone.Identifier"); err == nil {
		t.Fatalf("source user.ads.Zone.Identifier should have been removed")
	}
	for _, rk := range []struct{ k, v string }{
		{"user.DOSATTRIB", "0x22"},
		{"user.EA", "ea-blob"},
		{"user.reparse", "rp-blob"},
		{"user.casesensitive", "1"},
		{"security.NTACL", "acl-bytes"},
	} {
		got, err := fs.GetXattr("/doc.txt", rk.k)
		if err != nil || string(got) != rk.v {
			t.Fatalf("reserved key %s corrupted: got %q err=%v", rk.k, string(got), err)
		}
	}
	if v, err := fs.GetXattr("/work/note.txt", "user.Author"); err != nil || string(v) != "alice" {
		t.Fatalf("writable subvol /work/note.txt not migrated: got %q err=%v", string(v), err)
	}
	// RO snapshot must retain original user.ads.Author untouched!
	if v, err := fs.GetXattr("/snap_ro/note.txt", "user.ads.Author"); err != nil || string(v) != "alice" {
		t.Fatalf("RO snapshot /snap_ro/note.txt was unexpectedly modified: got %q err=%v", string(v), err)
	}
	if _, err := fs.GetXattr("/snap_ro/note.txt", "user.Author"); err == nil {
		t.Fatalf("RO snapshot /snap_ro/note.txt must not have user.Author")
	}

	// 4. Round-trip migrate winbtrfs -> default.
	mig2, err := fs.MigrateAdsLayout(AdsMigrateOptions{
		TargetLayout: AdsLayoutDefault,
		DryRun:       false,
		Conflict:     AdsConflictError,
	})
	if err != nil {
		t.Fatalf("migrate back to default: %v", err)
	}
	if !mig2.Committed || mig2.Migrated != 3 || mig2.ReadOnlySubvolsSkipped != 1 {
		t.Fatalf("unexpected migrate->default report: %+v", mig2)
	}
	if v, err := fs.GetXattr("/doc.txt", "user.ads.Zone.Identifier"); err != nil || string(v) != "[ZoneTransfer]\r\nZoneId=3\r\n" {
		t.Fatalf("round-trip user.ads.Zone.Identifier mismatch: %q err=%v", string(v), err)
	}
	if v, err := fs.GetXattr("/doc.txt", "user.DOSATTRIB"); err != nil || string(v) != "0x22" {
		t.Fatalf("user.DOSATTRIB lost during round-trip: %q err=%v", string(v), err)
	}

	// 5. Re-open and run btrfs check -data to guarantee on-disk integrity!
	_ = fs.Close()
	fs = nil
	_ = dev.Close()
	dev = nil

	roDev, err := blockdev.OpenFile(img, true)
	if err != nil {
		t.Fatalf("reopen RO: %v", err)
	}
	defer roDev.Close()
	roFS, err := Open(roDev)
	if err != nil {
		t.Fatalf("reopen FS: %v", err)
	}
	defer roFS.Close()
	chk, err := roFS.Check(CheckOptions{CheckData: true})
	if err != nil || chk.Errors != 0 {
		t.Fatalf("btrfs check failed after ADS migration: err=%v errors=%d issues=%+v", err, chk.Errors, chk.Issues)
	}
}

func TestAdsMigrateConflictPoliciesAndReservedProtection(t *testing.T) {
	_, fs, dev := createTestAdsVolume(t)
	defer func() {
		_ = fs.Close()
		_ = dev.Close()
	}()

	if err := fs.WriteFile("/a.txt", []byte("a"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/b.txt", []byte("b"), 0o644); err != nil {
		t.Fatal(err)
	}
	// /a.txt has clean stream; /b.txt has identical dedup + divergent conflict.
	if err := fs.SetXattr("/a.txt", "user.ads.Clean", []byte("clean")); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetXattr("/b.txt", "user.ads.Same", []byte("same")); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetXattr("/b.txt", "user.Same", []byte("same")); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetXattr("/b.txt", "user.ads.Diff", []byte("from-default")); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetXattr("/b.txt", "user.Diff", []byte("from-winbtrfs")); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// Default -conflict error MUST fail closed with ZERO partial modifications (even /a.txt untouched!).
	if _, err := fs.MigrateAdsLayout(AdsMigrateOptions{TargetLayout: AdsLayoutWinBtrfs, Conflict: AdsConflictError}); err == nil {
		t.Fatalf("expected conflict error to fail closed")
	}
	if _, err := fs.GetXattr("/a.txt", "user.ads.Clean"); err != nil {
		t.Fatalf("/a.txt should remain untouched when conflict aborts pre-flight: %v", err)
	}

	// -conflict skip migrates /a.txt, deduplicates Same, and leaves Diff untouched.
	skipRep, err := fs.MigrateAdsLayout(AdsMigrateOptions{TargetLayout: AdsLayoutWinBtrfs, Conflict: AdsConflictSkip})
	if err != nil {
		t.Fatalf("skip migrate: %v", err)
	}
	if skipRep.Migrated != 1 || skipRep.Deduplicated != 1 || skipRep.SkippedConflicts != 1 {
		t.Fatalf("unexpected skip report: %+v", skipRep)
	}
	if _, err := fs.GetXattr("/b.txt", "user.ads.Same"); err == nil {
		t.Fatalf("identical source user.ads.Same should have been deduplicated")
	}
	if v, _ := fs.GetXattr("/b.txt", "user.Diff"); string(v) != "from-winbtrfs" {
		t.Fatalf("skipped conflict user.Diff should keep original value, got %q", string(v))
	}
	if v, _ := fs.GetXattr("/b.txt", "user.ads.Diff"); string(v) != "from-default" {
		t.Fatalf("skipped conflict user.ads.Diff should remain intact, got %q", string(v))
	}

	// -conflict overwrite resolves Diff by overwriting target and deleting source.
	ovRep, err := fs.MigrateAdsLayout(AdsMigrateOptions{TargetLayout: AdsLayoutWinBtrfs, Conflict: AdsConflictOverwrite})
	if err != nil {
		t.Fatalf("overwrite migrate: %v", err)
	}
	if ovRep.Overwritten != 1 {
		t.Fatalf("expected 1 overwritten conflict, got %+v", ovRep)
	}
	if v, _ := fs.GetXattr("/b.txt", "user.Diff"); !bytes.Equal(v, []byte("from-default")) {
		t.Fatalf("overwritten user.Diff = %q, want from-default", string(v))
	}
	if _, err := fs.GetXattr("/b.txt", "user.ads.Diff"); err == nil {
		t.Fatalf("source user.ads.Diff should be removed after overwrite")
	}

	// Reserved key collision: user.ads.DOSATTRIB MUST NEVER overwrite user.DOSATTRIB even with -conflict overwrite!
	if err := fs.SetXattr("/a.txt", "user.DOSATTRIB", []byte("0x20")); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetXattr("/a.txt", "user.ads.DOSATTRIB", []byte("evil")); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.MigrateAdsLayout(AdsMigrateOptions{TargetLayout: AdsLayoutWinBtrfs, Conflict: AdsConflictOverwrite}); err == nil || !strings.Contains(err.Error(), "reserved") {
		t.Fatalf("expected reserved-key collision failure even under overwrite, got err=%v", err)
	}
	if v, _ := fs.GetXattr("/a.txt", "user.DOSATTRIB"); string(v) != "0x20" {
		t.Fatalf("user.DOSATTRIB was clobbered: %q", string(v))
	}
}
