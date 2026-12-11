package btrfs

import (
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
)

var (
	// ErrUnsupportedProfile indicates an unsupported RAID chunk profile (e.g. RAID5/RAID6).
	ErrUnsupportedProfile = errors.New("btrfs: unsupported chunk RAID profile")
	// ErrUnmappedLogical indicates a logical address does not fall within any known chunk.
	ErrUnmappedLogical = errors.New("btrfs: logical address not mapped by any chunk")
)

// PhysTarget identifies a physical byte location on a specific member device.
type PhysTarget struct {
	DevID  uint64
	Offset int64
}

// MappedSegment represents a contiguous logical sub-range that does not cross a stripe boundary,
// along with all physical mirror replicas (1 for SINGLE/RAID0, 2 for DUP/RAID1/RAID10, 3 for RAID1C3, 4 for RAID1C4).
type MappedSegment struct {
	Logical uint64
	BufOff  uint64
	Length  uint64
	Targets []PhysTarget
}

// ChunkMap translates Btrfs logical byte addresses to physical (DevID, offset) targets across all RAID profiles.
type ChunkMap struct {
	mu     sync.RWMutex
	chunks []ChunkItem
	devID  uint64 // optional single-device filter for legacy unit tests (0 = multi-device)
}

func NewChunkMap(devID uint64) *ChunkMap {
	return &ChunkMap{devID: devID}
}

// Add inserts or replaces a chunk entry while maintaining sorted order by Logical address.
func (m *ChunkMap) Add(c ChunkItem) {
	m.mu.Lock()
	defer m.mu.Unlock()
	idx := sort.Search(len(m.chunks), func(i int) bool {
		return m.chunks[i].Logical >= c.Logical
	})
	if idx < len(m.chunks) && m.chunks[idx].Logical == c.Logical {
		m.chunks[idx] = c
		return
	}
	m.chunks = append(m.chunks, ChunkItem{})
	copy(m.chunks[idx+1:], m.chunks[idx:])
	m.chunks[idx] = c
}

// Remove deletes the chunk starting at logical, returning true if it existed.
func (m *ChunkMap) Remove(logical uint64) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	idx := sort.Search(len(m.chunks), func(i int) bool {
		return m.chunks[i].Logical >= logical
	})
	if idx < len(m.chunks) && m.chunks[idx].Logical == logical {
		m.chunks = append(m.chunks[:idx], m.chunks[idx+1:]...)
		return true
	}
	return false
}

// Chunks returns a copy of all known chunks in ascending logical address order.
func (m *ChunkMap) Chunks() []ChunkItem {
	m.mu.RLock()
	defer m.mu.RUnlock()
	out := make([]ChunkItem, len(m.chunks))
	copy(out, m.chunks)
	return out
}

// LoadSysChunkArray parses the bootstrap system chunk array from the superblock.
func (m *ChunkMap) LoadSysChunkArray(raw []byte) error {
	pos := 0
	for pos < len(raw) {
		if pos+DiskKeySize > len(raw) {
			return fmt.Errorf("btrfs: truncated key in sys_chunk_array at %d/%d", pos, len(raw))
		}
		key := ParseDiskKey(raw[pos : pos+DiskKeySize])
		pos += DiskKeySize
		if key.Type != ChunkItemKey {
			return fmt.Errorf("btrfs: unexpected key type %d in sys_chunk_array", key.Type)
		}
		chunk, consumed, err := ParseChunkItem(key.Offset, raw[pos:])
		if err != nil {
			return fmt.Errorf("btrfs: parse sys_chunk_array chunk at %d: %w", pos, err)
		}
		pos += consumed
		m.Add(chunk)
	}
	return nil
}

// RebuildSysChunkArray serializes all SYSTEM chunks into superblock sys_chunk_array format.
func RebuildSysChunkArray(chunks []ChunkItem) ([2048]byte, uint32, error) {
	var out [2048]byte
	pos := 0
	for _, c := range chunks {
		if c.Type&BlockGroupSystem == 0 {
			continue
		}
		raw := MarshalChunkItem(c)
		need := DiskKeySize + len(raw)
		if pos+need > len(out) {
			return out, 0, fmt.Errorf("btrfs: sys_chunk_array overflow (%d > %d)", pos+need, len(out))
		}
		PutDiskKey(out[pos:pos+DiskKeySize], DiskKey{
			ObjectID: FirstChunkTreeObjectID,
			Type:     ChunkItemKey,
			Offset:   c.Logical,
		})
		pos += DiskKeySize
		copy(out[pos:pos+len(raw)], raw)
		pos += len(raw)
	}
	return out, uint32(pos), nil
}

// ChunkStripeSize returns the physical per-stripe length (DEV_EXTENT length) for chunk c.
func ChunkStripeSize(c ChunkItem) uint64 {
	profile := c.Type & BlockGroupProfileMask
	switch profile {
	case BlockGroupRAID0:
		if len(c.Stripes) > 0 {
			return c.Length / uint64(len(c.Stripes))
		}
	case BlockGroupRAID10:
		sub := uint64(c.SubStripes)
		if sub == 0 {
			sub = 2
		}
		groups := uint64(len(c.Stripes)) / sub
		if groups > 0 {
			return c.Length / groups
		}
	case BlockGroupRAID5:
		if len(c.Stripes) >= 2 {
			return c.Length / uint64(len(c.Stripes)-1)
		}
	case BlockGroupRAID6:
		if len(c.Stripes) >= 3 {
			return c.Length / uint64(len(c.Stripes)-2)
		}
	}
	return c.Length
}

// MinDevicesForProfile returns the minimum number of member devices required to hold a chunk of profile.
func MinDevicesForProfile(profile uint64) int {
	switch profile & BlockGroupProfileMask {
	case 0, BlockGroupDUP:
		return 1
	case BlockGroupRAID0, BlockGroupRAID1, BlockGroupRAID5:
		return 2
	case BlockGroupRAID1C3, BlockGroupRAID6:
		return 3
	case BlockGroupRAID10, BlockGroupRAID1C4:
		return 4
	default:
		return 999
	}
}

// ValidateChunkDegraded checks whether chunk c satisfies per-profile missing-device tolerance
// given the set of present member devices (hasDev). Returns sorted unique missing dev_ids
// referenced by c and a descriptive error if the chunk cannot survive degraded access.
func ValidateChunkDegraded(c ChunkItem, hasDev func(uint64) bool) ([]uint64, error) {
	if len(c.Stripes) == 0 {
		return nil, fmt.Errorf("btrfs: chunk 0x%x has no stripes", c.Logical)
	}
	profile := c.Type & BlockGroupProfileMask
	missingSet := make(map[uint64]struct{})
	var missingList []uint64
	recordMissing := func(devID uint64) {
		if _, seen := missingSet[devID]; !seen {
			missingSet[devID] = struct{}{}
			missingList = append(missingList, devID)
		}
	}

	switch profile {
	case 0, BlockGroupDUP, BlockGroupRAID0:
		// SINGLE, DUP, and RAID0 tolerate 0 missing devices.
		for _, s := range c.Stripes {
			if !hasDev(s.DevID) {
				recordMissing(s.DevID)
			}
		}
		sort.Slice(missingList, func(i, j int) bool { return missingList[i] < missingList[j] })
		if len(missingList) > 0 {
			return missingList, fmt.Errorf("btrfs: chunk 0x%x (%s) tolerates 0 missing devices; missing dev_id=%v",
				c.Logical, BlockGroupFlagsString(c.Type), missingList)
		}
		return nil, nil

	case BlockGroupRAID1, BlockGroupRAID1C3, BlockGroupRAID1C4:
		maxMissing := 1
		if profile == BlockGroupRAID1C3 {
			maxMissing = 2
		} else if profile == BlockGroupRAID1C4 {
			maxMissing = 3
		}
		missingCount := 0
		healthyCount := 0
		for _, s := range c.Stripes {
			if hasDev(s.DevID) {
				healthyCount++
			} else {
				missingCount++
				recordMissing(s.DevID)
			}
		}
		sort.Slice(missingList, func(i, j int) bool { return missingList[i] < missingList[j] })
		if missingCount > maxMissing || healthyCount < 1 {
			return missingList, fmt.Errorf("btrfs: chunk 0x%x (%s) has %d missing / %d healthy replicas (max tolerated missing=%d); missing dev_id=%v",
				c.Logical, BlockGroupFlagsString(c.Type), missingCount, healthyCount, maxMissing, missingList)
		}
		return missingList, nil

	case BlockGroupRAID10:
		sub := int(c.SubStripes)
		if sub < 2 {
			sub = 2
		}
		if len(c.Stripes) < sub || len(c.Stripes)%sub != 0 {
			return nil, fmt.Errorf("btrfs: invalid RAID10 chunk 0x%x (stripes=%d sub=%d)", c.Logical, len(c.Stripes), sub)
		}
		maxGroupMissing := sub - 1
		var badGroupErr error
		for g := 0; g < len(c.Stripes); g += sub {
			gMiss := 0
			gHealthy := 0
			var gMissIDs []uint64
			for j := 0; j < sub; j++ {
				id := c.Stripes[g+j].DevID
				if hasDev(id) {
					gHealthy++
				} else {
					gMiss++
					gMissIDs = append(gMissIDs, id)
					recordMissing(id)
				}
			}
			if (gMiss > maxGroupMissing || gHealthy < 1) && badGroupErr == nil {
				badGroupErr = fmt.Errorf("btrfs: RAID10 chunk 0x%x stripe group %d has %d missing / %d healthy replicas (max tolerated=%d); missing dev_id=%v",
					c.Logical, g/sub, gMiss, gHealthy, maxGroupMissing, gMissIDs)
			}
		}
		sort.Slice(missingList, func(i, j int) bool { return missingList[i] < missingList[j] })
		return missingList, badGroupErr

	case BlockGroupRAID5, BlockGroupRAID6:
		maxMissing := Raid56ParityCount(profile)
		minStripes := maxMissing + 1
		if len(c.Stripes) < minStripes {
			return nil, fmt.Errorf("btrfs: invalid %s chunk 0x%x (stripes=%d < minimum %d)",
				BlockGroupFlagsString(c.Type), c.Logical, len(c.Stripes), minStripes)
		}
		missingCount := 0
		healthyCount := 0
		for _, s := range c.Stripes {
			if hasDev(s.DevID) {
				healthyCount++
			} else {
				missingCount++
				recordMissing(s.DevID)
			}
		}
		sort.Slice(missingList, func(i, j int) bool { return missingList[i] < missingList[j] })
		if missingCount > maxMissing || healthyCount < len(c.Stripes)-maxMissing {
			return missingList, fmt.Errorf("btrfs: chunk 0x%x (%s) has %d missing / %d healthy stripes (max tolerated missing=%d); missing dev_id=%v",
				c.Logical, BlockGroupFlagsString(c.Type), missingCount, healthyCount, maxMissing, missingList)
		}
		return missingList, nil

	default:
		return nil, fmt.Errorf("%w: chunk 0x%x has profile %s", ErrUnsupportedProfile, c.Logical, BlockGroupFlagsString(c.Type))
	}
}

// ParseBlockGroupProfile parses a profile string into its BlockGroupProfileMask bit.
func ParseBlockGroupProfile(s string) (uint64, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "single":
		return 0, nil
	case "dup":
		return BlockGroupDUP, nil
	case "raid0":
		return BlockGroupRAID0, nil
	case "raid1":
		return BlockGroupRAID1, nil
	case "raid10":
		return BlockGroupRAID10, nil
	case "raid1c3":
		return BlockGroupRAID1C3, nil
	case "raid1c4":
		return BlockGroupRAID1C4, nil
	case "raid5":
		return BlockGroupRAID5, nil
	case "raid6":
		return BlockGroupRAID6, nil
	default:
		return 0, fmt.Errorf("btrfs: unsupported profile %q (expected single|dup|raid0|raid1|raid10|raid1c3|raid1c4|raid5|raid6)", s)
	}
}

// FindChunk returns the chunk covering [logical, logical+length).
func (m *ChunkMap) FindChunk(logical, length uint64) (ChunkItem, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if len(m.chunks) == 0 {
		return ChunkItem{}, fmt.Errorf("%w: 0x%x", ErrUnmappedLogical, logical)
	}
	idx := sort.Search(len(m.chunks), func(i int) bool {
		return m.chunks[i].Logical > logical
	}) - 1
	if idx < 0 {
		return ChunkItem{}, fmt.Errorf("%w: 0x%x", ErrUnmappedLogical, logical)
	}
	c := m.chunks[idx]
	if logical < c.Logical || logical+length > c.Logical+c.Length {
		return ChunkItem{}, fmt.Errorf("%w: [0x%x, 0x%x) outside chunk [0x%x, 0x%x)",
			ErrUnmappedLogical, logical, logical+length, c.Logical, c.Logical+c.Length)
	}
	return c, nil
}

// MapSegments decomposes [logical, logical+length) into stripe-aligned segments with all physical replicas.
func (m *ChunkMap) MapSegments(logical, length uint64) ([]MappedSegment, error) {
	if length == 0 {
		return nil, nil
	}
	c, err := m.FindChunk(logical, length)
	if err != nil {
		return nil, err
	}
	if len(c.Stripes) == 0 {
		return nil, fmt.Errorf("btrfs: chunk at 0x%x has no stripes", c.Logical)
	}

	profile := c.Type & BlockGroupProfileMask
	rel := logical - c.Logical

	switch profile {
	case 0, BlockGroupDUP, BlockGroupRAID1, BlockGroupRAID1C3, BlockGroupRAID1C4:
		targets := make([]PhysTarget, len(c.Stripes))
		for i, s := range c.Stripes {
			if m.devID != 0 && s.DevID != m.devID {
				return nil, fmt.Errorf("%w: stripe references devid=%d (expected single device %d)",
					ErrUnsupportedProfile, s.DevID, m.devID)
			}
			targets[i] = PhysTarget{DevID: s.DevID, Offset: int64(s.Offset + rel)}
		}
		return []MappedSegment{{
			Logical: logical,
			BufOff:  0,
			Length:  length,
			Targets: targets,
		}}, nil

	case BlockGroupRAID0:
		stripeLen := c.StripeLen
		if stripeLen == 0 {
			stripeLen = 65536
		}
		numStripes := uint64(len(c.Stripes))
		var segs []MappedSegment
		var bufOff uint64
		rem := length
		for rem > 0 {
			stripeNr := rel / stripeLen
			stripeOff := rel % stripeLen
			segLen := min(rem, stripeLen-stripeOff)
			stripeIdx := stripeNr % numStripes
			physRow := stripeNr / numStripes
			st := c.Stripes[stripeIdx]
			if m.devID != 0 && st.DevID != m.devID {
				return nil, fmt.Errorf("%w: stripe references devid=%d (expected single device %d)",
					ErrUnsupportedProfile, st.DevID, m.devID)
			}
			segs = append(segs, MappedSegment{
				Logical: c.Logical + rel,
				BufOff:  bufOff,
				Length:  segLen,
				Targets: []PhysTarget{{
					DevID:  st.DevID,
					Offset: int64(st.Offset + physRow*stripeLen + stripeOff),
				}},
			})
			rel += segLen
			bufOff += segLen
			rem -= segLen
		}
		return segs, nil

	case BlockGroupRAID10:
		stripeLen := c.StripeLen
		if stripeLen == 0 {
			stripeLen = 65536
		}
		subStripes := uint64(c.SubStripes)
		if subStripes == 0 {
			subStripes = 2
		}
		if uint64(len(c.Stripes)) < subStripes || uint64(len(c.Stripes))%subStripes != 0 {
			return nil, fmt.Errorf("btrfs: invalid RAID10 chunk at 0x%x: num_stripes=%d sub_stripes=%d",
				c.Logical, len(c.Stripes), subStripes)
		}
		numGroups := uint64(len(c.Stripes)) / subStripes
		var segs []MappedSegment
		var bufOff uint64
		rem := length
		for rem > 0 {
			stripeNr := rel / stripeLen
			stripeOff := rel % stripeLen
			segLen := min(rem, stripeLen-stripeOff)
			groupIdx := stripeNr % numGroups
			physRow := stripeNr / numGroups
			baseIdx := groupIdx * subStripes
			targets := make([]PhysTarget, subStripes)
			for j := uint64(0); j < subStripes; j++ {
				st := c.Stripes[baseIdx+j]
				if m.devID != 0 && st.DevID != m.devID {
					return nil, fmt.Errorf("%w: stripe references devid=%d (expected single device %d)",
						ErrUnsupportedProfile, st.DevID, m.devID)
				}
				targets[j] = PhysTarget{
					DevID:  st.DevID,
					Offset: int64(st.Offset + physRow*stripeLen + stripeOff),
				}
			}
			segs = append(segs, MappedSegment{
				Logical: c.Logical + rel,
				BufOff:  bufOff,
				Length:  segLen,
				Targets: targets,
			})
			rel += segLen
			bufOff += segLen
			rem -= segLen
		}
		return segs, nil

	case BlockGroupRAID5, BlockGroupRAID6:
		slices, err := SplitRaid56Slices(c, logical, length)
		if err != nil {
			return nil, err
		}
		segs := make([]MappedSegment, len(slices))
		for i, sl := range slices {
			if m.devID != 0 && sl.Target.DevID != m.devID {
				return nil, fmt.Errorf("%w: stripe references devid=%d (expected single device %d)",
					ErrUnsupportedProfile, sl.Target.DevID, m.devID)
			}
			segs[i] = MappedSegment{
				Logical: sl.Logical,
				BufOff:  sl.BufOff,
				Length:  sl.Length,
				Targets: []PhysTarget{sl.Target},
			}
		}
		return segs, nil

	default:
		return nil, fmt.Errorf("%w: chunk at 0x%x has profile %s",
			ErrUnsupportedProfile, c.Logical, BlockGroupFlagsString(c.Type))
	}
}

// MapPhysical maps a non-striped single-device range [logical, logical+length) to physical byte offsets.
// Retained for compatibility with single-device callers and unit tests.
func (m *ChunkMap) MapPhysical(logical, length uint64) ([]int64, error) {
	c, err := m.FindChunk(logical, length)
	if err != nil {
		return nil, err
	}
	profile := c.Type & BlockGroupProfileMask
	if profile != 0 && profile != BlockGroupDUP {
		return nil, fmt.Errorf("%w: chunk at 0x%x has profile %s",
			ErrUnsupportedProfile, c.Logical, BlockGroupFlagsString(c.Type))
	}
	segs, err := m.MapSegments(logical, length)
	if err != nil {
		return nil, err
	}
	if len(segs) != 1 {
		return nil, fmt.Errorf("%w: range crosses stripe boundary", ErrUnsupportedProfile)
	}
	offsets := make([]int64, len(segs[0].Targets))
	for i, t := range segs[0].Targets {
		offsets[i] = t.Offset
	}
	return offsets, nil
}

// ReadLogical reads len(buf) bytes from logical across all mirrors (supporting cross-stripe RAID0/RAID10
// and RAID5/RAID6 parity reconstruction), validating via validate and self-healing any failed replicas when heal is true.
func (m *ChunkMap) ReadLogical(ds *DeviceSet, logical uint64, buf []byte, validate func([]byte) error, heal bool) error {
	return m.ReadLogicalWithMetrics(ds, logical, buf, validate, heal, nil)
}

// ReadLogicalWithMetrics is like ReadLogical with optional atomic RAID5/6 rebuild counters.
func (m *ChunkMap) ReadLogicalWithMetrics(ds *DeviceSet, logical uint64, buf []byte, validate func([]byte) error, heal bool, metrics *Metrics) error {
	if len(buf) == 0 {
		return nil
	}
	c, err := m.FindChunk(logical, uint64(len(buf)))
	if err != nil {
		return err
	}
	if IsRaid56Profile(c.Type) {
		return ReadRaid56Block(ds, c, logical, buf, validate, heal, metrics)
	}
	segs, err := m.MapSegments(logical, uint64(len(buf)))
	if err != nil {
		return err
	}
	return ReadSegmentsWhole(ds, segs, buf, validate, heal)
}

// ReadSegmentsWhole reads segs into buf; used for atomic blocks (tree nodes) or unchecksummed reads.
func ReadSegmentsWhole(ds *DeviceSet, segs []MappedSegment, buf []byte, validate func([]byte) error, heal bool) error {
	if len(segs) == 0 {
		return nil
	}
	// Fast & common case (tree blocks, SINGLE, DUP, RAID1, RAID1C3, RAID1C4): single segment.
	if len(segs) == 1 {
		seg := segs[0]
		var lastErr error
		var badTargets []PhysTarget
		for _, tgt := range seg.Targets {
			dev, err := ds.Get(tgt.DevID)
			if err != nil {
				lastErr = err
				continue
			}
			if _, err := dev.ReadAt(buf, tgt.Offset); err != nil {
				lastErr = err
				badTargets = append(badTargets, tgt)
				continue
			}
			if validate != nil {
				if err := validate(buf); err != nil {
					lastErr = err
					badTargets = append(badTargets, tgt)
					continue
				}
			}
			// Good replica found; self-heal any earlier failed replicas in RW mode.
			if heal && len(badTargets) > 0 {
				healTargets(ds, badTargets, buf)
			}
			return nil
		}
		return lastErr
	}

	// Multi-segment case (e.g. read spanning RAID0/RAID10 stripes):
	// First try per-segment healthy replica selection (handles degraded RAID10 where
	// different stripe groups lose different mirror indices), then fall back to trying
	// alternate mirror combinations if validate fails on the combined buffer.
	var lastErr error
	allOK := true
	for _, seg := range segs {
		segOK := false
		for _, tgt := range seg.Targets {
			dev, err := ds.Get(tgt.DevID)
			if err != nil {
				lastErr = err
				continue
			}
			if _, err := dev.ReadAt(buf[seg.BufOff:seg.BufOff+seg.Length], tgt.Offset); err != nil {
				lastErr = err
				continue
			}
			segOK = true
			break
		}
		if !segOK {
			allOK = false
			break
		}
	}
	if allOK {
		if validate == nil {
			return nil
		}
		if err := validate(buf); err == nil {
			return nil
		} else {
			lastErr = err
		}
	}

	// Fallback: try aligned mirror index 1..maxMirrors-1 across segments (skips missing devs per segment).
	maxMirrors := 1
	for _, s := range segs {
		if len(s.Targets) > maxMirrors {
			maxMirrors = len(s.Targets)
		}
	}
	for mirror := 1; mirror < maxMirrors; mirror++ {
		ok := true
		for _, seg := range segs {
			segOK := false
			for attempt := 0; attempt < len(seg.Targets); attempt++ {
				idx := (mirror + attempt) % len(seg.Targets)
				tgt := seg.Targets[idx]
				dev, err := ds.Get(tgt.DevID)
				if err != nil {
					lastErr = err
					continue
				}
				if _, err := dev.ReadAt(buf[seg.BufOff:seg.BufOff+seg.Length], tgt.Offset); err != nil {
					lastErr = err
					continue
				}
				segOK = true
				break
			}
			if !segOK {
				ok = false
				break
			}
		}
		if !ok {
			continue
		}
		if validate != nil {
			if err := validate(buf); err != nil {
				lastErr = err
				continue
			}
		}
		return nil
	}
	return lastErr
}

// WriteLogical writes data to every physical replica of every stripe segment covering [logical, logical+len(data)).
// For RAID5/6 chunks, executes full-stripe parity generation or controlled RMW automatically.
func (m *ChunkMap) WriteLogical(ds *DeviceSet, logical uint64, data []byte) error {
	if len(data) == 0 {
		return nil
	}
	c, err := m.FindChunk(logical, uint64(len(data)))
	if err != nil {
		return err
	}
	if IsRaid56Profile(c.Type) {
		return WriteRaid56Batch(ds, m, []Raid56WriteItem{{Logical: logical, Data: data}}, Raid56WriteOpts{})
	}
	segs, err := m.MapSegments(logical, uint64(len(data)))
	if err != nil {
		return err
	}
	return WriteSegments(ds, segs, data)
}

// WriteSegments writes data to all physical targets of every MappedSegment.
// In degraded-write mode (ds.AllowDegradedWrite), missing member devices are skipped while
// still enforcing that every segment writes to at least one present healthy replica.
func WriteSegments(ds *DeviceSet, segs []MappedSegment, data []byte) error {
	for _, seg := range segs {
		chunk := data[seg.BufOff : seg.BufOff+seg.Length]
		written := 0
		var missingErr error
		for _, tgt := range seg.Targets {
			dev, err := ds.Get(tgt.DevID)
			if err != nil {
				if ds.AllowDegradedWrite {
					missingErr = err
					continue
				}
				return fmt.Errorf("btrfs: write devid=%d physical 0x%x (logical 0x%x): %w", tgt.DevID, tgt.Offset, seg.Logical, err)
			}
			if _, err := dev.WriteAt(chunk, tgt.Offset); err != nil {
				return fmt.Errorf("btrfs: write devid=%d physical 0x%x (logical 0x%x): %w", tgt.DevID, tgt.Offset, seg.Logical, err)
			}
			written++
		}
		if written == 0 {
			if missingErr != nil {
				return fmt.Errorf("btrfs: degraded write logical 0x%x has no healthy replica: %w", seg.Logical, missingErr)
			}
			return fmt.Errorf("btrfs: write logical 0x%x has no writable replica", seg.Logical)
		}
	}
	return nil
}

func healTargets(ds *DeviceSet, badTargets []PhysTarget, goodData []byte) {
	synced := make(map[uint64]struct{}, len(badTargets))
	for _, tgt := range badTargets {
		dev, err := ds.Get(tgt.DevID)
		if err != nil || dev.ReadOnly() {
			continue
		}
		if isPhysicalOffsetSequential(dev, uint64(tgt.Offset)) {
			continue
		}
		if _, err := dev.WriteAt(goodData, tgt.Offset); err == nil {
			synced[tgt.DevID] = struct{}{}
		}
	}
	for devID := range synced {
		if dev, err := ds.Get(devID); err == nil {
			_ = dev.Sync()
		}
	}
}

