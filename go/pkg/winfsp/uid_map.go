package winfsp

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
)

const (
	// UidMapVersion is the supported v1 schema version for JSON/TOML SID <-> UID/GID mapping files.
	UidMapVersion = 1

	sidMaxSubAuthorities = 15
	sidMaxAuthority      = uint64(0xFFFFFFFFFFFF)

	// Security descriptor control flags ([MS-DTYP] 2.4.6).
	seDaclPresent   uint16 = 0x0004
	seDaclProtected uint16 = 0x1000
	seSelfRelative  uint16 = 0x8000

	// FILE_ALL_ACCESS (FA in SDDL).
	sdFileAllAccess uint32 = 0x001F01FF

	maxSynthesizedSDCacheEntries = 4096
)

// WindowsSID represents a strictly validated Windows Security Identifier ([MS-DTYP] 2.4.2).
type WindowsSID struct {
	Revision       uint8
	Authority      uint64
	SubAuthorities []uint32
	Canonical      string
	Binary         []byte
}

var (
	wellKnownSidSystem = mustParseSID("S-1-5-18")
	wellKnownSidAdmins = mustParseSID("S-1-5-32-544")
	wellKnownSidWorld  = mustParseSID("S-1-1-0")
	defaultDaclBytes   = buildDefaultDaclBytes()
)

func mustParseSID(s string) WindowsSID {
	sid, err := ParseSID(s)
	if err != nil {
		panic(err)
	}
	return sid
}

// ParseSID strictly parses and validates a canonical Windows SID string ("S-1-<auth>-<sub1>[-<subN>]")
// and pre-encodes its [MS-DTYP] 2.4.2.2 binary representation.
func ParseSID(raw string) (WindowsSID, error) {
	if raw == "" || strings.TrimSpace(raw) != raw {
		return WindowsSID{}, fmt.Errorf("winfsp: invalid SID %q: empty or contains surrounding whitespace", raw)
	}
	if !strings.HasPrefix(raw, "S-") {
		return WindowsSID{}, fmt.Errorf("winfsp: invalid SID %q: must start with 'S-'", raw)
	}
	parts := strings.Split(raw, "-")
	// Minimum: S-1-<auth>-<sub1> (4 parts); max: S-1-<auth> + 15 subauthorities (18 parts).
	if len(parts) < 4 || len(parts) > 3+sidMaxSubAuthorities {
		return WindowsSID{}, fmt.Errorf("winfsp: invalid SID %q: expected 1..%d sub-authorities", raw, sidMaxSubAuthorities)
	}
	if parts[1] != "1" {
		return WindowsSID{}, fmt.Errorf("winfsp: invalid SID %q: unsupported revision %q (expected 1)", raw, parts[1])
	}

	auth, err := parseSIDAuthority(parts[2])
	if err != nil {
		return WindowsSID{}, fmt.Errorf("winfsp: invalid SID %q: authority: %w", raw, err)
	}

	subs := make([]uint32, len(parts)-3)
	for i, sp := range parts[3:] {
		v, err := parseStrictDecimalUint32(sp)
		if err != nil {
			return WindowsSID{}, fmt.Errorf("winfsp: invalid SID %q: sub-authority[%d]: %w", raw, i, err)
		}
		subs[i] = v
	}

	return buildWindowsSID(1, auth, subs), nil
}

func parseSIDAuthority(s string) (uint64, error) {
	if s == "" {
		return 0, fmt.Errorf("empty authority")
	}
	if strings.HasPrefix(s, "0x") || strings.HasPrefix(s, "0X") {
		hexPart := s[2:]
		if hexPart == "" || len(hexPart) > 12 {
			return 0, fmt.Errorf("invalid hex authority %q", s)
		}
		for i := 0; i < len(hexPart); i++ {
			c := hexPart[i]
			if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
				return 0, fmt.Errorf("invalid hex digit in authority %q", s)
			}
		}
		v, err := strconv.ParseUint(hexPart, 16, 48)
		if err != nil || v > sidMaxAuthority {
			return 0, fmt.Errorf("authority %q out of 48-bit range", s)
		}
		return v, nil
	}
	if len(s) > 1 && s[0] == '0' {
		return 0, fmt.Errorf("leading zero in decimal authority %q", s)
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, fmt.Errorf("non-digit in authority %q", s)
		}
	}
	v, err := strconv.ParseUint(s, 10, 64)
	if err != nil || v > sidMaxAuthority {
		return 0, fmt.Errorf("authority %q exceeds 48-bit range", s)
	}
	return v, nil
}

func parseStrictDecimalUint32(s string) (uint32, error) {
	if s == "" {
		return 0, fmt.Errorf("empty integer")
	}
	if len(s) > 1 && s[0] == '0' {
		return 0, fmt.Errorf("leading zero in %q", s)
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, fmt.Errorf("invalid digit in %q", s)
		}
	}
	v, err := strconv.ParseUint(s, 10, 32)
	if err != nil {
		return 0, fmt.Errorf("uint32 overflow in %q", s)
	}
	return uint32(v), nil
}

func buildWindowsSID(rev uint8, auth uint64, subs []uint32) WindowsSID {
	bin := make([]byte, 8+4*len(subs))
	bin[0] = rev
	bin[1] = uint8(len(subs))
	bin[2] = byte(auth >> 40)
	bin[3] = byte(auth >> 32)
	bin[4] = byte(auth >> 24)
	bin[5] = byte(auth >> 16)
	bin[6] = byte(auth >> 8)
	bin[7] = byte(auth)
	for i, sa := range subs {
		binary.LittleEndian.PutUint32(bin[8+i*4:12+i*4], sa)
	}

	var b strings.Builder
	b.WriteString("S-")
	b.WriteString(strconv.Itoa(int(rev)))
	b.WriteByte('-')
	if auth <= 0xFFFFFFFF {
		b.WriteString(strconv.FormatUint(auth, 10))
	} else {
		b.WriteString("0x")
		b.WriteString(strconv.FormatUint(auth, 16))
	}
	for _, sa := range subs {
		b.WriteByte('-')
		b.WriteString(strconv.FormatUint(uint64(sa), 10))
	}

	subsCopy := append([]uint32(nil), subs...)
	return WindowsSID{
		Revision:       rev,
		Authority:      auth,
		SubAuthorities: subsCopy,
		Canonical:      b.String(),
		Binary:         bin,
	}
}

// DecodeSIDBinary decodes a [MS-DTYP] 2.4.2.2 binary SID from buf and returns (sid, bytesRead, err).
func DecodeSIDBinary(buf []byte) (WindowsSID, int, error) {
	if len(buf) < 12 {
		return WindowsSID{}, 0, fmt.Errorf("winfsp: binary SID truncated (%d bytes)", len(buf))
	}
	rev := buf[0]
	count := int(buf[1])
	if rev != 1 {
		return WindowsSID{}, 0, fmt.Errorf("winfsp: unsupported binary SID revision %d", rev)
	}
	if count < 1 || count > sidMaxSubAuthorities {
		return WindowsSID{}, 0, fmt.Errorf("winfsp: invalid binary SID sub-authority count %d", count)
	}
	need := 8 + 4*count
	if len(buf) < need {
		return WindowsSID{}, 0, fmt.Errorf("winfsp: binary SID length %d < required %d", len(buf), need)
	}
	auth := (uint64(buf[2]) << 40) |
		(uint64(buf[3]) << 32) |
		(uint64(buf[4]) << 24) |
		(uint64(buf[5]) << 16) |
		(uint64(buf[6]) << 8) |
		uint64(buf[7])
	subs := make([]uint32, count)
	for i := 0; i < count; i++ {
		subs[i] = binary.LittleEndian.Uint32(buf[8+i*4 : 12+i*4])
	}
	return buildWindowsSID(rev, auth, subs), need, nil
}

// ExtractSDParties extracts the Owner and Primary Group SIDs from a Windows self-relative
// Security Descriptor ([MS-DTYP] 2.4.6). Returns nil pointers for absent Owner/Group offsets.
func ExtractSDParties(sd []byte) (owner *WindowsSID, group *WindowsSID, err error) {
	if len(sd) < 20 {
		return nil, nil, fmt.Errorf("winfsp: security descriptor too short (%d bytes)", len(sd))
	}
	if sd[0] != 1 {
		return nil, nil, fmt.Errorf("winfsp: unsupported security descriptor revision %d", sd[0])
	}
	control := binary.LittleEndian.Uint16(sd[2:4])
	if control&seSelfRelative == 0 {
		return nil, nil, fmt.Errorf("winfsp: security descriptor is not self-relative (control=0x%04x)", control)
	}
	offOwner := binary.LittleEndian.Uint32(sd[4:8])
	offGroup := binary.LittleEndian.Uint32(sd[8:12])

	if offOwner != 0 {
		if offOwner < 20 || int(offOwner) >= len(sd) {
			return nil, nil, fmt.Errorf("winfsp: invalid owner SID offset %d (sd len=%d)", offOwner, len(sd))
		}
		o, _, oerr := DecodeSIDBinary(sd[offOwner:])
		if oerr != nil {
			return nil, nil, fmt.Errorf("winfsp: decode owner SID: %w", oerr)
		}
		owner = &o
	}
	if offGroup != 0 {
		if offGroup < 20 || int(offGroup) >= len(sd) {
			return nil, nil, fmt.Errorf("winfsp: invalid group SID offset %d (sd len=%d)", offGroup, len(sd))
		}
		g, _, gerr := DecodeSIDBinary(sd[offGroup:])
		if gerr != nil {
			return nil, nil, fmt.Errorf("winfsp: decode group SID: %w", gerr)
		}
		group = &g
	}
	return owner, group, nil
}

func buildDefaultDaclBytes() []byte {
	sids := []WindowsSID{wellKnownSidSystem, wellKnownSidAdmins, wellKnownSidWorld}
	aclSize := 8
	for _, s := range sids {
		aclSize += 8 + len(s.Binary)
	}
	buf := make([]byte, aclSize)
	buf[0] = 2 // ACL_REVISION
	buf[1] = 0
	binary.LittleEndian.PutUint16(buf[2:4], uint16(aclSize))
	binary.LittleEndian.PutUint16(buf[4:6], uint16(len(sids)))
	binary.LittleEndian.PutUint16(buf[6:8], 0)
	off := 8
	for _, s := range sids {
		aceSize := 8 + len(s.Binary)
		buf[off] = 0 // ACCESS_ALLOWED_ACE_TYPE
		buf[off+1] = 0
		binary.LittleEndian.PutUint16(buf[off+2:off+4], uint16(aceSize))
		binary.LittleEndian.PutUint32(buf[off+4:off+8], sdFileAllAccess)
		copy(buf[off+8:off+aceSize], s.Binary)
		off += aceSize
	}
	return buf
}

// SynthesizeSelfRelativeSD constructs a valid Windows self-relative Security Descriptor
// ([MS-DTYP] 2.4.6) with the given Owner and Primary Group SIDs and the standard DACL
// D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD).
func SynthesizeSelfRelativeSD(ownerSID, groupSID WindowsSID) []byte {
	const hdrLen = 20
	daclOff := hdrLen
	ownerOff := daclOff + len(defaultDaclBytes)
	groupOff := ownerOff + len(ownerSID.Binary)
	totalLen := groupOff + len(groupSID.Binary)

	buf := make([]byte, totalLen)
	buf[0] = 1 // SECURITY_DESCRIPTOR_REVISION
	buf[1] = 0
	binary.LittleEndian.PutUint16(buf[2:4], seSelfRelative|seDaclPresent|seDaclProtected)
	binary.LittleEndian.PutUint32(buf[4:8], uint32(ownerOff))
	binary.LittleEndian.PutUint32(buf[8:12], uint32(groupOff))
	binary.LittleEndian.PutUint32(buf[12:16], 0) // no SACL
	binary.LittleEndian.PutUint32(buf[16:20], uint32(daclOff))
	copy(buf[daclOff:ownerOff], defaultDaclBytes)
	copy(buf[ownerOff:groupOff], ownerSID.Binary)
	copy(buf[groupOff:totalLen], groupSID.Binary)
	return buf
}

// UidMapUserEntry is a raw v1 user mapping entry (SID <-> UID + optional primary GID).
type UidMapUserEntry struct {
	SID string  `json:"sid"`
	UID *uint32 `json:"uid"`
	GID *uint32 `json:"gid,omitempty"`
}

// UidMapGroupEntry is a raw v1 group mapping entry (SID <-> GID).
type UidMapGroupEntry struct {
	SID string  `json:"sid"`
	GID *uint32 `json:"gid"`
}

// UidMapFile is the raw v1 JSON/TOML mapping file representation.
type UidMapFile struct {
	Version    *int               `json:"version"`
	DefaultUID *uint32            `json:"default_uid,omitempty"`
	DefaultGID *uint32            `json:"default_gid,omitempty"`
	Users      []UidMapUserEntry  `json:"users,omitempty"`
	Groups     []UidMapGroupEntry `json:"groups,omitempty"`
}

type resolvedUserEntry struct {
	sid    WindowsSID
	uid    uint32
	hasGid bool
	gid    uint32
}

// UidMap holds a validated, bidirectional Windows SID <-> Linux UID/GID mapping table.
// Strictly config-driven (CLI + optional JSON/TOML file) with zero Windows Registry coupling.
type UidMap struct {
	enabled        bool
	fileConfigured bool
	hasDefaultUID  bool
	defaultUID     uint32
	hasDefaultGID  bool
	defaultGID     uint32

	sidToUser  map[string]resolvedUserEntry
	uidToSID   map[uint32]WindowsSID
	sidToGroup map[string]uint32
	gidToSID   map[uint32]WindowsSID

	sdCacheMu sync.RWMutex
	sdCache   map[uint64][]byte
}

// Enabled reports whether UID/GID mapping or explicit default UID/GID is active.
func (m *UidMap) Enabled() bool { return m != nil && m.enabled }

// DefaultUID returns the effective default UID (0 if unset) and whether an explicit default was configured.
func (m *UidMap) DefaultUID() (uint32, bool) {
	if m == nil {
		return 0, false
	}
	return m.defaultUID, m.hasDefaultUID
}

// DefaultGID returns the effective default GID (0 if unset) and whether an explicit default was configured.
func (m *UidMap) DefaultGID() (uint32, bool) {
	if m == nil {
		return 0, false
	}
	return m.defaultGID, m.hasDefaultGID
}

// UserCount returns the number of bidirectional user SID <-> UID entries.
func (m *UidMap) UserCount() int {
	if m == nil {
		return 0
	}
	return len(m.sidToUser)
}

// GroupCount returns the number of bidirectional group SID <-> GID entries.
func (m *UidMap) GroupCount() int {
	if m == nil {
		return 0
	}
	return len(m.sidToGroup)
}

// FileConfigured reports whether an explicit -uid-map config file was loaded.
func (m *UidMap) FileConfigured() bool {
	return m != nil && m.fileConfigured
}

// EventLogFields returns non-sensitive observability metadata for -event-log startup events.
// Never includes raw SIDs or file contents.
func (m *UidMap) EventLogFields() map[string]any {
	if m == nil || !m.enabled {
		return map[string]any{
			"uid_map_enabled":         false,
			"uid_map_file_configured": false,
			"uid_map_users":           0,
			"uid_map_groups":          0,
		}
	}
	return map[string]any{
		"uid_map_enabled":         true,
		"uid_map_file_configured": m.fileConfigured,
		"uid_map_users":           len(m.sidToUser),
		"uid_map_groups":          len(m.sidToGroup),
		"default_uid":             m.defaultUID,
		"default_gid":             m.defaultGID,
	}
}

// LoadUidMap loads and strictly validates optional -uid-map (JSON or TOML) combined with
// optional CLI -uid / -gid overrides (CLI precedence > file defaults > 0).
// Returns (nil, nil) when all three are unset (default-off behavior).
func LoadUidMap(mapPath string, cliUID, cliGID *uint32) (*UidMap, error) {
	trimmedPath := strings.TrimSpace(mapPath)
	if trimmedPath == "" && cliUID == nil && cliGID == nil {
		return nil, nil
	}
	var file *UidMapFile
	if trimmedPath != "" {
		ext := strings.ToLower(filepath.Ext(trimmedPath))
		if ext != ".json" && ext != ".toml" {
			return nil, fmt.Errorf("winfsp: unsupported -uid-map file extension %q (expected .json or .toml)", ext)
		}
		raw, err := os.ReadFile(trimmedPath)
		if err != nil {
			return nil, fmt.Errorf("winfsp: read -uid-map %q: %w", trimmedPath, err)
		}
		if ext == ".json" {
			file, err = ParseUidMapJSON(raw)
		} else {
			file, err = ParseUidMapTOML(raw)
		}
		if err != nil {
			return nil, fmt.Errorf("winfsp: parse -uid-map %q: %w", trimmedPath, err)
		}
	}
	return BuildUidMap(file, cliUID, cliGID, trimmedPath != "")
}

// BuildUidMap validates a parsed UidMapFile and applies optional CLI -uid/-gid overrides.
func BuildUidMap(file *UidMapFile, cliUID, cliGID *uint32, fileConfigured bool) (*UidMap, error) {
	if file == nil && cliUID == nil && cliGID == nil {
		return nil, nil
	}
	m := &UidMap{
		enabled:        true,
		fileConfigured: fileConfigured,
		sidToUser:      make(map[string]resolvedUserEntry),
		uidToSID:       make(map[uint32]WindowsSID),
		sidToGroup:     make(map[string]uint32),
		gidToSID:       make(map[uint32]WindowsSID),
		sdCache:        make(map[uint64][]byte),
	}

	if file != nil {
		if file.Version == nil {
			return nil, fmt.Errorf("uid-map: missing required 'version' field (expected %d)", UidMapVersion)
		}
		if *file.Version != UidMapVersion {
			return nil, fmt.Errorf("uid-map: unsupported version %d (expected %d)", *file.Version, UidMapVersion)
		}
		if file.DefaultUID != nil {
			m.defaultUID = *file.DefaultUID
			m.hasDefaultUID = true
		}
		if file.DefaultGID != nil {
			m.defaultGID = *file.DefaultGID
			m.hasDefaultGID = true
		}

		for i, u := range file.Users {
			sid, err := ParseSID(u.SID)
			if err != nil {
				return nil, fmt.Errorf("uid-map: users[%d]: %w", i, err)
			}
			if u.UID == nil {
				return nil, fmt.Errorf("uid-map: users[%d] (%s): missing required 'uid'", i, sid.Canonical)
			}
			if _, dup := m.sidToUser[sid.Canonical]; dup {
				return nil, fmt.Errorf("uid-map: users[%d]: duplicate user SID %q", i, sid.Canonical)
			}
			if prev, dup := m.uidToSID[*u.UID]; dup {
				return nil, fmt.Errorf("uid-map: users[%d]: duplicate uid %d (conflicts with SID %q)", i, *u.UID, prev.Canonical)
			}
			ent := resolvedUserEntry{
				sid: sid,
				uid: *u.UID,
			}
			if u.GID != nil {
				ent.hasGid = true
				ent.gid = *u.GID
			}
			m.sidToUser[sid.Canonical] = ent
			m.uidToSID[*u.UID] = sid
		}

		for i, g := range file.Groups {
			sid, err := ParseSID(g.SID)
			if err != nil {
				return nil, fmt.Errorf("uid-map: groups[%d]: %w", i, err)
			}
			if g.GID == nil {
				return nil, fmt.Errorf("uid-map: groups[%d] (%s): missing required 'gid'", i, sid.Canonical)
			}
			if _, dup := m.sidToGroup[sid.Canonical]; dup {
				return nil, fmt.Errorf("uid-map: groups[%d]: duplicate group SID %q", i, sid.Canonical)
			}
			if prev, dup := m.gidToSID[*g.GID]; dup {
				return nil, fmt.Errorf("uid-map: groups[%d]: duplicate gid %d (conflicts with SID %q)", i, *g.GID, prev.Canonical)
			}
			m.sidToGroup[sid.Canonical] = *g.GID
			m.gidToSID[*g.GID] = sid
		}
	}

	// CLI explicit -uid / -gid strictly override mapping file defaults.
	if cliUID != nil {
		m.defaultUID = *cliUID
		m.hasDefaultUID = true
	}
	if cliGID != nil {
		m.defaultGID = *cliGID
		m.hasDefaultGID = true
	}

	return m, nil
}

// ParseUidMapJSON strictly parses a v1 JSON mapping file, rejecting unknown fields, negative/overflow
// integers, wrong types, and trailing content.
func ParseUidMapJSON(raw []byte) (*UidMapFile, error) {
	raw = bytes.TrimPrefix(raw, []byte{0xEF, 0xBB, 0xBF})
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()

	var f UidMapFile
	if err := dec.Decode(&f); err != nil {
		return nil, fmt.Errorf("invalid JSON: %w", err)
	}
	var trailing any
	if err := dec.Decode(&trailing); err != io.EOF {
		return nil, fmt.Errorf("unexpected trailing content after JSON")
	}
	return &f, nil
}

// ParseUidMapTOML strictly parses a v1 TOML mapping file without third-party dependencies.
// Supported structure:
//   - Top-level keys: version = 1, default_uid = N, default_gid = N, optional empty users = [] / groups = []
//   - Array-of-tables: [[users]] (sid, uid, optional gid) and [[groups]] (sid, gid)
// Rejects unknown sections/keys, duplicate keys within a table, bad types, negative/overflow ints, and syntax errors.
func ParseUidMapTOML(raw []byte) (*UidMapFile, error) {
	raw = bytes.TrimPrefix(raw, []byte{0xEF, 0xBB, 0xBF})
	text := string(raw)

	const (
		secTop = iota
		secUsers
		secGroups
	)
	section := secTop
	f := &UidMapFile{}
	topSeen := make(map[string]bool)
	var curKeys map[string]bool

	lines := strings.Split(text, "\n")
	for idx, rawLine := range lines {
		lineNo := idx + 1
		line := strings.TrimRight(rawLine, "\r")
		trimmed, err := stripTomlCommentAndTrim(line)
		if err != nil {
			return nil, fmt.Errorf("TOML line %d: %w", lineNo, err)
		}
		if trimmed == "" {
			continue
		}

		// Table header: only [[users]] and [[groups]] are valid.
		if strings.HasPrefix(trimmed, "[") {
			if !strings.HasPrefix(trimmed, "[[") || !strings.HasSuffix(trimmed, "]]") {
				return nil, fmt.Errorf("TOML line %d: unsupported table header %q (expected [[users]] or [[groups]])", lineNo, trimmed)
			}
			secName := strings.TrimSpace(trimmed[2 : len(trimmed)-2])
			switch secName {
			case "users":
				section = secUsers
				f.Users = append(f.Users, UidMapUserEntry{})
				curKeys = make(map[string]bool)
			case "groups":
				section = secGroups
				f.Groups = append(f.Groups, UidMapGroupEntry{})
				curKeys = make(map[string]bool)
			default:
				return nil, fmt.Errorf("TOML line %d: unknown section [[%s]] (expected [[users]] or [[groups]])", lineNo, secName)
			}
			continue
		}

		eqIdx := strings.IndexByte(trimmed, '=')
		if eqIdx <= 0 {
			return nil, fmt.Errorf("TOML line %d: expected key = value assignment", lineNo)
		}
		key := strings.TrimSpace(trimmed[:eqIdx])
		valStr := strings.TrimSpace(trimmed[eqIdx+1:])
		if !isValidTomlBareKey(key) {
			return nil, fmt.Errorf("TOML line %d: invalid key %q", lineNo, key)
		}
		if valStr == "" {
			return nil, fmt.Errorf("TOML line %d: missing value for key %q", lineNo, key)
		}

		switch section {
		case secTop:
			if topSeen[key] {
				return nil, fmt.Errorf("TOML line %d: duplicate top-level key %q", lineNo, key)
			}
			topSeen[key] = true
			switch key {
			case "version":
				v, perr := parseTomlUint32(valStr)
				if perr != nil {
					return nil, fmt.Errorf("TOML line %d: version: %w", lineNo, perr)
				}
				iv := int(v)
				f.Version = &iv
			case "default_uid":
				v, perr := parseTomlUint32(valStr)
				if perr != nil {
					return nil, fmt.Errorf("TOML line %d: default_uid: %w", lineNo, perr)
				}
				f.DefaultUID = &v
			case "default_gid":
				v, perr := parseTomlUint32(valStr)
				if perr != nil {
					return nil, fmt.Errorf("TOML line %d: default_gid: %w", lineNo, perr)
				}
				f.DefaultGID = &v
			case "users", "groups":
				if strings.TrimSpace(valStr) == "[]" {
					// Explicit empty array allowed at top level.
				} else {
					return nil, fmt.Errorf("TOML line %d: use [[%s]] array-of-tables syntax (inline non-empty arrays are unsupported)", lineNo, key)
				}
			default:
				return nil, fmt.Errorf("TOML line %d: unknown top-level key %q", lineNo, key)
			}

		case secUsers:
			if curKeys[key] {
				return nil, fmt.Errorf("TOML line %d: duplicate key %q in [[users]]", lineNo, key)
			}
			curKeys[key] = true
			ent := &f.Users[len(f.Users)-1]
			switch key {
			case "sid":
				s, perr := parseTomlString(valStr)
				if perr != nil {
					return nil, fmt.Errorf("TOML line %d: sid: %w", lineNo, perr)
				}
				ent.SID = s
			case "uid":
				v, perr := parseTomlUint32(valStr)
				if perr != nil {
					return nil, fmt.Errorf("TOML line %d: uid: %w", lineNo, perr)
				}
				ent.UID = &v
			case "gid":
				v, perr := parseTomlUint32(valStr)
				if perr != nil {
					return nil, fmt.Errorf("TOML line %d: gid: %w", lineNo, perr)
				}
				ent.GID = &v
			default:
				return nil, fmt.Errorf("TOML line %d: unknown key %q in [[users]]", lineNo, key)
			}

		case secGroups:
			if curKeys[key] {
				return nil, fmt.Errorf("TOML line %d: duplicate key %q in [[groups]]", lineNo, key)
			}
			curKeys[key] = true
			ent := &f.Groups[len(f.Groups)-1]
			switch key {
			case "sid":
				s, perr := parseTomlString(valStr)
				if perr != nil {
					return nil, fmt.Errorf("TOML line %d: sid: %w", lineNo, perr)
				}
				ent.SID = s
			case "gid":
				v, perr := parseTomlUint32(valStr)
				if perr != nil {
					return nil, fmt.Errorf("TOML line %d: gid: %w", lineNo, perr)
				}
				ent.GID = &v
			default:
				return nil, fmt.Errorf("TOML line %d: unknown key %q in [[groups]]", lineNo, key)
			}
		}
	}
	return f, nil
}

func isValidTomlBareKey(k string) bool {
	if k == "" {
		return false
	}
	for i := 0; i < len(k); i++ {
		c := k[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

func stripTomlCommentAndTrim(line string) (string, error) {
	inDouble := false
	inSingle := false
	escaped := false
	cut := len(line)
	for i := 0; i < len(line); i++ {
		c := line[i]
		if inDouble {
			if escaped {
				escaped = false
				continue
			}
			if c == '\\' {
				escaped = true
			} else if c == '"' {
				inDouble = false
			}
			continue
		}
		if inSingle {
			if c == '\'' {
				inSingle = false
			}
			continue
		}
		if c == '"' {
			inDouble = true
		} else if c == '\'' {
			inSingle = true
		} else if c == '#' {
			cut = i
			break
		}
	}
	if inDouble || inSingle {
		return "", fmt.Errorf("unterminated string literal")
	}
	return strings.TrimSpace(line[:cut]), nil
}

func parseTomlString(raw string) (string, error) {
	if len(raw) < 2 {
		return "", fmt.Errorf("expected quoted string, got %q", raw)
	}
	if raw[0] == '\'' && raw[len(raw)-1] == '\'' {
		inner := raw[1 : len(raw)-1]
		if strings.ContainsRune(inner, '\'') {
			return "", fmt.Errorf("invalid literal string %q", raw)
		}
		for i := 0; i < len(inner); i++ {
			if inner[i] < 0x20 && inner[i] != '\t' {
				return "", fmt.Errorf("control character in string literal")
			}
		}
		return inner, nil
	}
	if raw[0] == '"' && raw[len(raw)-1] == '"' {
		var b strings.Builder
		inner := raw[1 : len(raw)-1]
		for i := 0; i < len(inner); i++ {
			c := inner[i]
			if c < 0x20 && c != '\t' {
				return "", fmt.Errorf("control character in basic string")
			}
			if c == '"' {
				return "", fmt.Errorf("unescaped quote inside basic string %q", raw)
			}
			if c == '\\' {
				i++
				if i >= len(inner) {
					return "", fmt.Errorf("dangling escape in string %q", raw)
				}
				switch inner[i] {
				case '"':
					b.WriteByte('"')
				case '\\':
					b.WriteByte('\\')
				case 'n':
					b.WriteByte('\n')
				case 'r':
					b.WriteByte('\r')
				case 't':
					b.WriteByte('\t')
				default:
					return "", fmt.Errorf("unsupported escape \\%c in string", inner[i])
				}
			} else {
				b.WriteByte(c)
			}
		}
		return b.String(), nil
	}
	return "", fmt.Errorf("expected quoted string, got %q", raw)
}

func parseTomlUint32(raw string) (uint32, error) {
	if raw == "" {
		return 0, fmt.Errorf("empty integer")
	}
	// Strip optional TOML underscore separators strictly between ASCII digits.
	var digits strings.Builder
	for i := 0; i < len(raw); i++ {
		c := raw[i]
		if c == '_' {
			if i == 0 || i == len(raw)-1 || raw[i-1] < '0' || raw[i-1] > '9' || raw[i+1] < '0' || raw[i+1] > '9' {
				return 0, fmt.Errorf("invalid underscore placement in integer %q", raw)
			}
			continue
		}
		if c < '0' || c > '9' {
			return 0, fmt.Errorf("invalid uint32 integer %q", raw)
		}
		digits.WriteByte(c)
	}
	ds := digits.String()
	if len(ds) > 1 && ds[0] == '0' {
		return 0, fmt.Errorf("leading zero in integer %q", raw)
	}
	v, err := strconv.ParseUint(ds, 10, 32)
	if err != nil {
		return 0, fmt.Errorf("uint32 overflow in %q", raw)
	}
	return uint32(v), nil
}

// ResolveForCreate maps Windows Owner/Group SIDs from a Create Security Descriptor to Linux (uid, gid).
// Precedence:
//   - UID: mapped Owner SID in users -> effective default_uid (-uid > file default_uid > 0)
//   - GID: mapped Group SID in groups -> matched user's primary gid -> effective default_gid (-gid > file default_gid > 0)
func (m *UidMap) ResolveForCreate(ownerSID, groupSID *WindowsSID) (uid uint32, gid uint32) {
	if m == nil || !m.enabled {
		return 0, 0
	}
	uid = m.defaultUID
	gid = m.defaultGID

	var matchedUser resolvedUserEntry
	var hasMatchedUser bool
	if ownerSID != nil {
		if u, ok := m.sidToUser[ownerSID.Canonical]; ok {
			uid = u.uid
			matchedUser = u
			hasMatchedUser = true
		}
	}
	if groupSID != nil {
		if g, ok := m.sidToGroup[groupSID.Canonical]; ok {
			gid = g
			return uid, gid
		}
	}
	if hasMatchedUser && matchedUser.hasGid {
		gid = matchedUser.gid
	}
	return uid, gid
}

// ResolveForSetSecurity computes optional (*newUID, *newGID) updates when Windows SetSecurity
// modifies OWNER_SECURITY_INFORMATION and/or GROUP_SECURITY_INFORMATION.
func (m *UidMap) ResolveForSetSecurity(secInfo uint32, ownerSID, groupSID *WindowsSID) (newUID *uint32, newGID *uint32) {
	if m == nil || !m.enabled {
		return nil, nil
	}
	var matchedUser resolvedUserEntry
	var hasMatchedUser bool

	if secInfo&OwnerSecurityInformation != 0 && ownerSID != nil {
		if u, ok := m.sidToUser[ownerSID.Canonical]; ok {
			v := u.uid
			newUID = &v
			matchedUser = u
			hasMatchedUser = true
		} else if m.hasDefaultUID {
			v := m.defaultUID
			newUID = &v
		}
	}
	if secInfo&GroupSecurityInformation != 0 && groupSID != nil {
		if g, ok := m.sidToGroup[groupSID.Canonical]; ok {
			v := g
			newGID = &v
		} else if hasMatchedUser && matchedUser.hasGid {
			v := matchedUser.gid
			newGID = &v
		} else if m.hasDefaultGID {
			v := m.defaultGID
			newGID = &v
		}
	}
	return newUID, newGID
}

// SynthesizeSDForInode returns a cached self-relative Windows Security Descriptor synthesized from
// Linux (uid, gid) via the reverse mapping table. If neither uid nor gid has a reverse mapping,
// returns (fallbackSD, false) with zero allocations.
func (m *UidMap) SynthesizeSDForInode(uid, gid uint32, fallbackSD []byte) ([]byte, bool) {
	if m == nil || !m.enabled || (len(m.uidToSID) == 0 && len(m.gidToSID) == 0) {
		return fallbackSD, false
	}
	ownerSID, hasOwner := m.uidToSID[uid]
	groupSID, hasGroup := m.gidToSID[gid]
	if !hasOwner && !hasGroup {
		return fallbackSD, false
	}
	if !hasOwner {
		ownerSID = wellKnownSidAdmins
	}
	if !hasGroup {
		groupSID = wellKnownSidAdmins
	}

	cacheKey := (uint64(uid) << 32) | uint64(gid)
	m.sdCacheMu.RLock()
	if cached, ok := m.sdCache[cacheKey]; ok {
		m.sdCacheMu.RUnlock()
		return cached, true
	}
	m.sdCacheMu.RUnlock()

	sd := SynthesizeSelfRelativeSD(ownerSID, groupSID)
	m.sdCacheMu.Lock()
	if len(m.sdCache) >= maxSynthesizedSDCacheEntries {
		clear(m.sdCache)
	}
	m.sdCache[cacheKey] = sd
	m.sdCacheMu.Unlock()
	return sd, true
}
