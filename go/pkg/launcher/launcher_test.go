package launcher

import (
	"bytes"
	"encoding/binary"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf16"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

type fakeBackend struct {
	isAdmin   bool
	service   LauncherServiceStatus
	records   map[string]ServiceRecord
	writeHits int
	delHits   int
}

func (f *fakeBackend) IsAdmin() bool { return f.isAdmin }
func (f *fakeBackend) QueryLauncherService() LauncherServiceStatus {
	return f.service
}
func (f *fakeBackend) ReadServiceRecord(name string) (ServiceRecord, error) {
	if r, ok := f.records[name]; ok {
		return r, nil
	}
	return ServiceRecord{KeyPath: WinFspServicesFullRegPath + `\` + name}, nil
}
func (f *fakeBackend) WriteServiceRecord(cfg ServiceRegConfig) error {
	f.writeHits++
	if f.records == nil {
		f.records = map[string]ServiceRecord{}
	}
	f.records[cfg.ServiceName] = ServiceRecord{
		Registered:    true,
		KeyPath:       WinFspServicesFullRegPath + `\` + cfg.ServiceName,
		Executable:    cfg.Executable,
		CommandLine:   cfg.CommandLine,
		WorkDirectory: cfg.WorkDirectory,
		Security:      cfg.Security,
		JobControl:    cfg.JobControl,
		HasJobControl: true,
	}
	return nil
}
func (f *fakeBackend) DeleteServiceRecord(name string) (bool, error) {
	f.delHits++
	if _, ok := f.records[name]; ok {
		delete(f.records, name)
		return true, nil
	}
	return false, nil
}

func TestManifestParseValidateAndResolveSpec(t *testing.T) {
	raw := []byte(`{
		"version": 1,
		"mounts": [
			{
				"name": "data-vol",
				"devices": "D:\\images\\data.vhdx",
				"part": 0,
				"subvol": "@data",
				"mountPoint": "m:\\",
				"compress": "zstd",
				"profile": "ssd",
				"postSbSync": "on-flush",
				"adsLayout": "winbtrfs",
				"vhdxLog": true,
				"acl": true,
				"caseSensitive": true,
				"metricsFile": "C:\\logs\\metrics.json",
				"eventLog": "C:\\logs\\events.jsonl",
				"controlPipe": "btrfs-win-data"
			},
			{
				"name": "ro-degraded",
				"devices": "D:\\images\\d1.img,D:\\images\\d2.img",
				"scanDir": "D:\\images",
				"unc": "\\\\btrfs-win\\ro-degraded",
				"readOnly": true,
				"degraded": true,
				"streams": false
			}
		]
	}`)

	m, err := ParseAndValidateManifest(raw)
	if err != nil {
		t.Fatalf("ParseAndValidateManifest: %v", err)
	}
	if m.Version != 1 || len(m.Mounts) != 2 {
		t.Fatalf("unexpected manifest: %+v", m)
	}
	mt0 := m.Mounts[0]
	if mt0.MountPoint != "M:" || !mt0.Streams || mt0.AdsLayout != btrfs.AdsLayoutWinBtrfs || mt0.Compress != "zstd" || mt0.PostSbSync != "on-flush" {
		t.Fatalf("unexpected normalized mounts[0]: %+v", mt0)
	}
	mt1 := m.Mounts[1]
	if mt1.Streams || !mt1.ReadOnly || !mt1.Degraded || mt1.Unc != `\btrfs-win\ro-degraded` {
		t.Fatalf("unexpected normalized mounts[1]: %+v", mt1)
	}

	// Resolve plain profile + empty %2 mountpoint fallback to manifest M:
	r1, err := ResolveProfileSpec(m, "data-vol", "")
	if err != nil {
		t.Fatalf("ResolveProfileSpec plain: %v", err)
	}
	if r1.EffectiveMount != "M:" || r1.EffectiveUnc != "" {
		t.Fatalf("unexpected r1: %+v", r1)
	}
	cfg1 := r1.ToLiveUpgradeMountConfig()
	if cfg1.AdsLayout != "winbtrfs" || !cfg1.EnableStreams || !cfg1.EnableACL || !cfg1.CaseSensitive || !cfg1.VhdxLog {
		t.Fatalf("unexpected cfg1: %+v", cfg1)
	}

	// Resolve WinFsp UNC spec \btrfs-win\data-vol with explicit override drive Z:
	r2, err := ResolveProfileSpec(m, `\btrfs-win\DATA-VOL`, "z:")
	if err != nil {
		t.Fatalf("ResolveProfileSpec UNC: %v", err)
	}
	if r2.EffectiveMount != "Z:" || r2.EffectiveUnc != `\btrfs-win\DATA-VOL` {
		t.Fatalf("unexpected r2: %+v", r2)
	}
}

func TestManifestValidationRejectsBadInputsAndConflicts(t *testing.T) {
	cases := []struct {
		name string
		json string
		want string
	}{
		{"bad version", `{"version":2,"mounts":[{"name":"a","devices":"x.img"}]}`, "version"},
		{"empty mounts", `{"version":1,"mounts":[]}`, "at least one"},
		{"unknown field", `{"version":1,"mounts":[{"name":"a","devices":"x.img","bogus":1}]}`, "unknown field"},
		{"missing devices", `{"version":1,"mounts":[{"name":"a"}]}`, "devices"},
		{"duplicate profile CI", `{"version":1,"mounts":[{"name":"VolA","devices":"a.img"},{"name":"vola","devices":"b.img"}]}`, "duplicate"},
		{"path traversal devices", `{"version":1,"mounts":[{"name":"a","devices":"C:\\dir\\..\\secret.img"}]}`, ".."},
		{"path traversal mountPoint", `{"version":1,"mounts":[{"name":"a","devices":"a.img","mountPoint":"C:\\mnt\\..\\x"}]}`, ".."},
		{"degraded without readOnly", `{"version":1,"mounts":[{"name":"a","devices":"a.img","degraded":true}]}`, "degraded=true requires readOnly=true"},
		{"readOnly with compress", `{"version":1,"mounts":[{"name":"a","devices":"a.img","readOnly":true,"compress":"zstd"}]}`, "compress"},
		{"readOnly with vhdxLog", `{"version":1,"mounts":[{"name":"a","devices":"a.img","readOnly":true,"vhdxLog":true}]}`, "vhdxLog"},
		{"bad adsLayout", `{"version":1,"mounts":[{"name":"a","devices":"a.img","adsLayout":"ntfs"}]}`, "adsLayout"},
		{"negative part", `{"version":1,"mounts":[{"name":"a","devices":"a.img","part":-1}]}`, "part"},
		{"bad controlPipe", `{"version":1,"mounts":[{"name":"a","devices":"a.img","controlPipe":"a\\b"}]}`, "controlPipe"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ParseAndValidateManifest([]byte(tc.json))
			if err == nil || !strings.Contains(strings.ToLower(err.Error()), strings.ToLower(tc.want)) {
				t.Fatalf("got err=%v, want substring %q", err, tc.want)
			}
		})
	}
}

func TestRegExportEscapingUTF16LEAndGuardrails(t *testing.T) {
	cfg := ServiceRegConfig{
		ServiceName: "btrfs-win",
		Executable:  `C:\Program Files\btrfs-win\btrfs-win-go.exe`,
		ConfigPath:  `C:\ProgramData\btrfs-win\mounts.json`,
		CommandLine: BuildCommandLine(`C:\ProgramData\btrfs-win\mounts.json`),
		JobControl:  1,
	}

	outPath := filepath.Join(t.TempDir(), "btrfs-win.reg")
	text, err := WriteRegFileAtomic(outPath, cfg)
	if err != nil {
		t.Fatalf("WriteRegFileAtomic: %v", err)
	}
	if !strings.HasPrefix(text, "Windows Registry Editor Version 5.00\r\n\r\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\WOW6432Node\\WinFsp\\Services\\btrfs-win]\r\n") {
		t.Fatalf("unexpected .reg header:\n%s", text)
	}
	if !strings.Contains(text, `"Executable"="C:\\Program Files\\btrfs-win\\btrfs-win-go.exe"`) {
		t.Fatalf("missing escaped Executable:\n%s", text)
	}
	if !strings.Contains(text, `"CommandLine"="launcher run -config \"C:\\ProgramData\\btrfs-win\\mounts.json\" %1 %2"`) {
		t.Fatalf("missing escaped CommandLine:\n%s", text)
	}
	if !strings.Contains(text, `"JobControl"=dword:00000001`) {
		t.Fatalf("missing JobControl DWORD:\n%s", text)
	}
	// Default security policy guardrail: must NOT inject Security=WD by default!
	if strings.Contains(text, `"Security"`) {
		t.Fatalf("default export must NOT weaken WinFsp Security SDDL:\n%s", text)
	}

	rawBytes := EncodeUTF16LEWithBOM(text)
	if len(rawBytes) < 4 || rawBytes[0] != 0xFF || rawBytes[1] != 0xFE {
		t.Fatalf("expected UTF-16LE BOM")
	}
	u16 := make([]uint16, (len(rawBytes)-2)/2)
	for i := range u16 {
		u16[i] = binary.LittleEndian.Uint16(rawBytes[2+i*2 : 4+i*2])
	}
	if !bytes.Equal([]byte(string(utf16.Decode(u16))), []byte(text)) {
		t.Fatalf("UTF-16LE round-trip mismatch")
	}

	// Guardrails: -confirm and admin required for Register / Unregister.
	fb := &fakeBackend{
		isAdmin: false,
		service: LauncherServiceStatus{Installed: true, State: "Running", StartType: "Automatic"},
	}
	mgr := NewManager(fb)

	if err := mgr.Register(cfg, false); err == nil || !strings.Contains(err.Error(), "-confirm") {
		t.Fatalf("expected -confirm error, got %v", err)
	}
	if err := mgr.Register(cfg, true); err == nil || !strings.Contains(strings.ToLower(err.Error()), "administrator") {
		t.Fatalf("expected admin error, got %v", err)
	}
	if fb.writeHits != 0 {
		t.Fatalf("backend should not have been written")
	}

	fb.isAdmin = true
	if err := mgr.Register(cfg, true); err != nil {
		t.Fatalf("confirmed admin Register failed: %v", err)
	}
	st, err := mgr.Status("btrfs-win")
	if err != nil || !st.Registry.Registered || st.Registry.JobControl != 1 {
		t.Fatalf("unexpected Status after Register: %+v err=%v", st, err)
	}
	if _, err := mgr.Unregister("btrfs-win", false); err == nil || !strings.Contains(err.Error(), "-confirm") {
		t.Fatalf("expected unregister -confirm error, got %v", err)
	}
	existed, err := mgr.Unregister("btrfs-win", true)
	if err != nil || !existed {
		t.Fatalf("confirmed admin Unregister failed: existed=%v err=%v", existed, err)
	}
}

func TestManifestUidGidUidMapValidationAndPropagation(t *testing.T) {
	raw := []byte(`{
		"version": 1,
		"mounts": [{
			"name": "mapped",
			"devices": "E:\\data\\disk.vhdx",
			"mountPoint": "Z:",
			"uid": 1000,
			"gid": 1001,
			"uidMap": "C:\\ProgramData\\btrfs-win\\uid-map.toml"
		}]
	}`)
	m, err := ParseAndValidateManifest(raw)
	if err != nil {
		t.Fatalf("ParseAndValidateManifest: %v", err)
	}
	res, err := ResolveProfileSpec(m, "mapped", "")
	if err != nil {
		t.Fatalf("ResolveProfileSpec: %v", err)
	}
	cfg := res.ToLiveUpgradeMountConfig()
	if cfg.DefaultUid == nil || *cfg.DefaultUid != 1000 || cfg.DefaultGid == nil || *cfg.DefaultGid != 1001 || cfg.UidMapPath != `C:\ProgramData\btrfs-win\uid-map.toml` {
		t.Fatalf("unexpected LiveUpgradeMountConfig uid/gid/uidMap: uid=%v gid=%v map=%q", cfg.DefaultUid, cfg.DefaultGid, cfg.UidMapPath)
	}

	// Reject bad uidMap extension and traversal
	for _, bad := range []string{
		`{"version":1,"mounts":[{"name":"a","devices":"a.img","uidMap":"C:\\foo\\map.yaml"}]}`,
		`{"version":1,"mounts":[{"name":"a","devices":"a.img","uidMap":"..\\map.json"}]}`,
		`{"version":1,"mounts":[{"name":"a","devices":"a.img","uid":-1}]}`,
	} {
		if _, err := ParseAndValidateManifest([]byte(bad)); err == nil {
			t.Fatalf("expected error for %s", bad)
		}
	}
}

