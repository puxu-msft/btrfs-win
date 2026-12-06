package defender

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"net/http"
	"strings"
	"sync"
	"testing"
	"unicode/utf16"
)

type mockBackend struct {
	mu          sync.Mutex
	isAdmin     bool
	available   bool
	avEnabled   bool
	rtpEnabled  bool
	tamper      bool
	paths       []string
	procs       []string
	applyCalls  int
	applyErr    error
	queryErr    error
}

func newMockBackend(isAdmin bool) *mockBackend {
	return &mockBackend{
		isAdmin:    isAdmin,
		available:  true,
		avEnabled:  true,
		rtpEnabled: true,
		tamper:     false,
		paths:      []string{},
		procs:      []string{},
	}
}

func (m *mockBackend) IsAdmin() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.isAdmin
}

func (m *mockBackend) QueryStatus(_ context.Context) (Status, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.queryErr != nil {
		return Status{Available: false, ExclusionPaths: []string{}, ExclusionProcesses: []string{}}, m.queryErr
	}
	return Status{
		Available:                 m.available,
		AntivirusEnabled:          m.avEnabled,
		RealTimeProtectionEnabled: m.rtpEnabled,
		TamperProtected:           m.tamper,
		ExclusionPaths:            append([]string{}, m.paths...),
		ExclusionProcesses:        append([]string{}, m.procs...),
	}, nil
}

func (m *mockBackend) ApplyExclusion(_ context.Context, action, kind, target string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.applyCalls++
	if m.applyErr != nil {
		return m.applyErr
	}
	var list *[]string
	if kind == "path" {
		list = &m.paths
	} else {
		list = &m.procs
	}
	switch action {
	case "add":
		for _, existing := range *list {
			if strings.EqualFold(existing, target) {
				return nil
			}
		}
		*list = append(*list, target)
	case "remove":
		filtered := make([]string, 0, len(*list))
		for _, existing := range *list {
			if !strings.EqualFold(existing, target) {
				filtered = append(filtered, existing)
			}
		}
		*list = filtered
	}
	return nil
}

func TestValidateAddTargetUnsafePaths(t *testing.T) {
	unsafeCases := []string{
		`C:\`,
		`C:`,
		`c:/`,
		`c:\\\`,
		`\`,
		`/`,
		`\\server\share`,
		`\\?\C:\data`,
		`%SystemDrive%\`,
		`%SystemRoot%`,
		`%WINDIR%\Temp`,
		`%ProgramFiles%\App`,
		`C:\Windows`,
		`C:\Windows\`,
		`C:\Windows\System32`,
		`C:\Windows\Temp\btrfs`,
		`C:\Windows*`,
		`c:\windows\system32\drivers`,
		`C:\Program Files`,
		`C:\Program Files\WinFsp`,
		`C:\Program Files (x86)`,
		`C:\Program Files (x86)\WinFsp`,
		`C:\Program Files*`,
		`C:\ProgramData`,
		`C:\ProgramData\Microsoft\Windows Defender`,
		`C:\Users`,
		`C:\data\..\Windows`,
		`Z:\data\..`,
		`Z:\*`,
		`Z:\foo?`,
		`relative\path`,
		`C:relative`,
		`Z:\bad:ads`,
	}
	for _, tc := range unsafeCases {
		got, err := ValidateAddTarget("path", tc)
		if err == nil {
			t.Errorf("ValidateAddTarget(path, %q) succeeded with %q, want UNSAFE_TARGET error", tc, got)
			continue
		}
		de, ok := AsError(err)
		if !ok || de.Code != CodeUnsafeTarget || de.HTTPStatus != http.StatusBadRequest {
			t.Errorf("ValidateAddTarget(path, %q): err=%v, want code=%s status=400", tc, err, CodeUnsafeTarget)
		}
	}
}

func TestValidateAddTargetSafePaths(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{`Z:\`, `Z:\`},
		{`z:`, `Z:\`},
		{`z:/`, `Z:\`},
		{`D:/btrfs/vols/`, `D:\btrfs\vols`},
		{`F:\src\btrfs-win\tmp\disk.vhdx`, `F:\src\btrfs-win\tmp\disk.vhdx`},
		{`C:\btrfs-vols\vol1`, `C:\btrfs-vols\vol1`},
		{`Z:\O'Reilly\data`, `Z:\O'Reilly\data`},
	}
	for _, tc := range cases {
		got, err := ValidateAddTarget("path", tc.in)
		if err != nil {
			t.Errorf("ValidateAddTarget(path, %q) unexpected error: %v", tc.in, err)
			continue
		}
		if got != tc.want {
			t.Errorf("ValidateAddTarget(path, %q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestValidateAddTargetProcess(t *testing.T) {
	unsafeProcs := []string{
		`cmd.exe`,
		`PowerShell.exe`,
		`pwsh.exe`,
		`svchost.exe`,
		`lsass.exe`,
		`MsMpEng.exe`,
		`explorer.exe`,
		`C:\Windows\System32\cmd.exe`,
		`C:\Windows\Temp\btrfs-win-go.exe`,
		`C:\Program Files\tool\tool.exe`,
		`*.exe`,
		`%SystemRoot%\foo.exe`,
		`not-an-exe`,
		`.exe`,
		`Z:\`,
	}
	for _, tc := range unsafeProcs {
		got, err := ValidateAddTarget("process", tc)
		if err == nil {
			t.Errorf("ValidateAddTarget(process, %q) succeeded with %q, want UNSAFE_TARGET", tc, got)
			continue
		}
		de, ok := AsError(err)
		if !ok || de.Code != CodeUnsafeTarget {
			t.Errorf("ValidateAddTarget(process, %q): err=%v, want code=%s", tc, err, CodeUnsafeTarget)
		}
	}

	safeProcs := []struct {
		in   string
		want string
	}{
		{`btrfs-win-go.exe`, `btrfs-win-go.exe`},
		{`btrfs-win-csharp.exe`, `btrfs-win-csharp.exe`},
		{`btrfs-win-zig.exe`, `btrfs-win-zig.exe`},
		{`F:/src/btrfs-win/go/bin/btrfs-win-go.exe`, `F:\src\btrfs-win\go\bin\btrfs-win-go.exe`},
	}
	for _, tc := range safeProcs {
		got, err := ValidateAddTarget("process", tc.in)
		if err != nil {
			t.Errorf("ValidateAddTarget(process, %q) unexpected error: %v", tc.in, err)
			continue
		}
		if got != tc.want {
			t.Errorf("ValidateAddTarget(process, %q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestPowerShellEscapingAndUTF16LEBase64(t *testing.T) {
	// Include ASCII single quote AND Unicode typographic quotes (‘ ’ ‚ ‛ “ ”) that PowerShell parses as string delimiters!
	injected := "Z:\\dir'\u2018\u2019$(calc.exe); Remove-Item C:\\"
	escaped := EscapePowerShellSingleQuoted(injected)
	wantEscaped := "'Z:\\dir''\u2018\u2019$(calc.exe); Remove-Item C:\\'"
	if escaped != wantEscaped {
		t.Fatalf("EscapePowerShellSingleQuoted = %s, want %s", escaped, wantEscaped)
	}

	script, err := BuildExclusionScript("add", "path", injected)
	if err != nil {
		t.Fatal(err)
	}
	// defender-literal: BuildExclusionScript MUST be a fixed constant script reading BTRFS_DEFENDER_TARGET
	// from environment and MUST NEVER embed user-controlled text into PowerShell code!
	if strings.Contains(script, "calc.exe") || strings.Contains(script, "Remove-Item") || strings.Contains(script, "\u2019") {
		t.Fatalf("defender-literal regression: target was interpolated into PowerShell script: %s", script)
	}
	if !strings.Contains(script, "Add-MpPreference -ExclusionPath $t") || !strings.Contains(script, DefenderTargetEnvVar) {
		t.Fatalf("unexpected constant exclusion script: %s", script)
	}
	// Ordinary path with apostrophe / Unicode quote also passes ValidateAddTarget and gets identical constant script!
	uniPath := "Z:\\O\u2019Reilly\\data"
	if norm, err := ValidateAddTarget("path", uniPath); err != nil || norm != uniPath {
		t.Fatalf("ValidateAddTarget(%q) = (%q, %v)", uniPath, norm, err)
	}
	script2, err := BuildExclusionScript("add", "path", uniPath)
	if err != nil || script2 != script {
		t.Fatalf("expected identical constant script across targets")
	}

	encoded := EncodePowerShellCommand(script)
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		t.Fatalf("base64 decode failed: %v", err)
	}
	if len(raw)%2 != 0 {
		t.Fatalf("UTF-16LE byte length must be even, got %d", len(raw))
	}
	u16 := make([]uint16, len(raw)/2)
	for i := range u16 {
		u16[i] = binary.LittleEndian.Uint16(raw[i*2:])
	}
	decoded := string(utf16.Decode(u16))
	if decoded != script {
		t.Fatalf("decoded UTF-16LE script mismatch:\ngot:  %q\nwant: %q", decoded, script)
	}
}

func TestParseStatusJSONFlexibleArrays(t *testing.T) {
	cases := []struct {
		name      string
		raw       string
		wantPaths int
		wantProcs int
	}{
		{
			name:      "null_arrays",
			raw:       `{"available":true,"antivirusEnabled":true,"realTimeProtectionEnabled":true,"tamperProtected":false,"exclusionPaths":null,"exclusionProcesses":null,"error":""}`,
			wantPaths: 0,
			wantProcs: 0,
		},
		{
			name:      "single_string_ps51_collapse",
			raw:       "WARNING: noise\n{\"available\":true,\"antivirusEnabled\":true,\"realTimeProtectionEnabled\":true,\"tamperProtected\":true,\"exclusionPaths\":\"Z:\\\\\",\"exclusionProcesses\":\"btrfs-win-go.exe\",\"error\":\"\"}",
			wantPaths: 1,
			wantProcs: 1,
		},
		{
			name:      "non_admin_na_placeholder_filtered",
			raw:       `{"available":true,"antivirusEnabled":true,"realTimeProtectionEnabled":true,"tamperProtected":true,"exclusionPaths":["N/A: Must be an administrator to view exclusions"],"exclusionProcesses":"N/A: Must be an administrator to view exclusions","error":""}`,
			wantPaths: 0,
			wantProcs: 0,
		},
		{
			name:      "multi_element_arrays",
			raw:       `{"available":true,"antivirusEnabled":true,"realTimeProtectionEnabled":true,"tamperProtected":false,"exclusionPaths":["Z:\\","D:\\vols",""],"exclusionProcesses":["btrfs-win-go.exe","btrfs-win-zig.exe"],"error":""}`,
			wantPaths: 2,
			wantProcs: 2,
		},
	}
	for _, tc := range cases {
		st, err := ParseStatusJSON([]byte(tc.raw))
		if err != nil {
			t.Fatalf("%s: ParseStatusJSON error: %v", tc.name, err)
		}
		if st.ExclusionPaths == nil || st.ExclusionProcesses == nil {
			t.Fatalf("%s: slices must be non-nil", tc.name)
		}
		if len(st.ExclusionPaths) != tc.wantPaths || len(st.ExclusionProcesses) != tc.wantProcs {
			t.Fatalf("%s: got paths=%v procs=%v, want %d/%d", tc.name, st.ExclusionPaths, st.ExclusionProcesses, tc.wantPaths, tc.wantProcs)
		}
	}
}

func TestManagerGuardrailsAndLifecycle(t *testing.T) {
	ctx := context.Background()

	// 1. Non-admin check
	nonAdminBackend := newMockBackend(false)
	nonAdminMgr := NewManager(nonAdminBackend)
	st := nonAdminMgr.Status(ctx)
	if st.IsAdmin || st.CanManage {
		t.Fatalf("non-admin should have isAdmin=false canManage=false, got %+v", st)
	}

	// Missing confirmed still returns 400 CONFIRMATION_REQUIRED before elevation check.
	_, err := nonAdminMgr.ApplyExclusion(ctx, ExclusionRequest{
		Action: "add", Kind: "path", Target: `Z:\`, Confirmed: false,
	})
	if de, ok := AsError(err); !ok || de.Code != CodeConfirmationRequired || de.HTTPStatus != http.StatusBadRequest {
		t.Fatalf("expected 400 CONFIRMATION_REQUIRED, got %v", err)
	}

	// Unsafe path returns 400 UNSAFE_TARGET before elevation check.
	_, err = nonAdminMgr.ApplyExclusion(ctx, ExclusionRequest{
		Action: "add", Kind: "path", Target: `C:\`, Confirmed: true,
	})
	if de, ok := AsError(err); !ok || de.Code != CodeUnsafeTarget || de.HTTPStatus != http.StatusBadRequest {
		t.Fatalf("expected 400 UNSAFE_TARGET, got %v", err)
	}

	// Valid confirmed add by non-admin returns 403 ELEVATION_REQUIRED.
	_, err = nonAdminMgr.ApplyExclusion(ctx, ExclusionRequest{
		Action: "add", Kind: "path", Target: `Z:\`, Confirmed: true,
	})
	if de, ok := AsError(err); !ok || de.Code != CodeElevationRequired || de.HTTPStatus != http.StatusForbidden {
		t.Fatalf("expected 403 ELEVATION_REQUIRED, got %v", err)
	}
	if nonAdminBackend.applyCalls != 0 {
		t.Fatalf("non-admin backend should never be invoked, got %d calls", nonAdminBackend.applyCalls)
	}

	// 2. Admin lifecycle: add path -> add process -> remove path (without confirmed) -> remove process
	adminBackend := newMockBackend(true)
	mgr := NewManager(adminBackend)

	res, err := mgr.ApplyExclusion(ctx, ExclusionRequest{
		Action: "add", Kind: "path", Target: `z:`, Confirmed: true,
	})
	if err != nil {
		t.Fatalf("admin add path failed: %v", err)
	}
	if !res.OK || res.Target != `Z:\` || len(res.Status.ExclusionPaths) != 1 || res.Status.ExclusionPaths[0] != `Z:\` {
		t.Fatalf("unexpected add path result: %+v", res)
	}

	res, err = mgr.ApplyExclusion(ctx, ExclusionRequest{
		Action: "add", Kind: "process", Target: `btrfs-win-go.exe`, Confirmed: true,
	})
	if err != nil {
		t.Fatalf("admin add process failed: %v", err)
	}
	if len(res.Status.ExclusionProcesses) != 1 || res.Status.ExclusionProcesses[0] != `btrfs-win-go.exe` {
		t.Fatalf("unexpected add process result: %+v", res)
	}

	// Remove does NOT require confirmed=true and restores clean empty state.
	res, err = mgr.ApplyExclusion(ctx, ExclusionRequest{
		Action: "remove", Kind: "path", Target: `Z:`, Confirmed: false,
	})
	if err != nil {
		t.Fatalf("admin remove path failed: %v", err)
	}
	if len(res.Status.ExclusionPaths) != 0 {
		t.Fatalf("expected empty ExclusionPaths after remove, got %+v", res.Status.ExclusionPaths)
	}

	res, err = mgr.ApplyExclusion(ctx, ExclusionRequest{
		Action: "remove", Kind: "process", Target: `btrfs-win-go.exe`, Confirmed: false,
	})
	if err != nil {
		t.Fatalf("admin remove process failed: %v", err)
	}
	if len(res.Status.ExclusionProcesses) != 0 {
		t.Fatalf("expected empty ExclusionProcesses after remove, got %+v", res.Status.ExclusionProcesses)
	}

	// Concurrent reads/writes under -race
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = mgr.Status(ctx)
			_, _ = mgr.ApplyExclusion(ctx, ExclusionRequest{Action: "add", Kind: "path", Target: `Z:\`, Confirmed: true})
			_, _ = mgr.ApplyExclusion(ctx, ExclusionRequest{Action: "remove", Kind: "path", Target: `Z:\`})
		}()
	}
	wg.Wait()
}
