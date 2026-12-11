package btrfs

import (
	"encoding/binary"
	"fmt"
	"math"
	"sort"
	"time"
)

type interval struct {
	start uint64
	end   uint64 // exclusive
}

type pinnedGenEntry struct {
	freeGen uint64
	iv      interval
}

type bgState struct {
	item               BlockGroupItem
	allocated          []interval       // sorted, non-overlapping extents currently allocated in EXTENT_TREE
	pinned             []interval       // freed during current tx (excluded from allocation until next tx, NOT in allocated)
	pinnedInFlight     []interval       // freed by previous tx whose Phase 3 disk barriers are still in flight
	pinnedInFlightGen  uint64           // generation of pinnedInFlight spans
	pinnedAwaiting     []pinnedGenEntry // freed by committed txs whose superblock has not yet been post_sb_sync'd
	pinnedAwaitingFlat []interval       // sorted non-overlapping union of pinnedAwaiting for O(log K) allocation checks
	hintCursor         uint64           // next-fit search cursor for O(1) amortized sequential allocation
	dirty              bool             // whether used or free-space-tree needs updating
	noAlloc            bool             // temporarily excluded from new allocations (e.g. during balance evacuation)
	isSequential       bool             // zoned: true when backed by SeqWriteRequired zone(s)
	allocOffset        uint64           // zoned: monotonic allocation pointer relative to item.Start
	zoneCapacity       uint64           // zoned: usable capacity (<= item.Length)
}

// spaceAllocator tracks block groups, allocated spans, and pinned-freed spans within a transaction.
type spaceAllocator struct {
	fs     *FS
	groups []*bgState // sorted by item.Start
}

func newSpaceAllocator(fs *FS) (*spaceAllocator, error) {
	t0 := time.Now()
	bgs, err := fs.loadBlockGroupsLocked()
	if err != nil {
		return nil, fmt.Errorf("btrfs: load block groups for allocator: %w", err)
	}
	sort.Slice(bgs, func(i, j int) bool { return bgs[i].Start < bgs[j].Start })

	a := &spaceAllocator{
		fs:     fs,
		groups: make([]*bgState, len(bgs)),
	}
	for i, bg := range bgs {
		a.groups[i] = &bgState{
			item:       bg,
			hintCursor: bg.Start,
		}
	}

	canUseFST := fs.hasFreeSpace &&
		(fs.sb.CompatROFlags&CompatROFreeSpaceTree) != 0 &&
		(fs.sb.CompatROFlags&CompatROFreeSpaceTreeValid) != 0 &&
		fs.freeSpaceRoot.Bytenr != 0

	var (
		source         string
		nodesRead      int64
		fallback       bool
		fallbackReason string
	)

	if canUseFST {
		fstNodes, reason, ok := tryInitFromFreeSpaceTree(fs, a)
		nodesRead += fstNodes
		if ok {
			source = "free_space_tree"
		} else {
			// Reset any partial state populated during the failed FST pass and fall back cleanly to EXTENT_TREE.
			for _, bg := range a.groups {
				bg.allocated = bg.allocated[:0]
				bg.hintCursor = bg.item.Start
			}
			extNodes, err := initFromExtentTree(fs, a)
			if err != nil {
				return nil, err
			}
			nodesRead += extNodes
			source = "extent_tree_fallback"
			fallback = true
			fallbackReason = reason
		}
	} else {
		extNodes, err := initFromExtentTree(fs, a)
		if err != nil {
			return nil, err
		}
		nodesRead = extNodes
		source = "extent_tree"
	}

	if fs.zoned {
		for _, bg := range a.groups {
			if err := fs.initZonedBGState(bg); err != nil {
				return nil, err
			}
		}
	}

	elapsed := time.Since(t0)
	if fs.metrics != nil {
		fs.metrics.SpaceAllocInitNs.Store(elapsed.Nanoseconds())
		fs.metrics.SpaceAllocSource.Store(source)
		fs.metrics.SpaceAllocNodesRead.Store(nodesRead)
		fs.metrics.SpaceAllocBgCount.Store(int64(len(a.groups)))
	}
	if fs.opts.EventLog != nil {
		fs.opts.EventLog.LogSpaceAllocatorInitialized(
			source,
			len(a.groups),
			nodesRead,
			float64(elapsed.Nanoseconds())/1e6,
			fallback,
			fallbackReason,
		)
	}
	return a, nil
}

func newSpaceAllocatorFromExtentTree(fs *FS) (*spaceAllocator, int64, error) {
	bgs, err := fs.loadBlockGroupsLocked()
	if err != nil {
		return nil, 0, fmt.Errorf("btrfs: load block groups for allocator: %w", err)
	}
	sort.Slice(bgs, func(i, j int) bool { return bgs[i].Start < bgs[j].Start })
	a := &spaceAllocator{
		fs:     fs,
		groups: make([]*bgState, len(bgs)),
	}
	for i, bg := range bgs {
		a.groups[i] = &bgState{item: bg, hintCursor: bg.Start}
	}
	nodesRead, err := initFromExtentTree(fs, a)
	if err != nil {
		return nil, nodesRead, err
	}
	return a, nodesRead, nil
}

func initFromExtentTree(fs *FS, a *spaceAllocator) (int64, error) {
	nodeSize := uint64(fs.sb.NodeSize)
	minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
	nodesRead, err := fs.scanRangeCounted(fs.extentRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
		var length uint64
		switch item.Key.Type {
		case ExtentItemKey:
			length = item.Key.Offset
		case MetadataItemKey:
			length = nodeSize
		default:
			return nil
		}
		bg := a.findBG(item.Key.ObjectID)
		if bg == nil {
			return fmt.Errorf("btrfs: extent at 0x%x (len %d) has no matching block group", item.Key.ObjectID, length)
		}
		bg.allocated = insertInterval(bg.allocated, interval{start: item.Key.ObjectID, end: item.Key.ObjectID + length})
		return nil
	})
	if err != nil {
		return nodesRead, err
	}

	for _, bg := range a.groups {
		var sum uint64
		for _, iv := range bg.allocated {
			sum += iv.end - iv.start
		}
		bg.item.Used = sum
		if len(bg.allocated) > 0 {
			bg.hintCursor = bg.allocated[len(bg.allocated)-1].end
		} else {
			bg.hintCursor = bg.item.Start
		}
	}
	return nodesRead, nil
}

type fstBgAccum struct {
	infoFound           bool
	recordedExtentCount uint32
	recordedFlags       uint32
	freeIntervals       []interval
}

func tryInitFromFreeSpaceTree(fs *FS, a *spaceAllocator) (int64, string, bool) {
	sectorSize := uint64(fs.sb.SectorSize)
	if sectorSize == 0 {
		return 0, "invalid superblock sectorSize=0", false
	}

	bgCount := len(a.groups)
	accums := make([]fstBgAccum, bgCount)
	var scanErr string
	hintBgIdx := 0

	locateBgIndex := func(addr uint64) int {
		if bgCount == 0 {
			return -1
		}
		if hintBgIdx < bgCount {
			h := a.groups[hintBgIdx]
			if addr >= h.item.Start && addr < h.item.Start+h.item.Length {
				return hintBgIdx
			}
			if hintBgIdx+1 < bgCount {
				next := a.groups[hintBgIdx+1]
				if addr >= next.item.Start && addr < next.item.Start+next.item.Length {
					hintBgIdx++
					return hintBgIdx
				}
			}
		}
		idx := sort.Search(bgCount, func(i int) bool {
			return a.groups[i].item.Start > addr
		}) - 1
		if idx < 0 {
			return -1
		}
		bg := a.groups[idx]
		if addr >= bg.item.Start && addr < bg.item.Start+bg.item.Length {
			hintBgIdx = idx
			return idx
		}
		return -1
	}

	minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
	nodesRead, err := fs.scanRangeCounted(fs.freeSpaceRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
		switch item.Key.Type {
		case FreeSpaceInfoKey:
			bgIdx := locateBgIndex(item.Key.ObjectID)
			if bgIdx < 0 {
				scanErr = fmt.Sprintf("FREE_SPACE_INFO at 0x%x has no matching block group", item.Key.ObjectID)
				return errStopScan
			}
			bg := a.groups[bgIdx]
			if item.Key.ObjectID != bg.item.Start || item.Key.Offset != bg.item.Length {
				scanErr = fmt.Sprintf("FREE_SPACE_INFO [0x%x, +0x%x) mismatches BG [0x%x, +0x%x)",
					item.Key.ObjectID, item.Key.Offset, bg.item.Start, bg.item.Length)
				return errStopScan
			}
			if len(item.Data) < 8 {
				scanErr = fmt.Sprintf("FREE_SPACE_INFO for BG 0x%x truncated (len=%d)", bg.item.Start, len(item.Data))
				return errStopScan
			}
			if accums[bgIdx].infoFound {
				scanErr = fmt.Sprintf("duplicate FREE_SPACE_INFO for BG 0x%x", bg.item.Start)
				return errStopScan
			}
			accums[bgIdx].infoFound = true
			accums[bgIdx].recordedExtentCount = binary.LittleEndian.Uint32(item.Data[0:4])
			accums[bgIdx].recordedFlags = binary.LittleEndian.Uint32(item.Data[4:8])
			return nil

		case FreeSpaceExtentKey:
			start := item.Key.ObjectID
			length := item.Key.Offset
			if length == 0 || start%sectorSize != 0 || length%sectorSize != 0 || start > math.MaxUint64-length {
				scanErr = fmt.Sprintf("FREE_SPACE_EXTENT [0x%x, +0x%x) misaligned or invalid", start, length)
				return errStopScan
			}
			bgIdx := locateBgIndex(start)
			if bgIdx < 0 {
				scanErr = fmt.Sprintf("FREE_SPACE_EXTENT 0x%x has no matching block group", start)
				return errStopScan
			}
			bg := a.groups[bgIdx]
			bgEnd := bg.item.Start + bg.item.Length
			end := start + length
			if end > bgEnd {
				scanErr = fmt.Sprintf("FREE_SPACE_EXTENT [0x%x, 0x%x) exceeds BG end 0x%x", start, end, bgEnd)
				return errStopScan
			}
			freeList := accums[bgIdx].freeIntervals
			if len(freeList) > 0 && freeList[len(freeList)-1].end > start {
				scanErr = fmt.Sprintf("overlapping FREE_SPACE_EXTENT at 0x%x in BG 0x%x", start, bg.item.Start)
				return errStopScan
			}
			accums[bgIdx].freeIntervals = insertInterval(freeList, interval{start: start, end: end})
			return nil

		case FreeSpaceBitmapKey:
			rangeStart := item.Key.ObjectID
			rangeLen := item.Key.Offset
			if rangeLen == 0 || rangeStart%sectorSize != 0 || rangeLen%sectorSize != 0 || rangeStart > math.MaxUint64-rangeLen {
				scanErr = fmt.Sprintf("FREE_SPACE_BITMAP [0x%x, +0x%x) misaligned or invalid", rangeStart, rangeLen)
				return errStopScan
			}
			bgIdx := locateBgIndex(rangeStart)
			if bgIdx < 0 {
				scanErr = fmt.Sprintf("FREE_SPACE_BITMAP 0x%x has no matching block group", rangeStart)
				return errStopScan
			}
			bg := a.groups[bgIdx]
			bgEnd := bg.item.Start + bg.item.Length
			rangeEnd := rangeStart + rangeLen
			if rangeEnd > bgEnd {
				scanErr = fmt.Sprintf("FREE_SPACE_BITMAP [0x%x, 0x%x) exceeds BG end 0x%x", rangeStart, rangeEnd, bgEnd)
				return errStopScan
			}
			requiredBits := rangeLen / sectorSize
			if uint64(len(item.Data))*8 < requiredBits {
				scanErr = fmt.Sprintf("FREE_SPACE_BITMAP [0x%x, +0x%x) truncated (%d bytes for %d bits)",
					rangeStart, rangeLen, len(item.Data), requiredBits)
				return errStopScan
			}
			freeList := accums[bgIdx].freeIntervals
			if len(freeList) > 0 && freeList[len(freeList)-1].end > rangeStart {
				scanErr = fmt.Sprintf("overlapping FREE_SPACE_BITMAP at 0x%x in BG 0x%x", rangeStart, bg.item.Start)
				return errStopScan
			}
			accums[bgIdx].freeIntervals = decodeFreeSpaceBitmap(rangeStart, rangeLen, item.Data, sectorSize, freeList)
			return nil

		default:
			scanErr = fmt.Sprintf("unexpected FREE_SPACE_TREE key type %d at 0x%x", item.Key.Type, item.Key.ObjectID)
			return errStopScan
		}
	})
	if err != nil {
		return nodesRead, fmt.Sprintf("FREE_SPACE_TREE read failed: %v", err), false
	}
	if scanErr != "" {
		return nodesRead, scanErr, false
	}

	// Complement free intervals -> allocated intervals for every BG and strictly reconcile
	// FREE_SPACE_INFO.ExtentCount AND sum(Allocated) == bg.item.Used!
	for i := 0; i < bgCount; i++ {
		bg := a.groups[i]
		acc := &accums[i]
		if !acc.infoFound {
			return nodesRead, fmt.Sprintf("missing FREE_SPACE_INFO for BG 0x%x", bg.item.Start), false
		}
		if uint32(len(acc.freeIntervals)) != acc.recordedExtentCount {
			return nodesRead, fmt.Sprintf("FREE_SPACE_INFO extent_count mismatch for BG 0x%x (recorded=%d, decoded=%d)",
				bg.item.Start, acc.recordedExtentCount, len(acc.freeIntervals)), false
		}

		bgStart := bg.item.Start
		bgEnd := bgStart + bg.item.Length
		cur := bgStart
		var allocSum uint64

		bg.allocated = make([]interval, 0, len(acc.freeIntervals)+1)
		for _, fv := range acc.freeIntervals {
			if fv.start < cur || fv.end > bgEnd || fv.end <= fv.start {
				return nodesRead, fmt.Sprintf("invalid free interval [0x%x, 0x%x) in BG 0x%x", fv.start, fv.end, bgStart), false
			}
			if fv.start > cur {
				bg.allocated = append(bg.allocated, interval{start: cur, end: fv.start})
				allocSum += fv.start - cur
			}
			cur = fv.end
		}
		if cur < bgEnd {
			bg.allocated = append(bg.allocated, interval{start: cur, end: bgEnd})
			allocSum += bgEnd - cur
		}
		if allocSum != bg.item.Used {
			return nodesRead, fmt.Sprintf("BG 0x%x allocated sum mismatch (fst_complement=%d, bg_used=%d)",
				bgStart, allocSum, bg.item.Used), false
		}
		if len(bg.allocated) > 0 {
			bg.hintCursor = bg.allocated[len(bg.allocated)-1].end
		} else {
			bg.hintCursor = bgStart
		}
	}

	return nodesRead, "", true
}

// decodeFreeSpaceBitmap decodes a FREE_SPACE_BITMAP item and merges contiguous free runs
// (including across adjacent bitmap item boundaries) into dest.
func decodeFreeSpaceBitmap(rangeStart, rangeLen uint64, bitmap []byte, sectorSize uint64, dest []interval) []interval {
	totalSectors := rangeLen / sectorSize
	maxBits := uint64(len(bitmap)) * 8
	if totalSectors < maxBits {
		maxBits = totalSectors
	}
	inRun := false
	var runStart uint64
	for bit := uint64(0); bit < maxBits; bit++ {
		isFree := (bitmap[bit>>3] & (1 << (bit & 7))) != 0
		if isFree && !inRun {
			runStart = rangeStart + bit*sectorSize
			inRun = true
		} else if !isFree && inRun {
			dest = insertInterval(dest, interval{start: runStart, end: rangeStart + bit*sectorSize})
			inRun = false
		}
	}
	if inRun {
		dest = insertInterval(dest, interval{start: runStart, end: rangeStart + maxBits*sectorSize})
	}
	return dest
}

func (a *spaceAllocator) findBG(addr uint64) *bgState {
	idx := sort.Search(len(a.groups), func(i int) bool {
		return a.groups[i].item.Start > addr
	}) - 1
	if idx < 0 {
		return nil
	}
	bg := a.groups[idx]
	if addr >= bg.item.Start && addr < bg.item.Start+bg.item.Length {
		return bg
	}
	return nil
}

func (a *spaceAllocator) addBG(item BlockGroupItem) *bgState {
	bg := &bgState{
		item:         item,
		hintCursor:   item.Start,
		dirty:        true,
		zoneCapacity: item.Length,
	}
	if a.fs != nil && a.fs.zoned {
		_ = a.fs.initZonedBGState(bg)
	}
	idx := sort.Search(len(a.groups), func(i int) bool {
		return a.groups[i].item.Start >= item.Start
	})
	a.groups = append(a.groups, nil)
	copy(a.groups[idx+1:], a.groups[idx:])
	a.groups[idx] = bg
	return bg
}

func (a *spaceAllocator) removeBG(start uint64) bool {
	idx := sort.Search(len(a.groups), func(i int) bool {
		return a.groups[i].item.Start >= start
	})
	if idx < len(a.groups) && a.groups[idx].item.Start == start {
		a.groups = append(a.groups[:idx], a.groups[idx+1:]...)
		return true
	}
	return false
}

func (a *spaceAllocator) totalUsedBytes() uint64 {
	var total uint64
	for _, bg := range a.groups {
		total += bg.item.Used
	}
	return total
}

// overlapsSuperblock checks whether any physical stripe of [logical, logical+length) overlaps any superblock copy.
// For RAID5/6 chunks, checks ALL data, P, and Q stripes of every touched Full Stripe so parity writes
// can never overwrite any superblock mirror.
func (a *spaceAllocator) overlapsSuperblock(logical, length uint64) bool {
	if c, err := a.fs.chunks.FindChunk(logical, length); err == nil && IsRaid56Profile(c.Type) {
		return Raid56FullStripeOverlapsSuperblock(c, logical, length)
	}
	segs, err := a.fs.chunks.MapSegments(logical, length)
	if err != nil {
		return true
	}
	for _, seg := range segs {
		for _, tgt := range seg.Targets {
			pStart := tgt.Offset
			pEnd := tgt.Offset + int64(seg.Length)
			for _, sbOff := range SuperblockOffsets {
				sbEnd := sbOff + SuperblockSize
				if pStart < sbEnd && pEnd > sbOff {
					return true
				}
			}
		}
	}
	return false
}

func (a *spaceAllocator) hasZonedHeadroom(requiredType uint64, minBytes uint64) bool {
	for _, bg := range a.groups {
		if bg.noAlloc || (bg.item.Flags&requiredType) == 0 {
			continue
		}
		capLen := bg.zoneCapacity
		if capLen == 0 {
			capLen = bg.item.Length
		}
		if bg.allocOffset <= capLen && capLen-bg.allocOffset >= minBytes {
			return true
		}
	}
	return false
}

// allocRange finds and reserves a contiguous range of size length aligned to align
// inside a block group matching requiredType (BlockGroupData, BlockGroupMetadata, or BlockGroupSystem).
func (a *spaceAllocator) allocRange(requiredType uint64, length, align uint64) (uint64, error) {
	return a.allocRangeWithProfile(requiredType, false, 0, length, align)
}

func (a *spaceAllocator) tryFindFreeGap(bg *bgState, start, limit, length, align uint64) (uint64, bool) {
	if limit <= start || limit-start < length {
		return 0, false
	}
	cursor := alignUp(start, align)
	allocIdx := sort.Search(len(bg.allocated), func(i int) bool {
		return bg.allocated[i].end > cursor
	})
	pinIdx := sort.Search(len(bg.pinned), func(i int) bool {
		return bg.pinned[i].end > cursor
	})
	pinFlightIdx := sort.Search(len(bg.pinnedInFlight), func(i int) bool {
		return bg.pinnedInFlight[i].end > cursor
	})
	pinAwaitIdx := sort.Search(len(bg.pinnedAwaitingFlat), func(i int) bool {
		return bg.pinnedAwaitingFlat[i].end > cursor
	})
	for cursor+length <= limit {
		for allocIdx < len(bg.allocated) && bg.allocated[allocIdx].end <= cursor {
			allocIdx++
		}
		if allocIdx < len(bg.allocated) && bg.allocated[allocIdx].start < cursor+length {
			cursor = alignUp(bg.allocated[allocIdx].end, align)
			continue
		}
		for pinIdx < len(bg.pinned) && bg.pinned[pinIdx].end <= cursor {
			pinIdx++
		}
		if pinIdx < len(bg.pinned) && bg.pinned[pinIdx].start < cursor+length {
			cursor = alignUp(bg.pinned[pinIdx].end, align)
			continue
		}
		for pinFlightIdx < len(bg.pinnedInFlight) && bg.pinnedInFlight[pinFlightIdx].end <= cursor {
			pinFlightIdx++
		}
		if pinFlightIdx < len(bg.pinnedInFlight) && bg.pinnedInFlight[pinFlightIdx].start < cursor+length {
			cursor = alignUp(bg.pinnedInFlight[pinFlightIdx].end, align)
			continue
		}
		for pinAwaitIdx < len(bg.pinnedAwaitingFlat) && bg.pinnedAwaitingFlat[pinAwaitIdx].end <= cursor {
			pinAwaitIdx++
		}
		if pinAwaitIdx < len(bg.pinnedAwaitingFlat) && bg.pinnedAwaitingFlat[pinAwaitIdx].start < cursor+length {
			cursor = alignUp(bg.pinnedAwaitingFlat[pinAwaitIdx].end, align)
			continue
		}
		if a.overlapsSuperblock(cursor, length) {
			cursor = alignUp(cursor+SuperblockSize, align)
			continue
		}
		return cursor, true
	}
	return 0, false
}

func (a *spaceAllocator) allocRangeWithProfile(requiredType uint64, filterProfile bool, targetProfile uint64, length, align uint64) (uint64, error) {
	if align == 0 {
		align = uint64(a.fs.sb.SectorSize)
	}
	for _, bg := range a.groups {
		if bg.noAlloc {
			continue
		}
		if bg.item.Flags&requiredType == 0 {
			continue
		}
		if filterProfile && (bg.item.Flags&BlockGroupProfileMask) != targetProfile {
			continue
		}
		if a.fs != nil && a.fs.zoned {
			capLen := bg.zoneCapacity
			if capLen == 0 {
				capLen = bg.item.Length
			}
			bgStart := bg.item.Start
			cursor := alignUp(bgStart+bg.allocOffset, align)
			if cursor < bgStart || cursor+length > bgStart+capLen {
				continue
			}
			bg.allocated = insertInterval(bg.allocated, interval{start: cursor, end: cursor + length})
			bg.item.Used += length
			bg.allocOffset = (cursor + length) - bgStart
			bg.hintCursor = cursor + length
			bg.dirty = true
			return cursor, nil
		}
		if bg.item.Length-bg.item.Used < length {
			continue
		}
		bgStart := bg.item.Start
		bgEnd := bg.item.Start + bg.item.Length
		hint := bg.hintCursor
		if hint < bgStart || hint > bgEnd {
			hint = bgStart
		}

		found, ok := a.tryFindFreeGap(bg, hint, bgEnd, length, align)
		if !ok && hint > bgStart {
			wrapLimit := hint + length
			if wrapLimit > bgEnd || wrapLimit < hint {
				wrapLimit = bgEnd
			}
			found, ok = a.tryFindFreeGap(bg, bgStart, wrapLimit, length, align)
		}
		if ok {
			bg.allocated = insertInterval(bg.allocated, interval{start: found, end: found + length})
			bg.item.Used += length
			bg.hintCursor = found + length
			bg.dirty = true
			return found, nil
		}
	}
	return 0, fmt.Errorf("%w: cannot allocate %d bytes for type %s", ErrNoSpace, length, BlockGroupFlagsString(requiredType))
}

// freeRange marks [addr, addr+length) as freed; if pin is true, prevents reuse until next transaction.
func (a *spaceAllocator) freeRange(addr, length uint64, pin bool) error {
	bg := a.findBG(addr)
	if bg == nil {
		return fmt.Errorf("btrfs: freeRange 0x%x len %d: no owning block group", addr, length)
	}
	var removed uint64
	bg.allocated, removed = removeInterval(bg.allocated, interval{start: addr, end: addr + length})
	if removed > 0 {
		if bg.item.Used >= removed {
			bg.item.Used -= removed
		} else {
			bg.item.Used = 0
		}
		bg.dirty = true
	}
	if pin {
		bg.pinned = insertInterval(bg.pinned, interval{start: addr, end: addr + length})
	}
	return nil
}

func rebuildPinnedAwaitingFlat(bg *bgState) {
	if len(bg.pinnedAwaiting) == 0 {
		bg.pinnedAwaitingFlat = nil
		return
	}
	flat := make([]interval, 0, len(bg.pinnedAwaiting))
	for _, e := range bg.pinnedAwaiting {
		flat = insertInterval(flat, e.iv)
	}
	bg.pinnedAwaitingFlat = flat
}

// promotePinnedToInFlight moves current tx pinned spans into pinnedInFlight (tagged with gen)
// and resets per-BG dirty flags when Phase 2 publishes provisional roots before Phase 3 barriers finish.
func (a *spaceAllocator) promotePinnedToInFlight(gen uint64) {
	for _, bg := range a.groups {
		if len(bg.pinned) > 0 {
			for _, iv := range bg.pinned {
				bg.pinnedInFlight = insertInterval(bg.pinnedInFlight, iv)
			}
			bg.pinned = nil
			bg.pinnedInFlightGen = gen
		}
		bg.dirty = false
	}
}

// deferInFlightPinnedToAwaitingSync is called when gen's pre_sb_sync succeeded (making all superblocks
// < gen durable) while post_sb_sync was deferred for gen. It releases pinnedAwaiting entries with
// freeGen < gen and moves gen's pinnedInFlight spans into pinnedAwaiting tagged with freeGen = gen.
func (a *spaceAllocator) deferInFlightPinnedToAwaitingSync(gen uint64) {
	for _, bg := range a.groups {
		changed := false
		if len(bg.pinnedAwaiting) > 0 {
			kept := bg.pinnedAwaiting[:0]
			for _, e := range bg.pinnedAwaiting {
				if e.freeGen >= gen {
					kept = append(kept, e)
				} else {
					changed = true
				}
			}
			if len(kept) == 0 {
				bg.pinnedAwaiting = nil
			} else {
				bg.pinnedAwaiting = kept
			}
		}
		if len(bg.pinnedInFlight) > 0 {
			tagGen := bg.pinnedInFlightGen
			if tagGen == 0 {
				tagGen = gen
			}
			for _, iv := range bg.pinnedInFlight {
				bg.pinnedAwaiting = append(bg.pinnedAwaiting, pinnedGenEntry{freeGen: tagGen, iv: iv})
			}
			bg.pinnedInFlight = nil
			bg.pinnedInFlightGen = 0
			changed = true
		}
		if changed {
			rebuildPinnedAwaitingFlat(bg)
		}
	}
}

// releaseSyncedPinsUpTo releases pinnedInFlight (if <= maxSyncedGen) and all pinnedAwaiting entries
// with freeGen <= maxSyncedGen once a device SyncAll() guarantees superblocks <= maxSyncedGen are durable.
// Leaves any active next-gen bg.pinned untouched.
func (a *spaceAllocator) releaseSyncedPinsUpTo(maxSyncedGen uint64) {
	for _, bg := range a.groups {
		if len(bg.pinnedInFlight) > 0 && bg.pinnedInFlightGen <= maxSyncedGen {
			bg.pinnedInFlight = nil
			bg.pinnedInFlightGen = 0
		}
		if len(bg.pinnedAwaiting) > 0 {
			kept := bg.pinnedAwaiting[:0]
			changed := false
			for _, e := range bg.pinnedAwaiting {
				if e.freeGen > maxSyncedGen {
					kept = append(kept, e)
				} else {
					changed = true
				}
			}
			if changed {
				if len(kept) == 0 {
					bg.pinnedAwaiting = nil
					bg.pinnedAwaitingFlat = nil
				} else {
					bg.pinnedAwaiting = kept
					rebuildPinnedAwaitingFlat(bg)
				}
			}
		}
	}
}

// unpinSyncedUpTo releases bg.pinned, bg.pinnedInFlight, bg.dirty, and all pinnedAwaiting <= maxSyncedGen
// (used after a full synchronous post_sb_sync commit holding fs.mu).
func (a *spaceAllocator) unpinSyncedUpTo(maxSyncedGen uint64) {
	for _, bg := range a.groups {
		bg.pinned = nil
		bg.dirty = false
	}
	a.releaseSyncedPinsUpTo(maxSyncedGen)
}

// hasPinnedAwaitingSync reports whether any block group holds spans pinned awaiting post_sb_sync.
func (a *spaceAllocator) hasPinnedAwaitingSync() bool {
	if a == nil {
		return false
	}
	for _, bg := range a.groups {
		if len(bg.pinnedAwaiting) > 0 {
			return true
		}
	}
	return false
}

// totalPinnedAwaitingBytes returns the total logical bytes currently pinned awaiting post_sb_sync.
func (a *spaceAllocator) totalPinnedAwaitingBytes() uint64 {
	if a == nil {
		return 0
	}
	var sum uint64
	for _, bg := range a.groups {
		for _, iv := range bg.pinnedAwaitingFlat {
			sum += iv.end - iv.start
		}
	}
	return sum
}

// extractPinnedAwaitingSync snapshots all pinnedAwaiting entries across all BGs so they can be
// preserved if the spaceAllocator is discarded and rebuilt after a pre-publish rollback.
func (a *spaceAllocator) extractPinnedAwaitingSync() []pinnedGenEntry {
	if a == nil {
		return nil
	}
	var out []pinnedGenEntry
	for _, bg := range a.groups {
		out = append(out, bg.pinnedAwaiting...)
	}
	return out
}

// restorePinnedAwaitingSync re-applies preserved pinnedAwaiting entries to a freshly built allocator.
func (a *spaceAllocator) restorePinnedAwaitingSync(entries []pinnedGenEntry) {
	if a == nil || len(entries) == 0 {
		return
	}
	touched := make(map[*bgState]struct{})
	for _, e := range entries {
		bg := a.findBG(e.iv.start)
		if bg == nil {
			continue
		}
		bg.pinnedAwaiting = append(bg.pinnedAwaiting, e)
		touched[bg] = struct{}{}
	}
	for bg := range touched {
		rebuildPinnedAwaitingFlat(bg)
	}
}

// clearInFlightPinned releases pinnedInFlight ranges once Phase 3 post-superblock sync completes.
func (a *spaceAllocator) clearInFlightPinned() {
	for _, bg := range a.groups {
		bg.pinnedInFlight = nil
		bg.pinnedInFlightGen = 0
	}
}

// unpinAll releases all pinned ranges and clears per-BG dirty flags after a transaction commits.
func (a *spaceAllocator) unpinAll() {
	for _, bg := range a.groups {
		bg.pinned = nil
		bg.pinnedInFlight = nil
		bg.pinnedInFlightGen = 0
		bg.pinnedAwaiting = nil
		bg.pinnedAwaitingFlat = nil
		bg.dirty = false
	}
}

// freeSpaceIntervals returns the exact free space intervals inside bg (complement of bg.allocated).
// This matches what Btrfs FREE_SPACE_TREE expects for the committed transaction.
func freeSpaceIntervals(bg *bgState) []interval {
	bgStart := bg.item.Start
	bgEnd := bg.item.Start + bg.item.Length
	var free []interval
	cur := bgStart
	for _, iv := range bg.allocated {
		if iv.start > cur {
			free = append(free, interval{start: cur, end: iv.start})
		}
		if iv.end > cur {
			cur = iv.end
		}
	}
	if cur < bgEnd {
		free = append(free, interval{start: cur, end: bgEnd})
	}
	return free
}

func alignUp(v, align uint64) uint64 {
	if align <= 1 {
		return v
	}
	return ((v + align - 1) / align) * align
}

// insertInterval adds iv into a sorted non-overlapping slice (merging adjacent/overlapping spans).
// Fast O(1) amortized tail-append/merge path avoids O(N^2) allocations during sequential scans/allocations.
func insertInterval(list []interval, iv interval) []interval {
	if iv.end <= iv.start {
		return list
	}
	n := len(list)
	if n == 0 {
		return append(list, iv)
	}
	last := &list[n-1]
	if last.end < iv.start {
		return append(list, iv)
	}
	if last.start <= iv.start && last.end >= iv.start {
		if iv.end > last.end {
			last.end = iv.end
		}
		return list
	}

	res := make([]interval, 0, n+1)
	inserted := false
	for _, cur := range list {
		if cur.end < iv.start {
			res = append(res, cur)
		} else if iv.end < cur.start {
			if !inserted {
				res = append(res, iv)
				inserted = true
			}
			res = append(res, cur)
		} else {
			if cur.start < iv.start {
				iv.start = cur.start
			}
			if cur.end > iv.end {
				iv.end = cur.end
			}
		}
	}
	if !inserted {
		res = append(res, iv)
	}
	return res
}

// removeInterval subtracts iv from a sorted non-overlapping slice and returns total bytes removed.
func removeInterval(list []interval, iv interval) ([]interval, uint64) {
	if iv.end <= iv.start {
		return list, 0
	}
	res := make([]interval, 0, len(list)+1)
	var removed uint64
	for _, cur := range list {
		if cur.end <= iv.start || cur.start >= iv.end {
			res = append(res, cur)
			continue
		}
		ovStart := max(cur.start, iv.start)
		ovEnd := min(cur.end, iv.end)
		removed += ovEnd - ovStart
		if cur.start < iv.start {
			res = append(res, interval{start: cur.start, end: iv.start})
		}
		if cur.end > iv.end {
			res = append(res, interval{start: iv.end, end: cur.end})
		}
	}
	return res, removed
}

func unionIntervals(a, b []interval) []interval {
	if len(b) == 0 {
		return a
	}
	if len(a) == 0 {
		return b
	}
	all := make([]interval, 0, len(a)+len(b))
	all = append(all, a...)
	all = append(all, b...)
	sort.Slice(all, func(i, j int) bool {
		if all[i].start != all[j].start {
			return all[i].start < all[j].start
		}
		return all[i].end < all[j].end
	})
	merged := make([]interval, 0, len(all))
	for _, iv := range all {
		if len(merged) == 0 || merged[len(merged)-1].end < iv.start {
			merged = append(merged, iv)
		} else if iv.end > merged[len(merged)-1].end {
			merged[len(merged)-1].end = iv.end
		}
	}
	return merged
}
