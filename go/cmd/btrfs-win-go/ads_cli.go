package main

import (
	"flag"
	"fmt"
	"strings"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func cmdAds(args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: ads <inspect|migrate> [flags] <devices>")
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	rest := args[1:]
	switch sub {
	case "inspect":
		return cmdAdsInspect(rest)
	case "migrate":
		return cmdAdsMigrate(rest)
	default:
		return fmt.Errorf("unknown ads subcommand %q (expected inspect or migrate)", args[0])
	}
}

func cmdAdsInspect(args []string) error {
	fl := flag.NewFlagSet("ads inspect", flag.ContinueOnError)
	part := fl.Int("part", 0, "1-based partition index (0 = auto-detect)")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	if err := fl.Parse(args); err != nil {
		return err
	}
	pos := fl.Args()
	if len(pos) != 1 {
		return fmt.Errorf("usage: ads inspect [-part N] [-scan-dir DIR] <devices>")
	}

	fs, devs, err := openROWithScanPart(pos[0], *scanDir, *part)
	if err != nil {
		return err
	}
	defer func() {
		_ = fs.Close()
		closeDevices(devs)
	}()

	rep, err := fs.InspectAdsLayout()
	if err != nil {
		return err
	}

	fmt.Println("ADS Layout Inspection:")
	fmt.Printf("  subvolumes_scanned: %d (writable=%d, readonly=%d)\n", rep.SubvolumesScanned, rep.WritableSubvolumes, rep.ReadOnlySubvolumes)
	fmt.Printf("  inodes_with_ads: %d\n", rep.InodesWithAds)
	fmt.Printf("  default_streams: %d (user.ads.<name>)\n", rep.DefaultStreams)
	fmt.Printf("  winbtrfs_streams: %d (user.<name>)\n", rep.WinBtrfsStreams)
	fmt.Printf("  reserved_user_xattrs: %d (DOSATTRIB/EA/reparse/casesensitive)\n", rep.ReservedUserXattrs)
	fmt.Printf("  mixed_inodes: %d\n", rep.MixedInodes)
	fmt.Printf("  conflicts: %d\n", rep.Conflicts)
	fmt.Printf("  detected_layout: %s\n", rep.DetectedLayout)

	for _, sv := range rep.Subvols {
		if sv.DefaultStreams > 0 || sv.WinBtrfsStreams > 0 || sv.ReservedUserXattrs > 0 || sv.ReadOnly {
			roTag := "rw"
			if sv.ReadOnly {
				roTag = "ro"
			}
			fmt.Printf("  subvol id=%d path=%s mode=%s inodes=%d default=%d winbtrfs=%d reserved=%d mixed=%d conflicts=%d\n",
				sv.SubvolID, sv.Path, roTag, sv.InodesWithAds, sv.DefaultStreams, sv.WinBtrfsStreams, sv.ReservedUserXattrs, sv.MixedInodes, sv.Conflicts)
		}
	}
	const maxShown = 32
	for i, c := range rep.ConflictDetails {
		if i >= maxShown {
			fmt.Printf("  ... and %d more conflict(s)\n", len(rep.ConflictDetails)-maxShown)
			break
		}
		fmt.Printf("  conflict: subvol=%d (%s) ino=%d %s -> %s (%s)\n",
			c.SubvolID, c.SubvolPath, c.Ino, c.SourceKey, c.TargetKey, c.Reason)
	}
	return nil
}

func cmdAdsMigrate(args []string) error {
	fl := flag.NewFlagSet("ads migrate", flag.ContinueOnError)
	toStr := fl.String("to", "", "target ADS layout: default|winbtrfs (required)")
	dryRun := fl.Bool("dry-run", false, "rehearse migration read-only without modifying the volume")
	conflictStr := fl.String("conflict", "error", "conflict policy when target xattr exists with different content: error|skip|overwrite")
	part := fl.Int("part", 0, "1-based partition index (0 = auto-detect)")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	if err := fl.Parse(args); err != nil {
		return err
	}
	pos := fl.Args()
	if strings.TrimSpace(*toStr) == "" || len(pos) != 1 {
		return fmt.Errorf("usage: ads migrate -to default|winbtrfs [-dry-run] [-conflict error|skip|overwrite] [-part N] [-scan-dir DIR] <devices>")
	}

	targetLayout, err := btrfs.ParseAdsLayout(*toStr)
	if err != nil {
		return err
	}
	conflictPolicy, err := btrfs.ParseAdsConflictPolicy(*conflictStr)
	if err != nil {
		return err
	}

	var fs *btrfs.FS
	var devs []blockdev.Device
	if *dryRun {
		fs, devs, err = openROWithScanPart(pos[0], *scanDir, *part)
	} else {
		fs, devs, err = openRWWithScanPart(pos[0], *scanDir, *part)
	}
	if err != nil {
		return err
	}
	defer func() {
		_ = fs.Close()
		closeDevices(devs)
	}()

	rep, err := fs.MigrateAdsLayout(btrfs.AdsMigrateOptions{
		TargetLayout: targetLayout,
		DryRun:       *dryRun,
		Conflict:     conflictPolicy,
	})
	if err != nil {
		return err
	}

	modeTag := "applied"
	if rep.DryRun {
		modeTag = "dry-run"
	} else if !rep.Committed {
		modeTag = "no-op"
	}
	fmt.Printf("ADS Layout Migration (%s):\n", modeTag)
	fmt.Printf("  target_layout: %s\n", rep.TargetLayout)
	fmt.Printf("  conflict_policy: %s\n", rep.ConflictPolicy)
	fmt.Printf("  subvolumes_scanned: %d (writable=%d, readonly_skipped=%d)\n", rep.SubvolumesScanned, rep.WritableSubvolumes, rep.ReadOnlySubvolsSkipped)
	fmt.Printf("  inodes_modified: %d\n", rep.InodesModified)
	fmt.Printf("  migrated: %d\n", rep.Migrated)
	fmt.Printf("  deduplicated_identical: %d\n", rep.Deduplicated)
	fmt.Printf("  overwritten_conflicts: %d\n", rep.Overwritten)
	fmt.Printf("  skipped_conflicts: %d\n", rep.SkippedConflicts)
	fmt.Printf("  reserved_preserved: %d\n", rep.ReservedPreserved)
	fmt.Printf("  committed: %v\n", rep.Committed)

	for _, sv := range rep.Subvols {
		if sv.SkippedReadOnly {
			fmt.Printf("  skipped readonly subvol id=%d path=%s (untouched_streams=%d, reserved=%d)\n",
				sv.SubvolID, sv.Path, sv.UntouchedStreams, sv.ReservedPreserved)
		} else if sv.Migrated > 0 || sv.Deduplicated > 0 || sv.Overwritten > 0 || sv.SkippedConflicts > 0 {
			fmt.Printf("  subvol id=%d path=%s migrated=%d dedup=%d overwritten=%d skipped_conflicts=%d reserved=%d\n",
				sv.SubvolID, sv.Path, sv.Migrated, sv.Deduplicated, sv.Overwritten, sv.SkippedConflicts, sv.ReservedPreserved)
		}
	}
	const maxShown = 32
	for i, c := range rep.ConflictDetails {
		if i >= maxShown {
			fmt.Printf("  ... and %d more conflict(s)\n", len(rep.ConflictDetails)-maxShown)
			break
		}
		fmt.Printf("  conflict: subvol=%d (%s) ino=%d %s -> %s (%s)\n",
			c.SubvolID, c.SubvolPath, c.Ino, c.SourceKey, c.TargetKey, c.Reason)
	}
	return nil
}
