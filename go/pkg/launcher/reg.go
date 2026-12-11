package launcher

import (
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf16"
)

const (
	// WinFspServicesSubKey32 is opened on HKLM with KEY_WOW64_32KEY, mapping to WOW6432Node on x64.
	WinFspServicesSubKey32 = `SOFTWARE\WinFsp\Services`
	// WinFspServicesFullRegPath is the canonical 64-bit Windows registry path for .reg export and display.
	WinFspServicesFullRegPath = `HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\WinFsp\Services`
	// WinFspLauncherServiceName is the Windows Service Control Manager name of WinFsp's launcher.
	WinFspLauncherServiceName = "WinFsp.Launcher"
)

// ServiceRegConfig describes the WinFsp.Launcher service registry record to export or register.
// Notice Security defaults to empty (omitted), preserving WinFsp's least-privilege default
// (LocalSystem and Administrators only) instead of loosening security policy.
type ServiceRegConfig struct {
	ServiceName   string
	Executable    string
	ConfigPath    string
	CommandLine   string
	WorkDirectory string
	Security      string
	JobControl    uint32
}

// ServiceRecord holds the values currently stored under HKLM\SOFTWARE\WOW6432Node\WinFsp\Services\<Name>.
type ServiceRecord struct {
	Registered    bool
	KeyPath       string
	Executable    string
	CommandLine   string
	WorkDirectory string
	Security      string
	JobControl    uint32
	HasJobControl bool
	Credentials   uint32
}

// LauncherServiceStatus summarizes the Windows Service Control Manager state of WinFsp.Launcher.
type LauncherServiceStatus struct {
	Installed bool
	State     string
	StartType string
	Error     string
}

// StatusReport is the read-only status returned by `launcher status`.
type StatusReport struct {
	ServiceName     string
	IsAdmin         bool
	LauncherService LauncherServiceStatus
	Registry        ServiceRecord
}

// Backend abstracts OS privilege, SCM, and Windows Registry operations for unit testing.
type Backend interface {
	IsAdmin() bool
	QueryLauncherService() LauncherServiceStatus
	ReadServiceRecord(serviceName string) (ServiceRecord, error)
	WriteServiceRecord(cfg ServiceRegConfig) error
	DeleteServiceRecord(serviceName string) (existed bool, err error)
}

// Manager coordinates validation, .reg generation, and confirmed admin registry mutations.
type Manager struct {
	backend Backend
}

// NewManager creates a Manager backed by b (or the default OS backend if nil).
func NewManager(b Backend) *Manager {
	if b == nil {
		b = newPlatformBackend()
	}
	return &Manager{backend: b}
}

// DefaultManager returns a Manager backed by the current OS implementation.
func DefaultManager() *Manager {
	return NewManager(newPlatformBackend())
}

// BuildCommandLine builds the WinFsp.Launcher CommandLine value for btrfs-win.
// WinFsp.Launcher automatically quotes %1 and %2 expansions (launcher.c SvcInstanceReplaceArguments),
// so %1 and %2 must remain unquoted just like WinFsp's official memfs64 registration.
func BuildCommandLine(absConfigPath string) string {
	return fmt.Sprintf(`launcher run -config "%s" %%1 %%2`, absConfigPath)
}

// PrepareServiceRegConfig normalizes and validates a ServiceRegConfig.
func PrepareServiceRegConfig(serviceName, exePath, configPath, workDir, security string) (ServiceRegConfig, error) {
	svc := strings.TrimSpace(serviceName)
	if svc == "" {
		svc = DefaultServiceName
	}
	if err := ValidateServiceName(svc); err != nil {
		return ServiceRegConfig{}, fmt.Errorf("launcher: %w", err)
	}

	exe := strings.TrimSpace(exePath)
	if exe == "" {
		self, err := os.Executable()
		if err != nil {
			return ServiceRegConfig{}, fmt.Errorf("launcher: resolve executable path: %w", err)
		}
		exe = self
	}
	absExe, err := filepath.Abs(exe)
	if err != nil {
		return ServiceRegConfig{}, fmt.Errorf("launcher: resolve absolute exe path %q: %w", exe, err)
	}
	if hasControlChars(absExe) {
		return ServiceRegConfig{}, fmt.Errorf("launcher: executable path contains control characters")
	}

	cfg := strings.TrimSpace(configPath)
	if cfg == "" {
		cfg = filepath.Join(filepath.Dir(absExe), "btrfs-win-mounts.json")
	}
	absCfg, err := filepath.Abs(cfg)
	if err != nil {
		return ServiceRegConfig{}, fmt.Errorf("launcher: resolve absolute config path %q: %w", cfg, err)
	}
	if hasControlChars(absCfg) || strings.ContainsRune(absCfg, '"') {
		return ServiceRegConfig{}, fmt.Errorf("launcher: config path %q contains disallowed characters", absCfg)
	}

	wd := strings.TrimSpace(workDir)
	if wd != "" {
		absWD, err := filepath.Abs(wd)
		if err != nil {
			return ServiceRegConfig{}, fmt.Errorf("launcher: resolve workdir %q: %w", wd, err)
		}
		if hasControlChars(absWD) {
			return ServiceRegConfig{}, fmt.Errorf("launcher: workdir contains control characters")
		}
		wd = absWD
	}

	sec := strings.TrimSpace(security)
	if hasControlChars(sec) {
		return ServiceRegConfig{}, fmt.Errorf("launcher: security SDDL contains control characters")
	}

	return ServiceRegConfig{
		ServiceName:   svc,
		Executable:    absExe,
		ConfigPath:    absCfg,
		CommandLine:   BuildCommandLine(absCfg),
		WorkDirectory: wd,
		Security:      sec,
		JobControl:    1,
	}, nil
}

// EscapeRegString escapes backslashes and double quotes for Windows Registry Editor Version 5.00 `.reg` files.
func EscapeRegString(s string) string {
	var b strings.Builder
	b.Grow(len(s) + 8)
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '\\':
			b.WriteString(`\\`)
		case '"':
			b.WriteString(`\"`)
		default:
			b.WriteByte(s[i])
		}
	}
	return b.String()
}

// ExportRegUTF8 generates a standard Windows Registry Editor Version 5.00 `.reg` document (CRLF line endings).
func ExportRegUTF8(cfg ServiceRegConfig) (string, error) {
	if err := ValidateServiceName(cfg.ServiceName); err != nil {
		return "", fmt.Errorf("launcher: %w", err)
	}
	if strings.TrimSpace(cfg.Executable) == "" || strings.TrimSpace(cfg.CommandLine) == "" {
		return "", fmt.Errorf("launcher: Executable and CommandLine are required")
	}
	if hasControlChars(cfg.Executable) || hasControlChars(cfg.CommandLine) || hasControlChars(cfg.WorkDirectory) || hasControlChars(cfg.Security) {
		return "", fmt.Errorf("launcher: registry values cannot contain control characters")
	}

	var b strings.Builder
	b.WriteString("Windows Registry Editor Version 5.00\r\n")
	b.WriteString("\r\n")
	b.WriteString(fmt.Sprintf("[%s\\%s]\r\n", WinFspServicesFullRegPath, cfg.ServiceName))
	b.WriteString(fmt.Sprintf("\"Executable\"=\"%s\"\r\n", EscapeRegString(cfg.Executable)))
	b.WriteString(fmt.Sprintf("\"CommandLine\"=\"%s\"\r\n", EscapeRegString(cfg.CommandLine)))
	b.WriteString(fmt.Sprintf("\"JobControl\"=dword:%08x\r\n", cfg.JobControl))
	if cfg.WorkDirectory != "" {
		b.WriteString(fmt.Sprintf("\"WorkDirectory\"=\"%s\"\r\n", EscapeRegString(cfg.WorkDirectory)))
	}
	if cfg.Security != "" {
		b.WriteString(fmt.Sprintf("\"Security\"=\"%s\"\r\n", EscapeRegString(cfg.Security)))
	}
	return b.String(), nil
}

// EncodeUTF16LEWithBOM encodes a UTF-8 string into standard Windows UTF-16LE with BOM (0xFF 0xFE).
func EncodeUTF16LEWithBOM(s string) []byte {
	u16 := utf16.Encode([]rune(s))
	out := make([]byte, 2+len(u16)*2)
	out[0] = 0xFF
	out[1] = 0xFE
	for i, v := range u16 {
		binary.LittleEndian.PutUint16(out[2+i*2:4+i*2], v)
	}
	return out
}

// WriteRegFileAtomic writes a UTF-16LE BOM `.reg` file atomically to outPath.
func WriteRegFileAtomic(outPath string, cfg ServiceRegConfig) (string, error) {
	text, err := ExportRegUTF8(cfg)
	if err != nil {
		return "", err
	}
	data := EncodeUTF16LEWithBOM(text)
	absOut, err := filepath.Abs(outPath)
	if err != nil {
		return "", err
	}
	if dir := filepath.Dir(absOut); dir != "" {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return "", err
		}
	}
	tmp := absOut + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return "", err
	}
	if err := os.Rename(tmp, absOut); err != nil {
		_ = os.Remove(tmp)
		return "", err
	}
	return text, nil
}

// Status queries WinFsp.Launcher service and registry state read-only (no admin required).
func (m *Manager) Status(serviceName string) (StatusReport, error) {
	svc := strings.TrimSpace(serviceName)
	if svc == "" {
		svc = DefaultServiceName
	}
	if err := ValidateServiceName(svc); err != nil {
		return StatusReport{}, fmt.Errorf("launcher: %w", err)
	}
	rec, err := m.backend.ReadServiceRecord(svc)
	if err != nil {
		return StatusReport{}, err
	}
	return StatusReport{
		ServiceName:     svc,
		IsAdmin:         m.backend.IsAdmin(),
		LauncherService: m.backend.QueryLauncherService(),
		Registry:        rec,
	}, nil
}

// Register writes the WinFsp.Launcher service record after enforcing explicit -confirm and admin elevation.
func (m *Manager) Register(cfg ServiceRegConfig, confirmed bool) error {
	if err := ValidateServiceName(cfg.ServiceName); err != nil {
		return fmt.Errorf("launcher: %w", err)
	}
	if strings.TrimSpace(cfg.Executable) == "" || strings.TrimSpace(cfg.CommandLine) == "" {
		return fmt.Errorf("launcher: Executable and CommandLine are required")
	}
	if !confirmed {
		return fmt.Errorf("launcher: confirmation required — will write %s\\%s (Executable=%q, CommandLine=%q, JobControl=%d); re-run with -confirm to apply",
			WinFspServicesFullRegPath, cfg.ServiceName, cfg.Executable, cfg.CommandLine, cfg.JobControl)
	}
	if !m.backend.IsAdmin() {
		return fmt.Errorf("launcher: administrator privileges required to write %s\\%s; run from an elevated Administrator prompt or use 'launcher export-reg -out <file>.reg'",
			WinFspServicesFullRegPath, cfg.ServiceName)
	}
	return m.backend.WriteServiceRecord(cfg)
}

// Unregister removes the WinFsp.Launcher service record after enforcing explicit -confirm and admin elevation.
func (m *Manager) Unregister(serviceName string, confirmed bool) (bool, error) {
	svc := strings.TrimSpace(serviceName)
	if svc == "" {
		svc = DefaultServiceName
	}
	if err := ValidateServiceName(svc); err != nil {
		return false, fmt.Errorf("launcher: %w", err)
	}
	if !confirmed {
		return false, fmt.Errorf("launcher: confirmation required — will delete %s\\%s; re-run with -confirm to apply",
			WinFspServicesFullRegPath, svc)
	}
	if !m.backend.IsAdmin() {
		return false, fmt.Errorf("launcher: administrator privileges required to delete %s\\%s; run from an elevated Administrator prompt",
			WinFspServicesFullRegPath, svc)
	}
	return m.backend.DeleteServiceRecord(svc)
}
