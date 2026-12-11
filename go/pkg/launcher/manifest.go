package launcher

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
	"github.com/puxu/btrfs-win/go/pkg/winfsp"
)

const (
	// ManifestVersion is the supported declarative launcher manifest schema version.
	ManifestVersion = 1
	// DefaultServiceName is the default WinFsp.Launcher service class name.
	DefaultServiceName = "btrfs-win"
)

// Manifest is the raw JSON declarative mount manifest shared across Go, C#, and Zig.
type Manifest struct {
	Version int         `json:"version"`
	Mounts  []MountSpec `json:"mounts"`
}

// MountSpec defines a single declarative WinFsp.Launcher mount profile.
type MountSpec struct {
	Name          string `json:"name"`
	Devices       string `json:"devices"`
	ScanDir       string `json:"scanDir,omitempty"`
	Part          int    `json:"part,omitempty"`
	Subvol        string `json:"subvol,omitempty"`
	MountPoint    string `json:"mountPoint,omitempty"`
	Unc           string `json:"unc,omitempty"`
	ReadOnly      bool   `json:"readOnly,omitempty"`
	Degraded      bool   `json:"degraded,omitempty"`
	Compress      string `json:"compress,omitempty"`
	Profile       string `json:"profile,omitempty"`
	PostSbSync    string `json:"postSbSync,omitempty"`
	AdsLayout     string `json:"adsLayout,omitempty"`
	VhdxLog       bool   `json:"vhdxLog,omitempty"`
	Streams       *bool   `json:"streams,omitempty"`
	ACL           bool    `json:"acl,omitempty"`
	Uid           *uint32 `json:"uid,omitempty"`
	Gid           *uint32 `json:"gid,omitempty"`
	UidMap        string  `json:"uidMap,omitempty"`
	CaseSensitive bool    `json:"caseSensitive,omitempty"`
	HideDotFiles  bool   `json:"hideDotFiles,omitempty"`
	VolName       string `json:"volname,omitempty"`
	Sync          bool   `json:"sync,omitempty"`
	Discard       bool   `json:"discard,omitempty"`
	MetricsFile   string `json:"metricsFile,omitempty"`
	EventLog      string `json:"eventLog,omitempty"`
	ControlPipe   string `json:"controlPipe,omitempty"`
	ReadyFile     string `json:"readyFile,omitempty"`
	StopFile      string `json:"stopFile,omitempty"`
}

// NormalizedMount is a strictly validated, normalized mount profile ready for summary or launch.
type NormalizedMount struct {
	Name            string
	Devices         string
	ScanDir         string
	Part            int
	Subvol          string
	MountPoint      string
	Unc             string
	ReadOnly        bool
	Degraded        bool
	Compress        string
	CompressAlgo    uint8
	Profile         string
	PostSbSync      string
	AdsLayout       btrfs.AdsLayout
	VhdxLog         bool
	Streams         bool
	ACL             bool
	Uid             *uint32
	Gid             *uint32
	UidMap          string
	CaseSensitive   bool
	HideDotFiles    bool
	VolName         string
	Sync            bool
	Discard         bool
	MetricsFile     string
	EventLog        string
	ControlPipe     string
	ReadyFile       string
	StopFile        string
}

// NormalizedManifest holds a validated v1 mount manifest.
type NormalizedManifest struct {
	Version int
	Mounts  []NormalizedMount
}

// ResolvedRunSpec holds the resolved mount profile and effective target mountpoint/UNC for `launcher run`.
type ResolvedRunSpec struct {
	Mount           NormalizedMount
	EffectiveMount  string
	EffectiveUnc    string
	MatchedFromSpec string
}

// LoadAndValidateManifest reads a JSON manifest file from disk and strictly validates it.
func LoadAndValidateManifest(path string) (*NormalizedManifest, error) {
	if strings.TrimSpace(path) == "" {
		return nil, fmt.Errorf("launcher: -config path is required")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("launcher: read manifest %q: %w", path, err)
	}
	return ParseAndValidateManifest(raw)
}

// ParseAndValidateManifest strictly decodes JSON (rejecting unknown fields and trailing data)
// and validates all fields, paths, enums, uniqueness, and parameter conflicts.
func ParseAndValidateManifest(raw []byte) (*NormalizedManifest, error) {
	// Strip UTF-8 BOM if present.
	raw = bytes.TrimPrefix(raw, []byte{0xEF, 0xBB, 0xBF})
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()

	var m Manifest
	if err := dec.Decode(&m); err != nil {
		return nil, fmt.Errorf("launcher: invalid manifest JSON: %w", err)
	}
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return nil, fmt.Errorf("launcher: unexpected trailing content after manifest JSON")
	}
	return ValidateManifest(&m)
}

// ValidateManifest checks all manifest invariants and returns a normalized copy.
func ValidateManifest(m *Manifest) (*NormalizedManifest, error) {
	if m == nil {
		return nil, fmt.Errorf("launcher: nil manifest")
	}
	if m.Version != ManifestVersion {
		return nil, fmt.Errorf("launcher: unsupported manifest version %d (expected %d)", m.Version, ManifestVersion)
	}
	if len(m.Mounts) == 0 {
		return nil, fmt.Errorf("launcher: manifest must declare at least one entry in 'mounts'")
	}

	seenNames := make(map[string]int, len(m.Mounts))
	norm := &NormalizedManifest{
		Version: m.Version,
		Mounts:  make([]NormalizedMount, 0, len(m.Mounts)),
	}

	for idx, raw := range m.Mounts {
		prefix := fmt.Sprintf("mounts[%d]", idx)
		name := strings.TrimSpace(raw.Name)
		if err := ValidateIdentifier("name", name); err != nil {
			return nil, fmt.Errorf("launcher: %s: %w", prefix, err)
		}
		prefix = fmt.Sprintf("mounts[%d] (%s)", idx, name)
		lowerName := strings.ToLower(name)
		if prevIdx, dup := seenNames[lowerName]; dup {
			return nil, fmt.Errorf("launcher: %s: duplicate profile name %q (conflicts with mounts[%d])", prefix, name, prevIdx)
		}
		seenNames[lowerName] = idx

		devices := strings.TrimSpace(raw.Devices)
		if devices == "" {
			return nil, fmt.Errorf("launcher: %s: 'devices' is required", prefix)
		}
		if err := validateDeviceSpec(devices); err != nil {
			return nil, fmt.Errorf("launcher: %s: devices: %w", prefix, err)
		}

		scanDir := strings.TrimSpace(raw.ScanDir)
		if scanDir != "" {
			if err := validateSafePath("scanDir", scanDir); err != nil {
				return nil, fmt.Errorf("launcher: %s: %w", prefix, err)
			}
		}

		if raw.Part < 0 {
			return nil, fmt.Errorf("launcher: %s: 'part' must be >= 0 (got %d)", prefix, raw.Part)
		}

		subvol := strings.TrimSpace(raw.Subvol)
		if subvol != "" {
			if err := validateSafePath("subvol", subvol); err != nil {
				return nil, fmt.Errorf("launcher: %s: %w", prefix, err)
			}
		}

		mp, err := NormalizeAndValidateMountPoint(raw.MountPoint)
		if err != nil {
			return nil, fmt.Errorf("launcher: %s: mountPoint: %w", prefix, err)
		}

		unc, err := winfsp.NormalizeUncPrefix(raw.Unc)
		if err != nil {
			return nil, fmt.Errorf("launcher: %s: unc: %w", prefix, err)
		}

		compName := strings.TrimSpace(raw.Compress)
		if compName == "" {
			compName = "none"
		}
		compAlgo, err := btrfs.ParseCompression(compName)
		if err != nil {
			return nil, fmt.Errorf("launcher: %s: compress: %w", prefix, err)
		}
		compName = btrfs.CompressionName(compAlgo)

		profVal, err := btrfs.ParseTuningProfile(raw.Profile)
		if err != nil {
			return nil, fmt.Errorf("launcher: %s: profile: %w", prefix, err)
		}
		profName := btrfs.TuningProfileName(profVal)

		pssRaw := strings.TrimSpace(raw.PostSbSync)
		if pssRaw == "" {
			pssRaw = "always"
		}
		pssVal, err := btrfs.ParsePostSbSyncMode(pssRaw)
		if err != nil {
			return nil, fmt.Errorf("launcher: %s: postSbSync: %w", prefix, err)
		}
		pssName := btrfs.PostSbSyncModeName(pssVal)

		adsLayout, err := btrfs.ParseAdsLayout(raw.AdsLayout)
		if err != nil {
			return nil, fmt.Errorf("launcher: %s: adsLayout: %w", prefix, err)
		}

		// Parameter conflict checks (fail-closed).
		if raw.Degraded && !raw.ReadOnly {
			return nil, fmt.Errorf("launcher: %s: conflicting options: degraded=true requires readOnly=true (writable degraded mounts are forbidden)", prefix)
		}
		if raw.ReadOnly && compAlgo != btrfs.CompressNone {
			return nil, fmt.Errorf("launcher: %s: conflicting options: compress=%q cannot be combined with readOnly=true", prefix, compName)
		}
		if raw.ReadOnly && raw.VhdxLog {
			return nil, fmt.Errorf("launcher: %s: conflicting options: vhdxLog=true cannot be combined with readOnly=true", prefix)
		}
		if raw.ReadOnly && raw.Discard {
			return nil, fmt.Errorf("launcher: %s: conflicting options: discard=true cannot be combined with readOnly=true", prefix)
		}
		if raw.ReadOnly && raw.Sync {
			return nil, fmt.Errorf("launcher: %s: conflicting options: sync=true cannot be combined with readOnly=true", prefix)
		}

		streamsEnabled := true
		if raw.Streams != nil {
			streamsEnabled = *raw.Streams
		}

		volName := strings.TrimSpace(raw.VolName)
		if hasControlChars(volName) || len(volName) > 32 {
			return nil, fmt.Errorf("launcher: %s: invalid volname %q (max 32 printable chars)", prefix, volName)
		}

		metricsFile := strings.TrimSpace(raw.MetricsFile)
		if metricsFile != "" {
			if err := validateSafePath("metricsFile", metricsFile); err != nil {
				return nil, fmt.Errorf("launcher: %s: %w", prefix, err)
			}
		}
		eventLog := strings.TrimSpace(raw.EventLog)
		if eventLog != "" {
			if err := validateSafePath("eventLog", eventLog); err != nil {
				return nil, fmt.Errorf("launcher: %s: %w", prefix, err)
			}
		}
		readyFile := strings.TrimSpace(raw.ReadyFile)
		if readyFile != "" {
			if err := validateSafePath("readyFile", readyFile); err != nil {
				return nil, fmt.Errorf("launcher: %s: %w", prefix, err)
			}
		}
		stopFile := strings.TrimSpace(raw.StopFile)
		if stopFile != "" {
			if err := validateSafePath("stopFile", stopFile); err != nil {
				return nil, fmt.Errorf("launcher: %s: %w", prefix, err)
			}
		}

		controlPipe := strings.TrimSpace(raw.ControlPipe)
		if controlPipe != "" {
			if err := validateControlPipeName(controlPipe); err != nil {
				return nil, fmt.Errorf("launcher: %s: controlPipe: %w", prefix, err)
			}
		}

		uidMap := strings.TrimSpace(raw.UidMap)
		if uidMap != "" {
			if err := validateSafePath("uidMap", uidMap); err != nil {
				return nil, fmt.Errorf("launcher: %s: %w", prefix, err)
			}
			lowMap := strings.ToLower(uidMap)
			if !strings.HasSuffix(lowMap, ".json") && !strings.HasSuffix(lowMap, ".toml") {
				return nil, fmt.Errorf("launcher: %s: uidMap %q must end with .json or .toml", prefix, uidMap)
			}
		}

		var uidCopy, gidCopy *uint32
		if raw.Uid != nil {
			v := *raw.Uid
			uidCopy = &v
		}
		if raw.Gid != nil {
			v := *raw.Gid
			gidCopy = &v
		}

		norm.Mounts = append(norm.Mounts, NormalizedMount{
			Name:          name,
			Devices:       devices,
			ScanDir:       scanDir,
			Part:          raw.Part,
			Subvol:        subvol,
			MountPoint:    mp,
			Unc:           unc,
			ReadOnly:      raw.ReadOnly,
			Degraded:      raw.Degraded,
			Compress:      compName,
			CompressAlgo:  compAlgo,
			Profile:       profName,
			PostSbSync:    pssName,
			AdsLayout:     adsLayout,
			VhdxLog:       raw.VhdxLog,
			Streams:       streamsEnabled,
			ACL:           raw.ACL,
			Uid:           uidCopy,
			Gid:           gidCopy,
			UidMap:        uidMap,
			CaseSensitive: raw.CaseSensitive,
			HideDotFiles:  raw.HideDotFiles,
			VolName:       volName,
			Sync:          raw.Sync,
			Discard:       raw.Discard,
			MetricsFile:   metricsFile,
			EventLog:      eventLog,
			ControlPipe:   controlPipe,
			ReadyFile:     readyFile,
			StopFile:      stopFile,
		})
	}
	return norm, nil
}

// ResolveProfileSpec resolves a WinFsp.Launcher %1 specification (either a bare `<profile>` name
// or a WinFsp UNC-style `\<service>\<profile>` / `\\<service>\<profile>`) and optional %2 mountpoint.
func ResolveProfileSpec(m *NormalizedManifest, rawSpec string, rawMountPoint string) (ResolvedRunSpec, error) {
	if m == nil {
		return ResolvedRunSpec{}, fmt.Errorf("launcher: nil manifest")
	}
	spec := strings.TrimSpace(rawSpec)
	if spec == "" {
		return ResolvedRunSpec{}, fmt.Errorf("launcher: profile or UNC spec is required")
	}
	if hasControlChars(spec) {
		return ResolvedRunSpec{}, fmt.Errorf("launcher: profile spec contains control characters")
	}

	var profileName string
	var inferredUnc string

	normSlash := strings.ReplaceAll(spec, "/", `\`)
	if strings.HasPrefix(normSlash, `\`) {
		trimmed := strings.TrimLeft(normSlash, `\`)
		trimmed = strings.TrimRight(trimmed, `\`)
		parts := strings.Split(trimmed, `\`)
		if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
			return ResolvedRunSpec{}, fmt.Errorf("launcher: invalid WinFsp spec %q (expected <profile> or \\<service>\\<profile>)", rawSpec)
		}
		if err := ValidateIdentifier("service", parts[0]); err != nil {
			return ResolvedRunSpec{}, fmt.Errorf("launcher: invalid service component in spec %q: %w", rawSpec, err)
		}
		if err := ValidateIdentifier("profile", parts[1]); err != nil {
			return ResolvedRunSpec{}, fmt.Errorf("launcher: invalid profile component in spec %q: %w", rawSpec, err)
		}
		u, err := winfsp.NormalizeUncPrefix(`\` + parts[0] + `\` + parts[1])
		if err != nil {
			return ResolvedRunSpec{}, err
		}
		profileName = parts[1]
		inferredUnc = u
	} else {
		if strings.ContainsAny(normSlash, `\/`) {
			return ResolvedRunSpec{}, fmt.Errorf("launcher: invalid profile spec %q (expected <profile> or \\<service>\\<profile>)", rawSpec)
		}
		if err := ValidateIdentifier("profile", normSlash); err != nil {
			return ResolvedRunSpec{}, fmt.Errorf("launcher: invalid profile name %q: %w", rawSpec, err)
		}
		profileName = normSlash
	}

	var matched *NormalizedMount
	for i := range m.Mounts {
		if strings.EqualFold(m.Mounts[i].Name, profileName) {
			matched = &m.Mounts[i]
			break
		}
	}
	if matched == nil {
		return ResolvedRunSpec{}, fmt.Errorf("launcher: profile %q not found in manifest", profileName)
	}

	effMP := matched.MountPoint
	if strings.TrimSpace(rawMountPoint) != "" {
		parsedMP, err := NormalizeAndValidateMountPoint(rawMountPoint)
		if err != nil {
			return ResolvedRunSpec{}, fmt.Errorf("launcher: invalid mountpoint %q: %w", rawMountPoint, err)
		}
		effMP = parsedMP
	}

	effUnc := matched.Unc
	if effUnc == "" && inferredUnc != "" {
		effUnc = inferredUnc
	}

	return ResolvedRunSpec{
		Mount:           *matched,
		EffectiveMount:  effMP,
		EffectiveUnc:    effUnc,
		MatchedFromSpec: rawSpec,
	}, nil
}

// ToLiveUpgradeMountConfig converts a ResolvedRunSpec into the standard mount configuration
// shared by `mount` and `launcher run`.
func (r ResolvedRunSpec) ToLiveUpgradeMountConfig() winfsp.LiveUpgradeMountConfig {
	m := r.Mount
	return winfsp.LiveUpgradeMountConfig{
		DeviceSpec:         m.Devices,
		ScanDir:            m.ScanDir,
		Part:               m.Part,
		MountPoint:         r.EffectiveMount,
		VolumeName:         m.VolName,
		UncPrefix:          r.EffectiveUnc,
		Subvol:             m.Subvol,
		ReadOnly:           m.ReadOnly,
		Degraded:           m.Degraded,
		SyncMode:           m.Sync,
		Discard:            m.Discard,
		VhdxLog:            m.VhdxLog,
		HideDotFiles:       m.HideDotFiles,
		CaseSensitive:      m.CaseSensitive,
		EnableStreams:      m.Streams,
		AdsLayout:          btrfs.AdsLayoutName(m.AdsLayout),
		EnableACL:          m.ACL,
		DefaultUid:         m.Uid,
		DefaultGid:         m.Gid,
		UidMapPath:         m.UidMap,
		Compression:        m.CompressAlgo,
		ControlPipe:        m.ControlPipe,
		ReadyFile:          m.ReadyFile,
		StopFile:           m.StopFile,
		MetricsFile:        m.MetricsFile,
		MetricsIntervalSec: 5,
		Profile:            m.Profile,
		PostSbSync:         m.PostSbSync,
		EventLog:           m.EventLog,
	}
}

// ValidateIdentifier ensures a service or profile identifier is non-empty, <=64 chars,
// and consists only of ASCII alphanumerics, '.', '_', or '-'.
func ValidateIdentifier(field, val string) error {
	if val == "" {
		return fmt.Errorf("'%s' is required", field)
	}
	if len(val) > 64 {
		return fmt.Errorf("'%s' exceeds 64 characters", field)
	}
	if val == "." || val == ".." {
		return fmt.Errorf("'%s' cannot be '.' or '..'", field)
	}
	for i := 0; i < len(val); i++ {
		c := val[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-'
		if !ok {
			return fmt.Errorf("'%s' %q contains disallowed character %q (allowed: A-Z, a-z, 0-9, '.', '_', '-')", field, val, c)
		}
	}
	return nil
}

// ValidateServiceName validates a WinFsp.Launcher service class name.
func ValidateServiceName(name string) error {
	return ValidateIdentifier("service", strings.TrimSpace(name))
}

func hasControlChars(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] == 0x7f {
			return true
		}
	}
	return false
}

func hasParentTraversal(p string) bool {
	norm := strings.ReplaceAll(p, "/", `\`)
	for _, seg := range strings.Split(norm, `\`) {
		if seg == ".." {
			return true
		}
	}
	return false
}

func validateSafePath(field, p string) error {
	if hasControlChars(p) {
		return fmt.Errorf("'%s' contains control characters", field)
	}
	if hasParentTraversal(p) {
		return fmt.Errorf("'%s' %q contains disallowed '..' path traversal segment", field, p)
	}
	return nil
}

func validateDeviceSpec(spec string) error {
	if hasControlChars(spec) {
		return fmt.Errorf("contains control characters")
	}
	parts := strings.Split(spec, ",")
	for _, part := range parts {
		p := strings.TrimSpace(part)
		if p == "" {
			return fmt.Errorf("empty device entry in %q", spec)
		}
		if hasParentTraversal(p) {
			return fmt.Errorf("device path %q contains disallowed '..' path traversal segment", p)
		}
	}
	return nil
}

func validateControlPipeName(name string) error {
	if hasControlChars(name) || len(name) > 128 {
		return fmt.Errorf("invalid controlPipe %q", name)
	}
	if strings.ContainsAny(name, `\/:*?"<>| `) {
		return fmt.Errorf("controlPipe %q must be a plain pipe name without path separators or spaces", name)
	}
	return nil
}

// NormalizeAndValidateMountPoint validates a Windows drive letter ("M:" or "M:\") or
// absolute directory mountpoint ("C:\mnt\btrfs"), rejecting traversal and bare root paths.
func NormalizeAndValidateMountPoint(raw string) (string, error) {
	mp := strings.TrimSpace(raw)
	if mp == "" {
		return "", nil
	}
	if hasControlChars(mp) {
		return "", fmt.Errorf("contains control characters")
	}
	if hasParentTraversal(mp) {
		return "", fmt.Errorf("mountPoint %q contains disallowed '..' path traversal segment", mp)
	}
	if strings.ContainsAny(mp, `*?"<>|`) {
		return "", fmt.Errorf("mountPoint %q contains invalid Windows path characters", mp)
	}
	mp = strings.ReplaceAll(mp, "/", `\`)
	// Drive letter: "M:" or "M:\" -> normalize to "M:"
	if len(mp) >= 2 && isASCIILetter(mp[0]) && mp[1] == ':' {
		if len(mp) == 2 {
			return strings.ToUpper(mp[:1]) + ":", nil
		}
		if len(mp) == 3 && mp[2] == '\\' {
			return strings.ToUpper(mp[:1]) + ":", nil
		}
		if mp[2] != '\\' {
			return "", fmt.Errorf("mountPoint %q must be a drive letter (e.g. M:) or absolute directory path (e.g. C:\\mnt\\btrfs)", raw)
		}
		cleaned := strings.TrimRight(mp, `\`)
		if len(cleaned) <= 2 {
			return "", fmt.Errorf("mountPoint %q cannot be a bare drive root", raw)
		}
		return strings.ToUpper(cleaned[:1]) + cleaned[1:], nil
	}
	return "", fmt.Errorf("mountPoint %q must be a drive letter (e.g. M:) or absolute directory path (e.g. C:\\mnt\\btrfs)", raw)
}

func isASCIILetter(c byte) bool {
	return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
}
