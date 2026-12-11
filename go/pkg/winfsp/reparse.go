package winfsp

import (
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
	"unicode/utf16"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

const (
	// AdsXattrPrefix stores NTFS Alternate Data Streams (enabled by default; disable with -no-streams) under user.ads.<stream>.
	AdsXattrPrefix = "user.ads."
	// NtAclXattrName stores opt-in persistent Windows self-relative Security Descriptors.
	NtAclXattrName = "security.NTACL"
)

// MaxUncPrefixUTF16Units is the maximum UTF-16 code units allowed in WinFsp VolumeParams.Prefix
// (192-unit buffer minus mandatory trailing NUL terminator, per WFS-13).
const MaxUncPrefixUTF16Units = 191

// NormalizeUncPrefix normalizes a UNC mount prefix into WinFsp's "\server\share" form
// and rejects prefixes that would overflow WinFsp's 192-unit VolumeParams.Prefix buffer.
func NormalizeUncPrefix(raw string) (string, error) {
	s := strings.TrimSpace(strings.ReplaceAll(raw, "/", `\`))
	if s == "" {
		return "", nil
	}
	for strings.HasPrefix(s, `\\`) {
		s = s[1:]
	}
	if !strings.HasPrefix(s, `\`) {
		s = `\` + s
	}
	s = strings.TrimRight(s, `\`)
	parts := strings.Split(strings.TrimPrefix(s, `\`), `\`)
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return "", fmt.Errorf("winfsp: invalid UNC prefix %q (expected \\server\\share, e.g. \\btrfs\\share)", raw)
	}
	norm := `\` + parts[0] + `\` + parts[1]
	if len(utf16.Encode([]rune(norm))) > MaxUncPrefixUTF16Units {
		return "", fmt.Errorf("winfsp: UNC prefix %q exceeds maximum %d UTF-16 code units", norm, MaxUncPrefixUTF16Units)
	}
	return norm, nil
}

// EncodeSymlinkReparseData builds a Windows REPARSE_DATA_BUFFER for IO_REPARSE_TAG_SYMLINK
// from a POSIX Btrfs symlink target (converting '/' <-> '\').
func EncodeSymlinkReparseData(posixTarget string) []byte {
	winTarget := strings.ReplaceAll(posixTarget, "/", `\`)
	var flags uint32
	if !strings.HasPrefix(winTarget, `\`) {
		flags = SymlinkFlagRelative
	}
	u16 := utf16.Encode([]rune(winTarget))
	nameBytes := len(u16) * 2
	// Layout: 20-byte header + SubstituteName + PrintName (no NUL required per MS-FSCC §2.1.2.4)
	pathBufLen := nameBytes * 2
	buf := make([]byte, 20+pathBufLen)
	binary.LittleEndian.PutUint32(buf[0:4], IoReparseTagSymlink)
	binary.LittleEndian.PutUint16(buf[4:6], uint16(12+pathBufLen))
	binary.LittleEndian.PutUint16(buf[6:8], 0)
	binary.LittleEndian.PutUint16(buf[8:10], 0)                  // SubstituteNameOffset
	binary.LittleEndian.PutUint16(buf[10:12], uint16(nameBytes)) // SubstituteNameLength
	binary.LittleEndian.PutUint16(buf[12:14], uint16(nameBytes)) // PrintNameOffset
	binary.LittleEndian.PutUint16(buf[14:16], uint16(nameBytes)) // PrintNameLength
	binary.LittleEndian.PutUint32(buf[16:20], flags)
	for i, c := range u16 {
		binary.LittleEndian.PutUint16(buf[20+i*2:22+i*2], c)
		binary.LittleEndian.PutUint16(buf[20+nameBytes+i*2:22+nameBytes+i*2], c)
	}
	return buf
}

// DecodeSymlinkReparseData parses a Windows REPARSE_DATA_BUFFER (IO_REPARSE_TAG_SYMLINK)
// and returns the normalized POSIX symlink target string.
func DecodeSymlinkReparseData(buf []byte) (string, error) {
	if len(buf) < 20 {
		return "", errors.New("winfsp: reparse data buffer too short")
	}
	tag := binary.LittleEndian.Uint32(buf[0:4])
	if tag != IoReparseTagSymlink {
		return "", fmt.Errorf("winfsp: unsupported reparse tag 0x%08x", tag)
	}
	dataLen := int(binary.LittleEndian.Uint16(buf[4:6]))
	if 8+dataLen > len(buf) || dataLen < 12 {
		return "", errors.New("winfsp: invalid ReparseDataLength")
	}
	subOff := int(binary.LittleEndian.Uint16(buf[8:10]))
	subLen := int(binary.LittleEndian.Uint16(buf[10:12]))
	printOff := int(binary.LittleEndian.Uint16(buf[12:14]))
	printLen := int(binary.LittleEndian.Uint16(buf[14:16]))
	flags := binary.LittleEndian.Uint32(buf[16:20])

	pathBuf := buf[20 : 8+dataLen]
	decodeSlice := func(off, length int) (string, error) {
		if length == 0 {
			return "", nil
		}
		if off < 0 || length < 0 || off+length > len(pathBuf) || length%2 != 0 {
			return "", errors.New("winfsp: reparse name slice out of bounds")
		}
		n := length / 2
		u := make([]uint16, n)
		for i := 0; i < n; i++ {
			u[i] = binary.LittleEndian.Uint16(pathBuf[off+i*2 : off+i*2+2])
		}
		return strings.TrimRight(string(utf16.Decode(u)), "\x00"), nil
	}

	// Per MS-FSCC §2.1.2.4 (WFS-10), SubstituteName is the authoritative target resolved by the
	// OS; fall back to PrintName only when SubstituteName is empty.
	raw, err := decodeSlice(subOff, subLen)
	if err != nil {
		return "", err
	}
	if raw == "" {
		raw, err = decodeSlice(printOff, printLen)
		if err != nil {
			return "", err
		}
	}
	if raw == "" {
		return "", errors.New("winfsp: empty symlink target")
	}

	target := raw
	if flags&SymlinkFlagRelative != 0 {
		// Relative target: convert '\' -> '/' preserving relative semantics.
		target = strings.ReplaceAll(target, `\`, "/")
		return target, nil
	}
	// Absolute target: distinguish volume-rooted paths (\foo or \??\X:\foo) vs external NT device paths.
	if strings.HasPrefix(target, `\??\`) {
		rest := target[4:]
		if len(rest) >= 3 && ((rest[0] >= 'A' && rest[0] <= 'Z') || (rest[0] >= 'a' && rest[0] <= 'z')) && rest[1] == ':' && rest[2] == '\\' {
			// Volume-rooted drive letter target (\??\Z:\abs\path -> /abs/path)
			target = strings.ReplaceAll(rest[2:], `\`, "/")
		} else {
			// Non-drive NT object path (e.g. \??\UNC\... or \??\Volume{...}): preserve verbatim for Windows fidelity.
			return target, nil
		}
	} else {
		target = strings.ReplaceAll(target, `\`, "/")
	}
	if !strings.HasPrefix(target, "/") {
		target = "/" + target
	}
	return target, nil
}

// SplitStreamPath splits a Windows path like `\dir\file.txt:Zone.Identifier:$DATA` into
// (baseWinPath, streamName, isNamedStream). The default data stream (`::$DATA` or no colon)
// returns isNamedStream=false.
func SplitStreamPath(winPath string) (baseWinPath string, streamName string, isNamedStream bool) {
	colonIdx := strings.IndexByte(winPath, ':')
	if colonIdx < 0 {
		return winPath, "", false
	}
	base := winPath[:colonIdx]
	rest := winPath[colonIdx+1:]
	// Strip optional trailing ":$DATA" (case-insensitive).
	if typeIdx := strings.IndexByte(rest, ':'); typeIdx >= 0 {
		rest = rest[:typeIdx]
	}
	if rest == "" {
		return base, "", false
	}
	return base, rest, true
}

// AdsXattrName returns the Btrfs xattr key for a named NTFS alternate data stream (default layout).
func AdsXattrName(streamName string) string {
	return AdsXattrNameForLayout(streamName, btrfs.AdsLayoutDefault)
}

// AdsXattrNameForLayout returns the Btrfs xattr key for a named NTFS ADS under layout.
func AdsXattrNameForLayout(streamName string, layout btrfs.AdsLayout) string {
	return btrfs.AdsXattrKey(layout, streamName)
}

// IsValidAdsStreamName validates streamName for layout (rejecting WinBtrfs reserved keys under winbtrfs layout).
func IsValidAdsStreamName(streamName string, layout btrfs.AdsLayout) bool {
	return btrfs.IsValidAdsStreamName(streamName, layout)
}

// NamedStreamEntry represents an NTFS Alternate Data Stream.
type NamedStreamEntry struct {
	Name string
	Data []byte
}

// ExtractNamedStreams returns all user.ads.* streams on an inode (default layout).
func ExtractNamedStreams(pairs []btrfs.XattrPair) []NamedStreamEntry {
	return ExtractNamedStreamsForLayout(pairs, btrfs.AdsLayoutDefault)
}

// ExtractNamedStreamsForLayout returns all ADS streams on an inode under layout,
// strictly filtering WinBtrfs reserved keys (user.DOSATTRIB, user.EA, user.reparse, user.casesensitive, user.ads.*).
func ExtractNamedStreamsForLayout(pairs []btrfs.XattrPair, layout btrfs.AdsLayout) []NamedStreamEntry {
	var out []NamedStreamEntry
	for _, p := range pairs {
		if name, ok := btrfs.ExtractAdsStreamName(p.Name, layout); ok {
			out = append(out, NamedStreamEntry{Name: name, Data: p.Value})
		}
	}
	return out
}

// FindNamedStream looks up streamName in pairs under the default layout.
func FindNamedStream(pairs []btrfs.XattrPair, streamName string) (fullXattrName string, data []byte, found bool) {
	return FindNamedStreamForLayout(pairs, streamName, btrfs.AdsLayoutDefault)
}

// FindNamedStreamForLayout looks up streamName in pairs under layout (exact match first, then
// ASCII case-insensitive per NTFS ADS semantics), rejecting WinBtrfs reserved keys.
func FindNamedStreamForLayout(pairs []btrfs.XattrPair, streamName string, layout btrfs.AdsLayout) (fullXattrName string, data []byte, found bool) {
	if !btrfs.IsValidAdsStreamName(streamName, layout) {
		return "", nil, false
	}
	exact := btrfs.AdsXattrKey(layout, streamName)
	for _, p := range pairs {
		if p.Name == exact {
			return p.Name, p.Value, true
		}
	}
	for _, p := range pairs {
		if cand, ok := btrfs.ExtractAdsStreamName(p.Name, layout); ok && strings.EqualFold(cand, streamName) {
			return p.Name, p.Value, true
		}
	}
	return "", nil, false
}

// ExtractNtAcl returns the persisted self-relative security descriptor from security.NTACL if present.
func ExtractNtAcl(pairs []btrfs.XattrPair) ([]byte, bool) {
	for _, p := range pairs {
		if p.Name == NtAclXattrName && len(p.Value) >= 20 {
			return p.Value, true
		}
	}
	return nil, false
}
