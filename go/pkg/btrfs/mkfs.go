package btrfs

import (
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
)

const (
	DataRelocTreeObjectID uint64 = ^uint64(8) // -9 (0xfffffffffffffff7)
)

// MkfsOptions configures native Btrfs filesystem creation.
type MkfsOptions struct {
	Label              string
	CsumType           uint16
	DataProfile        uint64
	HasDataProfile     bool
	MetadataProfile    uint64
	HasMetadataProfile bool
	SectorSize         uint32
	NodeSize           uint32
	FreeSpaceTree      bool
	BlockGroupTree     bool
	SimpleQuota        bool
	MixedBG            bool
	RaidStripeTree     bool
	Zoned              bool
	NoHoles            bool
	SkinnyMetadata     bool
}

// MkfsReport summarizes the newly formatted filesystem.
type MkfsReport struct {
	FSID          [16]byte
	Label         string
	NumDevices    int
	TotalBytes    uint64
	BytesUsed     uint64
	SectorSize    uint32
	NodeSize      uint32
	CsumType      uint16
	CompatROFlags uint64
	IncompatFlags uint64
	DataProfile   string
	MetaProfile   string
	SysProfile    string
}

// DefaultMkfsOptions returns modern Linux 6.x Btrfs mkfs defaults
// (free-space-tree, no-holes, skinny-metadata, crc32c, 4 KiB sector, 16 KiB node).
func DefaultMkfsOptions() MkfsOptions {
	return MkfsOptions{
		CsumType:       CsumTypeCRC32C,
		SectorSize:     4096,
		NodeSize:       16384,
		FreeSpaceTree:  true,
		NoHoles:        true,
		SkinnyMetadata: true,
	}
}

// ParseCsumType parses a checksum algorithm name (crc32c|xxhash|sha256|blake2).
func ParseCsumType(name string) (uint16, error) {
	switch strings.ToLower(strings.TrimSpace(name)) {
	case "", "crc32c", "crc32":
		return CsumTypeCRC32C, nil
	case "xxhash", "xxhash64", "xxh64":
		return CsumTypeXXHash, nil
	case "sha256":
		return CsumTypeSHA256, nil
	case "blake2", "blake2b", "blake2b-256":
		return CsumTypeBlake2, nil
	default:
		return 0, fmt.Errorf("btrfs: unsupported csum type %q (expected crc32c|xxhash|sha256|blake2)", name)
	}
}

// ParseMkfsFeatures applies a comma-separated feature list (e.g. "block-group-tree,squota,^free-space-tree")
// onto opts, following Linux mkfs.btrfs -O semantics (additive on defaults unless prefixed with '^').
func ParseMkfsFeatures(spec string, opts *MkfsOptions) error {
	spec = strings.TrimSpace(spec)
	if spec == "" {
		return nil
	}
	for _, tok := range strings.Split(spec, ",") {
		tok = strings.TrimSpace(tok)
		if tok == "" {
			continue
		}
		enable := true
		if strings.HasPrefix(tok, "^") {
			enable = false
			tok = strings.TrimSpace(tok[1:])
		}
		switch strings.ToLower(tok) {
		case "free-space-tree", "fst":
			opts.FreeSpaceTree = enable
		case "block-group-tree", "bgt":
			opts.BlockGroupTree = enable
		case "squota", "simple-quota":
			opts.SimpleQuota = enable
		case "mixed-bg", "mixed":
			opts.MixedBG = enable
		case "raid-stripe-tree", "rst":
			opts.RaidStripeTree = enable
		case "zoned":
			opts.Zoned = enable
		case "no-holes":
			opts.NoHoles = enable
		case "skinny-metadata":
			opts.SkinnyMetadata = enable
		default:
			return fmt.Errorf("btrfs: unsupported mkfs feature %q (supported: free-space-tree,block-group-tree,squota,mixed-bg,raid-stripe-tree,zoned,no-holes,skinny-metadata)", tok)
		}
	}
	return nil
}

// ParseByteSize parses a byte size with optional K/M/G/T (or KiB/MiB/GiB/TiB) suffix.
func ParseByteSize(s string) (uint64, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return 0, fmt.Errorf("empty size")
	}
	upper := strings.ToUpper(s)
	var mult uint64 = 1
	numStr := upper
	for _, suf := range []struct {
		suffix string
		factor uint64
	}{
		{"TIB", 1 << 40}, {"TB", 1 << 40}, {"T", 1 << 40},
		{"GIB", 1 << 30}, {"GB", 1 << 30}, {"G", 1 << 30},
		{"MIB", 1 << 20}, {"MB", 1 << 20}, {"M", 1 << 20},
		{"KIB", 1 << 10}, {"KB", 1 << 10}, {"K", 1 << 10},
		{"B", 1},
	} {
		if strings.HasSuffix(upper, suf.suffix) {
			mult = suf.factor
			numStr = strings.TrimSpace(strings.TrimSuffix(upper, suf.suffix))
			break
		}
	}
	val, err := strconv.ParseUint(numStr, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("invalid byte size %q: %w", s, err)
	}
	return val * mult, nil
}

func minDevicesForProfile(profile uint64) int {
	return MinDevicesForProfile(profile)
}

// PrepareAndFormatPaths creates (if requested) and formats one or more image files, VHDX containers,
// or Windows raw disks into a valid Btrfs filesystem.
func PrepareAndFormatPaths(paths []string, sizeBytes uint64, useVHDX, vhdxFixed, force bool, opts MkfsOptions) (MkfsReport, error) {
	return PrepareAndFormatPathsWithOptions(paths, sizeBytes, useVHDX, vhdxFixed, force, opts, vhdx.OpenOptions{})
}

// PrepareAndFormatZonedEmuPaths creates and formats one or more strict virtual HM-SMR images
// (<path> pure raw image + <path>.zoned.json persistent zone metadata) with INCOMPAT_ZONED.
func PrepareAndFormatZonedEmuPaths(paths []string, sizeBytes uint64, emuOpts blockdev.EmulatedZonedOptions, force bool, opts MkfsOptions) (MkfsReport, error) {
	if len(paths) == 0 {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: at least one device path is required")
	}
	if emuOpts.ZoneSize == 0 {
		emuOpts.ZoneSize = 16 * 1024 * 1024
	}
	if err := validateZonedZoneSize(emuOpts.ZoneSize); err != nil {
		return MkfsReport{}, err
	}
	if emuOpts.Model == blockdev.ZonedModelNone {
		emuOpts.Model = blockdev.ZonedModelHostManaged
	}
	if emuOpts.SectorSize <= 0 {
		emuOpts.SectorSize = int(opts.SectorSize)
		if emuOpts.SectorSize <= 0 {
			emuOpts.SectorSize = 4096
		}
	}
	opts.Zoned = true
	if opts.MixedBG {
		return MkfsReport{}, fmt.Errorf("%w: zoned mode does not support mixed-bg", ErrUnsupported)
	}

	targetSizes := make([]uint64, len(paths))
	for i, rawPath := range paths {
		p, _ := blockdev.StripZonedEmuPrefix(rawPath)
		st, statErr := os.Stat(p)
		exists := statErr == nil
		if exists && !force {
			if sizeBytes > 0 {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: %q already exists (pass -force to overwrite)", p)
			}
			if probe, err := blockdev.Open(p, true); err == nil {
				_, sbErr := readBestSuperblock(probe)
				_ = probe.Close()
				if sbErr == nil {
					return MkfsReport{}, fmt.Errorf("btrfs mkfs: %q already contains a Btrfs filesystem (pass -force to overwrite)", p)
				}
			}
		}
		sz := sizeBytes
		if sz == 0 {
			if !exists {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: -size is required to create new virtual HM-SMR image %q", p)
			}
			sz = uint64(st.Size())
		}
		if sz < emuOpts.ZoneSize || sz%emuOpts.ZoneSize != 0 {
			sz = alignUp(max(sz, emuOpts.ZoneSize), emuOpts.ZoneSize)
		}
		targetSizes[i] = sz
	}

	devs := make([]blockdev.Device, 0, len(paths))
	cleanup := func() {
		for _, d := range devs {
			if d != nil {
				_ = d.Close()
			}
		}
	}
	for i, rawPath := range paths {
		p, _ := blockdev.StripZonedEmuPrefix(rawPath)
		d, err := blockdev.CreateEmulatedZoned(p, targetSizes[i], emuOpts)
		if err != nil {
			cleanup()
			return MkfsReport{}, err
		}
		devs = append(devs, d)
	}
	rep, err := Format(devs, opts)
	if err != nil {
		cleanup()
		return MkfsReport{}, err
	}
	for _, d := range devs {
		if cerr := d.Close(); cerr != nil && err == nil {
			err = cerr
		}
	}
	if err != nil {
		return MkfsReport{}, err
	}
	return rep, nil
}

// preflightMkfs validates all MkfsOptions, RAID profile constraints, minimum device sizes,
// and simulates the full initial chunk layout (SYSTEM, METADATA, DATA/MIXED) purely in memory
// so no device or file is truncated or wiped when formatting cannot succeed (e.g. 17 MiB default DUP).
func preflightMkfs(devSizes []uint64, opts MkfsOptions) error {
	if len(devSizes) == 0 {
		return fmt.Errorf("btrfs mkfs: no devices provided")
	}
	if _, err := CsumSize(opts.CsumType); err != nil {
		return err
	}
	sectorSize := opts.SectorSize
	if sectorSize == 0 {
		sectorSize = 4096
	}
	if sectorSize < 4096 || sectorSize > 65536 || (sectorSize&(sectorSize-1)) != 0 {
		return fmt.Errorf("btrfs mkfs: unsupported sector size %d (must be power of 2 in 4096..65536, e.g. 4096, 16384, 65536)", sectorSize)
	}
	nodeSize := opts.NodeSize
	if nodeSize == 0 {
		nodeSize = max(uint32(16384), sectorSize)
	}
	if opts.MixedBG {
		nodeSize = sectorSize
	}
	if nodeSize < 4096 || nodeSize > 65536 || (nodeSize&(nodeSize-1)) != 0 {
		return fmt.Errorf("btrfs mkfs: invalid nodesize %d (must be power of 2 in 4096..65536)", nodeSize)
	}
	if nodeSize < sectorSize {
		return fmt.Errorf("btrfs mkfs: nodesize %d must be >= sectorsize %d", nodeSize, sectorSize)
	}
	if len(opts.Label) > 255 {
		return fmt.Errorf("btrfs mkfs: label exceeds 255 bytes")
	}

	numDevs := len(devSizes)
	dataProf := opts.DataProfile
	metaProf := opts.MetadataProfile
	if !opts.HasDataProfile {
		if numDevs == 1 || opts.MixedBG {
			dataProf = 0
		} else {
			dataProf = BlockGroupRAID0
		}
	}
	if !opts.HasMetadataProfile {
		if opts.MixedBG {
			metaProf = dataProf
		} else if numDevs == 1 {
			metaProf = BlockGroupDUP
		} else {
			metaProf = BlockGroupRAID1
		}
	}
	if opts.MixedBG {
		if opts.HasDataProfile && opts.HasMetadataProfile && dataProf != metaProf {
			return fmt.Errorf("btrfs mkfs: mixed-bg requires matching data and metadata profiles (%s vs %s)",
				BlockGroupFlagsString(dataProf), BlockGroupFlagsString(metaProf))
		}
		if opts.HasMetadataProfile && !opts.HasDataProfile {
			dataProf = metaProf
		} else {
			metaProf = dataProf
		}
	}
	if req := minDevicesForProfile(dataProf); numDevs < req {
		return fmt.Errorf("btrfs mkfs: data profile %s requires at least %d devices (have %d)",
			BlockGroupFlagsString(dataProf), req, numDevs)
	}
	if req := minDevicesForProfile(metaProf); numDevs < req {
		return fmt.Errorf("btrfs mkfs: metadata profile %s requires at least %d devices (have %d)",
			BlockGroupFlagsString(metaProf), req, numDevs)
	}
	sysProf := metaProf
	if sysProf == BlockGroupRAID0 || sysProf == BlockGroupRAID10 {
		if numDevs >= 2 {
			sysProf = BlockGroupRAID1
		} else {
			sysProf = 0
		}
	}
	if opts.RaidStripeTree && (IsRaid56Profile(dataProf) || IsRaid56Profile(metaProf) || IsRaid56Profile(sysProf)) {
		return fmt.Errorf("%w: btrfs mkfs: RAID5/6 cannot be combined with raid-stripe-tree", ErrUnsupported)
	}

	const oneMiB uint64 = 1024 * 1024
	const minDevBytes uint64 = 16 * oneMiB
	devTotals := make([]uint64, numDevs)
	devCursors := make([]uint64, numDevs)
	for i, raw := range devSizes {
		sz := (raw / oneMiB) * oneMiB
		if sz < minDevBytes {
			return fmt.Errorf("btrfs mkfs: device[%d] too small (%d bytes; minimum 16 MiB)", i, raw)
		}
		devTotals[i] = sz
		devCursors[i] = oneMiB
	}

	simAlloc := func(profile, desiredStripe uint64) error {
		order := make([]int, numDevs)
		for i := range order {
			order[i] = i
		}
		sort.Slice(order, func(a, b int) bool {
			remA := devTotals[order[a]] - devCursors[order[a]]
			remB := devTotals[order[b]] - devCursors[order[b]]
			if remA != remB {
				return remA > remB
			}
			return order[a] < order[b]
		})
		switch profile {
		case 0:
			idx := order[0]
			rem := devTotals[idx] - devCursors[idx]
			if rem < oneMiB {
				return fmt.Errorf("%w: no space for SINGLE chunk", ErrNoSpace)
			}
			devCursors[idx] += min(desiredStripe, (rem/oneMiB)*oneMiB)
		case BlockGroupDUP:
			idx := order[0]
			rem := devTotals[idx] - devCursors[idx]
			half := ((rem / 2) / oneMiB) * oneMiB
			if half < oneMiB {
				return fmt.Errorf("%w: no space for DUP chunk", ErrNoSpace)
			}
			devCursors[idx] += 2 * min(desiredStripe, half)
		case BlockGroupRAID0:
			stripeSize := desiredStripe
			for _, idx := range order {
				rem := ((devTotals[idx] - devCursors[idx]) / oneMiB) * oneMiB
				if rem < oneMiB {
					return fmt.Errorf("%w: insufficient space for RAID0 on device %d", ErrNoSpace, idx+1)
				}
				if rem < stripeSize {
					stripeSize = rem
				}
			}
			for _, idx := range order {
				devCursors[idx] += stripeSize
			}
		case BlockGroupRAID1, BlockGroupRAID1C3, BlockGroupRAID1C4:
			copies := 2
			if profile == BlockGroupRAID1C3 {
				copies = 3
			} else if profile == BlockGroupRAID1C4 {
				copies = 4
			}
			if numDevs < copies {
				return fmt.Errorf("%w: need %d devices for %s", ErrNoSpace, copies, BlockGroupFlagsString(profile))
			}
			stripeSize := desiredStripe
			for _, idx := range order[:copies] {
				rem := ((devTotals[idx] - devCursors[idx]) / oneMiB) * oneMiB
				if rem < oneMiB {
					return fmt.Errorf("%w: insufficient space for %s", ErrNoSpace, BlockGroupFlagsString(profile))
				}
				if rem < stripeSize {
					stripeSize = rem
				}
			}
			for _, idx := range order[:copies] {
				devCursors[idx] += stripeSize
			}
		case BlockGroupRAID10:
			usableCount := (numDevs / 2) * 2
			if usableCount < 4 {
				return fmt.Errorf("%w: RAID10 requires at least 4 devices", ErrNoSpace)
			}
			stripeSize := desiredStripe
			for _, idx := range order[:usableCount] {
				rem := ((devTotals[idx] - devCursors[idx]) / oneMiB) * oneMiB
				if rem < oneMiB {
					return fmt.Errorf("%w: insufficient space for RAID10", ErrNoSpace)
				}
				if rem < stripeSize {
					stripeSize = rem
				}
			}
			for _, idx := range order[:usableCount] {
				devCursors[idx] += stripeSize
			}
		case BlockGroupRAID5, BlockGroupRAID6:
			nrParity := Raid56ParityCount(profile)
			minDevs := nrParity + 1
			if numDevs < minDevs {
				return fmt.Errorf("%w: %s requires at least %d devices", ErrNoSpace, BlockGroupFlagsString(profile), minDevs)
			}
			usableCount := numDevs
			if nrParity == 2 && usableCount-nrParity > raid6MaxData {
				usableCount = raid6MaxData + nrParity
			}
			stripeSize := desiredStripe
			for _, idx := range order[:usableCount] {
				rem := ((devTotals[idx] - devCursors[idx]) / oneMiB) * oneMiB
				if rem < oneMiB {
					return fmt.Errorf("%w: insufficient space for %s", ErrNoSpace, BlockGroupFlagsString(profile))
				}
				if rem < stripeSize {
					stripeSize = rem
				}
			}
			for _, idx := range order[:usableCount] {
				devCursors[idx] += stripeSize
			}
		default:
			return fmt.Errorf("%w: unsupported profile %s", ErrUnsupported, BlockGroupFlagsString(profile))
		}
		return nil
	}

	minCap := devTotals[0]
	for _, s := range devTotals[1:] {
		if s < minCap {
			minCap = s
		}
	}
	sysDesired := uint64(4 * oneMiB)
	if minCap >= 128*oneMiB {
		sysDesired = 8 * oneMiB
	}
	metaDesired := clampMiB(minCap/8, 4*oneMiB, 32*oneMiB)
	dataDesired := clampMiB(minCap/4, 8*oneMiB, 64*oneMiB)

	if err := simAlloc(sysProf, sysDesired); err != nil {
		return err
	}
	if opts.MixedBG {
		mixedDesired := clampMiB(minCap/3, 8*oneMiB, 32*oneMiB)
		return simAlloc(dataProf, mixedDesired)
	}
	if err := simAlloc(metaProf, metaDesired); err != nil {
		return err
	}
	return simAlloc(dataProf, dataDesired)
}

// PrepareAndFormatPathsWithOptions is like PrepareAndFormatPaths with explicit VHDX open options.
// Performs complete read-only preflight validation (options, existing filesystem checks, and chunk layout)
// before creating, truncating, or modifying any target file or block device. Newly created files are
// staged in same-directory temporary files and published atomically only after Format succeeds.
func PrepareAndFormatPathsWithOptions(paths []string, sizeBytes uint64, useVHDX, vhdxFixed, force bool, opts MkfsOptions, vhdxOpts vhdx.OpenOptions) (MkfsReport, error) {
	if len(paths) == 0 {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: at least one device path is required")
	}
	const oneMiB = 1024 * 1024
	if sizeBytes > 0 && sizeBytes%oneMiB != 0 {
		sizeBytes = ((sizeBytes + oneMiB - 1) / oneMiB) * oneMiB
	}

	type targetPlan struct {
		finalPath string
		workPath  string
		isRaw     bool
		isVHDX    bool
		exists    bool
		staged    bool
		targetSz  uint64
	}
	plans := make([]targetPlan, len(paths))
	plannedSizes := make([]uint64, len(paths))

	// Phase 1: Pure read-only preflight inspection of every target path (zero disk writes/truncations).
	for i, p := range paths {
		isRaw := strings.HasPrefix(p, `\\.\`) || strings.HasPrefix(p, `\\?\`)
		isVHDX := useVHDX || vhdxFixed || vhdx.IsVHDXPath(p)
		pl := targetPlan{finalPath: p, workPath: p, isRaw: isRaw, isVHDX: isVHDX}

		if isRaw {
			probe, err := blockdev.Open(p, true)
			if err != nil {
				return MkfsReport{}, err
			}
			devSz := uint64(probe.Size())
			if !force {
				if _, sbErr := readBestSuperblock(probe); sbErr == nil {
					_ = probe.Close()
					return MkfsReport{}, fmt.Errorf("btrfs mkfs: %q already contains a Btrfs filesystem (pass -force to overwrite)", p)
				}
			}
			_ = probe.Close()
			pl.exists = true
			pl.targetSz = devSz
			plans[i] = pl
			plannedSizes[i] = devSz
			continue
		}

		st, statErr := os.Stat(p)
		exists := statErr == nil
		pl.exists = exists

		if isVHDX {
			if exists && !force {
				if sizeBytes > 0 {
					return MkfsReport{}, fmt.Errorf("btrfs mkfs: %q already exists (pass -force to overwrite)", p)
				}
				if probe, err := vhdx.OpenDevice(p, true); err == nil {
					_, sbErr := readBestSuperblock(probe)
					_ = probe.Close()
					if sbErr == nil {
						return MkfsReport{}, fmt.Errorf("btrfs mkfs: %q already contains a Btrfs filesystem (pass -force to overwrite)", p)
					}
				}
			}
			if !exists || sizeBytes > 0 {
				if sizeBytes == 0 {
					return MkfsReport{}, fmt.Errorf("btrfs mkfs: -size is required to create new VHDX %q", p)
				}
				pl.targetSz = sizeBytes
				if !exists {
					pl.staged = true
				}
			} else {
				probe, err := vhdx.OpenDevice(p, true)
				if err != nil {
					return MkfsReport{}, err
				}
				pl.targetSz = uint64(probe.Size())
				_ = probe.Close()
			}
		} else {
			if exists {
				if !force && st.Size() > 0 {
					if probe, err := blockdev.Open(p, true); err == nil {
						_, sbErr := readBestSuperblock(probe)
						_ = probe.Close()
						if sbErr == nil {
							return MkfsReport{}, fmt.Errorf("btrfs mkfs: %q already contains a Btrfs filesystem (pass -force to overwrite)", p)
						}
					}
				}
				if sizeBytes > 0 {
					pl.targetSz = sizeBytes
				} else {
					pl.targetSz = uint64(st.Size())
				}
			} else {
				if sizeBytes == 0 {
					return MkfsReport{}, fmt.Errorf("btrfs mkfs: -size is required to create new image %q", p)
				}
				pl.targetSz = sizeBytes
				pl.staged = true
			}
		}
		plans[i] = pl
		plannedSizes[i] = pl.targetSz
	}

	// Validate ALL options, profiles, and full initial chunk layout BEFORE touching disk!
	if err := preflightMkfs(plannedSizes, opts); err != nil {
		return MkfsReport{}, err
	}

	// Phase 2: Open/create backing devices (staging newly created files into same-directory temps).
	var devs []blockdev.Device
	var tempFiles []string
	cleanupOnErr := func() {
		for _, d := range devs {
			if d != nil {
				_ = d.Close()
			}
		}
		for _, tf := range tempFiles {
			_ = os.Remove(tf)
		}
	}

	pid := os.Getpid()
	for i := range plans {
		pl := &plans[i]
		if pl.isRaw {
			d, err := blockdev.Open(pl.finalPath, false)
			if err != nil {
				cleanupOnErr()
				return MkfsReport{}, err
			}
			devs = append(devs, d)
			continue
		}

		if parentDir := filepath.Dir(pl.finalPath); parentDir != "" && parentDir != "." {
			if err := os.MkdirAll(parentDir, 0o755); err != nil {
				cleanupOnErr()
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: create parent dir %q: %w", parentDir, err)
			}
		}

		if pl.staged {
			suffix := ".mkfs.tmp"
			if pl.isVHDX {
				suffix = ".mkfs.tmp.vhdx"
			}
			pl.workPath = fmt.Sprintf("%s.%d.%d%s", pl.finalPath, pid, i, suffix)
			tempFiles = append(tempFiles, pl.workPath)
		}

		if pl.isVHDX {
			if !pl.exists || sizeBytes > 0 {
				if err := vhdx.Create(pl.workPath, pl.targetSz, vhdxFixed, force || pl.staged); err != nil {
					cleanupOnErr()
					return MkfsReport{}, err
				}
			}
			d, err := vhdx.OpenDeviceWithOptions(pl.workPath, false, vhdxOpts)
			if err != nil {
				cleanupOnErr()
				return MkfsReport{}, err
			}
			devs = append(devs, d)
			continue
		}

		if !pl.exists || sizeBytes > 0 {
			flags := os.O_RDWR | os.O_CREATE | os.O_TRUNC
			f, err := os.OpenFile(pl.workPath, flags, 0o644)
			if err != nil {
				cleanupOnErr()
				return MkfsReport{}, err
			}
			if err := f.Truncate(int64(pl.targetSz)); err != nil {
				_ = f.Close()
				cleanupOnErr()
				return MkfsReport{}, err
			}
			if err := f.Close(); err != nil {
				cleanupOnErr()
				return MkfsReport{}, err
			}
		}
		d, err := blockdev.Open(pl.workPath, false)
		if err != nil {
			cleanupOnErr()
			return MkfsReport{}, err
		}
		devs = append(devs, d)
	}

	rep, err := Format(devs, opts)
	if err != nil {
		cleanupOnErr()
		return MkfsReport{}, err
	}

	// Close all devices before publishing staged temp files.
	for _, d := range devs {
		if d != nil {
			if cerr := d.Close(); cerr != nil && err == nil {
				err = cerr
			}
		}
	}
	devs = nil
	if err != nil {
		cleanupOnErr()
		return MkfsReport{}, err
	}

	for _, pl := range plans {
		if pl.staged {
			if rerr := os.Rename(pl.workPath, pl.finalPath); rerr != nil {
				cleanupOnErr()
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: publish staged image %q: %w", pl.finalPath, rerr)
			}
		}
	}
	return rep, nil
}

// Format formats the provided writable block devices into a fresh Btrfs filesystem
// fully compatible with Linux 6.x btrfs.ko and btrfs-progs.
func Format(devs []blockdev.Device, opts MkfsOptions) (MkfsReport, error) {
	if len(devs) == 0 {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: no devices provided")
	}
	for i, d := range devs {
		if d == nil {
			return MkfsReport{}, fmt.Errorf("btrfs mkfs: device[%d] is nil", i)
		}
		if d.ReadOnly() {
			return MkfsReport{}, fmt.Errorf("btrfs mkfs: device[%d] is read-only", i)
		}
	}

	if _, err := CsumSize(opts.CsumType); err != nil {
		return MkfsReport{}, err
	}
	if opts.SectorSize == 0 {
		opts.SectorSize = 4096
	}
	if opts.SectorSize < 4096 || opts.SectorSize > 65536 || (opts.SectorSize&(opts.SectorSize-1)) != 0 {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: unsupported sector size %d (must be power of 2 in 4096..65536, e.g. 4096, 16384, 65536)", opts.SectorSize)
	}
	if opts.NodeSize == 0 {
		opts.NodeSize = max(uint32(16384), opts.SectorSize)
	}
	if opts.MixedBG {
		opts.NodeSize = opts.SectorSize
	}
	if opts.NodeSize < 4096 || opts.NodeSize > 65536 || (opts.NodeSize&(opts.NodeSize-1)) != 0 {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: invalid nodesize %d (must be power of 2 in 4096..65536)", opts.NodeSize)
	}
	if opts.NodeSize < opts.SectorSize {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: nodesize %d must be >= sectorsize %d", opts.NodeSize, opts.SectorSize)
	}
	if len(opts.Label) > 255 {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: label exceeds 255 bytes")
	}

	numDevs := len(devs)

	// Detect Zoned devices: Host-Managed devices automatically require INCOMPAT_ZONED.
	var (
		zonedMode bool = opts.Zoned
		zoneSize  uint64
		zonedDevs []blockdev.ZonedDevice
	)
	for i, d := range devs {
		zd, ok := blockdev.AsZoned(d)
		if ok {
			if zd.ZonedInfo().Model == blockdev.ZonedModelHostManaged {
				zonedMode = true
			}
			zonedDevs = append(zonedDevs, zd)
		} else if zonedMode {
			return MkfsReport{}, fmt.Errorf("%w: zoned mkfs requires device[%d] to implement ZonedDevice (use -zoned-emu or a ZBC device)", ErrUnsupported, i)
		}
	}
	if zonedMode {
		if len(zonedDevs) != numDevs {
			return MkfsReport{}, fmt.Errorf("%w: zoned mkfs requires all %d devices to be ZonedDevices (got %d)", ErrUnsupported, numDevs, len(zonedDevs))
		}
		if opts.MixedBG {
			return MkfsReport{}, fmt.Errorf("%w: zoned mode does not support mixed-bg", ErrUnsupported)
		}
		for _, zd := range zonedDevs {
			zs := zd.ZonedInfo().ZoneSize
			if err := validateZonedZoneSize(zs); err != nil {
				return MkfsReport{}, err
			}
			if zoneSize == 0 {
				zoneSize = zs
			} else if zs != zoneSize {
				return MkfsReport{}, fmt.Errorf("%w: unequal zoned device zone sizes (%d vs %d)", ErrUnsupported, zs, zoneSize)
			}
		}
	}

	// Resolve default profiles matching Linux mkfs.btrfs conventions.
	dataProf := opts.DataProfile
	metaProf := opts.MetadataProfile
	if !opts.HasDataProfile {
		if numDevs == 1 || opts.MixedBG || (zonedMode && !opts.RaidStripeTree) {
			dataProf = 0 // SINGLE
		} else {
			dataProf = BlockGroupRAID0
		}
	}
	if !opts.HasMetadataProfile {
		if opts.MixedBG {
			metaProf = dataProf
		} else if numDevs == 1 {
			metaProf = BlockGroupDUP
		} else {
			metaProf = BlockGroupRAID1
		}
	}
	if opts.MixedBG {
		if opts.HasDataProfile && opts.HasMetadataProfile && dataProf != metaProf {
			return MkfsReport{}, fmt.Errorf("btrfs mkfs: mixed-bg requires matching data and metadata profiles (%s vs %s)",
				BlockGroupFlagsString(dataProf), BlockGroupFlagsString(metaProf))
		}
		if opts.HasMetadataProfile && !opts.HasDataProfile {
			dataProf = metaProf
		} else {
			metaProf = dataProf
		}
	}

	if req := minDevicesForProfile(dataProf); numDevs < req {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: data profile %s requires at least %d devices (have %d)",
			BlockGroupFlagsString(dataProf), req, numDevs)
	}
	if req := minDevicesForProfile(metaProf); numDevs < req {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: metadata profile %s requires at least %d devices (have %d)",
			BlockGroupFlagsString(metaProf), req, numDevs)
	}

	sysProf := metaProf
	if sysProf == BlockGroupRAID0 || sysProf == BlockGroupRAID10 {
		if numDevs >= 2 {
			sysProf = BlockGroupRAID1
		} else {
			sysProf = 0
		}
	}
	if opts.RaidStripeTree && (IsRaid56Profile(dataProf) || IsRaid56Profile(metaProf) || IsRaid56Profile(sysProf)) {
		return MkfsReport{}, fmt.Errorf("%w: btrfs mkfs: RAID5/6 cannot be combined with raid-stripe-tree", ErrUnsupported)
	}
	if zonedMode {
		for _, chk := range []struct {
			label string
			flags uint64
		}{
			{"system", BlockGroupSystem | sysProf},
			{"metadata", BlockGroupMetadata | metaProf},
			{"data", BlockGroupData | dataProf},
		} {
			if !ZonedProfileSupported(chk.flags, opts.RaidStripeTree) {
				return MkfsReport{}, fmt.Errorf("%w: zoned mkfs does not support %s profile %s (non-SINGLE data requires raid-stripe-tree)",
					ErrUnsupported, chk.label, BlockGroupFlagsString(chk.flags))
			}
		}
	}

	const oneMiB uint64 = 1024 * 1024
	const minDevBytes uint64 = 16 * oneMiB

	devTotals := make([]uint64, numDevs)
	var totalBytes uint64
	for i, d := range devs {
		sz := uint64(d.Size())
		sz = (sz / oneMiB) * oneMiB
		if sz < minDevBytes {
			return MkfsReport{}, fmt.Errorf("btrfs mkfs: device[%d] too small (%d bytes; minimum 16 MiB)", i, d.Size())
		}
		devTotals[i] = sz
		totalBytes += sz
	}

	fsid, err := NewRandomUUID()
	if err != nil {
		return MkfsReport{}, err
	}
	chunkTreeUUID, err := NewRandomUUID()
	if err != nil {
		return MkfsReport{}, err
	}
	fsSubvolUUID, err := NewRandomUUID()
	if err != nil {
		return MkfsReport{}, err
	}

	// Build DeviceItems & DeviceSet for writing.
	ds := &DeviceSet{
		fsid:    fsid,
		members: make(map[uint64]*DeviceMember, numDevs),
		order:   make([]uint64, numDevs),
	}
	devCursors := make([]uint64, numDevs)
	for i, d := range devs {
		devUUID, err := NewRandomUUID()
		if err != nil {
			return MkfsReport{}, err
		}
		devID := uint64(i + 1)
		di := DevItem{
			DevID:      devID,
			TotalBytes: devTotals[i],
			BytesUsed:  0,
			IOAlign:    opts.SectorSize,
			IOWidth:    opts.SectorSize,
			SectorSize: opts.SectorSize,
			UUID:       devUUID,
			FSID:       fsid,
		}
		ds.members[devID] = &DeviceMember{Dev: d, DevItem: di}
		ds.order[i] = devID
		devCursors[i] = oneMiB // reserve [0, 1 MiB) on every device
	}
	if numDevs == 1 {
		ds.singleDevID = 1
		ds.singleDev = devs[0]
	}

	cm := NewChunkMap(0)
	var allChunks []ChunkItem
	var allDevExtents []struct {
		devID  uint64
		offset uint64
		de     DevExtent
	}
	nextLogical := oneMiB
	var zonedFree [][]uint64 // per-device list of eligible free zone start offsets when zonedMode
	if zonedMode {
		nextLogical = 2 * zoneSize
		zonedFree = make([][]uint64, numDevs)
		for i, zd := range zonedDevs {
			zinfo := zd.ZonedInfo()
			allZ, err := zd.ReportZones(0, zinfo.NumZones)
			if err != nil {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: report zones on device[%d]: %w", i, err)
			}
			for _, z := range allZ {
				if z.Length != zoneSize || z.Start%zoneSize != 0 {
					continue
				}
				if IsReservedZonedZone(z.Start, zoneSize) {
					continue
				}
				if z.Condition == blockdev.ZoneCondReadOnly || z.Condition == blockdev.ZoneCondOffline {
					continue
				}
				zonedFree[i] = append(zonedFree[i], z.Start)
			}
		}
	}

	allocInitialChunk := func(kind, profile, desiredStripe uint64) (ChunkItem, error) {
		var stripes []Stripe
		var stripeSize uint64
		var logicalLen uint64
		var subStripes uint16 = 1

		if zonedMode {
			stripeSize = zoneSize
			order := make([]int, numDevs)
			for i := range order {
				order[i] = i
			}
			sort.Slice(order, func(a, b int) bool {
				la, lb := len(zonedFree[order[a]]), len(zonedFree[order[b]])
				if la != lb {
					return la > lb
				}
				return order[a] < order[b]
			})
			popZone := func(devIdx int) (uint64, error) {
				if len(zonedFree[devIdx]) == 0 {
					return 0, fmt.Errorf("%w: zoned mkfs ran out of allocatable zones on device[%d]", ErrNoSpace, devIdx)
				}
				off := zonedFree[devIdx][0]
				zonedFree[devIdx] = zonedFree[devIdx][1:]
				return off, nil
			}
			switch profile {
			case 0: // SINGLE
				idx := order[0]
				off, err := popZone(idx)
				if err != nil {
					return ChunkItem{}, err
				}
				logicalLen = zoneSize
				m := ds.members[uint64(idx+1)]
				stripes = []Stripe{{DevID: m.DevItem.DevID, Offset: off, DevUUID: m.DevItem.UUID}}
			case BlockGroupDUP:
				idx := order[0]
				if len(zonedFree[idx]) < 2 {
					return ChunkItem{}, fmt.Errorf("%w: zoned mkfs needs 2 free zones for %s DUP chunk (have %d)", ErrNoSpace, BlockGroupFlagsString(kind), len(zonedFree[idx]))
				}
				off1, _ := popZone(idx)
				off2, _ := popZone(idx)
				logicalLen = zoneSize
				m := ds.members[uint64(idx+1)]
				stripes = []Stripe{
					{DevID: m.DevItem.DevID, Offset: off1, DevUUID: m.DevItem.UUID},
					{DevID: m.DevItem.DevID, Offset: off2, DevUUID: m.DevItem.UUID},
				}
			case BlockGroupRAID0:
				logicalLen = zoneSize * uint64(len(order))
				for _, idx := range order {
					off, err := popZone(idx)
					if err != nil {
						return ChunkItem{}, err
					}
					m := ds.members[uint64(idx+1)]
					stripes = append(stripes, Stripe{DevID: m.DevItem.DevID, Offset: off, DevUUID: m.DevItem.UUID})
				}
			case BlockGroupRAID1, BlockGroupRAID1C3, BlockGroupRAID1C4:
				need := 2
				if profile == BlockGroupRAID1C3 {
					need = 3
				} else if profile == BlockGroupRAID1C4 {
					need = 4
				}
				logicalLen = zoneSize
				for _, idx := range order[:need] {
					off, err := popZone(idx)
					if err != nil {
						return ChunkItem{}, err
					}
					m := ds.members[uint64(idx+1)]
					stripes = append(stripes, Stripe{DevID: m.DevItem.DevID, Offset: off, DevUUID: m.DevItem.UUID})
				}
			case BlockGroupRAID10:
				cnt := numDevs - (numDevs % 2)
				subStripes = 2
				logicalLen = zoneSize * uint64(cnt/2)
				for _, idx := range order[:cnt] {
					off, err := popZone(idx)
					if err != nil {
						return ChunkItem{}, err
					}
					m := ds.members[uint64(idx+1)]
					stripes = append(stripes, Stripe{DevID: m.DevItem.DevID, Offset: off, DevUUID: m.DevItem.UUID})
				}
			default:
				return ChunkItem{}, fmt.Errorf("%w: zoned mkfs unsupported profile %s", ErrUnsupportedProfile, BlockGroupFlagsString(profile))
			}

			c := ChunkItem{
				Logical:    nextLogical,
				Length:     logicalLen,
				Owner:      ExtentTreeObjectID,
				StripeLen:  65536,
				Type:       kind | profile,
				IOAlign:    65536,
				IOWidth:    65536,
				SectorSize: opts.SectorSize,
				NumStripes: uint16(len(stripes)),
				SubStripes: subStripes,
				Stripes:    stripes,
			}
			nextLogical = alignUp(nextLogical+logicalLen, zoneSize)
			cm.Add(c)
			allChunks = append(allChunks, c)
			for _, s := range stripes {
				m := ds.members[s.DevID]
				m.DevItem.BytesUsed += stripeSize
				allDevExtents = append(allDevExtents, struct {
					devID  uint64
					offset uint64
					de     DevExtent
				}{
					devID:  s.DevID,
					offset: s.Offset,
					de: DevExtent{
						ChunkTree:     ChunkTreeObjectID,
						ChunkObjectID: FirstChunkTreeObjectID,
						ChunkOffset:   c.Logical,
						Length:        stripeSize,
						ChunkTreeUUID: chunkTreeUUID,
					},
				})
			}
			return c, nil
		}

		// Order device indices by largest remaining space descending, then index ascending.
		order := make([]int, numDevs)
		for i := range order {
			order[i] = i
		}
		sort.Slice(order, func(a, b int) bool {
			remA := devTotals[order[a]] - devCursors[order[a]]
			remB := devTotals[order[b]] - devCursors[order[b]]
			if remA != remB {
				return remA > remB
			}
			return order[a] < order[b]
		})

		switch profile {
		case 0: // SINGLE
			idx := order[0]
			rem := devTotals[idx] - devCursors[idx]
			if rem < oneMiB {
				return ChunkItem{}, fmt.Errorf("%w: no space for SINGLE chunk", ErrNoSpace)
			}
			stripeSize = min(desiredStripe, (rem/oneMiB)*oneMiB)
			logicalLen = stripeSize
			off := devCursors[idx]
			devCursors[idx] += stripeSize
			m := ds.members[uint64(idx+1)]
			stripes = []Stripe{{DevID: m.DevItem.DevID, Offset: off, DevUUID: m.DevItem.UUID}}

		case BlockGroupDUP:
			idx := order[0]
			rem := devTotals[idx] - devCursors[idx]
			half := ((rem / 2) / oneMiB) * oneMiB
			if half < oneMiB {
				return ChunkItem{}, fmt.Errorf("%w: no space for DUP chunk", ErrNoSpace)
			}
			stripeSize = min(desiredStripe, half)
			logicalLen = stripeSize
			off1 := devCursors[idx]
			off2 := off1 + stripeSize
			devCursors[idx] += 2 * stripeSize
			m := ds.members[uint64(idx+1)]
			stripes = []Stripe{
				{DevID: m.DevItem.DevID, Offset: off1, DevUUID: m.DevItem.UUID},
				{DevID: m.DevItem.DevID, Offset: off2, DevUUID: m.DevItem.UUID},
			}

		case BlockGroupRAID0:
			usable := order
			stripeSize = desiredStripe
			for _, idx := range usable {
				rem := ((devTotals[idx] - devCursors[idx]) / oneMiB) * oneMiB
				if rem < oneMiB {
					return ChunkItem{}, fmt.Errorf("%w: insufficient space for RAID0 on device %d", ErrNoSpace, idx+1)
				}
				if rem < stripeSize {
					stripeSize = rem
				}
			}
			logicalLen = stripeSize * uint64(len(usable))
			for _, idx := range usable {
				off := devCursors[idx]
				devCursors[idx] += stripeSize
				m := ds.members[uint64(idx+1)]
				stripes = append(stripes, Stripe{DevID: m.DevItem.DevID, Offset: off, DevUUID: m.DevItem.UUID})
			}

		case BlockGroupRAID1, BlockGroupRAID1C3, BlockGroupRAID1C4:
			need := 2
			if profile == BlockGroupRAID1C3 {
				need = 3
			} else if profile == BlockGroupRAID1C4 {
				need = 4
			}
			chosen := order[:need]
			stripeSize = desiredStripe
			for _, idx := range chosen {
				rem := ((devTotals[idx] - devCursors[idx]) / oneMiB) * oneMiB
				if rem < oneMiB {
					return ChunkItem{}, fmt.Errorf("%w: insufficient space for %s on device %d", ErrNoSpace, BlockGroupFlagsString(profile), idx+1)
				}
				if rem < stripeSize {
					stripeSize = rem
				}
			}
			logicalLen = stripeSize
			for _, idx := range chosen {
				off := devCursors[idx]
				devCursors[idx] += stripeSize
				m := ds.members[uint64(idx+1)]
				stripes = append(stripes, Stripe{DevID: m.DevItem.DevID, Offset: off, DevUUID: m.DevItem.UUID})
			}

		case BlockGroupRAID10:
			cnt := numDevs - (numDevs % 2)
			chosen := order[:cnt]
			stripeSize = desiredStripe
			for _, idx := range chosen {
				rem := ((devTotals[idx] - devCursors[idx]) / oneMiB) * oneMiB
				if rem < oneMiB {
					return ChunkItem{}, fmt.Errorf("%w: insufficient space for RAID10 on device %d", ErrNoSpace, idx+1)
				}
				if rem < stripeSize {
					stripeSize = rem
				}
			}
			subStripes = 2
			logicalLen = stripeSize * uint64(cnt/2)
			for _, idx := range chosen {
				off := devCursors[idx]
				devCursors[idx] += stripeSize
				m := ds.members[uint64(idx+1)]
				stripes = append(stripes, Stripe{DevID: m.DevItem.DevID, Offset: off, DevUUID: m.DevItem.UUID})
			}

		case BlockGroupRAID5, BlockGroupRAID6:
			nrParity := Raid56ParityCount(profile)
			cnt := numDevs
			if nrParity == 2 && cnt-nrParity > raid6MaxData {
				cnt = raid6MaxData + nrParity
			}
			chosen := order[:cnt]
			stripeSize = desiredStripe
			for _, idx := range chosen {
				rem := ((devTotals[idx] - devCursors[idx]) / oneMiB) * oneMiB
				if rem < oneMiB {
					return ChunkItem{}, fmt.Errorf("%w: insufficient space for %s on device %d", ErrNoSpace, BlockGroupFlagsString(profile), idx+1)
				}
				if rem < stripeSize {
					stripeSize = rem
				}
			}
			subStripes = 1
			logicalLen = stripeSize * uint64(cnt-nrParity)
			for _, idx := range chosen {
				off := devCursors[idx]
				devCursors[idx] += stripeSize
				m := ds.members[uint64(idx+1)]
				stripes = append(stripes, Stripe{DevID: m.DevItem.DevID, Offset: off, DevUUID: m.DevItem.UUID})
			}

		default:
			return ChunkItem{}, fmt.Errorf("%w: %s", ErrUnsupportedProfile, BlockGroupFlagsString(profile))
		}

		c := ChunkItem{
			Logical:    nextLogical,
			Length:     logicalLen,
			Owner:      ExtentTreeObjectID,
			StripeLen:  65536,
			Type:       kind | profile,
			IOAlign:    65536,
			IOWidth:    65536,
			SectorSize: opts.SectorSize,
			NumStripes: uint16(len(stripes)),
			SubStripes: subStripes,
			Stripes:    stripes,
		}
		nextLogical = alignUp(nextLogical+logicalLen, oneMiB)
		cm.Add(c)
		allChunks = append(allChunks, c)
		for _, s := range stripes {
			m := ds.members[s.DevID]
			m.DevItem.BytesUsed += stripeSize
			allDevExtents = append(allDevExtents, struct {
				devID  uint64
				offset uint64
				de     DevExtent
			}{
				devID:  s.DevID,
				offset: s.Offset,
				de: DevExtent{
					ChunkTree:     ChunkTreeObjectID,
					ChunkObjectID: FirstChunkTreeObjectID,
					ChunkOffset:   c.Logical,
					Length:        stripeSize,
					ChunkTreeUUID: chunkTreeUUID,
				},
			})
		}
		return c, nil
	}

	// Pick sensible initial chunk sizes scaled to smallest device capacity (leaving room for dynamic growth/balance).
	minCap := devTotals[0]
	for _, s := range devTotals[1:] {
		if s < minCap {
			minCap = s
		}
	}
	sysDesired := uint64(4 * oneMiB)
	if minCap >= 128*oneMiB {
		sysDesired = 8 * oneMiB
	}
	metaDesired := clampMiB(minCap/8, 4*oneMiB, 32*oneMiB)
	dataDesired := clampMiB(minCap/4, 8*oneMiB, 64*oneMiB)

	sysChunk, err := allocInitialChunk(BlockGroupSystem, sysProf, sysDesired)
	if err != nil {
		return MkfsReport{}, err
	}
	var metaChunk, dataChunk ChunkItem
	if opts.MixedBG {
		mixedDesired := clampMiB(minCap/3, 8*oneMiB, 32*oneMiB)
		metaChunk, err = allocInitialChunk(BlockGroupData|BlockGroupMetadata, dataProf, mixedDesired)
		if err != nil {
			return MkfsReport{}, err
		}
		dataChunk = metaChunk
	} else {
		metaChunk, err = allocInitialChunk(BlockGroupMetadata, metaProf, metaDesired)
		if err != nil {
			return MkfsReport{}, err
		}
		dataChunk, err = allocInitialChunk(BlockGroupData, dataProf, dataDesired)
		if err != nil {
			return MkfsReport{}, err
		}
	}

	// Track allocated tree blocks per block group so EXTENT_TREE, BLOCK_GROUP_ITEM, and FREE_SPACE_TREE match 100%.
	const initGen uint64 = 6
	nodeSize := uint64(opts.NodeSize)
	now := TimespecFromTime(time.Now().UTC())

	overlapsAnySB := func(logical, length uint64) bool {
		if c, err := cm.FindChunk(logical, length); err == nil && IsRaid56Profile(c.Type) {
			return Raid56FullStripeOverlapsSuperblock(c, logical, length)
		}
		segs, err := cm.MapSegments(logical, length)
		if err != nil {
			return true
		}
		for _, seg := range segs {
			for _, tgt := range seg.Targets {
				pStart := tgt.Offset
				pEnd := tgt.Offset + int64(seg.Length)
				for _, sbOff := range SuperblockOffsets {
					if pStart < sbOff+SuperblockSize && pEnd > sbOff {
						return true
					}
				}
			}
		}
		return false
	}

	bgAlloc := make(map[uint64][]interval, len(allChunks))
	bgCursor := make(map[uint64]uint64, len(allChunks))
	for _, c := range allChunks {
		bgCursor[c.Logical] = c.Logical
	}

	type allocTreeSpec struct {
		owner  uint64
		bytenr uint64
		node   *TreeNode
	}
	var allTreeNodes []*allocTreeSpec

	allocLeafInChunk := func(c ChunkItem, owner uint64) *allocTreeSpec {
		cur := alignUp(bgCursor[c.Logical], nodeSize)
		for overlapsAnySB(cur, nodeSize) {
			cur = alignUp(cur+SuperblockSize, nodeSize)
		}
		bgCursor[c.Logical] = cur + nodeSize
		bgAlloc[c.Logical] = insertInterval(bgAlloc[c.Logical], interval{start: cur, end: cur + nodeSize})
		n := &TreeNode{
			Header: Header{
				FSID:          fsid,
				Bytenr:        cur,
				Flags:         HeaderFlagWritten | HeaderBackrefRev1,
				ChunkTreeUUID: chunkTreeUUID,
				Generation:    initGen,
				Owner:         owner,
				Level:         0,
			},
		}
		sp := &allocTreeSpec{owner: owner, bytenr: cur, node: n}
		allTreeNodes = append(allTreeNodes, sp)
		return sp
	}

	// Allocate all initial tree root leaves.
	chunkSpec := allocLeafInChunk(sysChunk, ChunkTreeObjectID)
	rootSpec := allocLeafInChunk(metaChunk, RootTreeObjectID)
	extentSpec := allocLeafInChunk(metaChunk, ExtentTreeObjectID)
	devSpec := allocLeafInChunk(metaChunk, DevTreeObjectID)
	fsSpec := allocLeafInChunk(metaChunk, FSTreeObjectID)
	csumSpec := allocLeafInChunk(metaChunk, CsumTreeObjectID)
	uuidSpec := allocLeafInChunk(metaChunk, UUIDTreeObjectID)
	dataRelocSpec := allocLeafInChunk(metaChunk, DataRelocTreeObjectID)

	var fstSpec *allocTreeSpec
	if opts.FreeSpaceTree {
		fstSpec = allocLeafInChunk(metaChunk, FreeSpaceTreeObjectID)
	}
	var bgtSpec *allocTreeSpec
	if opts.BlockGroupTree {
		bgtSpec = allocLeafInChunk(metaChunk, BlockGroupTreeObjectID)
	}
	var quotaSpec *allocTreeSpec
	if opts.SimpleQuota {
		quotaSpec = allocLeafInChunk(metaChunk, QuotaTreeObjectID)
	}
	var rstSpec *allocTreeSpec
	if opts.RaidStripeTree {
		rstSpec = allocLeafInChunk(metaChunk, RaidStripeTreeObjectID)
	}

	// 1. Populate CHUNK_TREE (DEV_ITEMs + CHUNK_ITEMs).
	for _, id := range ds.order {
		buf := make([]byte, DevItemSize)
		PutDevItem(buf, ds.members[id].DevItem)
		chunkSpec.node.Items = append(chunkSpec.node.Items, LeafItem{
			Key:  DiskKey{ObjectID: DevItemsObjectID, Type: DevItemKey, Offset: id},
			Data: buf,
		})
	}
	for _, c := range allChunks {
		chunkSpec.node.Items = append(chunkSpec.node.Items, LeafItem{
			Key:  DiskKey{ObjectID: FirstChunkTreeObjectID, Type: ChunkItemKey, Offset: c.Logical},
			Data: MarshalChunkItem(c),
		})
	}

	// 2. Populate DEV_TREE (all DEV_EXTENTs).
	for _, de := range allDevExtents {
		devSpec.node.Items = append(devSpec.node.Items, LeafItem{
			Key:  DiskKey{ObjectID: de.devID, Type: DevExtentKey, Offset: de.offset},
			Data: MarshalDevExtent(de.de),
		})
	}

	// 3. Populate FS_TREE (root inode 256 + ".." INODE_REF).
	fsRootInode := InodeItem{
		Generation: initGen,
		TransID:    0,
		Size:       0,
		NBytes:     nodeSize,
		NLink:      1,
		Mode:       ModeDir | 0o755,
		ATime:      now,
		CTime:      now,
		MTime:      now,
		OTime:      now,
	}
	fsSpec.node.Items = append(fsSpec.node.Items,
		LeafItem{Key: DiskKey{ObjectID: FirstFreeObjectID, Type: InodeItemKey, Offset: 0}, Data: MarshalInodeItem(fsRootInode)},
		LeafItem{Key: DiskKey{ObjectID: FirstFreeObjectID, Type: InodeRefKey, Offset: FirstFreeObjectID}, Data: MarshalInodeRefs([]InodeRef{{Index: 0, Name: ".."}})},
	)

	// 4. Populate DATA_RELOC_TREE (empty root dir 256).
	relocInode := InodeItem{
		Generation: initGen,
		NLink:      1,
		Mode:       ModeDir | 0o755,
		ATime:      now,
		CTime:      now,
		MTime:      now,
	}
	dataRelocSpec.node.Items = append(dataRelocSpec.node.Items,
		LeafItem{Key: DiskKey{ObjectID: FirstFreeObjectID, Type: InodeItemKey, Offset: 0}, Data: MarshalInodeItem(relocInode)},
		LeafItem{Key: DiskKey{ObjectID: FirstFreeObjectID, Type: InodeRefKey, Offset: FirstFreeObjectID}, Data: MarshalInodeRefs([]InodeRef{{Index: 0, Name: ".."}})},
	)

	// 5. Populate UUID_TREE (FS_TREE subvol UUID -> 5).
	var sv5Val [8]byte
	binary.LittleEndian.PutUint64(sv5Val[:], FSTreeObjectID)
	uuidSpec.node.Items = append(uuidSpec.node.Items, LeafItem{
		Key:  UUIDKey(fsSubvolUUID),
		Data: sv5Val[:],
	})

	// 6. Populate QUOTA_TREE (if SimpleQuota).
	if quotaSpec != nil {
		st := QgroupStatus{
			Version:    1,
			Generation: initGen,
			Flags:      QgroupStatusFlagOn | QgroupStatusFlagSimpleMode,
			Rescan:     0,
			EnableGen:  initGen,
		}
		info5 := QgroupInfo{
			Generation:           initGen,
			Referenced:           nodeSize,
			ReferencedCompressed: nodeSize,
			Exclusive:            nodeSize,
			ExclusiveCompressed:  nodeSize,
		}
		quotaSpec.node.Items = append(quotaSpec.node.Items,
			LeafItem{Key: DiskKey{ObjectID: 0, Type: QgroupStatusKey, Offset: 0}, Data: MarshalQgroupStatus(st)},
			LeafItem{Key: DiskKey{ObjectID: 0, Type: QgroupInfoKey, Offset: FSTreeObjectID}, Data: MarshalQgroupInfo(info5)},
			LeafItem{Key: DiskKey{ObjectID: 0, Type: QgroupLimitKey, Offset: FSTreeObjectID}, Data: MarshalQgroupLimit(QgroupLimit{})},
		)
	}

	// 7. Populate FREE_SPACE_TREE (if FreeSpaceTree).
	if fstSpec != nil {
		for _, c := range allChunks {
			bg := &bgState{
				item:      BlockGroupItem{Start: c.Logical, Length: c.Length},
				allocated: bgAlloc[c.Logical],
			}
			freeIvs := freeSpaceIntervals(bg)
			fstSpec.node.Items = append(fstSpec.node.Items, LeafItem{
				Key:  DiskKey{ObjectID: c.Logical, Type: FreeSpaceInfoKey, Offset: c.Length},
				Data: MarshalFreeSpaceInfo(FreeSpaceInfo{ExtentCount: uint32(len(freeIvs)), Flags: 0}),
			})
			for _, iv := range freeIvs {
				fstSpec.node.Items = append(fstSpec.node.Items, LeafItem{
					Key:  DiskKey{ObjectID: iv.start, Type: FreeSpaceExtentKey, Offset: iv.end - iv.start},
					Data: nil,
				})
			}
		}
	}

	// 8. Populate ROOT_TREE.
	makeSysRootItem := func(bytenr, rootDirID uint64, uuid [16]byte, withTimes bool) RootItem {
		ri := RootItem{
			Inode: InodeItem{
				Generation: 1,
				Size:       3,
				NBytes:     nodeSize,
				NLink:      1,
				Mode:       ModeDir | 0o755,
			},
			Generation:   initGen,
			RootDirID:    rootDirID,
			Bytenr:       bytenr,
			BytesUsed:    nodeSize,
			Refs:         1,
			Level:        0,
			IsV2:         true,
			GenerationV2: initGen,
			UUID:         uuid,
		}
		if withTimes {
			ri.CTime = now
			ri.OTime = now
		}
		return ri
	}

	var zeroUUID [16]byte
	rootDirInode := InodeItem{
		Generation: initGen,
		Size:       0,
		NBytes:     nodeSize,
		NLink:      1,
		Mode:       ModeDir | 0o755,
		ATime:      now,
		CTime:      now,
		MTime:      now,
		OTime:      now,
	}
	defaultDirItem := DirItem{
		Location: DiskKey{ObjectID: FSTreeObjectID, Type: RootItemKey, Offset: ^uint64(0)},
		TransID:  0,
		Type:     FTDir,
		Name:     "default",
	}

	rootSpec.node.Items = append(rootSpec.node.Items,
		LeafItem{Key: DiskKey{ObjectID: ExtentTreeObjectID, Type: RootItemKey, Offset: 0}, Data: MarshalRootItem(makeSysRootItem(extentSpec.bytenr, 0, zeroUUID, false))},
		LeafItem{Key: DiskKey{ObjectID: DevTreeObjectID, Type: RootItemKey, Offset: 0}, Data: MarshalRootItem(makeSysRootItem(devSpec.bytenr, 0, zeroUUID, false))},
		LeafItem{Key: DiskKey{ObjectID: FSTreeObjectID, Type: InodeRefKey, Offset: RootTreeDirObjectID}, Data: MarshalInodeRefs([]InodeRef{{Index: 0, Name: "default"}})},
		LeafItem{Key: DiskKey{ObjectID: FSTreeObjectID, Type: RootItemKey, Offset: 0}, Data: MarshalRootItem(makeSysRootItem(fsSpec.bytenr, FirstFreeObjectID, fsSubvolUUID, true))},
		LeafItem{Key: DiskKey{ObjectID: RootTreeDirObjectID, Type: InodeItemKey, Offset: 0}, Data: MarshalInodeItem(rootDirInode)},
		LeafItem{Key: DiskKey{ObjectID: RootTreeDirObjectID, Type: InodeRefKey, Offset: RootTreeDirObjectID}, Data: MarshalInodeRefs([]InodeRef{{Index: 0, Name: ".."}})},
		LeafItem{Key: DiskKey{ObjectID: RootTreeDirObjectID, Type: DirItemKey, Offset: NameHash([]byte("default"))}, Data: MarshalDirItems([]DirItem{defaultDirItem})},
		LeafItem{Key: DiskKey{ObjectID: CsumTreeObjectID, Type: RootItemKey, Offset: 0}, Data: MarshalRootItem(makeSysRootItem(csumSpec.bytenr, 0, zeroUUID, false))},
		LeafItem{Key: DiskKey{ObjectID: UUIDTreeObjectID, Type: RootItemKey, Offset: 0}, Data: MarshalRootItem(makeSysRootItem(uuidSpec.bytenr, 0, zeroUUID, false))},
		LeafItem{Key: DiskKey{ObjectID: DataRelocTreeObjectID, Type: RootItemKey, Offset: 0}, Data: MarshalRootItem(makeSysRootItem(dataRelocSpec.bytenr, FirstFreeObjectID, zeroUUID, false))},
	)
	if quotaSpec != nil {
		rootSpec.node.Items = append(rootSpec.node.Items, LeafItem{
			Key:  DiskKey{ObjectID: QuotaTreeObjectID, Type: RootItemKey, Offset: 0},
			Data: MarshalRootItem(makeSysRootItem(quotaSpec.bytenr, 0, zeroUUID, false)),
		})
	}
	if fstSpec != nil {
		rootSpec.node.Items = append(rootSpec.node.Items, LeafItem{
			Key:  DiskKey{ObjectID: FreeSpaceTreeObjectID, Type: RootItemKey, Offset: 0},
			Data: MarshalRootItem(makeSysRootItem(fstSpec.bytenr, 0, zeroUUID, false)),
		})
	}
	if bgtSpec != nil {
		rootSpec.node.Items = append(rootSpec.node.Items, LeafItem{
			Key:  DiskKey{ObjectID: BlockGroupTreeObjectID, Type: RootItemKey, Offset: 0},
			Data: MarshalRootItem(makeSysRootItem(bgtSpec.bytenr, 0, zeroUUID, false)),
		})
	}
	if rstSpec != nil {
		rootSpec.node.Items = append(rootSpec.node.Items, LeafItem{
			Key:  DiskKey{ObjectID: RaidStripeTreeObjectID, Type: RootItemKey, Offset: 0},
			Data: MarshalRootItem(makeSysRootItem(rstSpec.bytenr, 0, zeroUUID, false)),
		})
	}

	// Sort items in all non-EXTENT trees first so non-skinny FirstKey is exact.
	for _, sp := range allTreeNodes {
		if sp.owner == ExtentTreeObjectID {
			continue
		}
		sort.Slice(sp.node.Items, func(i, j int) bool {
			return sp.node.Items[i].Key.Compare(sp.node.Items[j].Key) < 0
		})
	}

	// 9. Populate BLOCK_GROUP_ITEMs (into BLOCK_GROUP_TREE or EXTENT_TREE).
	bgTarget := extentSpec
	if bgtSpec != nil {
		bgTarget = bgtSpec
	}
	for _, c := range allChunks {
		var used uint64
		for _, iv := range bgAlloc[c.Logical] {
			used += iv.end - iv.start
		}
		bgi := BlockGroupItem{
			Start:         c.Logical,
			Length:        c.Length,
			Used:          used,
			ChunkObjectID: FirstChunkTreeObjectID,
			Flags:         c.Type,
		}
		bgTarget.node.Items = append(bgTarget.node.Items, LeafItem{
			Key:  DiskKey{ObjectID: c.Logical, Type: BlockGroupItemKey, Offset: c.Length},
			Data: MarshalBlockGroupItem(bgi),
		})
	}
	if bgtSpec != nil {
		sort.Slice(bgtSpec.node.Items, func(i, j int) bool {
			return bgtSpec.node.Items[i].Key.Compare(bgtSpec.node.Items[j].Key) < 0
		})
	}

	// 10. Populate EXTENT_TREE metadata items for EVERY tree block (including EXTENT_TREE itself).
	for _, sp := range allTreeNodes {
		ei := ExtentItem{
			Bytenr:           sp.bytenr,
			Length:           nodeSize,
			IsSkinny:         opts.SkinnyMetadata,
			Refs:             1,
			Generation:       initGen,
			Flags:            ExtentFlagTreeBlock,
			HasTreeBlockInfo: !opts.SkinnyMetadata,
			FirstKey:         firstKeyOf(sp.node),
			TreeLevel:        0,
			InlineRefs: []ExtentInlineRef{
				{Type: TreeBlockRefKey, Offset: sp.owner},
			},
		}
		k, b := MarshalExtentItem(ei)
		extentSpec.node.Items = append(extentSpec.node.Items, LeafItem{Key: k, Data: b})
	}
	sort.Slice(extentSpec.node.Items, func(i, j int) bool {
		return extentSpec.node.Items[i].Key.Compare(extentSpec.node.Items[j].Key) < 0
	})
	// For non-skinny metadata, fix EXTENT_TREE's own FirstKey after sorting extentSpec.node.Items!
	if !opts.SkinnyMetadata {
		extFK := firstKeyOf(extentSpec.node)
		for i := range extentSpec.node.Items {
			if extentSpec.node.Items[i].Key.ObjectID == extentSpec.bytenr && extentSpec.node.Items[i].Key.Type == ExtentItemKey {
				ei, err := ParseExtentItem(extentSpec.node.Items[i].Key, extentSpec.node.Items[i].Data, nodeSize)
				if err != nil {
					return MkfsReport{}, err
				}
				ei.FirstKey = extFK
				_, raw := MarshalExtentItem(ei)
				extentSpec.node.Items[i].Data = raw
				break
			}
		}
	}

	// 11. Serialize all initial tree blocks in memory first (zero disk writes until 100% validated).
	rawNodes := make([][]byte, len(allTreeNodes))
	for i, sp := range allTreeNodes {
		raw, err := MarshalTreeNode(sp.node, int(opts.NodeSize), opts.CsumType)
		if err != nil {
			return MkfsReport{}, fmt.Errorf("btrfs mkfs: marshal tree %d: %w", sp.owner, err)
		}
		rawNodes[i] = raw
	}

	// Wipe any stale superblock copies (or reset all SWR zones in Zoned mode) only after every
	// preflight check, chunk layout, and node marshal succeeded.
	zeroSB := make([]byte, SuperblockSize)
	if zonedMode {
		for i, zd := range zonedDevs {
			zinfo := zd.ZonedInfo()
			allZ, err := zd.ReportZones(0, zinfo.NumZones)
			if err != nil {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: report zones before reset on device[%d]: %w", i, err)
			}
			for _, z := range allZ {
				if z.Type.IsSequential() {
					if z.Condition != blockdev.ZoneCondEmpty && z.Condition != blockdev.ZoneCondReadOnly && z.Condition != blockdev.ZoneCondOffline {
						if err := zd.ResetZone(z.Start); err != nil {
							return MkfsReport{}, fmt.Errorf("btrfs mkfs: reset zone 0x%x on device[%d]: %w", z.Start, i, err)
						}
					}
				} else if z.Start == 0 {
					// Zero conventional zone 0 superblock locations.
					_, _ = devs[i].WriteAt(zeroSB, 0)
					if SuperblockOffset0+SuperblockSize <= int64(z.Capacity) {
						_, _ = devs[i].WriteAt(zeroSB, SuperblockOffset0)
					}
				}
			}
		}
		// Write all initial tree blocks strictly sorted by ascending logical bytenr so SWR write pointers advance sequentially.
		type indexedNode struct {
			sp  *allocTreeSpec
			raw []byte
		}
		ordered := make([]indexedNode, len(allTreeNodes))
		for i, sp := range allTreeNodes {
			ordered[i] = indexedNode{sp: sp, raw: rawNodes[i]}
		}
		sort.Slice(ordered, func(i, j int) bool { return ordered[i].sp.bytenr < ordered[j].sp.bytenr })
		for _, item := range ordered {
			segs, err := cm.MapSegments(item.sp.bytenr, uint64(len(item.raw)))
			if err != nil {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: map tree %d at 0x%x: %w", item.sp.owner, item.sp.bytenr, err)
			}
			var pos uint64
			for _, seg := range segs {
				chunk := item.raw[pos : pos+seg.Length]
				for _, tgt := range seg.Targets {
					dev, err := ds.Get(tgt.DevID)
					if err != nil {
						return MkfsReport{}, err
					}
					zd, _ := blockdev.AsZoned(dev)
					if err := writeZonedPhysical(dev, zd, tgt.DevID, uint64(tgt.Offset), chunk, nil, nil); err != nil {
						return MkfsReport{}, fmt.Errorf("btrfs mkfs: write zoned tree %d at 0x%x: %w", item.sp.owner, item.sp.bytenr, err)
					}
				}
				pos += seg.Length
			}
		}
	} else {
		for _, d := range devs {
			for _, sbOff := range SuperblockOffsets {
				if sbOff+SuperblockSize <= d.Size() {
					if _, err := d.WriteAt(zeroSB, sbOff); err != nil {
						return MkfsReport{}, fmt.Errorf("btrfs mkfs: wipe superblock at 0x%x: %w", sbOff, err)
					}
				}
			}
		}

		// Write all initial tree blocks to every physical replica.
		// RAID5/6 tree blocks are written in Full-Stripe zero-initialized batches so stale disk garbage
		// in unused portions of initial 64 KiB stripes can never violate P/Q parity.
		var raid56InitItems []Raid56WriteItem
		for i, sp := range allTreeNodes {
			if ch, cerr := cm.FindChunk(sp.bytenr, uint64(len(rawNodes[i]))); cerr == nil && IsRaid56Profile(ch.Type) {
				raid56InitItems = append(raid56InitItems, Raid56WriteItem{Logical: sp.bytenr, Data: rawNodes[i]})
				continue
			}
			if err := cm.WriteLogical(ds, sp.bytenr, rawNodes[i]); err != nil {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: write tree %d at 0x%x: %w", sp.owner, sp.bytenr, err)
			}
		}
		if len(raid56InitItems) > 0 {
			if err := WriteRaid56Batch(ds, cm, raid56InitItems, Raid56WriteOpts{FullZeroInit: true}); err != nil {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: write RAID56 initial tree blocks: %w", err)
			}
		}
	}
	if err := ds.SyncAll(); err != nil {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: sync tree blocks: %w", err)
	}

	// 12. Build and write Superblocks on every member device (with each device's own DevItem).
	bytesUsed := uint64(len(allTreeNodes)) * nodeSize
	var compatRO, incompat uint64
	incompat = IncompatMixedBackref | IncompatExtendedIref
	if opts.SkinnyMetadata {
		incompat |= IncompatSkinnyMetadata
	}
	if opts.NoHoles {
		incompat |= IncompatNoHoles
	}
	if opts.MixedBG {
		incompat |= IncompatMixedGroups
	}
	if opts.SimpleQuota {
		incompat |= IncompatSimpleQuota
	}
	if opts.RaidStripeTree {
		incompat |= IncompatRAIDStripeTree
	}
	if zonedMode {
		incompat |= IncompatZoned
	}
	if dataProf == BlockGroupRAID1C3 || dataProf == BlockGroupRAID1C4 ||
		metaProf == BlockGroupRAID1C3 || metaProf == BlockGroupRAID1C4 ||
		sysProf == BlockGroupRAID1C3 || sysProf == BlockGroupRAID1C4 {
		incompat |= IncompatRAID1C34
	}
	if IsRaid56Profile(dataProf) || IsRaid56Profile(metaProf) || IsRaid56Profile(sysProf) {
		incompat |= IncompatRAID56
	}
	if opts.FreeSpaceTree {
		compatRO |= CompatROFreeSpaceTree | CompatROFreeSpaceTreeValid
	}
	if opts.BlockGroupTree {
		compatRO |= CompatROBlockGroupTree
	}

	sysArr, sysArrSz, err := RebuildSysChunkArray(allChunks)
	if err != nil {
		return MkfsReport{}, err
	}

	baseSB := Superblock{
		FSID:                fsid,
		Flags:               HeaderFlagWritten,
		Magic:               SuperblockMagic,
		Generation:          initGen,
		Root:                rootSpec.bytenr,
		ChunkRoot:           chunkSpec.bytenr,
		TotalBytes:          totalBytes,
		BytesUsed:           bytesUsed,
		RootDirObjectID:     RootTreeDirObjectID,
		NumDevices:          uint64(numDevs),
		SectorSize:          opts.SectorSize,
		NodeSize:            opts.NodeSize,
		UnusedLeafSize:      opts.NodeSize,
		StripeSize:          opts.SectorSize,
		SysChunkArraySize:   sysArrSz,
		ChunkRootGeneration: initGen,
		CompatROFlags:       compatRO,
		IncompatFlags:       incompat,
		CsumType:            opts.CsumType,
		RootLevel:           0,
		ChunkRootLevel:      0,
		UUIDTreeGeneration:  initGen,
		SysChunkArray:       sysArr,
	}
	copy(baseSB.Label[:], opts.Label)
	baseSB.SuperRoots[0] = RootBackup{
		TreeRoot:       rootSpec.bytenr,
		TreeRootGen:    initGen,
		ChunkRoot:      chunkSpec.bytenr,
		ChunkRootGen:   initGen,
		ExtentRoot:     extentSpec.bytenr,
		ExtentRootGen:  initGen,
		FSRoot:         fsSpec.bytenr,
		FSRootGen:      initGen,
		DevRoot:        devSpec.bytenr,
		DevRootGen:     initGen,
		CsumRoot:       csumSpec.bytenr,
		CsumRootGen:    initGen,
		TotalBytes:     totalBytes,
		BytesUsed:      bytesUsed,
		NumDevices:     uint64(numDevs),
	}

	for _, id := range ds.order {
		m := ds.members[id]
		devSB := baseSB
		devSB.DevItem = m.DevItem
		if zonedMode {
			zd, _ := blockdev.AsZoned(m.Dev)
			if err := writeZonedSuperblock(m.Dev, zd, devSB, nil, nil); err != nil {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: write zoned superblock devid=%d: %w", id, err)
			}
			continue
		}
		for _, sbOff := range SuperblockOffsets {
			if sbOff+SuperblockSize > m.Dev.Size() {
				continue
			}
			rawSB, err := devSB.Marshal(uint64(sbOff))
			if err != nil {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: marshal superblock devid=%d at 0x%x: %w", id, sbOff, err)
			}
			if _, err := m.Dev.WriteAt(rawSB, sbOff); err != nil {
				return MkfsReport{}, fmt.Errorf("btrfs mkfs: write superblock devid=%d at 0x%x: %w", id, sbOff, err)
			}
		}
	}
	if err := ds.SyncAll(); err != nil {
		return MkfsReport{}, fmt.Errorf("btrfs mkfs: sync superblocks: %w", err)
	}

	return MkfsReport{
		FSID:          fsid,
		Label:         opts.Label,
		NumDevices:    numDevs,
		TotalBytes:    totalBytes,
		BytesUsed:     bytesUsed,
		SectorSize:    opts.SectorSize,
		NodeSize:      opts.NodeSize,
		CsumType:      opts.CsumType,
		CompatROFlags: compatRO,
		IncompatFlags: incompat,
		DataProfile:   BlockGroupFlagsString(dataChunk.Type),
		MetaProfile:   BlockGroupFlagsString(metaChunk.Type),
		SysProfile:    BlockGroupFlagsString(sysChunk.Type),
	}, nil
}

func clampMiB(v, minVal, maxVal uint64) uint64 {
	const oneMiB uint64 = 1024 * 1024
	v = (v / oneMiB) * oneMiB
	if v < minVal {
		return minVal
	}
	if v > maxVal {
		return maxVal
	}
	return v
}
