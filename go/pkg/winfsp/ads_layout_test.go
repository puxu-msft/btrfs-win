package winfsp

import (
	"bytes"
	"path/filepath"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func TestWinBtrfsAdsLayoutReservedKeyProtectionAndEAIsolation(t *testing.T) {
	// 1. Stream name validation under winbtrfs layout strictly rejects reserved keys.
	for _, forbidden := range []string{"DOSATTRIB", "dosattrib", "EA", "ea", "reparse", "REPARSE", "casesensitive", "CaseSensitive", "ads.Zone.Identifier", "ADS.foo"} {
		if IsValidAdsStreamName(forbidden, btrfs.AdsLayoutWinBtrfs) {
			t.Fatalf("expected winbtrfs layout to reject reserved stream name %q", forbidden)
		}
	}
	if !IsValidAdsStreamName("Zone.Identifier", btrfs.AdsLayoutWinBtrfs) {
		t.Fatalf("expected Zone.Identifier to be valid under winbtrfs layout")
	}
	if AdsXattrNameForLayout("Zone.Identifier", btrfs.AdsLayoutWinBtrfs) != "user.Zone.Identifier" {
		t.Fatalf("unexpected winbtrfs xattr key")
	}
	if AdsXattrNameForLayout("Zone.Identifier", btrfs.AdsLayoutDefault) != "user.ads.Zone.Identifier" {
		t.Fatalf("unexpected default xattr key")
	}

	// 2. ExtractNamedStreamsForLayout & FindNamedStreamForLayout filter all reserved keys.
	pairs := []btrfs.XattrPair{
		{Name: "user.DOSATTRIB", Value: []byte("0x22")},
		{Name: "user.EA", Value: SerializeFullEABuffer([]EAEntry{{Name: "TAG", Value: []byte("ea-val")}})},
		{Name: "user.reparse", Value: []byte("rp")},
		{Name: "user.casesensitive", Value: []byte("1")},
		{Name: "user.ads.LegacyStream", Value: []byte("legacy")},
		{Name: "user.Zone.Identifier", Value: []byte("[ZoneTransfer]\r\nZoneId=3\r\n")},
		{Name: "security.NTACL", Value: []byte("acl")},
	}

	wbStreams := ExtractNamedStreamsForLayout(pairs, btrfs.AdsLayoutWinBtrfs)
	if len(wbStreams) != 1 || wbStreams[0].Name != "Zone.Identifier" {
		t.Fatalf("winbtrfs ExtractNamedStreamsForLayout leaked reserved/legacy keys: %+v", wbStreams)
	}
	if full, _, ok := FindNamedStreamForLayout(pairs, "zone.identifier", btrfs.AdsLayoutWinBtrfs); !ok || full != "user.Zone.Identifier" {
		t.Fatalf("case-insensitive winbtrfs stream lookup failed: full=%q ok=%v", full, ok)
	}
	if _, _, ok := FindNamedStreamForLayout(pairs, "DOSATTRIB", btrfs.AdsLayoutWinBtrfs); ok {
		t.Fatalf("user.DOSATTRIB must never resolve as an ADS stream")
	}
	if _, _, ok := FindNamedStreamForLayout(pairs, "EA", btrfs.AdsLayoutWinBtrfs); ok {
		t.Fatalf("user.EA must never resolve as an ADS stream")
	}

	// 3. NT EA isolation under winbtrfs layout (packed inside user.EA, never seeing user.Zone.Identifier!).
	wbEAs := VisibleEAsFromXattrsForLayout(pairs, btrfs.AdsLayoutWinBtrfs)
	if len(wbEAs) != 1 || wbEAs[0].Name != "TAG" || string(wbEAs[0].Value) != "ea-val" {
		t.Fatalf("winbtrfs VisibleEAsFromXattrsForLayout = %+v, want only TAG=ea-val", wbEAs)
	}
	if sz := EAPackedSizeForLayout(pairs, btrfs.AdsLayoutWinBtrfs); sz != 5+3+6 {
		t.Fatalf("winbtrfs EAPackedSize = %d, want 14", sz)
	}

	// 4. Full FS round-trip of ApplyEAsToFSWithLayout(..., AdsLayoutWinBtrfs) preserving ADS & DOSATTRIB!
	img := filepath.Join(t.TempDir(), "wb_ea.img")
	if _, err := btrfs.PrepareAndFormatPaths([]string{img}, 128*1024*1024, false, false, true, btrfs.DefaultMkfsOptions()); err != nil {
		t.Fatal(err)
	}
	dev, err := blockdev.OpenFile(img, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dev.Close()
	fs, err := btrfs.Open(dev)
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	if err := fs.WriteFile("/f.txt", []byte("body"), 0o644); err != nil {
		t.Fatal(err)
	}
	fi, err := fs.Stat("/f.txt")
	if err != nil {
		t.Fatal(err)
	}
	if err := fs.SetXattrByIno(fi.SubvolID, fi.Ino, DosAttribXattrName, []byte("0x22")); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetXattrByIno(fi.SubvolID, fi.Ino, "user.Zone.Identifier", []byte("zone-data")); err != nil {
		t.Fatal(err)
	}

	// Set two EAs via winbtrfs layout -> stored inside user.EA, leaving user.Zone.Identifier & user.DOSATTRIB intact.
	if err := ApplyEAsToFSWithLayout(fs, fi.SubvolID, fi.Ino, []EAEntry{
		{Name: "Author", Value: []byte("bob")},
		{Name: "Role", Value: []byte("eng")},
	}, btrfs.AdsLayoutWinBtrfs, false); err != nil {
		t.Fatalf("ApplyEAsToFSWithLayout set: %v", err)
	}
	if _, err := fs.GetXattr("/f.txt", "user.AUTHOR"); err == nil {
		t.Fatalf("winbtrfs layout must NOT write individual user.AUTHOR xattr (would leak as ADS!)")
	}
	rawEA, err := fs.GetXattr("/f.txt", "user.EA")
	if err != nil || len(rawEA) == 0 {
		t.Fatalf("expected user.EA blob, got len=%d err=%v", len(rawEA), err)
	}
	// Update one EA and delete the other.
	if err := ApplyEAsToFSWithLayout(fs, fi.SubvolID, fi.Ino, []EAEntry{
		{Name: "author", Value: []byte("carol")},
		{Name: "ROLE", Value: nil},
	}, btrfs.AdsLayoutWinBtrfs, false); err != nil {
		t.Fatalf("ApplyEAsToFSWithLayout update/delete: %v", err)
	}
	curPairs, err := fs.ListXattrsWithValuesByIno(fi.SubvolID, fi.Ino)
	if err != nil {
		t.Fatal(err)
	}
	gotEAs := VisibleEAsFromXattrsForLayout(curPairs, btrfs.AdsLayoutWinBtrfs)
	if len(gotEAs) != 1 || gotEAs[0].Name != "AUTHOR" || !bytes.Equal(gotEAs[0].Value, []byte("carol")) {
		t.Fatalf("unexpected winbtrfs EAs after update/delete: %+v", gotEAs)
	}
	gotStreams := ExtractNamedStreamsForLayout(curPairs, btrfs.AdsLayoutWinBtrfs)
	if len(gotStreams) != 1 || gotStreams[0].Name != "Zone.Identifier" || string(gotStreams[0].Data) != "zone-data" {
		t.Fatalf("winbtrfs ADS corrupted by EA mutation: %+v", gotStreams)
	}
	if dos, ok := ExtractDosAttribFromXattrs(curPairs); !ok || dos != 0x22 {
		t.Fatalf("user.DOSATTRIB corrupted: dos=0x%x ok=%v", dos, ok)
	}

	// Delete final EA -> removes user.EA cleanly.
	if err := ApplyEAsToFSWithLayout(fs, fi.SubvolID, fi.Ino, []EAEntry{{Name: "AUTHOR", Value: nil}}, btrfs.AdsLayoutWinBtrfs, false); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.GetXattr("/f.txt", "user.EA"); err == nil {
		t.Fatalf("expected user.EA to be deleted when last EA removed")
	}

	// 5. LiveUpgradeMountConfig preserves adsLayout through JSON round-trip and ApplyOverrides.
	cfg := LiveUpgradeMountConfig{
		DeviceSpec:    img,
		MountPoint:    "Z:",
		EnableStreams: true,
		AdsLayout:     "winbtrfs",
	}
	payload := &LiveUpgradeHandoffPayload{ProtocolVersion: 1, Config: cfg}
	b, err := MarshalHandoffPayload(payload)
	if err != nil {
		t.Fatal(err)
	}
	dec, err := UnmarshalHandoffPayload(b)
	if err != nil {
		t.Fatal(err)
	}
	if dec.Config.EffectiveAdsLayout() != btrfs.AdsLayoutWinBtrfs {
		t.Fatalf("adsLayout lost across live-upgrade JSON round-trip: %q", dec.Config.AdsLayout)
	}
	ov := dec.Config.ApplyOverrides(&LiveUpgradeHandoffRequest{}, "Z:")
	if ov.EffectiveAdsLayout() != btrfs.AdsLayoutWinBtrfs {
		t.Fatalf("adsLayout lost across ApplyOverrides: %q", ov.AdsLayout)
	}
}
