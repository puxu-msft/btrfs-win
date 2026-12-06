package defender

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"unicode/utf16"
)

// Machine-readable error codes shared across REST API v1 and CLI.
const (
	CodeInvalidRequest       = "INVALID_REQUEST"
	CodeConfirmationRequired = "CONFIRMATION_REQUIRED"
	CodeUnsafeTarget         = "UNSAFE_TARGET"
	CodeElevationRequired    = "ELEVATION_REQUIRED"
	CodeDefenderUnavailable  = "DEFENDER_UNAVAILABLE"
	CodeDefenderFailed       = "DEFENDER_FAILED"
)

// Error is a structured Defender management error carrying an API code and HTTP status.
type Error struct {
	Code       string
	HTTPStatus int
	Message    string
	Err        error
}

func (e *Error) Error() string {
	if e.Code != "" {
		return fmt.Sprintf("[%s] %s", e.Code, e.Message)
	}
	return e.Message
}

func (e *Error) Unwrap() error {
	return e.Err
}

// AsError extracts a structured *Error if present.
func AsError(err error) (*Error, bool) {
	var de *Error
	if errors.As(err, &de) {
		return de, true
	}
	return nil, false
}

// Status represents the read-only Windows Defender status and current exclusions.
// Field names strictly match the frozen REST API v1 contract.
type Status struct {
	Available                 bool     `json:"available"`
	IsAdmin                   bool     `json:"isAdmin"`
	AntivirusEnabled          bool     `json:"antivirusEnabled"`
	RealTimeProtectionEnabled bool     `json:"realTimeProtectionEnabled"`
	TamperProtected           bool     `json:"tamperProtected"`
	CanManage                 bool     `json:"canManage"`
	ExclusionPaths            []string `json:"exclusionPaths"`
	ExclusionProcesses        []string `json:"exclusionProcesses"`
	Error                     string   `json:"error,omitempty"`
}

// ExclusionRequest describes an explicit opt-in add or remove Defender exclusion request.
type ExclusionRequest struct {
	Action    string `json:"action"`    // "add" | "remove"
	Kind      string `json:"kind"`      // "path" | "process"
	Target    string `json:"target"`
	Confirmed bool   `json:"confirmed"`
}

// ExclusionResult is returned on successful add/remove exclusion operations.
type ExclusionResult struct {
	OK     bool   `json:"ok"`
	Action string `json:"action"`
	Kind   string `json:"kind"`
	Target string `json:"target"`
	Status Status `json:"status"`
}

// Backend abstracts OS-level elevation check and Windows Defender queries/mutations for testability.
type Backend interface {
	IsAdmin() bool
	QueryStatus(ctx context.Context) (Status, error)
	ApplyExclusion(ctx context.Context, action, kind, target string) error
}

// Manager enforces explicit-confirmation, unsafe-target, and elevation guardrails around a Backend.
// Nothing in btrfs-win calls Manager automatically; every mutation is strictly opt-in.
type Manager struct {
	backend Backend
}

// NewManager constructs a Manager using the supplied Backend.
func NewManager(backend Backend) *Manager {
	if backend == nil {
		backend = newPlatformBackend()
	}
	return &Manager{backend: backend}
}

// DefaultManager returns a Manager backed by the current OS implementation.
func DefaultManager() *Manager {
	return NewManager(newPlatformBackend())
}

// Status queries the current Defender state without modifying any system configuration.
func (m *Manager) Status(ctx context.Context) Status {
	isAdmin := m.backend.IsAdmin()
	st, err := m.backend.QueryStatus(ctx)
	st.IsAdmin = isAdmin
	if st.ExclusionPaths == nil {
		st.ExclusionPaths = []string{}
	}
	if st.ExclusionProcesses == nil {
		st.ExclusionProcesses = []string{}
	}
	if err != nil && st.Error == "" {
		st.Error = err.Error()
	}
	st.CanManage = st.Available && st.IsAdmin
	return st
}

// ApplyExclusion validates safety guardrails, checks elevation, applies the add/remove operation,
// and returns the refreshed Defender status.
func (m *Manager) ApplyExclusion(ctx context.Context, req ExclusionRequest) (ExclusionResult, error) {
	action := strings.ToLower(strings.TrimSpace(req.Action))
	kind := strings.ToLower(strings.TrimSpace(req.Kind))

	if action != "add" && action != "remove" {
		return ExclusionResult{}, &Error{
			Code:       CodeInvalidRequest,
			HTTPStatus: http.StatusBadRequest,
			Message:    fmt.Sprintf("invalid action %q: expected \"add\" or \"remove\"", req.Action),
		}
	}
	if kind != "path" && kind != "process" {
		return ExclusionResult{}, &Error{
			Code:       CodeInvalidRequest,
			HTTPStatus: http.StatusBadRequest,
			Message:    fmt.Sprintf("invalid kind %q: expected \"path\" or \"process\"", req.Kind),
		}
	}

	rawTarget := strings.TrimSpace(req.Target)
	if rawTarget == "" {
		return ExclusionResult{}, &Error{
			Code:       CodeInvalidRequest,
			HTTPStatus: http.StatusBadRequest,
			Message:    "target is required",
		}
	}
	if hasControlChars(rawTarget) || len(rawTarget) > 1024 {
		return ExclusionResult{}, &Error{
			Code:       CodeInvalidRequest,
			HTTPStatus: http.StatusBadRequest,
			Message:    "target contains control characters or exceeds maximum length",
		}
	}

	var normTarget string
	if action == "add" {
		if !req.Confirmed {
			return ExclusionResult{}, &Error{
				Code:       CodeConfirmationRequired,
				HTTPStatus: http.StatusBadRequest,
				Message:    "adding a Windows Defender exclusion reduces real-time malware protection for the target; explicit confirmation (confirmed=true / -confirm) is required",
			}
		}
		var err error
		normTarget, err = ValidateAddTarget(kind, rawTarget)
		if err != nil {
			return ExclusionResult{}, err
		}
	} else {
		// Removal is always permitted to restore default protection (still normalized safely).
		normTarget = normalizeRemoveTarget(kind, rawTarget)
	}

	if !m.backend.IsAdmin() {
		return ExclusionResult{}, &Error{
			Code:       CodeElevationRequired,
			HTTPStatus: http.StatusForbidden,
			Message:    "administrator elevation is required to modify Windows Defender exclusions",
		}
	}

	if err := m.backend.ApplyExclusion(ctx, action, kind, normTarget); err != nil {
		if de, ok := AsError(err); ok {
			return ExclusionResult{}, de
		}
		return ExclusionResult{}, &Error{
			Code:       CodeDefenderFailed,
			HTTPStatus: http.StatusInternalServerError,
			Message:    err.Error(),
			Err:        err,
		}
	}

	st := m.Status(ctx)
	return ExclusionResult{
		OK:     true,
		Action: action,
		Kind:   kind,
		Target: normTarget,
		Status: st,
	}, nil
}

// ValidateAddTarget enforces strict safety guardrails for targets being added to Defender exclusions.
// It rejects system drives/roots, Windows/Program Files/Defender system directories, wildcards,
// environment variable expressions, relative paths, and sensitive system/LoLBin processes.
func ValidateAddTarget(kind, target string) (string, error) {
	t := strings.TrimSpace(target)
	if t == "" {
		return "", &Error{
			Code:       CodeInvalidRequest,
			HTTPStatus: http.StatusBadRequest,
			Message:    "target is required",
		}
	}
	if hasControlChars(t) || len(t) > 1024 {
		return "", &Error{
			Code:       CodeInvalidRequest,
			HTTPStatus: http.StatusBadRequest,
			Message:    "target contains control characters or exceeds maximum length",
		}
	}
	switch strings.ToLower(strings.TrimSpace(kind)) {
	case "path":
		return validatePathTarget(t)
	case "process":
		return validateProcessTarget(t)
	default:
		return "", &Error{
			Code:       CodeInvalidRequest,
			HTTPStatus: http.StatusBadRequest,
			Message:    fmt.Sprintf("invalid kind %q: expected \"path\" or \"process\"", kind),
		}
	}
}

func unsafeTargetErr(msg string) error {
	return &Error{
		Code:       CodeUnsafeTarget,
		HTTPStatus: http.StatusBadRequest,
		Message:    msg,
	}
}

func hasControlChars(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c < 0x20 || c == 0x7f {
			return true
		}
	}
	return false
}

func normalizeRemoveTarget(kind, target string) string {
	t := strings.TrimSpace(target)
	if kind == "path" {
		norm := strings.ReplaceAll(t, "/", `\`)
		if len(norm) == 2 && isASCIILetter(norm[0]) && norm[1] == ':' {
			return strings.ToUpper(norm[:1]) + `:\`
		}
		if len(norm) >= 3 && isASCIILetter(norm[0]) && norm[1] == ':' && strings.TrimLeft(norm[2:], `\`) == "" {
			return strings.ToUpper(norm[:1]) + `:\`
		}
		return t
	}
	return t
}

func isASCIILetter(b byte) bool {
	return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z')
}

func validatePathTarget(raw string) (string, error) {
	if strings.ContainsAny(raw, "*?%<>\"|") {
		return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion path %q: wildcards, environment variables, or invalid path characters are not allowed", raw))
	}

	norm := strings.ReplaceAll(raw, "/", `\`)
	// Reject bare roots (\, /), UNC/device paths (\\...), and relative paths.
	if strings.HasPrefix(norm, `\`) {
		return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion path %q: root-relative, UNC, or device paths are not allowed", raw))
	}
	if len(norm) < 2 || !isASCIILetter(norm[0]) || norm[1] != ':' {
		return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion path %q: an explicit absolute drive path (e.g. Z:\\ or D:\\btrfs) is required", raw))
	}
	if len(norm) > 2 && norm[2] != '\\' {
		return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion path %q: drive-relative paths are not allowed", raw))
	}

	drive := strings.ToUpper(norm[:1]) + ":"
	rest := ""
	if len(norm) > 2 {
		rest = norm[2:]
	}

	// Reject any traversal segments (. or ..) and collapse duplicate separators cleanly.
	rawParts := strings.Split(rest, `\`)
	cleanParts := make([]string, 0, len(rawParts))
	for _, seg := range rawParts {
		if seg == "" {
			continue
		}
		if seg == "." || seg == ".." {
			return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion path %q: relative traversal segments (. or ..) are not allowed", raw))
		}
		if strings.Contains(seg, ":") {
			return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion path %q: embedded colon/ADS syntax is not allowed", raw))
		}
		cleanParts = append(cleanParts, seg)
	}

	var canonical string
	if len(cleanParts) == 0 {
		canonical = drive + `\`
	} else {
		canonical = drive + `\` + strings.Join(cleanParts, `\`)
	}

	if err := checkForbiddenWindowsPath(drive, canonical); err != nil {
		return "", err
	}
	return canonical, nil
}

func collectSystemDrives() []string {
	seen := map[string]bool{"C:": true}
	out := []string{"C:"}
	if sd := strings.TrimSpace(os.Getenv("SystemDrive")); len(sd) >= 2 && isASCIILetter(sd[0]) && sd[1] == ':' {
		d := strings.ToUpper(sd[:2])
		if !seen[d] {
			seen[d] = true
			out = append(out, d)
		}
	}
	return out
}

func normalizeEnvDir(val string) string {
	val = strings.TrimSpace(strings.ReplaceAll(val, "/", `\`))
	val = strings.TrimRight(val, `\`)
	return strings.ToLower(val)
}

func isSameOrSubpath(candLower, baseLower string) bool {
	if baseLower == "" {
		return false
	}
	return candLower == baseLower || strings.HasPrefix(candLower, baseLower+`\`)
}

func checkForbiddenWindowsPath(driveUpper, canonical string) error {
	sysDrives := collectSystemDrives()
	candLower := strings.ToLower(strings.TrimRight(canonical, `\`))
	isRoot := strings.HasSuffix(canonical, `\`) && len(canonical) == 3

	// 1. Refuse excluding the system drive root (C:\, %SystemDrive%\).
	if isRoot {
		for _, sd := range sysDrives {
			if driveUpper == sd {
				return unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion path %q: excluding the system drive root is prohibited", canonical))
			}
		}
	}

	// 2. Build protected system directory subtrees (exact dir and all descendants forbidden).
	forbiddenSubtrees := []string{}
	for _, sd := range sysDrives {
		sdl := strings.ToLower(sd)
		forbiddenSubtrees = append(forbiddenSubtrees,
			sdl+`\windows`,
			sdl+`\program files`,
			sdl+`\program files (x86)`,
			sdl+`\programdata\microsoft\windows defender`,
			sdl+`\programdata\microsoft\windows defender advanced threat protection`,
			sdl+`\system volume information`,
			sdl+`\$recycle.bin`,
			sdl+`\recovery`,
			sdl+`\boot`,
		)
	}
	for _, envName := range []string{"SystemRoot", "WINDIR", "ProgramFiles", "ProgramFiles(x86)", "ProgramW6432"} {
		if v := normalizeEnvDir(os.Getenv(envName)); v != "" {
			forbiddenSubtrees = append(forbiddenSubtrees, v)
		}
	}

	for _, base := range forbiddenSubtrees {
		if isSameOrSubpath(candLower, base) {
			return unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion path %q: excluding Windows system or program directories is prohibited", canonical))
		}
	}

	// 3. Refuse excluding top-level shared system roots themselves (e.g. C:\Users, C:\ProgramData).
	for _, sd := range sysDrives {
		sdl := strings.ToLower(sd)
		if candLower == sdl+`\users` || candLower == sdl+`\programdata` {
			return unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion path %q: excluding top-level %s is too broad and prohibited", canonical, canonical))
		}
	}

	return nil
}

var forbiddenProcessNames = map[string]bool{
	"cmd.exe":                   true,
	"powershell.exe":            true,
	"pwsh.exe":                  true,
	"conhost.exe":               true,
	"explorer.exe":              true,
	"svchost.exe":               true,
	"lsass.exe":                 true,
	"csrss.exe":                 true,
	"services.exe":              true,
	"smss.exe":                  true,
	"wininit.exe":               true,
	"winlogon.exe":              true,
	"taskhostw.exe":             true,
	"wscript.exe":               true,
	"cscript.exe":               true,
	"mshta.exe":                 true,
	"rundll32.exe":              true,
	"regsvr32.exe":              true,
	"msiexec.exe":               true,
	"certutil.exe":              true,
	"bitsadmin.exe":             true,
	"msmpeng.exe":               true,
	"mpcmdrun.exe":              true,
	"nissrv.exe":                true,
	"securityhealthservice.exe": true,
	"ntoskrnl.exe":              true,
	"system":                    true,
}

func validateProcessTarget(raw string) (string, error) {
	if strings.ContainsAny(raw, "*?%<>\"|") {
		return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion process %q: wildcards, environment variables, or invalid characters are not allowed", raw))
	}
	norm := strings.ReplaceAll(raw, "/", `\`)

	var base string
	var canonical string
	if strings.ContainsAny(norm, `\:`) {
		p, err := validatePathTarget(norm)
		if err != nil {
			return "", err
		}
		if strings.HasSuffix(p, `\`) {
			return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion process %q: expected an executable file, not a directory", raw))
		}
		idx := strings.LastIndexByte(p, '\\')
		base = p[idx+1:]
		canonical = p
	} else {
		if norm == "." || norm == ".." {
			return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion process %q", raw))
		}
		base = norm
		canonical = norm
	}

	baseLower := strings.ToLower(base)
	if !strings.HasSuffix(baseLower, ".exe") || len(baseLower) <= 4 {
		return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion process %q: process target must name a .exe executable", raw))
	}
	if forbiddenProcessNames[baseLower] {
		return "", unsafeTargetErr(fmt.Sprintf("refusing unsafe exclusion process %q: excluding Windows core or scripting host processes is prohibited", raw))
	}
	return canonical, nil
}

// EscapePowerShellSingleQuoted safely wraps a value in PowerShell single quotes ('...'),
// doubling any embedded single quotes. Single-quoted PowerShell strings perform no interpolation.
func EscapePowerShellSingleQuoted(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "''") + "'"
}

// EncodePowerShellCommand encodes a PowerShell script as UTF-16LE Base64 for -EncodedCommand.
func EncodePowerShellCommand(script string) string {
	u16 := utf16.Encode([]rune(script))
	buf := make([]byte, len(u16)*2)
	for i, v := range u16 {
		binary.LittleEndian.PutUint16(buf[i*2:], v)
	}
	return base64.StdEncoding.EncodeToString(buf)
}

// BuildStatusScript constructs the read-only PowerShell script to inspect Defender state and exclusions.
func BuildStatusScript() string {
	return `$ErrorActionPreference = 'Stop'
$res = [ordered]@{
  available = $false
  antivirusEnabled = $false
  realTimeProtectionEnabled = $false
  tamperProtected = $false
  exclusionPaths = @()
  exclusionProcesses = @()
  error = ''
}
try {
  $st = Get-MpComputerStatus
  $res.available = $true
  $res.antivirusEnabled = [bool]$st.AntivirusEnabled
  $res.realTimeProtectionEnabled = [bool]$st.RealTimeProtectionEnabled
  $res.tamperProtected = [bool]$st.IsTamperProtected
} catch {
  $res.error = $_.Exception.Message
}
if ($res.available) {
  try {
    $pref = Get-MpPreference
    $paths = @()
    if ($null -ne $pref.ExclusionPath) {
      foreach ($p in @($pref.ExclusionPath)) {
        $s = [string]$p
        if (-not [string]::IsNullOrWhiteSpace($s) -and -not $s.TrimStart().StartsWith('N/A:', [System.StringComparison]::OrdinalIgnoreCase)) { $paths += $s }
      }
    }
    $procs = @()
    if ($null -ne $pref.ExclusionProcess) {
      foreach ($p in @($pref.ExclusionProcess)) {
        $s = [string]$p
        if (-not [string]::IsNullOrWhiteSpace($s) -and -not $s.TrimStart().StartsWith('N/A:', [System.StringComparison]::OrdinalIgnoreCase)) { $procs += $s }
      }
    }
    $res.exclusionPaths = $paths
    $res.exclusionProcesses = $procs
  } catch {
    if (-not $res.error) { $res.error = $_.Exception.Message }
  }
}
ConvertTo-Json -InputObject $res -Depth 4 -Compress`
}

// DefenderTargetEnvVar is the child-process environment variable carrying the exclusion target
// into the fixed constant PowerShell script (preventing ASCII/Unicode quote injection).
const DefenderTargetEnvVar = "BTRFS_DEFENDER_TARGET"

// BuildExclusionScript returns a fixed constant PowerShell Add-/Remove-MpPreference command
// that reads the exclusion target strictly from $env:BTRFS_DEFENDER_TARGET without interpolating
// any user-supplied text into PowerShell source (eliminating Unicode typographic quote breaks).
func BuildExclusionScript(action, kind, target string) (string, error) {
	if strings.TrimSpace(target) == "" {
		return "", fmt.Errorf("exclusion target is required")
	}
	switch action {
	case "add":
		switch kind {
		case "path":
			return `$ErrorActionPreference = 'Stop'; $t = [System.Environment]::GetEnvironmentVariable('BTRFS_DEFENDER_TARGET'); if ([string]::IsNullOrEmpty($t)) { throw 'missing target' }; Add-MpPreference -ExclusionPath $t`, nil
		case "process":
			return `$ErrorActionPreference = 'Stop'; $t = [System.Environment]::GetEnvironmentVariable('BTRFS_DEFENDER_TARGET'); if ([string]::IsNullOrEmpty($t)) { throw 'missing target' }; Add-MpPreference -ExclusionProcess $t`, nil
		default:
			return "", fmt.Errorf("unsupported kind %q", kind)
		}
	case "remove":
		switch kind {
		case "path":
			return `$ErrorActionPreference = 'Stop'; $t = [System.Environment]::GetEnvironmentVariable('BTRFS_DEFENDER_TARGET'); if ([string]::IsNullOrEmpty($t)) { throw 'missing target' }; Remove-MpPreference -ExclusionPath $t`, nil
		case "process":
			return `$ErrorActionPreference = 'Stop'; $t = [System.Environment]::GetEnvironmentVariable('BTRFS_DEFENDER_TARGET'); if ([string]::IsNullOrEmpty($t)) { throw 'missing target' }; Remove-MpPreference -ExclusionProcess $t`, nil
		default:
			return "", fmt.Errorf("unsupported kind %q", kind)
		}
	default:
		return "", fmt.Errorf("unsupported action %q", action)
	}
}

// flexibleStringSlice tolerates PowerShell 5.1 ConvertTo-Json returning null, a single string, or a JSON array.
type flexibleStringSlice []string

func isNonAdminPlaceholder(s string) bool {
	u := strings.ToUpper(strings.TrimSpace(s))
	return u == "" || u == "N/A" || strings.HasPrefix(u, "N/A:")
}

func (f *flexibleStringSlice) UnmarshalJSON(data []byte) error {
	s := strings.TrimSpace(string(data))
	if s == "" || s == "null" {
		*f = []string{}
		return nil
	}
	if strings.HasPrefix(s, "[") {
		var arr []string
		if err := json.Unmarshal(data, &arr); err != nil {
			return err
		}
		out := make([]string, 0, len(arr))
		for _, item := range arr {
			if !isNonAdminPlaceholder(item) {
				out = append(out, item)
			}
		}
		*f = out
		return nil
	}
	var single string
	if err := json.Unmarshal(data, &single); err != nil {
		return err
	}
	if isNonAdminPlaceholder(single) {
		*f = []string{}
	} else {
		*f = []string{single}
	}
	return nil
}

type rawStatusPayload struct {
	Available                 bool                `json:"available"`
	AntivirusEnabled          bool                `json:"antivirusEnabled"`
	RealTimeProtectionEnabled bool                `json:"realTimeProtectionEnabled"`
	TamperProtected           bool                `json:"tamperProtected"`
	ExclusionPaths            flexibleStringSlice `json:"exclusionPaths"`
	ExclusionProcesses        flexibleStringSlice `json:"exclusionProcesses"`
	Error                     string              `json:"error"`
}

// ParseStatusJSON parses the JSON output emitted by BuildStatusScript.
func ParseStatusJSON(raw []byte) (Status, error) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return Status{ExclusionPaths: []string{}, ExclusionProcesses: []string{}}, errors.New("empty status output from PowerShell")
	}
	// Strip any accidental leading non-JSON lines (e.g. module import notices) if present.
	if idx := strings.IndexByte(trimmed, '{'); idx > 0 {
		trimmed = trimmed[idx:]
	}
	var payload rawStatusPayload
	if err := json.Unmarshal([]byte(trimmed), &payload); err != nil {
		return Status{ExclusionPaths: []string{}, ExclusionProcesses: []string{}}, fmt.Errorf("parse defender status JSON: %w", err)
	}
	paths := []string(payload.ExclusionPaths)
	if paths == nil {
		paths = []string{}
	}
	procs := []string(payload.ExclusionProcesses)
	if procs == nil {
		procs = []string{}
	}
	return Status{
		Available:                 payload.Available,
		AntivirusEnabled:          payload.AntivirusEnabled,
		RealTimeProtectionEnabled: payload.RealTimeProtectionEnabled,
		TamperProtected:           payload.TamperProtected,
		ExclusionPaths:            paths,
		ExclusionProcesses:        procs,
		Error:                     strings.TrimSpace(payload.Error),
	}, nil
}
