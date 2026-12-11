package blockdev

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

const (
	// ZonedSidecarSuffix is appended to a raw image path to persist virtual HM-SMR zone state.
	ZonedSidecarSuffix = ".zoned.json"
	// ZonedEmuPrefix is an optional explicit CLI prefix ("zoned-emu:<path>") for emulated HM-SMR images.
	ZonedEmuPrefix = "zoned-emu:"
	// DefaultZonedSectorSize is the logical block size enforced for SWR alignment (4 KiB).
	DefaultZonedSectorSize = 4096
)

// EmulatedZonedOptions configures a strict virtual Host-Managed (or Host-Aware) SMR device.
type EmulatedZonedOptions struct {
	Model          ZonedModel
	ZoneSize       uint64
	SectorSize     int
	ConvZones      uint32
	MaxOpenZones   uint32
	MaxActiveZones uint32
}

// ZonedSidecarPath returns the metadata sidecar path for a virtual HM-SMR data image.
func ZonedSidecarPath(dataPath string) string {
	return dataPath + ZonedSidecarSuffix
}

// HasZonedSidecar reports whether a virtual HM-SMR sidecar exists alongside dataPath.
func HasZonedSidecar(dataPath string) bool {
	if dataPath == "" || isRawDevicePath(dataPath) {
		return false
	}
	st, err := os.Stat(ZonedSidecarPath(dataPath))
	return err == nil && !st.IsDir()
}

// StripZonedEmuPrefix checks for an explicit "zoned-emu:" prefix and returns the underlying path.
func StripZonedEmuPrefix(spec string) (string, bool) {
	if len(spec) >= len(ZonedEmuPrefix) && strings.EqualFold(spec[:len(ZonedEmuPrefix)], ZonedEmuPrefix) {
		return spec[len(ZonedEmuPrefix):], true
	}
	return spec, false
}

type zonedSidecarFile struct {
	Version        int                 `json:"version"`
	Model          string              `json:"model"`
	SectorSize     int                 `json:"sector_size"`
	ZoneSize       uint64              `json:"zone_size"`
	NumZones       uint32              `json:"num_zones"`
	MaxOpenZones   uint32              `json:"max_open_zones"`
	MaxActiveZones uint32              `json:"max_active_zones"`
	Zones          []zonedSidecarEntry `json:"zones"`
}

type zonedSidecarEntry struct {
	Start    uint64 `json:"start"`
	Length   uint64 `json:"length"`
	Capacity uint64 `json:"capacity"`
	WP       uint64 `json:"wp"`
	Type     string `json:"type"`
	Cond     string `json:"cond"`
}

// EmulatedZonedDevice enforces zero-tolerance T10 ZBC Host-Managed SMR hardware semantics
// over a raw file (with <path>.zoned.json sidecar) or an in-memory backing Device.
// The raw data file contains zero wrapper headers so Linux btrfs-progs and all three engines
// can inspect it directly.
type EmulatedZonedDevice struct {
	mu          sync.Mutex
	backing     Device
	sidecarPath string // empty for pure in-memory devices
	info        ZonedInfo
	sectorSize  int
	readOnly    bool
	zones       []ZoneInfo
	dirtyMeta   bool
	closed      bool
}

func validateEmulatedOpts(totalBytes uint64, opts EmulatedZonedOptions) (EmulatedZonedOptions, uint32, error) {
	if opts.Model == ZonedModelNone {
		opts.Model = ZonedModelHostManaged
	}
	if opts.SectorSize <= 0 {
		opts.SectorSize = DefaultZonedSectorSize
	}
	if opts.SectorSize < 512 || (opts.SectorSize&(opts.SectorSize-1)) != 0 {
		return opts, 0, fmt.Errorf("blockdev zoned: invalid sector size %d", opts.SectorSize)
	}
	if opts.ZoneSize == 0 || (opts.ZoneSize&(opts.ZoneSize-1)) != 0 || opts.ZoneSize < uint64(opts.SectorSize) {
		return opts, 0, fmt.Errorf("blockdev zoned: zone size %d must be a power of 2 >= sector size %d", opts.ZoneSize, opts.SectorSize)
	}
	if totalBytes < opts.ZoneSize || totalBytes%opts.ZoneSize != 0 {
		return opts, 0, fmt.Errorf("blockdev zoned: device size %d must be a non-zero multiple of zone size %d", totalBytes, opts.ZoneSize)
	}
	nrZones64 := totalBytes / opts.ZoneSize
	if nrZones64 == 0 || nrZones64 > uint64(^uint32(0)) {
		return opts, 0, fmt.Errorf("blockdev zoned: invalid zone count %d", nrZones64)
	}
	nrZones := uint32(nrZones64)
	if opts.ConvZones > nrZones {
		return opts, 0, fmt.Errorf("blockdev zoned: conv-zones %d exceeds total zones %d", opts.ConvZones, nrZones)
	}
	return opts, nrZones, nil
}

func buildInitialZones(nrZones uint32, opts EmulatedZonedOptions) []ZoneInfo {
	zones := make([]ZoneInfo, nrZones)
	for i := uint32(0); i < nrZones; i++ {
		start := uint64(i) * opts.ZoneSize
		if i < opts.ConvZones {
			zones[i] = ZoneInfo{
				Start:        start,
				Length:       opts.ZoneSize,
				Capacity:     opts.ZoneSize,
				WritePointer: start + opts.ZoneSize,
				Type:         ZoneTypeConventional,
				Condition:    ZoneCondNotWritePointer,
			}
		} else {
			zones[i] = ZoneInfo{
				Start:        start,
				Length:       opts.ZoneSize,
				Capacity:     opts.ZoneSize,
				WritePointer: start,
				Type:         ZoneTypeSeqWriteRequired,
				Condition:    ZoneCondEmpty,
			}
		}
	}
	return zones
}

// NewMemoryEmulatedZoned creates an in-memory strict virtual HM-SMR device for unit testing.
func NewMemoryEmulatedZoned(totalBytes uint64, opts EmulatedZonedOptions) (*EmulatedZonedDevice, error) {
	opts, nrZones, err := validateEmulatedOpts(totalBytes, opts)
	if err != nil {
		return nil, err
	}
	mem := NewMemoryDevice(make([]byte, totalBytes), opts.SectorSize, false)
	return &EmulatedZonedDevice{
		backing:    mem,
		sectorSize: opts.SectorSize,
		readOnly:   false,
		info: ZonedInfo{
			Model:          opts.Model,
			ZoneSize:       opts.ZoneSize,
			NumZones:       nrZones,
			MaxOpenZones:   opts.MaxOpenZones,
			MaxActiveZones: opts.MaxActiveZones,
			Emulated:       true,
		},
		zones: buildInitialZones(nrZones, opts),
	}, nil
}

// CreateEmulatedZoned creates a fresh raw backing image file at path plus its persistent <path>.zoned.json sidecar.
func CreateEmulatedZoned(path string, totalBytes uint64, opts EmulatedZonedOptions) (*EmulatedZonedDevice, error) {
	opts, nrZones, err := validateEmulatedOpts(totalBytes, opts)
	if err != nil {
		return nil, err
	}
	if dir := filepath.Dir(path); dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return nil, fmt.Errorf("blockdev zoned: create dir %q: %w", dir, err)
		}
	}
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		return nil, fmt.Errorf("blockdev zoned: create data file %q: %w", path, err)
	}
	if err := f.Truncate(int64(totalBytes)); err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("blockdev zoned: truncate %q: %w", path, err)
	}
	if err := f.Close(); err != nil {
		return nil, err
	}

	backing, err := OpenFile(path, false)
	if err != nil {
		return nil, err
	}
	d := &EmulatedZonedDevice{
		backing:     backing,
		sidecarPath: ZonedSidecarPath(path),
		sectorSize:  opts.SectorSize,
		readOnly:    false,
		info: ZonedInfo{
			Model:          opts.Model,
			ZoneSize:       opts.ZoneSize,
			NumZones:       nrZones,
			MaxOpenZones:   opts.MaxOpenZones,
			MaxActiveZones: opts.MaxActiveZones,
			Emulated:       true,
		},
		zones: buildInitialZones(nrZones, opts),
	}
	if err := d.persistSidecarLocked(true); err != nil {
		_ = backing.Close()
		return nil, err
	}
	return d, nil
}

// OpenEmulatedZoned opens an existing virtual HM-SMR data image and loads its persistent <path>.zoned.json sidecar.
func OpenEmulatedZoned(path string, readOnly bool) (*EmulatedZonedDevice, error) {
	sidecarPath := ZonedSidecarPath(path)
	raw, err := os.ReadFile(sidecarPath)
	if err != nil {
		return nil, fmt.Errorf("blockdev zoned: open sidecar %q: %w", sidecarPath, err)
	}
	var sf zonedSidecarFile
	if err := json.Unmarshal(raw, &sf); err != nil {
		return nil, fmt.Errorf("blockdev zoned: parse sidecar %q: %w", sidecarPath, err)
	}
	if sf.Version != 1 {
		return nil, fmt.Errorf("blockdev zoned: unsupported sidecar version %d in %q", sf.Version, sidecarPath)
	}
	model, err := ParseZonedModel(sf.Model)
	if err != nil {
		return nil, err
	}
	if model == ZonedModelNone {
		return nil, fmt.Errorf("blockdev zoned: invalid model %q in %q", sf.Model, sidecarPath)
	}
	if sf.ZoneSize == 0 || (sf.ZoneSize&(sf.ZoneSize-1)) != 0 {
		return nil, fmt.Errorf("blockdev zoned: invalid zone_size %d in %q", sf.ZoneSize, sidecarPath)
	}
	if sf.SectorSize <= 0 {
		sf.SectorSize = DefaultZonedSectorSize
	}
	if uint32(len(sf.Zones)) != sf.NumZones || sf.NumZones == 0 {
		return nil, fmt.Errorf("blockdev zoned: zone array length %d != num_zones %d", len(sf.Zones), sf.NumZones)
	}

	zones := make([]ZoneInfo, sf.NumZones)
	for i, ze := range sf.Zones {
		zt, err := ParseZoneType(ze.Type)
		if err != nil {
			return nil, fmt.Errorf("blockdev zoned: zone[%d] %w", i, err)
		}
		zc, err := ParseZoneCondition(ze.Cond)
		if err != nil {
			return nil, fmt.Errorf("blockdev zoned: zone[%d] %w", i, err)
		}
		expectedStart := uint64(i) * sf.ZoneSize
		if ze.Start != expectedStart || ze.Length != sf.ZoneSize || ze.Capacity > ze.Length {
			return nil, fmt.Errorf("blockdev zoned: zone[%d] geometry mismatch (start=%d len=%d cap=%d)", i, ze.Start, ze.Length, ze.Capacity)
		}
		zones[i] = ZoneInfo{
			Start:        ze.Start,
			Length:       ze.Length,
			Capacity:     ze.Capacity,
			WritePointer: ze.WP,
			Type:         zt,
			Condition:    zc,
		}
	}

	backing, err := OpenFile(path, readOnly)
	if err != nil {
		return nil, err
	}
	expectedSize := int64(sf.ZoneSize) * int64(sf.NumZones)
	if backing.Size() != expectedSize {
		_ = backing.Close()
		return nil, fmt.Errorf("blockdev zoned: backing file %q size %d != zoned geometry %d (%d * %d)",
			path, backing.Size(), expectedSize, sf.NumZones, sf.ZoneSize)
	}

	return &EmulatedZonedDevice{
		backing:     backing,
		sidecarPath: sidecarPath,
		sectorSize:  sf.SectorSize,
		readOnly:    readOnly,
		info: ZonedInfo{
			Model:          model,
			ZoneSize:       sf.ZoneSize,
			NumZones:       sf.NumZones,
			MaxOpenZones:   sf.MaxOpenZones,
			MaxActiveZones: sf.MaxActiveZones,
			Emulated:       true,
		},
		zones: zones,
	}, nil
}

// SidecarPath returns the sidecar file path (empty for in-memory devices).
func (d *EmulatedZonedDevice) SidecarPath() string { return d.sidecarPath }

func (d *EmulatedZonedDevice) persistSidecarLocked(syncFile bool) error {
	if d.sidecarPath == "" {
		return nil
	}
	entries := make([]zonedSidecarEntry, len(d.zones))
	for i, z := range d.zones {
		entries[i] = zonedSidecarEntry{
			Start:    z.Start,
			Length:   z.Length,
			Capacity: z.Capacity,
			WP:       z.WritePointer,
			Type:     z.Type.String(),
			Cond:     z.Condition.String(),
		}
	}
	sf := zonedSidecarFile{
		Version:        1,
		Model:          d.info.Model.String(),
		SectorSize:     d.sectorSize,
		ZoneSize:       d.info.ZoneSize,
		NumZones:       d.info.NumZones,
		MaxOpenZones:   d.info.MaxOpenZones,
		MaxActiveZones: d.info.MaxActiveZones,
		Zones:          entries,
	}
	data, err := json.Marshal(sf)
	if err != nil {
		return fmt.Errorf("blockdev zoned: marshal sidecar: %w", err)
	}
	tmpPath := fmt.Sprintf("%s.tmp.%d", d.sidecarPath, os.Getpid())
	f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		return fmt.Errorf("blockdev zoned: open temp sidecar %q: %w", tmpPath, err)
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return fmt.Errorf("blockdev zoned: write temp sidecar %q: %w", tmpPath, err)
	}
	if syncFile {
		if err := f.Sync(); err != nil {
			_ = f.Close()
			_ = os.Remove(tmpPath)
			return fmt.Errorf("blockdev zoned: sync temp sidecar %q: %w", tmpPath, err)
		}
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if err := os.Rename(tmpPath, d.sidecarPath); err != nil {
		// Fallback for Windows transient sharing contention: overwrite in place.
		_ = os.Remove(tmpPath)
		if werr := os.WriteFile(d.sidecarPath, data, 0o644); werr != nil {
			return fmt.Errorf("blockdev zoned: commit sidecar %q: %w (rename err: %v)", d.sidecarPath, werr, err)
		}
	}
	d.dirtyMeta = !syncFile
	return nil
}

func (d *EmulatedZonedDevice) countOpenActiveLocked() (openCnt, activeCnt uint32) {
	for _, z := range d.zones {
		if z.Type == ZoneTypeConventional {
			continue
		}
		if z.Condition.IsOpen() {
			openCnt++
		}
		if z.Condition.IsActive() {
			activeCnt++
		}
	}
	return openCnt, activeCnt
}

func (d *EmulatedZonedDevice) zoneIndexLocked(zoneStart uint64) (int, error) {
	if zoneStart%d.info.ZoneSize != 0 {
		return -1, fmt.Errorf("%w: zone start 0x%x not aligned to zone size 0x%x", ErrZoneUnalignedWrite, zoneStart, d.info.ZoneSize)
	}
	idx := zoneStart / d.info.ZoneSize
	if idx >= uint64(len(d.zones)) {
		return -1, fmt.Errorf("%w: zone start 0x%x out of bounds", ErrOutOfBounds, zoneStart)
	}
	return int(idx), nil
}

func (d *EmulatedZonedDevice) checkQuotasForOpenLocked(z ZoneInfo) error {
	openCnt, activeCnt := d.countOpenActiveLocked()
	if z.Condition == ZoneCondEmpty {
		if d.info.MaxActiveZones > 0 && activeCnt >= d.info.MaxActiveZones {
			return fmt.Errorf("%w: active zones=%d >= max_active_zones=%d (zone 0x%x)",
				ErrZoneResourceLimit, activeCnt, d.info.MaxActiveZones, z.Start)
		}
		if d.info.MaxOpenZones > 0 && openCnt >= d.info.MaxOpenZones {
			return fmt.Errorf("%w: open zones=%d >= max_open_zones=%d (zone 0x%x)",
				ErrZoneResourceLimit, openCnt, d.info.MaxOpenZones, z.Start)
		}
	} else if z.Condition == ZoneCondClosed {
		if d.info.MaxOpenZones > 0 && openCnt >= d.info.MaxOpenZones {
			return fmt.Errorf("%w: open zones=%d >= max_open_zones=%d (zone 0x%x)",
				ErrZoneResourceLimit, openCnt, d.info.MaxOpenZones, z.Start)
		}
	}
	return nil
}

// ReadAt implements ZBC URSWRZ: bytes beyond an SWR zone's write pointer are read as zeroes.
func (d *EmulatedZonedDevice) ReadAt(p []byte, off int64) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return 0, fmt.Errorf("blockdev zoned: device closed")
	}
	totalSize := d.backing.Size()
	if off < 0 || off+int64(len(p)) > totalSize {
		return 0, fmt.Errorf("%w: read off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), totalSize)
	}

	done := 0
	for done < len(p) {
		curOff := uint64(off) + uint64(done)
		zno := curOff / d.info.ZoneSize
		z := d.zones[zno]
		if z.Condition == ZoneCondOffline {
			return done, fmt.Errorf("%w: cannot read offline zone %d (0x%x)", ErrZoneReadOnlyOrOffline, zno, z.Start)
		}
		zoneEnd := z.Start + z.Length
		chunkLen := uint64(len(p) - done)
		if curOff+chunkLen > zoneEnd {
			chunkLen = zoneEnd - curOff
		}
		dst := p[done : done+int(chunkLen)]
		if z.Type == ZoneTypeConventional {
			if _, err := d.backing.ReadAt(dst, int64(curOff)); err != nil {
				return done, err
			}
		} else {
			// URSWRZ: read written region [curOff, min(curOff+chunkLen, z.WritePointer)), zero-fill unwritten tail.
			if curOff >= z.WritePointer {
				clear(dst)
			} else {
				writtenEnd := z.WritePointer
				if curOff+chunkLen <= writtenEnd {
					if _, err := d.backing.ReadAt(dst, int64(curOff)); err != nil {
						return done, err
					}
				} else {
					validLen := int(writtenEnd - curOff)
					if _, err := d.backing.ReadAt(dst[:validLen], int64(curOff)); err != nil {
						return done, err
					}
					clear(dst[validLen:])
				}
			}
		}
		done += int(chunkLen)
	}
	return done, nil
}

// WriteAt enforces strict HM-SMR sequential write pointer, alignment, zone boundary, capacity, and quota rules.
func (d *EmulatedZonedDevice) WriteAt(p []byte, off int64) (int, error) {
	if d.readOnly {
		return 0, ErrReadOnly
	}
	if len(p) == 0 {
		return 0, nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return 0, fmt.Errorf("blockdev zoned: device closed")
	}
	totalSize := d.backing.Size()
	if off < 0 || off+int64(len(p)) > totalSize {
		return 0, fmt.Errorf("%w: write off=%d len=%d size=%d", ErrOutOfBounds, off, len(p), totalSize)
	}

	uoff := uint64(off)
	ulen := uint64(len(p))
	zno := uoff / d.info.ZoneSize
	z := &d.zones[zno]

	if z.Type == ZoneTypeConventional {
		// Allow random writes inside Conventional zones, but never straddling into a non-Conventional zone.
		endZone := (uoff + ulen - 1) / d.info.ZoneSize
		for zi := zno; zi <= endZone; zi++ {
			if d.zones[zi].Type != ZoneTypeConventional {
				return 0, fmt.Errorf("%w: write [0x%x, 0x%x) crosses from conventional into SWR zone %d",
					ErrZoneBoundaryViolation, uoff, uoff+ulen, zi)
			}
			if d.zones[zi].Condition == ZoneCondReadOnly || d.zones[zi].Condition == ZoneCondOffline {
				return 0, fmt.Errorf("%w: zone %d is %s", ErrZoneReadOnlyOrOffline, zi, d.zones[zi].Condition)
			}
		}
		return d.backing.WriteAt(p, off)
	}

	// Sequential Write Required (or SWP strict) hardware checks:
	ss := uint64(d.sectorSize)
	if uoff%ss != 0 || ulen%ss != 0 {
		return 0, fmt.Errorf("%w: off=0x%x len=%d not aligned to sector size %d (zone %d)",
			ErrZoneUnalignedWrite, uoff, ulen, ss, zno)
	}
	if uoff+ulen > z.Start+z.Length {
		return 0, fmt.Errorf("%w: write [0x%x, 0x%x) crosses end of zone %d (0x%x)",
			ErrZoneBoundaryViolation, uoff, uoff+ulen, zno, z.Start+z.Length)
	}
	if z.Condition == ZoneCondFull || z.Condition == ZoneCondReadOnly || z.Condition == ZoneCondOffline {
		return 0, fmt.Errorf("%w: zone %d (0x%x) condition is %s", ErrZoneReadOnlyOrOffline, zno, z.Start, z.Condition)
	}
	if uoff != z.WritePointer {
		return 0, fmt.Errorf("%w: zone %d write at 0x%x != wp 0x%x (delta=%d)",
			ErrZoneUnalignedWrite, zno, uoff, z.WritePointer, int64(uoff)-int64(z.WritePointer))
	}
	if uoff+ulen > z.Start+z.Capacity {
		return 0, fmt.Errorf("%w: write [0x%x, 0x%x) exceeds zone %d capacity end 0x%x",
			ErrZoneBoundaryViolation, uoff, uoff+ulen, zno, z.Start+z.Capacity)
	}
	if err := d.checkQuotasForOpenLocked(*z); err != nil {
		return 0, err
	}

	n, err := d.backing.WriteAt(p, off)
	if err != nil {
		return n, err
	}
	z.WritePointer += ulen
	if z.WritePointer >= z.Start+z.Capacity {
		z.WritePointer = z.Start + z.Capacity
		z.Condition = ZoneCondFull
	} else if z.Condition == ZoneCondEmpty || z.Condition == ZoneCondClosed {
		z.Condition = ZoneCondImplicitOpen
	}
	if err := d.persistSidecarLocked(false); err != nil {
		return n, err
	}
	return n, nil
}

// ZoneAppend atomically appends data at the zone's current write pointer and returns the written start offset.
func (d *EmulatedZonedDevice) ZoneAppend(zoneStart uint64, data []byte) (uint64, error) {
	if d.readOnly {
		return 0, ErrReadOnly
	}
	if len(data) == 0 {
		return 0, fmt.Errorf("%w: empty ZoneAppend", ErrZoneUnalignedWrite)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return 0, fmt.Errorf("blockdev zoned: device closed")
	}
	idx, err := d.zoneIndexLocked(zoneStart)
	if err != nil {
		return 0, err
	}
	z := &d.zones[idx]
	if z.Type == ZoneTypeConventional {
		return 0, fmt.Errorf("%w: ZoneAppend not valid on conventional zone %d", ErrZoneUnalignedWrite, idx)
	}
	ss := uint64(d.sectorSize)
	ulen := uint64(len(data))
	if ulen%ss != 0 {
		return 0, fmt.Errorf("%w: ZoneAppend len=%d not aligned to sector size %d", ErrZoneUnalignedWrite, ulen, ss)
	}
	if z.Condition == ZoneCondFull || z.Condition == ZoneCondReadOnly || z.Condition == ZoneCondOffline {
		return 0, fmt.Errorf("%w: zone %d condition is %s", ErrZoneReadOnlyOrOffline, idx, z.Condition)
	}
	wp := z.WritePointer
	if wp+ulen > z.Start+z.Capacity {
		return 0, fmt.Errorf("%w: ZoneAppend [0x%x, 0x%x) exceeds zone %d capacity", ErrZoneBoundaryViolation, wp, wp+ulen, idx)
	}
	if err := d.checkQuotasForOpenLocked(*z); err != nil {
		return 0, err
	}
	if _, err := d.backing.WriteAt(data, int64(wp)); err != nil {
		return 0, err
	}
	z.WritePointer += ulen
	if z.WritePointer >= z.Start+z.Capacity {
		z.WritePointer = z.Start + z.Capacity
		z.Condition = ZoneCondFull
	} else if z.Condition == ZoneCondEmpty || z.Condition == ZoneCondClosed {
		z.Condition = ZoneCondImplicitOpen
	}
	if err := d.persistSidecarLocked(false); err != nil {
		return wp, err
	}
	return wp, nil
}

func (d *EmulatedZonedDevice) ZonedInfo() ZonedInfo {
	return d.info
}

func (d *EmulatedZonedDevice) ReportZones(startByte uint64, maxZones uint32) ([]ZoneInfo, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return nil, fmt.Errorf("blockdev zoned: device closed")
	}
	first := startByte / d.info.ZoneSize
	if first >= uint64(len(d.zones)) {
		return nil, nil
	}
	rem := uint64(len(d.zones)) - first
	cnt := rem
	if maxZones > 0 && uint64(maxZones) < cnt {
		cnt = uint64(maxZones)
	}
	out := make([]ZoneInfo, cnt)
	copy(out, d.zones[first:first+cnt])
	return out, nil
}

func (d *EmulatedZonedDevice) ResetZone(zoneStart uint64) error {
	if d.readOnly {
		return ErrReadOnly
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return fmt.Errorf("blockdev zoned: device closed")
	}
	idx, err := d.zoneIndexLocked(zoneStart)
	if err != nil {
		return err
	}
	z := &d.zones[idx]
	if z.Type == ZoneTypeConventional {
		return nil
	}
	if z.Condition == ZoneCondReadOnly || z.Condition == ZoneCondOffline {
		return fmt.Errorf("%w: cannot reset %s zone %d", ErrZoneReadOnlyOrOffline, z.Condition, idx)
	}
	// Clear written range so stale bytes can never masquerade as valid data/superblock.
	if z.WritePointer > z.Start {
		written := z.WritePointer - z.Start
		if err := d.zeroRangeLocked(z.Start, written); err != nil {
			return err
		}
	}
	z.WritePointer = z.Start
	z.Condition = ZoneCondEmpty
	return d.persistSidecarLocked(false)
}

func (d *EmulatedZonedDevice) zeroRangeLocked(start, length uint64) error {
	// Best-effort sparse punch/discard first, then zero write to guarantee zero reads on all filesystems.
	_ = d.backing.Discard(int64(start), int64(length))
	const chunk = 256 * 1024
	zeros := make([]byte, min(uint64(chunk), length))
	var off uint64
	for off < length {
		n := min(uint64(len(zeros)), length-off)
		if _, err := d.backing.WriteAt(zeros[:n], int64(start+off)); err != nil {
			return err
		}
		off += n
	}
	return nil
}

func (d *EmulatedZonedDevice) OpenZone(zoneStart uint64) error {
	if d.readOnly {
		return ErrReadOnly
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return fmt.Errorf("blockdev zoned: device closed")
	}
	idx, err := d.zoneIndexLocked(zoneStart)
	if err != nil {
		return err
	}
	z := &d.zones[idx]
	if z.Type == ZoneTypeConventional {
		return nil
	}
	if z.Condition == ZoneCondFull || z.Condition == ZoneCondReadOnly || z.Condition == ZoneCondOffline {
		return fmt.Errorf("%w: cannot open %s zone %d", ErrZoneReadOnlyOrOffline, z.Condition, idx)
	}
	if z.Condition == ZoneCondExplicitOpen {
		return nil
	}
	if z.Condition != ZoneCondImplicitOpen {
		if err := d.checkQuotasForOpenLocked(*z); err != nil {
			return err
		}
	}
	z.Condition = ZoneCondExplicitOpen
	return d.persistSidecarLocked(false)
}

func (d *EmulatedZonedDevice) CloseZone(zoneStart uint64) error {
	if d.readOnly {
		return ErrReadOnly
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return fmt.Errorf("blockdev zoned: device closed")
	}
	idx, err := d.zoneIndexLocked(zoneStart)
	if err != nil {
		return err
	}
	z := &d.zones[idx]
	if z.Type == ZoneTypeConventional {
		return nil
	}
	if z.Condition == ZoneCondReadOnly || z.Condition == ZoneCondOffline {
		return fmt.Errorf("%w: cannot close %s zone %d", ErrZoneReadOnlyOrOffline, z.Condition, idx)
	}
	if z.Condition.IsOpen() {
		if z.WritePointer == z.Start {
			z.Condition = ZoneCondEmpty
		} else {
			z.Condition = ZoneCondClosed
		}
		return d.persistSidecarLocked(false)
	}
	return nil
}

func (d *EmulatedZonedDevice) FinishZone(zoneStart uint64) error {
	if d.readOnly {
		return ErrReadOnly
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return fmt.Errorf("blockdev zoned: device closed")
	}
	idx, err := d.zoneIndexLocked(zoneStart)
	if err != nil {
		return err
	}
	z := &d.zones[idx]
	if z.Type == ZoneTypeConventional {
		return nil
	}
	if z.Condition == ZoneCondReadOnly || z.Condition == ZoneCondOffline {
		return fmt.Errorf("%w: cannot finish %s zone %d", ErrZoneReadOnlyOrOffline, z.Condition, idx)
	}
	if z.Condition == ZoneCondFull {
		return nil
	}
	z.WritePointer = z.Start + z.Capacity
	z.Condition = ZoneCondFull
	return d.persistSidecarLocked(false)
}

// SetZoneConditionForTest allows tests to mark a zone ReadOnly or Offline to verify fail-closed handling.
func (d *EmulatedZonedDevice) SetZoneConditionForTest(zoneIndex int, cond ZoneCondition) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if zoneIndex < 0 || zoneIndex >= len(d.zones) {
		return ErrOutOfBounds
	}
	d.zones[zoneIndex].Condition = cond
	return d.persistSidecarLocked(false)
}

func (d *EmulatedZonedDevice) Size() int64     { return d.backing.Size() }
func (d *EmulatedZonedDevice) SectorSize() int { return d.sectorSize }
func (d *EmulatedZonedDevice) ReadOnly() bool  { return d.readOnly }

func (d *EmulatedZonedDevice) Sync() error {
	if d.readOnly {
		return nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return fmt.Errorf("blockdev zoned: device closed")
	}
	if err := d.backing.Sync(); err != nil {
		return err
	}
	if d.dirtyMeta || d.sidecarPath != "" {
		return d.persistSidecarLocked(true)
	}
	return nil
}

func (d *EmulatedZonedDevice) Discard(off, length int64) error {
	if d.readOnly {
		return ErrReadOnly
	}
	if length <= 0 {
		return nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return fmt.Errorf("blockdev zoned: device closed")
	}
	totalSize := d.backing.Size()
	if off < 0 || off+length > totalSize {
		return fmt.Errorf("%w: discard off=%d len=%d size=%d", ErrOutOfBounds, off, length, totalSize)
	}
	// Only discard within Conventional zones; sub-zone discards on SWR zones are ignored (must use ResetZone).
	done := uint64(0)
	ulen := uint64(length)
	for done < ulen {
		cur := uint64(off) + done
		z := d.zones[cur/d.info.ZoneSize]
		zoneEnd := z.Start + z.Length
		step := min(ulen-done, zoneEnd-cur)
		if z.Type == ZoneTypeConventional {
			if err := d.backing.Discard(int64(cur), int64(step)); err != nil {
				return err
			}
		}
		done += step
	}
	return nil
}

func (d *EmulatedZonedDevice) Close() error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.closed {
		return nil
	}
	var firstErr error
	if !d.readOnly && d.dirtyMeta {
		firstErr = d.persistSidecarLocked(true)
	}
	if err := d.backing.Close(); err != nil && firstErr == nil {
		firstErr = err
	}
	d.closed = true
	return firstErr
}
