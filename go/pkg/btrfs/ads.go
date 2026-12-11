package btrfs

import (
	"bytes"
	"fmt"
	"math"
	"sort"
	"strings"
	"time"
)

// AdsLayout selects how NTFS Alternate Data Streams (and NT Extended Attributes)
// are mapped to Btrfs xattrs.
type AdsLayout string

const (
	// AdsLayoutDefault stores ADS under user.ads.<stream> and NT EAs under user.<EA>,
	// avoiding collisions with regular Linux user.* xattrs (default).
	AdsLayoutDefault AdsLayout = "default"
	// AdsLayoutWinBtrfs stores ADS under user.<stream> (matching maharmstone/btrfs v1.10)
	// and NT EAs packed inside user.EA, while strictly protecting WinBtrfs reserved keys.
	AdsLayoutWinBtrfs AdsLayout = "winbtrfs"
)

const (
	XattrUserPrefix            = "user."
	AdsDefaultPrefix           = "user.ads."
	XattrDosAttrib             = "user.DOSATTRIB"
	XattrWinBtrfsEA            = "user.EA"
	XattrWinBtrfsReparse       = "user.reparse"
	XattrWinBtrfsCaseSensitive = "user.casesensitive"
	MaxXattrNameBytes          = 255
)

// ParseAdsLayout parses -ads-layout values ("default" or "winbtrfs"). Empty string selects default.
func ParseAdsLayout(s string) (AdsLayout, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "default":
		return AdsLayoutDefault, nil
	case "winbtrfs":
		return AdsLayoutWinBtrfs, nil
	default:
		return "", fmt.Errorf("btrfs: invalid ads-layout %q (expected default or winbtrfs)", s)
	}
}

// AdsLayoutName returns the canonical lowercase name of an AdsLayout.
func AdsLayoutName(layout AdsLayout) string {
	if layout == AdsLayoutWinBtrfs {
		return string(AdsLayoutWinBtrfs)
	}
	return string(AdsLayoutDefault)
}

// AdsConflictPolicy governs how `ads migrate` handles differing values when the destination xattr already exists.
type AdsConflictPolicy string

const (
	AdsConflictError     AdsConflictPolicy = "error"
	AdsConflictSkip      AdsConflictPolicy = "skip"
	AdsConflictOverwrite AdsConflictPolicy = "overwrite"
)

// ParseAdsConflictPolicy parses -conflict values ("error", "skip", "overwrite"). Empty string selects error.
func ParseAdsConflictPolicy(s string) (AdsConflictPolicy, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "error":
		return AdsConflictError, nil
	case "skip":
		return AdsConflictSkip, nil
	case "overwrite":
		return AdsConflictOverwrite, nil
	default:
		return "", fmt.Errorf("btrfs: invalid conflict policy %q (expected error, skip, or overwrite)", s)
	}
}

// IsWinBtrfsDriverReservedSuffix reports whether suffix (the portion after "user.") is one of
// WinBtrfs v1.10's four reserved internal metadata keys: DOSATTRIB, EA, reparse, casesensitive.
func IsWinBtrfsDriverReservedSuffix(suffix string) bool {
	return strings.EqualFold(suffix, "DOSATTRIB") ||
		strings.EqualFold(suffix, "EA") ||
		strings.EqualFold(suffix, "reparse") ||
		strings.EqualFold(suffix, "casesensitive")
}

// IsDefaultAdsSuffix reports whether suffix (after "user.") belongs to the default btrfs-win ADS
// namespace ("ads.<name>").
func IsDefaultAdsSuffix(suffix string) (streamName string, ok bool) {
	if len(suffix) > 4 && strings.EqualFold(suffix[:4], "ads.") {
		return suffix[4:], true
	}
	return "", false
}

// IsWinBtrfsReservedStreamName reports whether streamName is forbidden as a WinBtrfs ADS stream name
// because it collides with WinBtrfs internal user.* keys or btrfs-win's default user.ads.* prefix.
func IsWinBtrfsReservedStreamName(streamName string) bool {
	if IsWinBtrfsDriverReservedSuffix(streamName) {
		return true
	}
	if len(streamName) >= 4 && strings.EqualFold(streamName[:4], "ads.") {
		return true
	}
	return false
}

// IsWinBtrfsReservedInternalKey reports whether fullXattrName is a WinBtrfs driver reserved user.* key.
func IsWinBtrfsReservedInternalKey(fullXattrName string) bool {
	if !strings.HasPrefix(fullXattrName, XattrUserPrefix) {
		return false
	}
	return IsWinBtrfsDriverReservedSuffix(fullXattrName[len(XattrUserPrefix):])
}

// AdsXattrKey returns the Btrfs xattr key used to store streamName under layout.
func AdsXattrKey(layout AdsLayout, streamName string) string {
	if layout == AdsLayoutWinBtrfs {
		return XattrUserPrefix + streamName
	}
	return AdsDefaultPrefix + streamName
}

// IsValidAdsStreamName validates streamName for the given ADS layout, rejecting empty names,
// path/colon/NUL characters, XATTR_NAME_MAX (>255 bytes) overflow, and reserved WinBtrfs keys.
func IsValidAdsStreamName(streamName string, layout AdsLayout) bool {
	if streamName == "" || strings.ContainsAny(streamName, "\x00\\/:") {
		return false
	}
	if len(AdsXattrKey(layout, streamName)) > MaxXattrNameBytes {
		return false
	}
	if layout == AdsLayoutWinBtrfs && IsWinBtrfsReservedStreamName(streamName) {
		return false
	}
	return true
}

// ExtractAdsStreamName extracts the NTFS stream name from fullXattrName under layout,
// filtering out non-user.* xattrs and all reserved internal keys.
func ExtractAdsStreamName(fullXattrName string, layout AdsLayout) (string, bool) {
	if !strings.HasPrefix(fullXattrName, XattrUserPrefix) {
		return "", false
	}
	suffix := fullXattrName[len(XattrUserPrefix):]
	if suffix == "" {
		return "", false
	}
	if layout == AdsLayoutWinBtrfs {
		if IsWinBtrfsReservedStreamName(suffix) {
			return "", false
		}
		return suffix, true
	}
	streamName, ok := IsDefaultAdsSuffix(suffix)
	if !ok || streamName == "" {
		return "", false
	}
	return streamName, true
}

// AdsSubvolSummary reports per-subvolume ADS statistics for `ads inspect`.
type AdsSubvolSummary struct {
	SubvolID           uint64
	Path               string
	ReadOnly           bool
	InodesWithAds      int
	DefaultStreams     int
	WinBtrfsStreams    int
	ReservedUserXattrs int
	MixedInodes        int
	Conflicts          int
}

// AdsConflictDetail describes a single detected conflict or compatibility hazard during inspect/migrate.
type AdsConflictDetail struct {
	SubvolID   uint64
	SubvolPath string
	Ino        uint64
	SourceKey  string
	TargetKey  string
	StreamName string
	Reason     string
}

// AdsInspectReport is the full read-only volume summary returned by InspectAdsLayout.
type AdsInspectReport struct {
	SubvolumesScanned  int
	WritableSubvolumes int
	ReadOnlySubvolumes int
	InodesWithAds      int
	DefaultStreams     int
	WinBtrfsStreams    int
	ReservedUserXattrs int
	MixedInodes        int
	Conflicts          int
	DetectedLayout     string // "none", "default", "winbtrfs", or "mixed"
	Subvols            []AdsSubvolSummary
	ConflictDetails    []AdsConflictDetail
}

// AdsMigrateOptions controls offline `ads migrate`.
type AdsMigrateOptions struct {
	TargetLayout AdsLayout
	DryRun       bool
	Conflict     AdsConflictPolicy
}

// AdsMigrateSubvolReport summarizes migration activity (or read-only skip) for one subvolume.
type AdsMigrateSubvolReport struct {
	SubvolID           uint64
	Path               string
	ReadOnly           bool
	SkippedReadOnly    bool
	UntouchedStreams   int
	Migrated           int
	Deduplicated       int
	Overwritten        int
	SkippedConflicts   int
	ReservedPreserved  int
}

// AdsMigrateReport is returned by MigrateAdsLayout.
type AdsMigrateReport struct {
	TargetLayout           AdsLayout
	DryRun                 bool
	ConflictPolicy         AdsConflictPolicy
	SubvolumesScanned      int
	WritableSubvolumes     int
	ReadOnlySubvolsSkipped int
	InodesModified         int
	Migrated               int
	Deduplicated           int
	Overwritten            int
	SkippedConflicts       int
	ReservedPreserved      int
	Committed              bool
	Subvols                []AdsMigrateSubvolReport
	ConflictDetails        []AdsConflictDetail
}

type subvolScanTarget struct {
	id       uint64
	path     string
	readOnly bool
	rootItem RootItem
}

func (fs *FS) collectAllSubvolTargetsLocked() ([]subvolScanTarget, error) {
	pathByID := map[uint64]string{
		FSTreeObjectID: "/",
	}
	// Resolve human-readable paths for non-root subvolumes using ROOT_BACKREF chain.
	nonRoot, err := fs.listSubvolumesLocked()
	if err == nil {
		for _, sv := range nonRoot {
			if sv.Path != "" {
				pathByID[sv.ID] = "/" + strings.TrimPrefix(sv.Path, "/")
			}
		}
	}

	ids := make([]uint64, 0, len(fs.subvols))
	for id := range fs.subvols {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })

	targets := make([]subvolScanTarget, 0, len(ids))
	for _, id := range ids {
		ri := fs.subvols[id]
		p := pathByID[id]
		if p == "" {
			if id == FSTreeObjectID {
				p = "/"
			} else {
				p = fmt.Sprintf("subvol:%d", id)
			}
		}
		targets = append(targets, subvolScanTarget{
			id:       id,
			path:     p,
			readOnly: (ri.Flags & RootSubvolReadOnly) != 0,
			rootItem: ri,
		})
	}
	return targets, nil
}

func (fs *FS) listSubvolumesLocked() ([]SubvolInfo, error) {
	type backrefInfo struct {
		parentID uint64
		name     string
	}
	backrefs := make(map[uint64]backrefInfo)
	for k, childID := range fs.subvolLinks {
		backrefs[childID] = backrefInfo{parentID: k.parentSubvol, name: k.name}
	}
	var resolvePath func(id uint64, depth int) string
	resolvePath = func(id uint64, depth int) string {
		if id == FSTreeObjectID || depth > 64 {
			return ""
		}
		br, ok := backrefs[id]
		if !ok {
			return fmt.Sprintf("subvol-%d", id)
		}
		parent := resolvePath(br.parentID, depth+1)
		if parent == "" {
			return br.name
		}
		return parent + "/" + br.name
	}
	var out []SubvolInfo
	for id, ri := range fs.subvols {
		if id == FSTreeObjectID {
			continue
		}
		out = append(out, SubvolInfo{
			ID:       id,
			Path:     resolvePath(id, 0),
			ReadOnly: (ri.Flags & RootSubvolReadOnly) != 0,
		})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out, nil
}

type inodeXattrs struct {
	ino   uint64
	pairs []XattrPair
}

func (fs *FS) scanSubvolXattrsLocked(subvolID uint64) ([]inodeXattrs, error) {
	rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
	if !ok {
		return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}

	var result []inodeXattrs
	err := fs.ScanRange(rootBytenr, minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type != XattrItemKey {
			return nil
		}
		dis, perr := ParseDirItems(item.Data)
		if perr != nil {
			return perr
		}
		if len(dis) == 0 {
			return nil
		}
		ino := item.Key.ObjectID
		if len(result) == 0 || result[len(result)-1].ino != ino {
			result = append(result, inodeXattrs{ino: ino})
		}
		cur := &result[len(result)-1]
		for _, di := range dis {
			val := make([]byte, len(di.Data))
			copy(val, di.Data)
			cur.pairs = append(cur.pairs, XattrPair{Name: di.Name, Value: val})
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	for i := range result {
		sort.Slice(result[i].pairs, func(a, b int) bool { return result[i].pairs[a].Name < result[i].pairs[b].Name })
	}
	return result, nil
}

// InspectAdsLayout scans every subvolume (root 5 and all child subvolumes/snapshots) read-only
// and classifies default-layout (user.ads.*), WinBtrfs-layout (user.<name>), reserved keys,
// mixed inodes, and cross-layout conflicts.
func (fs *FS) InspectAdsLayout() (AdsInspectReport, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()

	targets, err := fs.collectAllSubvolTargetsLocked()
	if err != nil {
		return AdsInspectReport{}, err
	}

	var rep AdsInspectReport
	rep.SubvolumesScanned = len(targets)

	for _, sv := range targets {
		if sv.readOnly {
			rep.ReadOnlySubvolumes++
		} else {
			rep.WritableSubvolumes++
		}
		svSum := AdsSubvolSummary{
			SubvolID: sv.id,
			Path:     sv.path,
			ReadOnly: sv.readOnly,
		}
		inodes, err := fs.scanSubvolXattrsLocked(sv.id)
		if err != nil {
			return AdsInspectReport{}, fmt.Errorf("ads inspect subvol %d (%s): %w", sv.id, sv.path, err)
		}
		for _, ix := range inodes {
			type entry struct {
				fullKey    string
				streamName string
				value      []byte
			}
			var defEntries []entry
			var wbEntries []entry
			wbByLower := make(map[string][]entry)

			for _, p := range ix.pairs {
				if !strings.HasPrefix(p.Name, XattrUserPrefix) {
					continue
				}
				suffix := p.Name[len(XattrUserPrefix):]
				if suffix == "" || IsWinBtrfsDriverReservedSuffix(suffix) {
					svSum.ReservedUserXattrs++
					continue
				}
				if sName, isDef := IsDefaultAdsSuffix(suffix); isDef {
					if sName == "" {
						svSum.ReservedUserXattrs++
						continue
					}
					svSum.DefaultStreams++
					defEntries = append(defEntries, entry{fullKey: p.Name, streamName: sName, value: p.Value})
				} else {
					svSum.WinBtrfsStreams++
					e := entry{fullKey: p.Name, streamName: suffix, value: p.Value}
					wbEntries = append(wbEntries, e)
					lower := strings.ToLower(suffix)
					wbByLower[lower] = append(wbByLower[lower], e)
				}
			}

			if len(defEntries) > 0 || len(wbEntries) > 0 {
				svSum.InodesWithAds++
			}
			if len(defEntries) > 0 && len(wbEntries) > 0 {
				svSum.MixedInodes++
			}

			for _, de := range defEntries {
				if IsWinBtrfsReservedStreamName(de.streamName) {
					svSum.Conflicts++
					rep.ConflictDetails = append(rep.ConflictDetails, AdsConflictDetail{
						SubvolID:   sv.id,
						SubvolPath: sv.path,
						Ino:        ix.ino,
						SourceKey:  de.fullKey,
						TargetKey:  XattrUserPrefix + de.streamName,
						StreamName: de.streamName,
						Reason:     "default stream name collides with WinBtrfs reserved key",
					})
					continue
				}
				if matches := wbByLower[strings.ToLower(de.streamName)]; len(matches) > 0 {
					for _, m := range matches {
						reason := "exists in both default and winbtrfs layouts (different content)"
						if bytes.Equal(de.value, m.value) {
							reason = "exists in both default and winbtrfs layouts (identical content; idempotently deduplicatable)"
						}
						svSum.Conflicts++
						rep.ConflictDetails = append(rep.ConflictDetails, AdsConflictDetail{
							SubvolID:   sv.id,
							SubvolPath: sv.path,
							Ino:        ix.ino,
							SourceKey:  de.fullKey,
							TargetKey:  m.fullKey,
							StreamName: de.streamName,
							Reason:     reason,
						})
					}
				}
			}
			for _, we := range wbEntries {
				if len(AdsDefaultPrefix+we.streamName) > MaxXattrNameBytes {
					svSum.Conflicts++
					rep.ConflictDetails = append(rep.ConflictDetails, AdsConflictDetail{
						SubvolID:   sv.id,
						SubvolPath: sv.path,
						Ino:        ix.ino,
						SourceKey:  we.fullKey,
						TargetKey:  AdsDefaultPrefix + we.streamName,
						StreamName: we.streamName,
						Reason:     fmt.Sprintf("default-layout key exceeds %d bytes", MaxXattrNameBytes),
					})
				}
			}
		}

		rep.InodesWithAds += svSum.InodesWithAds
		rep.DefaultStreams += svSum.DefaultStreams
		rep.WinBtrfsStreams += svSum.WinBtrfsStreams
		rep.ReservedUserXattrs += svSum.ReservedUserXattrs
		rep.MixedInodes += svSum.MixedInodes
		rep.Conflicts += svSum.Conflicts
		rep.Subvols = append(rep.Subvols, svSum)
	}

	switch {
	case rep.DefaultStreams == 0 && rep.WinBtrfsStreams == 0:
		rep.DetectedLayout = "none"
	case rep.DefaultStreams > 0 && rep.WinBtrfsStreams > 0:
		rep.DetectedLayout = "mixed"
	case rep.DefaultStreams > 0:
		rep.DetectedLayout = string(AdsLayoutDefault)
	default:
		rep.DetectedLayout = string(AdsLayoutWinBtrfs)
	}
	return rep, nil
}

type plannedXattrOp struct {
	subvolID   uint64
	ino        uint64
	setKey     string
	setVal     []byte
	hasSet     bool
	removeKeys []string
}

// MigrateAdsLayout migrates ADS xattr keys across all writable subvolumes to opts.TargetLayout
// inside a single atomic COW transaction, skipping read-only snapshots with explicit reporting.
// Pre-flight validation runs across the entire volume before any mutation so `-conflict error`
// and reserved-key collisions fail closed with zero partial modifications.
func (fs *FS) MigrateAdsLayout(opts AdsMigrateOptions) (AdsMigrateReport, error) {
	if opts.TargetLayout != AdsLayoutDefault && opts.TargetLayout != AdsLayoutWinBtrfs {
		return AdsMigrateReport{}, fmt.Errorf("btrfs: invalid target ads-layout %q", opts.TargetLayout)
	}
	if opts.Conflict == "" {
		opts.Conflict = AdsConflictError
	}
	if opts.Conflict != AdsConflictError && opts.Conflict != AdsConflictSkip && opts.Conflict != AdsConflictOverwrite {
		return AdsMigrateReport{}, fmt.Errorf("btrfs: invalid conflict policy %q", opts.Conflict)
	}
	if !opts.DryRun && fs.ReadOnly() {
		return AdsMigrateReport{}, ErrReadOnlyFS
	}

	// Pre-flight scan and plan under RLock (zero writes until entire plan validates cleanly!).
	fs.mu.RLock()
	targets, err := fs.collectAllSubvolTargetsLocked()
	if err != nil {
		fs.mu.RUnlock()
		return AdsMigrateReport{}, err
	}

	maxPayload := int(fs.sb.NodeSize) - HeaderSize - ItemSize - 32
	rep := AdsMigrateReport{
		TargetLayout:      opts.TargetLayout,
		DryRun:            opts.DryRun,
		ConflictPolicy:    opts.Conflict,
		SubvolumesScanned: len(targets),
	}
	var planned []plannedXattrOp
	modifiedInodes := make(map[inodeKey]struct{})

	for _, sv := range targets {
		svRep := AdsMigrateSubvolReport{
			SubvolID: sv.id,
			Path:     sv.path,
			ReadOnly: sv.readOnly,
		}
		inodes, serr := fs.scanSubvolXattrsLocked(sv.id)
		if serr != nil {
			fs.mu.RUnlock()
			return AdsMigrateReport{}, fmt.Errorf("ads migrate scan subvol %d (%s): %w", sv.id, sv.path, serr)
		}

		if sv.readOnly {
			rep.ReadOnlySubvolsSkipped++
			svRep.SkippedReadOnly = true
			for _, ix := range inodes {
				for _, p := range ix.pairs {
					if !strings.HasPrefix(p.Name, XattrUserPrefix) {
						continue
					}
					suffix := p.Name[len(XattrUserPrefix):]
					if suffix == "" || IsWinBtrfsDriverReservedSuffix(suffix) {
						svRep.ReservedPreserved++
						continue
					}
					if opts.TargetLayout == AdsLayoutWinBtrfs {
						if sName, isDef := IsDefaultAdsSuffix(suffix); isDef && sName != "" {
							svRep.UntouchedStreams++
						}
					} else {
						if _, isDef := IsDefaultAdsSuffix(suffix); !isDef {
							svRep.UntouchedStreams++
						}
					}
				}
			}
			rep.ReservedPreserved += svRep.ReservedPreserved
			rep.Subvols = append(rep.Subvols, svRep)
			continue
		}

		rep.WritableSubvolumes++
		for _, ix := range inodes {
			type xItem struct {
				key        string
				streamName string
				val        []byte
			}
			var sources []xItem
			existingTargetsExact := make(map[string][]byte)
			existingTargetsLower := make(map[string][]xItem)

			for _, p := range ix.pairs {
				if !strings.HasPrefix(p.Name, XattrUserPrefix) {
					continue
				}
				suffix := p.Name[len(XattrUserPrefix):]
				if suffix == "" || IsWinBtrfsDriverReservedSuffix(suffix) {
					svRep.ReservedPreserved++
					continue
				}
				sName, isDef := IsDefaultAdsSuffix(suffix)
				if opts.TargetLayout == AdsLayoutWinBtrfs {
					if isDef {
						if sName == "" {
							svRep.ReservedPreserved++
							continue
						}
						sources = append(sources, xItem{key: p.Name, streamName: sName, val: p.Value})
					} else {
						existingTargetsExact[p.Name] = p.Value
						lower := strings.ToLower(suffix)
						existingTargetsLower[lower] = append(existingTargetsLower[lower], xItem{key: p.Name, streamName: suffix, val: p.Value})
					}
				} else {
					if !isDef {
						sources = append(sources, xItem{key: p.Name, streamName: suffix, val: p.Value})
					} else if sName != "" {
						existingTargetsExact[p.Name] = p.Value
						lower := strings.ToLower(sName)
						existingTargetsLower[lower] = append(existingTargetsLower[lower], xItem{key: p.Name, streamName: sName, val: p.Value})
					} else {
						svRep.ReservedPreserved++
					}
				}
			}

			// Detect intra-inode case collisions among multiple source keys targeting the same lower-case stream name.
			plannedTargetsLower := make(map[string]xItem)

			for _, src := range sources {
				targetKey := AdsXattrKey(opts.TargetLayout, src.streamName)
				lowerStream := strings.ToLower(src.streamName)

				// Guard 1: Never migrate into a WinBtrfs reserved key (DOSATTRIB/EA/reparse/casesensitive/ads.*).
				if opts.TargetLayout == AdsLayoutWinBtrfs && IsWinBtrfsReservedStreamName(src.streamName) {
					detail := AdsConflictDetail{
						SubvolID:   sv.id,
						SubvolPath: sv.path,
						Ino:        ix.ino,
						SourceKey:  src.key,
						TargetKey:  targetKey,
						StreamName: src.streamName,
						Reason:     "cannot migrate into WinBtrfs reserved xattr key",
					}
					rep.ConflictDetails = append(rep.ConflictDetails, detail)
					if opts.Conflict == AdsConflictSkip {
						svRep.SkippedConflicts++
						continue
					}
					fs.mu.RUnlock()
					return rep, fmt.Errorf("ads migrate conflict in subvol %d (%s) ino=%d: %s -> %s (%s)",
						sv.id, sv.path, ix.ino, src.key, targetKey, detail.Reason)
				}

				// Guard 2: Target xattr name length <= 255 and single-leaf capacity.
				if len(targetKey) > MaxXattrNameBytes || 30+len(targetKey)+len(src.val) > maxPayload {
					detail := AdsConflictDetail{
						SubvolID:   sv.id,
						SubvolPath: sv.path,
						Ino:        ix.ino,
						SourceKey:  src.key,
						TargetKey:  targetKey,
						StreamName: src.streamName,
						Reason:     "target xattr name or payload exceeds Btrfs limits",
					}
					rep.ConflictDetails = append(rep.ConflictDetails, detail)
					if opts.Conflict == AdsConflictSkip {
						svRep.SkippedConflicts++
						continue
					}
					fs.mu.RUnlock()
					return rep, fmt.Errorf("ads migrate limit exceeded in subvol %d (%s) ino=%d: %s -> %s (%s)",
						sv.id, sv.path, ix.ino, src.key, targetKey, detail.Reason)
				}

				// Guard 3: Multiple source keys colliding case-insensitively on the same inode.
				if prev, dup := plannedTargetsLower[lowerStream]; dup {
					if bytes.Equal(prev.val, src.val) {
						planned = append(planned, plannedXattrOp{
							subvolID:   sv.id,
							ino:        ix.ino,
							removeKeys: []string{src.key},
						})
						modifiedInodes[inodeKey{subvolID: sv.id, ino: ix.ino}] = struct{}{}
						svRep.Deduplicated++
						continue
					}
					detail := AdsConflictDetail{
						SubvolID:   sv.id,
						SubvolPath: sv.path,
						Ino:        ix.ino,
						SourceKey:  src.key,
						TargetKey:  targetKey,
						StreamName: src.streamName,
						Reason:     fmt.Sprintf("case-insensitive collision with source key %s (different content)", prev.key),
					}
					rep.ConflictDetails = append(rep.ConflictDetails, detail)
					switch opts.Conflict {
					case AdsConflictError:
						fs.mu.RUnlock()
						return rep, fmt.Errorf("ads migrate conflict in subvol %d (%s) ino=%d: %s vs %s (%s)",
							sv.id, sv.path, ix.ino, src.key, prev.key, detail.Reason)
					case AdsConflictSkip:
						svRep.SkippedConflicts++
						continue
					case AdsConflictOverwrite:
						rem := make([]string, 0, 2)
						if prev.key != targetKey {
							rem = append(rem, prev.key)
						}
						rem = append(rem, src.key)
						planned = append(planned, plannedXattrOp{
							subvolID:   sv.id,
							ino:        ix.ino,
							setKey:     targetKey,
							setVal:     append([]byte(nil), src.val...),
							hasSet:     true,
							removeKeys: rem,
						})
						plannedTargetsLower[lowerStream] = xItem{key: targetKey, streamName: src.streamName, val: src.val}
						modifiedInodes[inodeKey{subvolID: sv.id, ino: ix.ino}] = struct{}{}
						svRep.Overwritten++
						continue
					}
				}

				// Check existing destination keys (exact or case-insensitive).
				exactVal, hasExact := existingTargetsExact[targetKey]
				ciMatches := existingTargetsLower[lowerStream]

				if hasExact && len(ciMatches) <= 1 {
					if bytes.Equal(exactVal, src.val) {
						// Identical content: idempotently remove redundant source key!
						planned = append(planned, plannedXattrOp{
							subvolID:   sv.id,
							ino:        ix.ino,
							removeKeys: []string{src.key},
						})
						plannedTargetsLower[lowerStream] = xItem{key: targetKey, streamName: src.streamName, val: src.val}
						modifiedInodes[inodeKey{subvolID: sv.id, ino: ix.ino}] = struct{}{}
						svRep.Deduplicated++
						continue
					}
					detail := AdsConflictDetail{
						SubvolID:   sv.id,
						SubvolPath: sv.path,
						Ino:        ix.ino,
						SourceKey:  src.key,
						TargetKey:  targetKey,
						StreamName: src.streamName,
						Reason:     "target xattr already exists with different content",
					}
					rep.ConflictDetails = append(rep.ConflictDetails, detail)
					switch opts.Conflict {
					case AdsConflictError:
						fs.mu.RUnlock()
						return rep, fmt.Errorf("ads migrate conflict in subvol %d (%s) ino=%d: %s -> %s (%s)",
							sv.id, sv.path, ix.ino, src.key, targetKey, detail.Reason)
					case AdsConflictSkip:
						svRep.SkippedConflicts++
						continue
					case AdsConflictOverwrite:
						planned = append(planned, plannedXattrOp{
							subvolID:   sv.id,
							ino:        ix.ino,
							setKey:     targetKey,
							setVal:     append([]byte(nil), src.val...),
							hasSet:     true,
							removeKeys: []string{src.key},
						})
						plannedTargetsLower[lowerStream] = xItem{key: targetKey, streamName: src.streamName, val: src.val}
						modifiedInodes[inodeKey{subvolID: sv.id, ino: ix.ino}] = struct{}{}
						svRep.Overwritten++
						continue
					}
				} else if len(ciMatches) > 0 {
					// Case-insensitive destination match(es) exist.
					allIdentical := true
					for _, cm := range ciMatches {
						if !bytes.Equal(cm.val, src.val) {
							allIdentical = false
							break
						}
					}
					if allIdentical && len(ciMatches) == 1 {
						planned = append(planned, plannedXattrOp{
							subvolID:   sv.id,
							ino:        ix.ino,
							removeKeys: []string{src.key},
						})
						plannedTargetsLower[lowerStream] = ciMatches[0]
						modifiedInodes[inodeKey{subvolID: sv.id, ino: ix.ino}] = struct{}{}
						svRep.Deduplicated++
						continue
					}
					detail := AdsConflictDetail{
						SubvolID:   sv.id,
						SubvolPath: sv.path,
						Ino:        ix.ino,
						SourceKey:  src.key,
						TargetKey:  ciMatches[0].key,
						StreamName: src.streamName,
						Reason:     "case-insensitive target xattr already exists with different content",
					}
					rep.ConflictDetails = append(rep.ConflictDetails, detail)
					switch opts.Conflict {
					case AdsConflictError:
						fs.mu.RUnlock()
						return rep, fmt.Errorf("ads migrate conflict in subvol %d (%s) ino=%d: %s -> %s (%s)",
							sv.id, sv.path, ix.ino, src.key, ciMatches[0].key, detail.Reason)
					case AdsConflictSkip:
						svRep.SkippedConflicts++
						continue
					case AdsConflictOverwrite:
						rem := make([]string, 0, len(ciMatches)+1)
						for _, cm := range ciMatches {
							if cm.key != targetKey {
								rem = append(rem, cm.key)
							}
						}
						rem = append(rem, src.key)
						planned = append(planned, plannedXattrOp{
							subvolID:   sv.id,
							ino:        ix.ino,
							setKey:     targetKey,
							setVal:     append([]byte(nil), src.val...),
							hasSet:     true,
							removeKeys: rem,
						})
						plannedTargetsLower[lowerStream] = xItem{key: targetKey, streamName: src.streamName, val: src.val}
						modifiedInodes[inodeKey{subvolID: sv.id, ino: ix.ino}] = struct{}{}
						svRep.Overwritten++
						continue
					}
				}

				// Clean migration: write targetKey and remove src.key.
				planned = append(planned, plannedXattrOp{
					subvolID:   sv.id,
					ino:        ix.ino,
					setKey:     targetKey,
					setVal:     append([]byte(nil), src.val...),
					hasSet:     true,
					removeKeys: []string{src.key},
				})
				plannedTargetsLower[lowerStream] = xItem{key: targetKey, streamName: src.streamName, val: src.val}
				modifiedInodes[inodeKey{subvolID: sv.id, ino: ix.ino}] = struct{}{}
				svRep.Migrated++
			}
		}

		rep.Migrated += svRep.Migrated
		rep.Deduplicated += svRep.Deduplicated
		rep.Overwritten += svRep.Overwritten
		rep.SkippedConflicts += svRep.SkippedConflicts
		rep.ReservedPreserved += svRep.ReservedPreserved
		rep.Subvols = append(rep.Subvols, svRep)
	}
	fs.mu.RUnlock()

	rep.InodesModified = len(modifiedInodes)
	if opts.DryRun || len(planned) == 0 {
		return rep, nil
	}

	// Execute all planned migrations atomically in a single COW metadata transaction + durable Sync!
	if err := fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.readOnly {
			return autoCommitDecision{}, ErrReadOnlyFS
		}
		t, err := fs.ensureActiveTxLocked()
		if err != nil {
			return autoCommitDecision{}, err
		}
		now := TimespecFromTime(time.Now().UTC())
		touchedInodes := make(map[inodeKey]struct{}, len(modifiedInodes))

		for _, op := range planned {
			fsTree, err := t.tree(op.subvolID)
			if err != nil {
				return autoCommitDecision{}, err
			}
			if op.hasSet {
				if err := setXattrInTreeTx(t, fsTree, op.ino, op.setKey, op.setVal); err != nil {
					return autoCommitDecision{}, err
				}
			}
			for _, rk := range op.removeKeys {
				if err := removeXattrInTreeTx(fsTree, op.ino, rk); err != nil {
					return autoCommitDecision{}, err
				}
			}
			touchedInodes[inodeKey{subvolID: op.subvolID, ino: op.ino}] = struct{}{}
		}

		// Update ctime/transid/sequence once per modified inode in deterministic order.
		touchedList := make([]inodeKey, 0, len(touchedInodes))
		for k := range touchedInodes {
			touchedList = append(touchedList, k)
		}
		sort.Slice(touchedList, func(i, j int) bool {
			if touchedList[i].subvolID != touchedList[j].subvolID {
				return touchedList[i].subvolID < touchedList[j].subvolID
			}
			return touchedList[i].ino < touchedList[j].ino
		})
		for _, k := range touchedList {
			fsTree, err := t.tree(k.subvolID)
			if err != nil {
				return autoCommitDecision{}, err
			}
			in, err := t.getInodeTx(fsTree, k.ino)
			if err != nil {
				return autoCommitDecision{}, err
			}
			in.CTime = now
			in.TransID = t.gen
			in.Sequence++
			if err := fsTree.Put(DiskKey{ObjectID: k.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
				return autoCommitDecision{}, err
			}
			fs.xattrCacheInvalidate(k)
			fs.dirtyMetaOps++
		}
		return autoCommitDecision{needed: true, trigger: TriggerExplicitFlush}, nil
	}); err != nil {
		return rep, err
	}

	if err := fs.Sync(); err != nil {
		return rep, err
	}
	rep.Committed = true
	return rep, nil
}

func setXattrInTreeTx(t *tx, fsTree *cowTree, ino uint64, name string, value []byte) error {
	key := DiskKey{ObjectID: ino, Type: XattrItemKey, Offset: NameHash([]byte(name))}
	var dis []DirItem
	if item, found, err := fsTree.Get(key); err != nil {
		return err
	} else if found {
		dis, err = ParseDirItems(item.Data)
		if err != nil {
			return err
		}
	}
	valCopy := append([]byte(nil), value...)
	entry := DirItem{
		Location: DiskKey{},
		TransID:  t.gen,
		DataLen:  uint16(len(valCopy)),
		NameLen:  uint16(len(name)),
		Type:     FTXattr,
		Name:     name,
		Data:     valCopy,
	}
	replaced := false
	for i := range dis {
		if dis[i].Name == name {
			dis[i] = entry
			replaced = true
			break
		}
	}
	if !replaced {
		dis = append(dis, entry)
	}
	payload := MarshalDirItems(dis)
	if ItemSize+len(payload) > fsTree.maxLeafPayload() {
		return fmt.Errorf("%w: xattr %q payload too large", ErrNoSpace, name)
	}
	return fsTree.Put(key, payload)
}

func removeXattrInTreeTx(fsTree *cowTree, ino uint64, name string) error {
	key := DiskKey{ObjectID: ino, Type: XattrItemKey, Offset: NameHash([]byte(name))}
	item, found, err := fsTree.Get(key)
	if err != nil {
		return err
	}
	if !found {
		return nil
	}
	dis, err := ParseDirItems(item.Data)
	if err != nil {
		return err
	}
	var rem []DirItem
	removed := false
	for _, di := range dis {
		if di.Name == name && !removed {
			removed = true
		} else {
			rem = append(rem, di)
		}
	}
	if !removed {
		return nil
	}
	if len(rem) == 0 {
		_, err = fsTree.Delete(key)
		return err
	}
	return fsTree.Put(key, MarshalDirItems(rem))
}
