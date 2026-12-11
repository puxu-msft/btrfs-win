package winfsp

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"strconv"
	"strings"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

const (
	// DosAttribXattrName is the standard Samba / WinBtrfs xattr storing Windows file attributes.
	DosAttribXattrName = "user.DOSATTRIB"
	// DosAttribPersistMask covers the four Windows DOS attributes persisted in user.DOSATTRIB.
	DosAttribPersistMask uint32 = FileAttributeReadOnly | FileAttributeHidden | FileAttributeSystem | FileAttributeArchive
	// DosAttribParseMask additionally preserves FileAttributeDirectory (0x10) when stored on directory symlinks (WFS-10).
	DosAttribParseMask uint32 = DosAttribPersistMask | FileAttributeDirectory

	xattrUserPrefix     = "user."
	sambaDosInfoAttrBit = 0x00000001
)

// EAEntry represents a single Windows NT Extended Attribute (FILE_FULL_EA_INFORMATION).
type EAEntry struct {
	Name  string
	Value []byte
	Flags uint8
}

// FormatDosAttrib encodes Windows DOS attributes into the Samba/WinBtrfs compatible "0x%x" string format.
func FormatDosAttrib(attrs uint32) []byte {
	return []byte(fmt.Sprintf("0x%x", attrs&DosAttribPersistMask))
}

// ParseDosAttrib parses user.DOSATTRIB values in either:
//   - Plain/NUL-terminated text hex ("0x27", "0X20\x00"), or
//   - Samba NDR v1/v2/v3/v4/v5 binary xattr_DOSATTRIB layout.
func ParseDosAttrib(val []byte) (uint32, bool) {
	if len(val) == 0 {
		return 0, false
	}

	// 1. Check leading NUL-terminated ASCII string ("0x..." text format or Samba v1-v3 compat prefix).
	nulIdx := bytes.IndexByte(val, 0)
	textPart := val
	if nulIdx >= 0 {
		textPart = val[:nulIdx]
	}
	trimmed := strings.TrimSpace(string(textPart))
	if len(trimmed) > 2 && (strings.HasPrefix(trimmed, "0x") || strings.HasPrefix(trimmed, "0X")) {
		if parsed, err := strconv.ParseUint(trimmed[2:], 16, 32); err == nil {
			return uint32(parsed) & DosAttribParseMask, true
		}
	}

	// 2. Samba NDR binary format: NUL-terminated attrib_hex, align2 -> version (u16) -> union switch (u16) -> align4 -> struct.
	if nulIdx >= 0 && nulIdx+1 < len(val) {
		if attr, ok := parseSambaNDRDosAttrib(val, nulIdx+1); ok {
			return attr & DosAttribParseMask, true
		}
	}

	// 3. Fallback for bare packed v3/v4 struct without leading NUL string: version(u16) + valid_flags(u32) + attrib(u32).
	if len(val) >= 10 {
		ver := binary.LittleEndian.Uint16(val[0:2])
		if ver == 3 || ver == 4 {
			flags := binary.LittleEndian.Uint32(val[2:6])
			if flags&sambaDosInfoAttrBit != 0 {
				attr := binary.LittleEndian.Uint32(val[6:10])
				return attr & DosAttribParseMask, true
			}
		}
	}
	return 0, false
}

func parseSambaNDRDosAttrib(val []byte, start int) (uint32, bool) {
	off := (start + 1) &^ 1 // align to 2 bytes for uint16 version
	if off+4 > len(val) {
		return 0, false
	}
	version := binary.LittleEndian.Uint16(val[off : off+2])
	sw := binary.LittleEndian.Uint16(val[off+2 : off+4])
	if version != sw {
		return 0, false
	}
	off += 4
	off = (off + 3) &^ 3 // align to 4 bytes for uint32 fields

	switch version {
	case 1, 2:
		if off+4 > len(val) {
			return 0, false
		}
		return binary.LittleEndian.Uint32(val[off : off+4]), true
	case 3, 4, 5:
		if off+8 > len(val) {
			return 0, false
		}
		validFlags := binary.LittleEndian.Uint32(val[off : off+4])
		if validFlags&sambaDosInfoAttrBit == 0 {
			return 0, false
		}
		return binary.LittleEndian.Uint32(val[off+4 : off+8]), true
	default:
		return 0, false
	}
}

// ParseFullEABuffer decodes a Windows FILE_FULL_EA_INFORMATION chain into EAEntry items.
func ParseFullEABuffer(buf []byte) ([]EAEntry, error) {
	if len(buf) == 0 {
		return nil, nil
	}
	var out []EAEntry
	off := 0
	for {
		if off+8 > len(buf) {
			return nil, errors.New("winfsp: truncated FILE_FULL_EA_INFORMATION header")
		}
		nextOff := binary.LittleEndian.Uint32(buf[off : off+4])
		flags := buf[off+4]
		nameLen := int(buf[off+5])
		valLen := int(binary.LittleEndian.Uint16(buf[off+6 : off+8]))
		if nameLen == 0 {
			return nil, errors.New("winfsp: empty EA name")
		}
		nameStart := off + 8
		nameEnd := nameStart + nameLen
		valStart := nameEnd + 1 // NUL terminator after EaName
		valEnd := valStart + valLen
		if valEnd > len(buf) {
			return nil, errors.New("winfsp: FILE_FULL_EA_INFORMATION entry exceeds buffer")
		}
		if buf[nameEnd] != 0 {
			return nil, errors.New("winfsp: EA name is not NUL-terminated")
		}
		name := string(buf[nameStart:nameEnd])
		val := make([]byte, valLen)
		copy(val, buf[valStart:valEnd])
		out = append(out, EAEntry{Name: name, Value: val, Flags: flags})

		if nextOff == 0 {
			break
		}
		if nextOff < uint32(valEnd-off) || off+int(nextOff) > len(buf) {
			return nil, errors.New("winfsp: invalid NextEntryOffset in FILE_FULL_EA_INFORMATION")
		}
		off += int(nextOff)
	}
	return out, nil
}

// EncodeSingleEA encodes one EAEntry into a standalone FILE_FULL_EA_INFORMATION buffer
// suitable for passing to FspFileSystemAddEa.
func EncodeSingleEA(e EAEntry) []byte {
	nameBytes := []byte(e.Name)
	if len(nameBytes) > 255 {
		nameBytes = nameBytes[:255]
	}
	valLen := len(e.Value)
	if valLen > 0xFFFF {
		valLen = 0xFFFF
	}
	size := 8 + len(nameBytes) + 1 + valLen
	buf := make([]byte, size)
	binary.LittleEndian.PutUint32(buf[0:4], 0) // NextEntryOffset = 0 for single entry
	buf[4] = e.Flags
	buf[5] = byte(len(nameBytes))
	binary.LittleEndian.PutUint16(buf[6:8], uint16(valLen))
	copy(buf[8:8+len(nameBytes)], nameBytes)
	buf[8+len(nameBytes)] = 0
	copy(buf[8+len(nameBytes)+1:], e.Value[:valLen])
	return buf
}

// SerializeFullEABuffer encodes a slice of EAEntry into a Windows FILE_FULL_EA_INFORMATION
// linked chain (4-byte aligned NextEntryOffset, final entry NextEntryOffset == 0), matching
// Windows IoCheckEaBufferValidity and WinBtrfs user.EA on-disk format.
func SerializeFullEABuffer(entries []EAEntry) []byte {
	if len(entries) == 0 {
		return nil
	}
	total := 0
	for i, e := range entries {
		nameLen := len(e.Name)
		if nameLen > 255 {
			nameLen = 255
		}
		valLen := len(e.Value)
		if valLen > 0xFFFF {
			valLen = 0xFFFF
		}
		recLen := 8 + nameLen + 1 + valLen
		if i+1 < len(entries) {
			recLen = (recLen + 3) &^ 3
		}
		total += recLen
	}
	buf := make([]byte, total)
	off := 0
	for i, e := range entries {
		nameBytes := []byte(e.Name)
		if len(nameBytes) > 255 {
			nameBytes = nameBytes[:255]
		}
		valLen := len(e.Value)
		if valLen > 0xFFFF {
			valLen = 0xFFFF
		}
		recLen := 8 + len(nameBytes) + 1 + valLen
		nextOff := uint32(0)
		if i+1 < len(entries) {
			recLen = (recLen + 3) &^ 3
			nextOff = uint32(recLen)
		}
		binary.LittleEndian.PutUint32(buf[off:off+4], nextOff)
		buf[off+4] = e.Flags
		buf[off+5] = byte(len(nameBytes))
		binary.LittleEndian.PutUint16(buf[off+6:off+8], uint16(valLen))
		copy(buf[off+8:off+8+len(nameBytes)], nameBytes)
		buf[off+8+len(nameBytes)] = 0
		copy(buf[off+8+len(nameBytes)+1:off+8+len(nameBytes)+1+valLen], e.Value[:valLen])
		off += recLen
	}
	return buf
}

// isDosAttribName reports whether xattrName is user.DOSATTRIB (case-insensitive).
func isDosAttribName(xattrName string) bool {
	return strings.EqualFold(xattrName, DosAttribXattrName)
}

func isWinBtrfsEAXattrName(xattrName string) bool {
	return strings.EqualFold(xattrName, btrfs.XattrWinBtrfsEA)
}

func isCaseSensitiveXattrName(xattrName string) bool {
	return strings.EqualFold(xattrName, btrfs.XattrWinBtrfsCaseSensitive)
}

// isHiddenInternalUserXattr reports whether xattrName is an internal user.* xattr
// (user.DOSATTRIB, user.casesensitive, or user.ads.*) that must NOT appear in NT Extended Attributes lists in default layout.
func isHiddenInternalUserXattr(xattrName string) bool {
	return isDosAttribName(xattrName) ||
		isCaseSensitiveXattrName(xattrName) ||
		(len(xattrName) >= len(AdsXattrPrefix) && strings.EqualFold(xattrName[:len(AdsXattrPrefix)], AdsXattrPrefix))
}

// VisibleEAsFromXattrs converts Btrfs user.* xattrs into NT EA entries (default layout).
func VisibleEAsFromXattrs(pairs []btrfs.XattrPair) []EAEntry {
	return VisibleEAsFromXattrsForLayout(pairs, btrfs.AdsLayoutDefault)
}

// VisibleEAsFromXattrsForLayout converts Btrfs xattrs into NT EA entries according to ADS layout:
//   - default: exposes user.* excluding user.DOSATTRIB and user.ads.*
//   - winbtrfs: parses WinBtrfs's packed FILE_FULL_EA_INFORMATION blob in user.EA, completely isolating
//     NT EAs from user.<stream> ADS and reserved keys (user.DOSATTRIB, user.reparse, user.casesensitive).
func VisibleEAsFromXattrsForLayout(pairs []btrfs.XattrPair, layout btrfs.AdsLayout) []EAEntry {
	if len(pairs) == 0 {
		return nil
	}
	if layout == btrfs.AdsLayoutWinBtrfs {
		for _, p := range pairs {
			if isWinBtrfsEAXattrName(p.Name) && len(p.Value) > 0 {
				entries, err := ParseFullEABuffer(p.Value)
				if err != nil {
					return nil
				}
				return entries
			}
		}
		return nil
	}
	var out []EAEntry
	for _, p := range pairs {
		if !strings.HasPrefix(p.Name, xattrUserPrefix) || isHiddenInternalUserXattr(p.Name) {
			continue
		}
		suffix := p.Name[len(xattrUserPrefix):]
		if suffix == "" || len(suffix) > 255 {
			continue
		}
		out = append(out, EAEntry{
			Name:  suffix,
			Value: p.Value,
		})
	}
	return out
}

// EAPackedSize computes the NTFS/WinFsp packed EA size (default layout).
func EAPackedSize(pairs []btrfs.XattrPair) uint32 {
	return EAPackedSizeForLayout(pairs, btrfs.AdsLayoutDefault)
}

// EAPackedSizeForLayout computes the NTFS/WinFsp packed EA size (sum of 5 + EaNameLength + EaValueLength)
// according to the active ADS layout.
func EAPackedSizeForLayout(pairs []btrfs.XattrPair, layout btrfs.AdsLayout) uint32 {
	if len(pairs) == 0 {
		return 0
	}
	if layout == btrfs.AdsLayoutWinBtrfs {
		var total uint32
		for _, e := range VisibleEAsFromXattrsForLayout(pairs, layout) {
			if len(e.Name) == 0 || len(e.Name) > 255 {
				continue
			}
			total += 5 + uint32(len(e.Name)) + uint32(len(e.Value))
		}
		return total
	}
	var total uint32
	for _, p := range pairs {
		if !strings.HasPrefix(p.Name, xattrUserPrefix) || isHiddenInternalUserXattr(p.Name) {
			continue
		}
		suffixLen := len(p.Name) - len(xattrUserPrefix)
		if suffixLen <= 0 || suffixLen > 255 {
			continue
		}
		total += 5 + uint32(suffixLen) + uint32(len(p.Value))
	}
	return total
}

// ExtractDosAttribFromXattrs locates and parses user.DOSATTRIB from a cached xattr list.
func ExtractDosAttribFromXattrs(pairs []btrfs.XattrPair) (uint32, bool) {
	for _, p := range pairs {
		if isDosAttribName(p.Name) {
			return ParseDosAttrib(p.Value)
		}
	}
	return 0, false
}

// ApplyEAsToFS applies NT EA mutations under the default layout.
func ApplyEAsToFS(fs *btrfs.FS, subvolID, ino uint64, entries []EAEntry) error {
	return ApplyEAsToFSWithLayout(fs, subvolID, ino, entries, btrfs.AdsLayoutDefault, false)
}

// ApplyEAsToFSWithLayout applies NT EA additions, updates, and deletions (len(Value)==0) according to layout.
// Under AdsLayoutDefault, EAs are stored as individual user.<EA> xattrs (protecting user.DOSATTRIB and user.ads.*).
// Under AdsLayoutWinBtrfs, EAs are stored in the packed FILE_FULL_EA_INFORMATION xattr user.EA, leaving all
// user.<stream> ADS and reserved keys untouched.
func ApplyEAsToFSWithLayout(fs *btrfs.FS, subvolID, ino uint64, entries []EAEntry, layout btrfs.AdsLayout, replaceExisting bool) error {
	if len(entries) == 0 {
		return nil
	}
	if layout == btrfs.AdsLayoutWinBtrfs {
		existing, err := fs.ListXattrsWithValuesByIno(subvolID, ino)
		if err != nil {
			return err
		}
		var merged []EAEntry
		var existingEAKey string
		for _, p := range existing {
			if isWinBtrfsEAXattrName(p.Name) {
				existingEAKey = p.Name
				if !replaceExisting && len(p.Value) > 0 {
					if parsed, perr := ParseFullEABuffer(p.Value); perr == nil {
						merged = append(merged, parsed...)
					}
				}
				break
			}
		}
		for _, e := range entries {
			if e.Flags != 0 {
				return fmt.Errorf("%w: unsupported EA flags 0x%02x on %q", btrfs.ErrUnsupported, e.Flags, e.Name)
			}
			if e.Name == "" || len(e.Name) > 250 || strings.ContainsAny(e.Name, "\x00\\/") {
				return fmt.Errorf("%w: invalid EA name %q", btrfs.ErrInvalidPath, e.Name)
			}
			idx := -1
			for i := range merged {
				if strings.EqualFold(merged[i].Name, e.Name) {
					idx = i
					break
				}
			}
			if len(e.Value) == 0 {
				if idx >= 0 {
					merged = append(merged[:idx], merged[idx+1:]...)
				}
				continue
			}
			valCopy := append([]byte(nil), e.Value...)
			if idx >= 0 {
				merged[idx].Value = valCopy
				merged[idx].Flags = 0
			} else {
				merged = append(merged, EAEntry{Name: strings.ToUpper(e.Name), Value: valCopy})
			}
		}
		if len(merged) == 0 {
			if existingEAKey != "" {
				if err := fs.RemoveXattrByIno(subvolID, ino, existingEAKey); err != nil && !errors.Is(err, btrfs.ErrNotFound) {
					return err
				}
			}
			return nil
		}
		blob := SerializeFullEABuffer(merged)
		maxPayload := int(fs.Superblock().NodeSize) - btrfs.HeaderSize - btrfs.ItemSize - 32
		if 30+len(btrfs.XattrWinBtrfsEA)+len(blob) > maxPayload {
			return fmt.Errorf("%w: packed user.EA payload (%d bytes) exceeds Btrfs leaf capacity", btrfs.ErrNoSpace, len(blob))
		}
		if existingEAKey != "" && existingEAKey != btrfs.XattrWinBtrfsEA {
			_ = fs.RemoveXattrByIno(subvolID, ino, existingEAKey)
		}
		return fs.SetXattrByIno(subvolID, ino, btrfs.XattrWinBtrfsEA, blob)
	}

	existing, err := fs.ListXattrsWithValuesByIno(subvolID, ino)
	if err != nil {
		return err
	}
	// Map lowercase EA suffix -> canonical existing full xattr name ("user.<...>").
	existingByLower := make(map[string]string, len(existing))
	for _, p := range existing {
		if strings.HasPrefix(p.Name, xattrUserPrefix) && !isHiddenInternalUserXattr(p.Name) {
			existingByLower[strings.ToLower(p.Name[len(xattrUserPrefix):])] = p.Name
		}
	}

	for _, e := range entries {
		if e.Flags != 0 {
			// WFS-12: reject non-zero EA flags (including unsupported FILE_NEED_EA=0x80) instead of
			// silently dropping them, keeping Btrfs user.* xattrs 100% raw-byte Linux-compatible.
			return fmt.Errorf("%w: unsupported EA flags 0x%02x on %q", btrfs.ErrUnsupported, e.Flags, e.Name)
		}
		if e.Name == "" || len(e.Name) > 250 || strings.ContainsAny(e.Name, "\x00\\/") {
			return fmt.Errorf("%w: invalid EA name %q", btrfs.ErrInvalidPath, e.Name)
		}
		if strings.EqualFold(e.Name, "DOSATTRIB") || strings.EqualFold(e.Name, "casesensitive") || strings.HasPrefix(strings.ToLower(e.Name), "ads.") {
			return fmt.Errorf("%w: reserved internal attribute %q cannot be modified via EA", btrfs.ErrInvalidPath, e.Name)
		}
		lower := strings.ToLower(e.Name)
		matchedFull, exists := existingByLower[lower]

		if len(e.Value) == 0 {
			if exists {
				if err := fs.RemoveXattrByIno(subvolID, ino, matchedFull); err != nil && !errors.Is(err, btrfs.ErrNotFound) {
					return err
				}
				delete(existingByLower, lower)
			}
			continue
		}

		targetFull := xattrUserPrefix + strings.ToUpper(e.Name)
		if exists {
			targetFull = matchedFull
		}
		if err := fs.SetXattrByIno(subvolID, ino, targetFull, e.Value); err != nil {
			return err
		}
		existingByLower[lower] = targetFull
	}
	return nil
}

// ValidateEAsForFS pre-validates an entire NT EA list (default layout).
func ValidateEAsForFS(fs *btrfs.FS, entries []EAEntry) error {
	return ValidateEAsForFSWithLayout(fs, entries, btrfs.AdsLayoutDefault)
}

// ValidateEAsForFSWithLayout pre-validates an entire NT EA list (names, flags, reserved attributes,
// and Btrfs single-leaf xattr payload capacity) BEFORE creating or truncating a file (WFS-02).
func ValidateEAsForFSWithLayout(fs *btrfs.FS, entries []EAEntry, layout btrfs.AdsLayout) error {
	if len(entries) == 0 {
		return nil
	}
	maxPayload := int(fs.Superblock().NodeSize) - btrfs.HeaderSize - btrfs.ItemSize - 32
	if layout == btrfs.AdsLayoutWinBtrfs {
		var nonEmpty []EAEntry
		for _, e := range entries {
			if e.Flags != 0 {
				return fmt.Errorf("%w: unsupported EA flags 0x%02x on %q", btrfs.ErrUnsupported, e.Flags, e.Name)
			}
			if e.Name == "" || len(e.Name) > 250 || strings.ContainsAny(e.Name, "\x00\\/") {
				return fmt.Errorf("%w: invalid EA name %q", btrfs.ErrInvalidPath, e.Name)
			}
			if len(e.Value) > 0 {
				nonEmpty = append(nonEmpty, e)
			}
		}
		if len(nonEmpty) > 0 {
			blob := SerializeFullEABuffer(nonEmpty)
			if 30+len(btrfs.XattrWinBtrfsEA)+len(blob) > maxPayload {
				return fmt.Errorf("%w: packed user.EA payload (%d bytes) exceeds Btrfs leaf capacity", btrfs.ErrNoSpace, len(blob))
			}
		}
		return nil
	}
	for _, e := range entries {
		if e.Flags != 0 {
			return fmt.Errorf("%w: unsupported EA flags 0x%02x on %q", btrfs.ErrUnsupported, e.Flags, e.Name)
		}
		if e.Name == "" || len(e.Name) > 250 || strings.ContainsAny(e.Name, "\x00\\/") {
			return fmt.Errorf("%w: invalid EA name %q", btrfs.ErrInvalidPath, e.Name)
		}
		if strings.EqualFold(e.Name, "DOSATTRIB") || strings.EqualFold(e.Name, "casesensitive") || strings.HasPrefix(strings.ToLower(e.Name), "ads.") {
			return fmt.Errorf("%w: reserved internal attribute %q cannot be modified via EA", btrfs.ErrInvalidPath, e.Name)
		}
		if len(e.Value) > 0 {
			fullNameLen := len(xattrUserPrefix) + len(e.Name)
			// Btrfs DIR_ITEM header for xattr is 30 bytes + name + value.
			if 30+fullNameLen+len(e.Value) > maxPayload {
				return fmt.Errorf("%w: EA %q payload (%d bytes) exceeds Btrfs leaf capacity", btrfs.ErrNoSpace, e.Name, len(e.Value))
			}
		}
	}
	return nil
}

// FillFileInfoWithXattrs populates WinFsp FileInfo combining POSIX metadata, user.DOSATTRIB,
// optional HideDotFiles, and packed EaSize (default layout).
func FillFileInfoWithXattrs(dst *FileInfo, src btrfs.FileInfo, sectorSize uint64, hideDotFiles bool, xattrs []btrfs.XattrPair) {
	FillFileInfoWithXattrsForLayout(dst, src, sectorSize, hideDotFiles, xattrs, btrfs.AdsLayoutDefault)
}

// FillFileInfoWithXattrsForLayout populates WinFsp FileInfo combining POSIX metadata, user.DOSATTRIB,
// optional HideDotFiles, and layout-aware packed EaSize.
func FillFileInfoWithXattrsForLayout(dst *FileInfo, src btrfs.FileInfo, sectorSize uint64, hideDotFiles bool, xattrs []btrfs.XattrPair, layout btrfs.AdsLayout) {
	if dst == nil {
		return
	}
	FillFileInfo(dst, src, sectorSize)

	if dosAttr, ok := ExtractDosAttribFromXattrs(xattrs); ok {
		var attrs uint32
		if src.IsDir() {
			attrs = FileAttributeDirectory | (dosAttr & DosAttribPersistMask)
		} else {
			attrs = dosAttr & DosAttribPersistMask
			if attrs == 0 {
				attrs = FileAttributeNormal
			}
		}
		if src.IsSymlink() {
			attrs = (attrs &^ FileAttributeNormal) | FileAttributeReparsePoint
			if dosAttr&FileAttributeDirectory != 0 {
				attrs = (attrs &^ FileAttributeArchive) | FileAttributeDirectory
			}
		}
		dst.FileAttributes = attrs
	}

	if hideDotFiles && strings.HasPrefix(src.Name, ".") && src.Name != "." && src.Name != ".." {
		dst.FileAttributes = (dst.FileAttributes &^ FileAttributeNormal) | FileAttributeHidden
	}

	dst.EaSize = EAPackedSizeForLayout(xattrs, layout)
}
