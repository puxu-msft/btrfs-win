package btrfs

import (
	"fmt"
	"math"
	"sort"
)

type interval struct {
	start uint64
	end   uint64 // exclusive
}

type bgState struct {
	item      BlockGroupItem
	allocated []interval // sorted, non-overlapping extents currently allocated in EXTENT_TREE
	pinned    []interval // freed during current tx (excluded from allocation until next tx, NOT in allocated)
	dirty     bool       // whether used or free-space-tree needs updating
	noAlloc   bool       // temporarily excluded from new allocations (e.g. during balance evacuation)
}

// spaceAllocator tracks block groups, allocated spans, and pinned-freed spans within a transaction.
type spaceAllocator struct {
	fs     *FS
	groups []*bgState // sorted by item.Start
}

func newSpaceAllocator(fs *FS) (*spaceAllocator, error) {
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
		a.groups[i] = &bgState{item: bg}
	}

	// Scan all existing allocated extents from EXTENT_TREE into their owning block groups.
	nodeSize := uint64(fs.sb.NodeSize)
	minKey := DiskKey{ObjectID: 0, Type: 0, Offset: 0}
	maxKey := DiskKey{ObjectID: math.MaxUint64, Type: math.MaxUint8, Offset: math.MaxUint64}
	err = fs.ScanRange(fs.extentRoot.Bytenr, minKey, maxKey, func(item LeafItem) error {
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
		return nil, err
	}

	// Sanity check: recompute used bytes matches allocated intervals.
	for _, bg := range a.groups {
		var sum uint64
		for _, iv := range bg.allocated {
			sum += iv.end - iv.start
		}
		bg.item.Used = sum
	}
	return a, nil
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
	bg := &bgState{item: item, dirty: true}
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
func (a *spaceAllocator) overlapsSuperblock(logical, length uint64) bool {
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

// allocRange finds and reserves a contiguous range of size length aligned to align
// inside a block group matching requiredType (BlockGroupData, BlockGroupMetadata, or BlockGroupSystem).
func (a *spaceAllocator) allocRange(requiredType uint64, length, align uint64) (uint64, error) {
	return a.allocRangeWithProfile(requiredType, false, 0, length, align)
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
		if bg.item.Length-bg.item.Used < length {
			continue
		}
		// Compute unavailable intervals = allocated U pinned.
		busy := unionIntervals(bg.allocated, bg.pinned)
		bgStart := bg.item.Start
		bgEnd := bg.item.Start + bg.item.Length

		cursor := alignUp(bgStart, align)
		busyIdx := 0
		for cursor+length <= bgEnd {
			for busyIdx < len(busy) && busy[busyIdx].end <= cursor {
				busyIdx++
			}
			if busyIdx < len(busy) && busy[busyIdx].start < cursor+length {
				cursor = alignUp(busy[busyIdx].end, align)
				continue
			}
			// Also verify no stripe overlaps any superblock copy.
			if a.overlapsSuperblock(cursor, length) {
				cursor = alignUp(cursor+SuperblockSize, align)
				continue
			}
			// Reserve!
			bg.allocated = insertInterval(bg.allocated, interval{start: cursor, end: cursor + length})
			bg.item.Used += length
			bg.dirty = true
			return cursor, nil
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

// unpinAll releases all pinned ranges and clears per-BG dirty flags after a transaction commits.
func (a *spaceAllocator) unpinAll() {
	for _, bg := range a.groups {
		bg.pinned = nil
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
func insertInterval(list []interval, iv interval) []interval {
	if iv.end <= iv.start {
		return list
	}
	res := make([]interval, 0, len(list)+1)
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
