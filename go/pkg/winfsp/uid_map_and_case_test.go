package winfsp

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func createTestBtrfsFS(t *testing.T) (*btrfs.FS, blockdev.Device) {
	t.Helper()
	dev := blockdev.NewMemoryDevice(make([]byte, 128*1024*1024), 4096, false)
	opts := btrfs.DefaultMkfsOptions()
	opts.Label = "t-uid-cs"
	if _, err := btrfs.Format([]blockdev.Device{dev}, opts); err != nil {
		t.Fatalf("mkfs: %v", err)
	}
	fs, err := btrfs.Open(dev)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	t.Cleanup(func() {
		_ = fs.Close()
		_ = dev.Close()
	})
	return fs, dev
}

func TestParseSIDStrictAndBinaryRoundTrip(t *testing.T) {
	valid := []string{
		"S-1-1-0",
		"S-1-5-18",
		"S-1-5-32-544",
		"S-1-5-21-3623811015-3361044348-30300820-1013",
		"S-1-0x100000000-42",
		"S-1-5-1-2-3-4-5-6-7-8-9-10-11-12-13-14-15",
	}
	for _, s := range valid {
		sid, err := ParseSID(s)
		if err != nil {
			t.Fatalf("ParseSID(%q) unexpected error: %v", s, err)
		}
		decoded, n, err := DecodeSIDBinary(sid.Binary)
		if err != nil {
			t.Fatalf("DecodeSIDBinary(%q): %v", s, err)
		}
		if n != len(sid.Binary) || decoded.Canonical != sid.Canonical {
			t.Fatalf("roundtrip mismatch for %q: got %q (n=%d/%d)", s, decoded.Canonical, n, len(sid.Binary))
		}
	}

	invalid := []string{
		"",
		" S-1-5-18",
		"S-1-5-18 ",
		"s-1-5-18",
		"S-2-5-18",
		"S-1-5",
		"S-1-5-",
		"S-1-05-18",
		"S-1-5-018",
		"S-1-5--18",
		"S-1-5-4294967296",
		"S-1-0x1000000000000-1",
		"S-1-5-1-2-3-4-5-6-7-8-9-10-11-12-13-14-15-16", // 16 sub-authorities > 15
		"not-a-sid",
	}
	for _, s := range invalid {
		if _, err := ParseSID(s); err == nil {
			t.Fatalf("ParseSID(%q) expected failure, got nil", s)
		}
	}
}

func TestUidMapJSONAndTOMLParityAndFailClosed(t *testing.T) {
	dir := t.TempDir()
	jsonPath := filepath.Join(dir, "map.json")
	tomlPath := filepath.Join(dir, "map.toml")

	jsonContent := `{
  "version": 1,
  "default_uid": 65534,
  "default_gid": 65534,
  "users": [
    { "sid": "S-1-5-21-100-200-300-1001", "uid": 1000, "gid": 1000 },
    { "sid": "S-1-5-18", "uid": 0 }
  ],
  "groups": [
    { "sid": "S-1-5-32-544", "gid": 0 },
    { "sid": "S-1-5-21-100-200-300-513", "gid": 1000 }
  ]
}`
	tomlContent := `
# v1 SID <-> UID/GID map
version = 1
default_uid = 65534
default_gid = 65534

[[users]]
sid = "S-1-5-21-100-200-300-1001"
uid = 1000
gid = 1000

[[users]]
sid = 'S-1-5-18'
uid = 0

[[groups]]
sid = "S-1-5-32-544"
gid = 0

[[groups]]
sid = "S-1-5-21-100-200-300-513"
gid = 1000
`
	if err := os.WriteFile(jsonPath, []byte(jsonContent), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(tomlPath, []byte(tomlContent), 0o600); err != nil {
		t.Fatal(err)
	}

	mJSON, err := LoadUidMap(jsonPath, nil, nil)
	if err != nil {
		t.Fatalf("LoadUidMap JSON: %v", err)
	}
	mTOML, err := LoadUidMap(tomlPath, nil, nil)
	if err != nil {
		t.Fatalf("LoadUidMap TOML: %v", err)
	}

	alice, _ := ParseSID("S-1-5-21-100-200-300-1001")
	admins, _ := ParseSID("S-1-5-32-544")
	unknown, _ := ParseSID("S-1-5-21-999-999-999-2000")

	for label, m := range map[string]*UidMap{"json": mJSON, "toml": mTOML} {
		if !m.Enabled() || !m.FileConfigured() || m.UserCount() != 2 || m.GroupCount() != 2 {
			t.Fatalf("%s: unexpected metadata: enabled=%v file=%v u=%d g=%d", label, m.Enabled(), m.FileConfigured(), m.UserCount(), m.GroupCount())
		}
		// User + mapped group
		u, g := m.ResolveForCreate(&alice, &admins)
		if u != 1000 || g != 0 {
			t.Fatalf("%s: alice+admins got (%d,%d), want (1000,0)", label, u, g)
		}
		// User + unmapped group -> falls back to user's primary gid
		u, g = m.ResolveForCreate(&alice, &unknown)
		if u != 1000 || g != 1000 {
			t.Fatalf("%s: alice+unknown got (%d,%d), want (1000,1000)", label, u, g)
		}
		// Unmapped owner & group -> default_uid/default_gid
		u, g = m.ResolveForCreate(&unknown, &unknown)
		if u != 65534 || g != 65534 {
			t.Fatalf("%s: unknown got (%d,%d), want (65534,65534)", label, u, g)
		}
		// Reverse synthesis: (1000, 1000) -> alice / domain users
		sd, ok := m.SynthesizeSDForInode(1000, 1000, nil)
		if !ok {
			t.Fatalf("%s: expected synthesized SD for (1000,1000)", label)
		}
		owner, grp, err := ExtractSDParties(sd)
		if err != nil || owner == nil || grp == nil {
			t.Fatalf("%s: ExtractSDParties failed: %v", label, err)
		}
		if owner.Canonical != "S-1-5-21-100-200-300-1001" || grp.Canonical != "S-1-5-21-100-200-300-513" {
			t.Fatalf("%s: synthesized SD parties got (%s, %s)", label, owner.Canonical, grp.Canonical)
		}
	}

	// CLI -uid / -gid override file defaults
	cliUID := uint32(2000)
	cliGID := uint32(2001)
	mOver, err := LoadUidMap(tomlPath, &cliUID, &cliGID)
	if err != nil {
		t.Fatalf("LoadUidMap override: %v", err)
	}
	u, g := mOver.ResolveForCreate(&unknown, &unknown)
	if u != 2000 || g != 2001 {
		t.Fatalf("CLI override failed: got (%d,%d), want (2000,2001)", u, g)
	}

	// Default-off when nothing passed
	mOff, err := LoadUidMap("", nil, nil)
	if err != nil || mOff != nil {
		t.Fatalf("expected nil UidMap when unset, got (%v, %v)", mOff, err)
	}

	// Fail-closed error cases
	badJSONCases := []string{
		`{"version": 2}`,
		`{"default_uid": 1000}`,
		`{"version": 1, "unknown_key": true}`,
		`{"version": 1, "default_uid": -1}`,
		`{"version": 1, "users": [{"sid": "bad", "uid": 1000}]}`,
		`{"version": 1, "users": [{"sid": "S-1-5-18", "uid": 1000}, {"sid": "S-1-5-18", "uid": 1001}]}`,
		`{"version": 1, "users": [{"sid": "S-1-5-18", "uid": 1000}, {"sid": "S-1-5-19", "uid": 1000}]}`,
		`{"version": 1, "groups": [{"sid": "S-1-5-32-544", "gid": 0}, {"sid": "S-1-5-32-545", "gid": 0}]}`,
	}
	for i, tc := range badJSONCases {
		p := filepath.Join(dir, "bad.json")
		_ = os.WriteFile(p, []byte(tc), 0o600)
		if _, err := LoadUidMap(p, nil, nil); err == nil {
			t.Fatalf("bad JSON case %d (%s) expected error, got nil", i, tc)
		}
	}

	badTOMLCases := []string{
		"version = 2\n",
		"version = 1\nunknown = 1\n",
		"version = 1\n[users]\nsid = \"S-1-5-18\"\nuid = 0\n",
		"version = 1\n[[users]]\nsid = \"S-1-5-18\"\nuid = -5\n",
		"version = 1\n[[users]]\nsid = \"S-1-5-18\"\nuid = 1\nuid = 2\n",
		"version = 1\n[[unknown]]\nsid = \"S-1-5-18\"\n",
	}
	for i, tc := range badTOMLCases {
		p := filepath.Join(dir, "bad.toml")
		_ = os.WriteFile(p, []byte(tc), 0o600)
		if _, err := LoadUidMap(p, nil, nil); err == nil {
			t.Fatalf("bad TOML case %d expected error, got nil", i)
		}
	}
}

func TestPerDirCaseSensitivityPersistenceCacheAndGuards(t *testing.T) {
	fs, _ := createTestBtrfsFS(t)
	if err := fs.Mkdir("/cs", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := fs.Mkdir("/normal", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := fs.CreateFile("/regular.txt", 0o644); err != nil {
		t.Fatal(err)
	}

	// Reject regular file
	if err := fs.SetDirCaseSensitive("/regular.txt", true); !errors.Is(err, btrfs.ErrNotDir) {
		t.Fatalf("expected ErrNotDir for regular file, got %v", err)
	}
	if _, err := fs.GetDirCaseSensitive("/regular.txt"); !errors.Is(err, btrfs.ErrNotDir) {
		t.Fatalf("expected ErrNotDir on GetDirCaseSensitive for file, got %v", err)
	}

	// Reject enabling on non-empty directory
	if err := fs.CreateFile("/normal/Hello.txt", 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetDirCaseSensitive("/normal", true); !errors.Is(err, btrfs.ErrNotEmpty) {
		t.Fatalf("expected ErrNotEmpty when enabling on non-empty dir, got %v", err)
	}

	// Enable on empty /cs directory -> persists user.casesensitive = "1"
	if err := fs.SetDirCaseSensitive("/cs", true); err != nil {
		t.Fatalf("enable /cs: %v", err)
	}
	csVal, err := fs.GetXattr("/cs", btrfs.XattrWinBtrfsCaseSensitive)
	if err != nil || string(csVal) != "1" {
		t.Fatalf("expected user.casesensitive=\"1\", got %q (%v)", string(csVal), err)
	}

	// Verify user.casesensitive is strictly hidden from BOTH ADS layouts and BOTH EA layouts
	csFI, err := fs.Stat("/cs")
	if err != nil {
		t.Fatal(err)
	}
	pairs, err := fs.ListXattrsWithValuesByIno(csFI.SubvolID, csFI.Ino)
	if err != nil {
		t.Fatal(err)
	}
	for _, layout := range []btrfs.AdsLayout{btrfs.AdsLayoutDefault, btrfs.AdsLayoutWinBtrfs} {
		if streams := ExtractNamedStreamsForLayout(pairs, layout); len(streams) != 0 {
			t.Fatalf("layout=%s leaked user.casesensitive into ADS: %+v", layout, streams)
		}
		if eas := VisibleEAsFromXattrsForLayout(pairs, layout); len(eas) != 0 {
			t.Fatalf("layout=%s leaked user.casesensitive into EA: %+v", layout, eas)
		}
		if sz := EAPackedSizeForLayout(pairs, layout); sz != 0 {
			t.Fatalf("layout=%s counted user.casesensitive in EaSize: %d", layout, sz)
		}
	}
	if err := ValidateEAsForFSWithLayout(fs, []EAEntry{{Name: "casesensitive", Value: []byte("0")}}, btrfs.AdsLayoutDefault); err == nil {
		t.Fatalf("expected EA write to reserved 'casesensitive' to be rejected in default layout")
	}

	// Sibling case-differing files inside /cs coexist and resolve strictly while /normal stays case-insensitive!
	if err := fs.CreateFile("/cs/Alpha.txt", 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.CreateFile("/cs/alpha.txt", 0o644); err != nil {
		t.Fatal(err)
	}
	var wfMetrics btrfs.WinFspMetrics
	cache := NewDirCaseCache(&wfMetrics, 64, 1024)

	// Normal dir: case-insensitive hit
	pNorm, _, _, err := fs.ResolvePathWithPerDirCaseCache("/NORMAL/hello.TXT", false, cache.LookupOrLoadWithCaseFlag)
	if err != nil || pNorm != "/normal/Hello.txt" {
		t.Fatalf("normal dir case-insensitive resolve failed: got %q (%v)", pNorm, err)
	}
	// Case-sensitive dir: exact matches succeed, mismatched case fails with ErrNotFound!
	pUpper, _, _, err := fs.ResolvePathWithPerDirCaseCache("/cs/Alpha.txt", false, cache.LookupOrLoadWithCaseFlag)
	if err != nil || pUpper != "/cs/Alpha.txt" {
		t.Fatalf("/cs/Alpha.txt resolve failed: got %q (%v)", pUpper, err)
	}
	pLower, _, _, err := fs.ResolvePathWithPerDirCaseCache("/cs/alpha.txt", false, cache.LookupOrLoadWithCaseFlag)
	if err != nil || pLower != "/cs/alpha.txt" {
		t.Fatalf("/cs/alpha.txt resolve failed: got %q (%v)", pLower, err)
	}
	if _, _, _, err := fs.ResolvePathWithPerDirCaseCache("/cs/ALPHA.TXT", false, cache.LookupOrLoadWithCaseFlag); !errors.Is(err, btrfs.ErrNotFound) {
		t.Fatalf("expected ErrNotFound for /cs/ALPHA.TXT, got %v", err)
	}
	// Second lookup of /cs/ALPHA.TXT hits DirCaseCache with 0 extra dir scans!
	missesBefore := wfMetrics.CaseCacheMisses.Load()
	hitsBefore := wfMetrics.CaseCacheHits.Load()
	if _, _, _, err := fs.ResolvePathWithPerDirCaseCache("/cs/ALPHA.TXT", false, cache.LookupOrLoadWithCaseFlag); !errors.Is(err, btrfs.ErrNotFound) {
		t.Fatalf("second lookup /cs/ALPHA.TXT expected ErrNotFound, got %v", err)
	}
	if wfMetrics.CaseCacheMisses.Load() != missesBefore || wfMetrics.CaseCacheHits.Load() <= hitsBefore {
		t.Fatalf("expected DirCaseCache hit for case-sensitive dir (misses %d->%d, hits %d->%d)",
			missesBefore, wfMetrics.CaseCacheMisses.Load(), hitsBefore, wfMetrics.CaseCacheHits.Load())
	}

	// Disabling /cs while Alpha.txt and alpha.txt collide MUST fail closed with ErrExist!
	if err := fs.SetDirCaseSensitive("/cs", false); !errors.Is(err, btrfs.ErrExist) {
		t.Fatalf("expected ErrExist when disabling case sensitivity with colliding siblings, got %v", err)
	}

	// Remove collision, then disabling succeeds and DirStamp automatically invalidates DirCaseCache!
	if err := fs.Remove("/cs/alpha.txt"); err != nil {
		t.Fatal(err)
	}
	if err := fs.SetDirCaseSensitive("/cs", false); err != nil {
		t.Fatalf("disable /cs after removing collision: %v", err)
	}
	// Now /cs/ALPHA.TXT resolves case-insensitively to /cs/Alpha.txt!
	pAfter, _, _, err := fs.ResolvePathWithPerDirCaseCache("/cs/ALPHA.TXT", false, cache.LookupOrLoadWithCaseFlag)
	if err != nil || pAfter != "/cs/Alpha.txt" {
		t.Fatalf("expected /cs/ALPHA.TXT -> /cs/Alpha.txt after disabling, got %q (%v)", pAfter, err)
	}
}
