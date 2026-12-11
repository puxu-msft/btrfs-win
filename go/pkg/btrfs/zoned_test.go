package btrfs

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

func TestZonedBtrfsFullSWRAndMixedConvLifecycle(t *testing.T) {
	for _, tc := range []struct {
		name      string
		convZones uint32
	}{
		{"FullSWR_Conv0", 0},
		{"MixedConv2_SWR", 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			imgPath := filepath.Join(dir, "zoned.img")
			evPath := filepath.Join(dir, "events.jsonl")

			opts := DefaultMkfsOptions()
			opts.Label = "zoned-" + tc.name
			opts.SimpleQuota = true
			rep, err := PrepareAndFormatZonedEmuPaths([]string{imgPath}, 128*1024*1024, blockdev.EmulatedZonedOptions{
				Model:        blockdev.ZonedModelHostManaged,
				ZoneSize:     8 * 1024 * 1024,
				SectorSize:   4096,
				ConvZones:    tc.convZones,
				MaxOpenZones: 4, // tight quota to exercise auto-CloseZone!
			}, true, opts)
			if err != nil {
				t.Fatalf("PrepareAndFormatZonedEmuPaths: %v", err)
			}
			if rep.IncompatFlags&IncompatZoned == 0 {
				t.Fatalf("expected IncompatZoned in mkfs report: 0x%x", rep.IncompatFlags)
			}

			// Opening the raw image WITHOUT ZonedDevice (plain OpenFile) must fail clearly!
			plainDev, err := blockdev.OpenFile(imgPath, true)
			if err != nil {
				t.Fatalf("OpenFile: %v", err)
			}
			if _, oerr := Open(plainDev); oerr == nil {
				_ = plainDev.Close()
				t.Fatalf("expected Open on non-ZonedDevice for INCOMPAT_ZONED image to fail")
			}
			_ = plainDev.Close()

			// Open via blockdev.Open (auto-detects <path>.zoned.json!).
			dev, err := blockdev.Open(imgPath, false)
			if err != nil {
				t.Fatalf("blockdev.Open: %v", err)
			}
			fsOpts := DefaultFSOptions()
			fsOpts.Compression = CompressZstd
			fsOpts.EventLog = NewEventLog(evPath)
			fs, err := OpenWithFSOptions(dev, fsOpts)
			if err != nil {
				_ = dev.Close()
				t.Fatalf("OpenWithFSOptions: %v", err)
			}
			if !fs.IsZoned() || fs.ZoneSize() != 8*1024*1024 {
				t.Fatalf("unexpected IsZoned=%v ZoneSize=%d", fs.IsZoned(), fs.ZoneSize())
			}

			// Verify NOCOW is forbidden on Zoned Btrfs!
			if err := fs.WriteFile("/test.txt", []byte("hello zoned"), 0o644); err != nil {
				t.Fatalf("WriteFile inline: %v", err)
			}
			if err := fs.SetInodeFlags("/test.txt", InodeNoDataCow, 0); !errors.Is(err, ErrUnsupported) {
				t.Fatalf("expected ErrUnsupported for chattr +C on zoned FS, got %v", err)
			}
			if err := fs.WriteFileWithOptions("/nocow.bin", bytes.Repeat([]byte("N"), 8192), 0o644, WriteOptions{NoCOW: true}); !errors.Is(err, ErrUnsupported) {
				t.Fatalf("expected ErrUnsupported for WriteFile NoCOW on zoned FS, got %v", err)
			}

			// Write compressible file (zstd), incompressible file, reflink, subvol + snapshot, fs-verity.
			compData := bytes.Repeat([]byte("ZONED-HM-SMR-BTRFS-COMPRESS-0123456789\n"), 2048) // ~80 KiB
			if err := fs.WriteFile("/comp.bin", compData, 0o644); err != nil {
				t.Fatalf("WriteFile comp.bin: %v", err)
			}
			if err := fs.CloneFile("/comp.bin", "/comp_reflink.bin"); err != nil {
				t.Fatalf("CloneFile: %v", err)
			}
			if _, err := fs.SubvolCreate("/sv1"); err != nil {
				t.Fatalf("SubvolCreate: %v", err)
			}
			if err := fs.WriteFile("/sv1/inside.bin", compData[:16384], 0o644); err != nil {
				t.Fatalf("WriteFile inside sv1: %v", err)
			}
			if _, err := fs.SubvolSnapshot("/sv1", "/sv1_ro", true); err != nil {
				t.Fatalf("SubvolSnapshot: %v", err)
			}
			// Send/Receive round-trip on zoned volume!
			var sendBuf bytes.Buffer
			if err := fs.Send("/sv1_ro", &sendBuf, SendOptions{}); err != nil {
				t.Fatalf("Send: %v", err)
			}
			if err := fs.Mkdir("/recv_dir", 0o755); err != nil {
				t.Fatalf("Mkdir recv_dir: %v", err)
			}
			if _, err := fs.Receive("/recv_dir", bytes.NewReader(sendBuf.Bytes())); err != nil {
				t.Fatalf("Receive: %v", err)
			}
			// fs-verity on zoned file!
			if _, err := fs.EnableVerity("/comp.bin"); err != nil {
				t.Fatalf("EnableVerity: %v", err)
			}
			if err := fs.Sync(); err != nil {
				t.Fatalf("Sync: %v", err)
			}

			// Verify DUP metadata chunks occupy 2 distinct physical zones!
			for _, c := range fs.Chunks() {
				if c.Type&BlockGroupDUP != 0 {
					if len(c.Stripes) != 2 || c.Stripes[0].Offset == c.Stripes[1].Offset {
						t.Fatalf("zoned DUP chunk 0x%x must use 2 distinct zones: %+v", c.Logical, c.Stripes)
					}
				}
			}

			// Verify metrics JSON includes zoned counters!
			mj, err := SerializeMetricsSnapshotJSON(fs, fs.DeviceSet(), nil, nil)
			if err != nil {
				t.Fatalf("SerializeMetricsSnapshotJSON: %v", err)
			}
			var parsed map[string]any
			if err := json.Unmarshal(mj, &parsed); err != nil {
				t.Fatalf("unmarshal metrics.json: %v", err)
			}
			zObj, ok := parsed["zoned"].(map[string]any)
			if !ok || zObj["enabled"] != true || zObj["zoned_sb_log_writes"].(float64) < 1 || zObj["zoned_wp_errors"].(float64) != 0 {
				t.Fatalf("unexpected zoned metrics: %v", zObj)
			}

			// Close & reopen to verify full persistence through zoned SB log!
			if err := fs.Close(); err != nil {
				t.Fatalf("Close: %v", err)
			}
			_ = dev.Close()

			dev2, err := blockdev.Open(imgPath, false)
			if err != nil {
				t.Fatalf("reopen blockdev: %v", err)
			}
			defer dev2.Close()
			fs2, err := Open(dev2)
			if err != nil {
				t.Fatalf("reopen FS: %v", err)
			}
			defer fs2.Close()

			got, err := fs2.ReadFile("/comp.bin")
			if err != nil || !bytes.Equal(got, compData) {
				t.Fatalf("read back /comp.bin mismatch: err=%v len=%d", err, len(got))
			}
			gotRef, err := fs2.ReadFile("/comp_reflink.bin")
			if err != nil || !bytes.Equal(gotRef, compData) {
				t.Fatalf("read back /comp_reflink.bin mismatch: err=%v len=%d", err, len(gotRef))
			}
			gotRecv, err := fs2.ReadFile("/recv_dir/sv1_ro/inside.bin")
			if err != nil || !bytes.Equal(gotRecv, compData[:16384]) {
				t.Fatalf("read back received file mismatch: err=%v len=%d", err, len(gotRecv))
			}

			chk, err := fs2.Check(CheckOptions{CheckData: true})
			if err != nil || chk.Errors != 0 {
				t.Fatalf("Check(-data) failed: err=%v errors=%d issues=%+v", err, chk.Errors, chk.Issues)
			}
			if _, err := fs2.Verify(); err != nil {
				t.Fatalf("Verify failed: %v", err)
			}
		})
	}
}

func TestZonedBtrfsZoneResetReclaimOver2xCapacity(t *testing.T) {
	// Disk total = 64 MiB (16 zones * 4 MiB). Write > 140 MiB total (> 2x disk capacity!) across
	// repeated write -> partial-delete -> balance -> full-delete rounds to prove ResetZone reclamation works!
	const (
		zoneSize   = 4 * 1024 * 1024
		totalBytes = 16 * zoneSize // 64 MiB
	)
	dir := t.TempDir()
	imgPath := filepath.Join(dir, "reclaim.img")
	evPath := filepath.Join(dir, "reclaim_events.jsonl")

	opts := DefaultMkfsOptions()
	opts.DataProfile = 0
	opts.HasDataProfile = true
	opts.MetadataProfile = BlockGroupDUP
	opts.HasMetadataProfile = true
	if _, err := PrepareAndFormatZonedEmuPaths([]string{imgPath}, totalBytes, blockdev.EmulatedZonedOptions{
		Model:        blockdev.ZonedModelHostManaged,
		ZoneSize:     zoneSize,
		SectorSize:   4096,
		ConvZones:    0,
		MaxOpenZones: 8,
	}, true, opts); err != nil {
		t.Fatalf("mkfs zoned: %v", err)
	}

	dev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatalf("Open dev: %v", err)
	}
	defer dev.Close()
	fsOpts := DefaultFSOptions()
	fsOpts.EventLog = NewEventLog(evPath)
	fs, err := OpenWithFSOptions(dev, fsOpts)
	if err != nil {
		t.Fatalf("Open FS: %v", err)
	}
	defer fs.Close()

	// Create incompressible 2 MiB payload so compression doesn't hide zone consumption!
	payload := make([]byte, 2*1024*1024)
	var totalWritten uint64
	for round := 0; round < 9; round++ {
		for i := range payload {
			payload[i] = byte((i*31 + round*17 + (i >> 8)) & 0xFF)
		}
		// Write 8 x 2 MiB = 16 MiB per round -> 9 rounds = 144 MiB (> 2.25x 64 MiB total disk!)
		for f := 0; f < 8; f++ {
			name := fmt.Sprintf("/r%d_f%d.bin", round, f)
			if err := fs.WriteFile(name, payload, 0o644); err != nil {
				t.Fatalf("round %d file %d WriteFile: %v", round, f, err)
			}
			totalWritten += uint64(len(payload))
		}
		if err := fs.Sync(); err != nil {
			t.Fatalf("round %d Sync: %v", round, err)
		}
		// Delete half the files and run Balance to compact partially-used zones + trigger ResetZone!
		for f := 0; f < 4; f++ {
			if err := fs.Remove(fmt.Sprintf("/r%d_f%d.bin", round, f)); err != nil {
				t.Fatalf("round %d Remove first half: %v", round, err)
			}
		}
		if err := fs.Sync(); err != nil {
			t.Fatalf("round %d Sync after half-delete: %v", round, err)
		}
		if _, err := fs.Balance(BalanceOptions{HasDataUsage: true, DataUsageMax: 100}); err != nil {
			t.Fatalf("round %d Balance: %v", round, err)
		}
		// Verify surviving files are intact, then delete them too (triggers auto-reclaim).
		for f := 4; f < 8; f++ {
			name := fmt.Sprintf("/r%d_f%d.bin", round, f)
			got, err := fs.ReadFile(name)
			if err != nil || !bytes.Equal(got, payload) {
				t.Fatalf("round %d ReadFile %s mismatch: err=%v len=%d", round, name, err, len(got))
			}
			if err := fs.Remove(name); err != nil {
				t.Fatalf("round %d Remove second half: %v", round, err)
			}
		}
		if err := fs.Sync(); err != nil {
			t.Fatalf("round %d final Sync: %v", round, err)
		}
	}

	if totalWritten <= 2*totalBytes {
		t.Fatalf("expected > 2x disk capacity written, got %d", totalWritten)
	}
	resets := fs.Metrics().ZonedResets.Load()
	if resets < 10 {
		t.Fatalf("expected >= 10 ResetZone calls during 2x+ capacity reclaim, got %d", resets)
	}
	if wpErrs := fs.Metrics().ZonedWpErrors.Load(); wpErrs != 0 {
		t.Fatalf("expected 0 zoned_wp_errors, got %d", wpErrs)
	}
	chk, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || chk.Errors != 0 {
		t.Fatalf("Check(-data) after 2x+ reclaim failed: err=%v errors=%d issues=%+v", err, chk.Errors, chk.Issues)
	}
	evRaw, err := os.ReadFile(evPath)
	if err != nil || !strings.Contains(string(evRaw), `"event":"zoned_zone_reset"`) {
		t.Fatalf("expected zoned_zone_reset event in %s, err=%v", evPath, err)
	}
}

func TestZonedBtrfsDualZoneSuperblockLogWrapAndReset(t *testing.T) {
	// 4 MiB zones = 1024 x 4 KiB superblock entries per zone.
	// Filling zone 0 (1024 writes) -> switches to zone 1 -> filling zone 1 (2048 writes) ->
	// resets zone 0 and wraps back to zone 0!
	const (
		zoneSize   = 4 * 1024 * 1024
		totalBytes = 12 * zoneSize // 48 MiB
		slotsPerZ  = zoneSize / SuperblockSize
	)
	dev, err := blockdev.NewMemoryEmulatedZoned(totalBytes, blockdev.EmulatedZonedOptions{
		Model:        blockdev.ZonedModelHostManaged,
		ZoneSize:     zoneSize,
		SectorSize:   4096,
		ConvZones:    0,
		MaxOpenZones: 8,
	})
	if err != nil {
		t.Fatalf("NewMemoryEmulatedZoned: %v", err)
	}
	if _, err := Format([]blockdev.Device{dev}, DefaultMkfsOptions()); err != nil {
		t.Fatalf("Format: %v", err)
	}

	fs, err := Open(dev)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	payload := []byte("dual-zone-sb-wrap-payload-verified")
	if err := fs.WriteFile("/anchor.txt", payload, 0o644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync: %v", err)
	}

	// Advance Zone 0 to 2 slots before FULL using the committed SB, then execute REAL transactions
	// across the exact Zone 0 -> Zone 1 switch boundary!
	sb := fs.Superblock()
	metrics := fs.Metrics()
	z01, err := dev.ReportZones(0, 2)
	if err != nil {
		t.Fatalf("ReportZones: %v", err)
	}
	z0UsedSlots := (z01[0].WritePointer - z01[0].Start) / SuperblockSize
	for s := z0UsedSlots; s < slotsPerZ-2; s++ {
		if err := writeZonedSuperblock(dev, dev, sb, metrics, nil); err != nil {
			t.Fatalf("prefill zone 0 slot %d: %v", s, err)
		}
	}
	// Real tx 1 & 2 fill Zone 0 completely (Full); real tx 3 switches to Zone 1!
	for k := 0; k < 3; k++ {
		if err := fs.WriteFile(fmt.Sprintf("/switch_%d.txt", k), []byte(fmt.Sprintf("switch-%d", k)), 0o644); err != nil {
			t.Fatalf("switch tx %d WriteFile: %v", k, err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatalf("switch tx %d Sync: %v", k, err)
		}
	}
	z01, err = dev.ReportZones(0, 2)
	if err != nil {
		t.Fatalf("ReportZones after switch: %v", err)
	}
	if z01[0].Condition != blockdev.ZoneCondFull || z01[1].Condition != blockdev.ZoneCondImplicitOpen {
		t.Fatalf("expected z0=Full z1=ImpOpen after switch, got z0=%+v z1=%+v", z01[0], z01[1])
	}

	// Now advance Zone 1 to 2 slots before FULL with the committed SB, then execute REAL transactions
	// to fill Zone 1 (Full) and trigger ResetZone(Zone 0) + wrap back to Zone 0!
	sb = fs.Superblock()
	z1UsedSlots := (z01[1].WritePointer - z01[1].Start) / SuperblockSize
	for s := z1UsedSlots; s < slotsPerZ-2; s++ {
		if err := writeZonedSuperblock(dev, dev, sb, metrics, nil); err != nil {
			t.Fatalf("prefill zone 1 slot %d: %v", s, err)
		}
	}
	resetsBefore := metrics.ZonedResets.Load()
	for k := 0; k < 4; k++ {
		if err := fs.WriteFile(fmt.Sprintf("/wrap_%d.txt", k), []byte(fmt.Sprintf("wrap-%d", k)), 0o644); err != nil {
			t.Fatalf("wrap tx %d WriteFile: %v", k, err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatalf("wrap tx %d Sync: %v", k, err)
		}
	}
	wantGen := fs.Superblock().Generation
	if metrics.ZonedResets.Load() <= resetsBefore {
		t.Fatalf("expected ResetZone on SB log wrap, resets before=%d after=%d", resetsBefore, metrics.ZonedResets.Load())
	}
	if err := fs.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}

	// Verify zones[0] was reset and is now actively receiving wrapped SBs while zones[1] is Full.
	z01, err = dev.ReportZones(0, 2)
	if err != nil || len(z01) != 2 {
		t.Fatalf("ReportZones(0,2): %+v err=%v", z01, err)
	}
	if z01[1].Condition != blockdev.ZoneCondFull || z01[0].Condition != blockdev.ZoneCondImplicitOpen {
		t.Fatalf("unexpected wrapped SB zone states: z0=%+v z1=%+v", z01[0], z01[1])
	}

	// Reopen filesystem: must locate the exact wrapped latest generation and pass full Check(-data)!
	fs2, err := Open(dev)
	if err != nil {
		t.Fatalf("reopen after SB wrap: %v", err)
	}
	defer fs2.Close()
	if fs2.Superblock().Generation != wantGen {
		t.Fatalf("reopened generation=%d want %d", fs2.Superblock().Generation, wantGen)
	}
	got, err := fs2.ReadFile("/anchor.txt")
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("reopened /anchor.txt mismatch: err=%v got=%q", err, string(got))
	}
	gotWrap, err := fs2.ReadFile("/wrap_3.txt")
	if err != nil || string(gotWrap) != "wrap-3" {
		t.Fatalf("reopened /wrap_3.txt mismatch: err=%v got=%q", err, string(gotWrap))
	}
	chk, err := fs2.Check(CheckOptions{CheckData: true})
	if err != nil || chk.Errors != 0 {
		t.Fatalf("Check(-data) after SB wrap failed: err=%v issues=%+v", err, chk.Issues)
	}
}

func TestZonedBtrfsScrubRepairViaCOWRelocation(t *testing.T) {
	// Create a file-backed virtual HM-SMR volume (METADATA|DUP across 2 SWR zones),
	// tamper with one physical copy of FS_TREE root block directly in the raw file,
	// then run Scrub(repair=true) and verify COW zone relocation repairs it without any WP error!
	const (
		zoneSize   = 4 * 1024 * 1024
		totalBytes = 16 * zoneSize // 64 MiB
	)
	dir := t.TempDir()
	imgPath := filepath.Join(dir, "scrub_zoned.img")
	opts := DefaultMkfsOptions()
	opts.MetadataProfile = BlockGroupDUP
	opts.HasMetadataProfile = true
	if _, err := PrepareAndFormatZonedEmuPaths([]string{imgPath}, totalBytes, blockdev.EmulatedZonedOptions{
		Model:        blockdev.ZonedModelHostManaged,
		ZoneSize:     zoneSize,
		SectorSize:   4096,
		ConvZones:    0,
		MaxOpenZones: 8,
	}, true, opts); err != nil {
		t.Fatalf("mkfs: %v", err)
	}

	dev, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatalf("Open dev: %v", err)
	}
	fs, err := Open(dev)
	if err != nil {
		_ = dev.Close()
		t.Fatalf("Open FS: %v", err)
	}
	if err := fs.WriteFile("/important.txt", []byte("scrub-protected-on-hm-smr"), 0o644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync: %v", err)
	}
	// Locate second DUP physical replica of FS_TREE root node.
	sv5Root := fs.subvols[FSTreeObjectID].Bytenr
	segs, err := fs.chunks.MapSegments(sv5Root, uint64(fs.sb.NodeSize))
	if err != nil || len(segs) != 1 || len(segs[0].Targets) != 2 {
		t.Fatalf("expected 2 DUP targets for FS_TREE root, got %+v err=%v", segs, err)
	}
	corruptPhysOff := segs[0].Targets[1].Offset
	if err := fs.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	_ = dev.Close()

	// Inject silent media bitflip into raw image at corruptPhysOff+128 (bypassing EmulatedZonedDevice).
	rawFile, err := os.OpenFile(imgPath, os.O_RDWR, 0)
	if err != nil {
		t.Fatalf("open raw image: %v", err)
	}
	var b [1]byte
	if _, err := rawFile.ReadAt(b[:], corruptPhysOff+128); err != nil {
		_ = rawFile.Close()
		t.Fatalf("read raw byte: %v", err)
	}
	b[0] ^= 0xFF
	if _, err := rawFile.WriteAt(b[:], corruptPhysOff+128); err != nil {
		_ = rawFile.Close()
		t.Fatalf("write corrupt byte: %v", err)
	}
	_ = rawFile.Close()

	// Reopen and run Scrub(repair=true)!
	dev2, err := blockdev.Open(imgPath, false)
	if err != nil {
		t.Fatalf("reopen dev: %v", err)
	}
	defer dev2.Close()
	fs2, err := Open(dev2)
	if err != nil {
		t.Fatalf("reopen FS: %v", err)
	}
	defer fs2.Close()

	srep, err := fs2.Scrub(true)
	if err != nil {
		t.Fatalf("Scrub(true): %v", err)
	}
	if srep.TreeErrorsFound < 1 || srep.TreeErrorsRepaired != srep.TreeErrorsFound || srep.TreeUnrepairable != 0 {
		t.Fatalf("expected zoned scrub repair via COW reloc, got %+v", srep)
	}
	if fs2.Metrics().ZonedWpErrors.Load() != 0 {
		t.Fatalf("scrub repair caused WP error!")
	}
	// Follow-up read-only scrub & check must report 0 errors!
	srep2, err := fs2.Scrub(false)
	if err != nil || srep2.TotalErrors() != 0 {
		t.Fatalf("post-repair Scrub(false) found errors: %+v err=%v", srep2, err)
	}
	chk, err := fs2.Check(CheckOptions{CheckData: true})
	if err != nil || chk.Errors != 0 {
		t.Fatalf("post-repair Check(-data) failed: err=%v errors=%d issues=%+v", err, chk.Errors, chk.Issues)
	}
	got, err := fs2.ReadFile("/important.txt")
	if err != nil || string(got) != "scrub-protected-on-hm-smr" {
		t.Fatalf("file corrupted after scrub repair: err=%v got=%q", err, string(got))
	}
}

func TestZonedBtrfsProfileAndFeatureRejections(t *testing.T) {
	const zoneSize = 4 * 1024 * 1024
	dev, err := blockdev.NewMemoryEmulatedZoned(12*zoneSize, blockdev.EmulatedZonedOptions{
		Model:    blockdev.ZonedModelHostManaged,
		ZoneSize: zoneSize,
	})
	if err != nil {
		t.Fatalf("NewMemoryEmulatedZoned: %v", err)
	}

	// 1. Mixed-bg rejected on Zoned
	mopts := DefaultMkfsOptions()
	mopts.MixedBG = true
	if _, err := Format([]blockdev.Device{dev}, mopts); !errors.Is(err, ErrUnsupported) {
		t.Fatalf("expected ErrUnsupported for zoned + mixed-bg, got %v", err)
	}

	// 2. DATA|DUP without RAID_STRIPE_TREE rejected
	dopts := DefaultMkfsOptions()
	dopts.DataProfile = BlockGroupDUP
	dopts.HasDataProfile = true
	if _, err := Format([]blockdev.Device{dev}, dopts); !errors.Is(err, ErrUnsupported) {
		t.Fatalf("expected ErrUnsupported for zoned DATA|DUP without RST, got %v", err)
	}

	// 3. DATA|DUP WITH RAID_STRIPE_TREE succeeds!
	dopts.RaidStripeTree = true
	if _, err := Format([]blockdev.Device{dev}, dopts); err != nil {
		t.Fatalf("expected zoned DATA|DUP + RST to succeed, got %v", err)
	}
	fs, err := Open(dev)
	if err != nil {
		t.Fatalf("Open zoned DATA|DUP + RST: %v", err)
	}
	if err := fs.WriteFile("/rst_zoned.bin", bytes.Repeat([]byte{0x5A}, 32768), 0o644); err != nil {
		t.Fatalf("WriteFile on zoned DATA|DUP + RST: %v", err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatalf("Sync: %v", err)
	}
	chk, err := fs.Check(CheckOptions{CheckData: true})
	if err != nil || chk.Errors != 0 {
		t.Fatalf("Check(-data) on zoned DATA|DUP + RST: err=%v issues=%+v", err, chk.Issues)
	}
	_ = fs.Close()
}
