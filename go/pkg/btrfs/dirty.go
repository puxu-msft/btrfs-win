package btrfs

import "sort"

type inodeKey struct {
	subvolID uint64
	ino      uint64
}

type dirtySeg struct {
	off  uint64
	data []byte
}

func (s dirtySeg) end() uint64 {
	return s.off + uint64(len(s.data))
}

// dirtyFile coalesces sequential and random writes for a single inode in memory
// before flushing them as large contiguous COW extents during transaction commit.
type dirtyFile struct {
	segs                []dirtySeg // sorted by off, non-overlapping
	size                uint64     // latest logical EOF
	hasTruncate         bool       // whether file was truncated below its on-disk committed size
	truncatedTo         uint64     // lowest size truncated to since last commit
	dirtyBytes          uint64     // sum of len(seg.data) across segs
	baseInode           InodeItem  // cached inode snapshot for O(1) StatByIno without B-tree lookup
	hasBase             bool
	atime               Timespec
	hasATime            bool
	mtime               Timespec
	ctime               Timespec
	hasTimes            bool
	hasExplicitMTime    bool
	hasCompressOverride bool
	compressOverride    uint8
}

func newDirtyFile(in InodeItem) *dirtyFile {
	return &dirtyFile{
		size:        in.Size,
		truncatedTo: in.Size,
		baseInode:   in,
		hasBase:     true,
	}
}

func (df *dirtyFile) liveInode() InodeItem {
	in := df.baseInode
	in.Size = df.size
	if df.hasATime {
		in.ATime = df.atime
	}
	if df.hasTimes {
		in.MTime = df.mtime
		in.CTime = df.ctime
	}
	return in
}

const (
	initialSmallSegCap = 4 * 1024
	appendGrowMinCap   = 64 * 1024
)

// write merges data at [off, off+len(data)) into df.segs and returns the signed change in dirtyBytes.
func (df *dirtyFile) write(off uint64, data []byte, now Timespec) int64 {
	if len(data) == 0 {
		return 0
	}
	oldDirty := df.dirtyBytes
	newStart := off
	newEnd := off + uint64(len(data))
	if newEnd > df.size {
		df.size = newEnd
	}
	df.mtime = now
	df.ctime = now
	df.hasTimes = true

	n := len(df.segs)
	// Fast path 1: contiguous append to tail segment (sequential write hot path).
	if n > 0 {
		last := &df.segs[n-1]
		lastEnd := last.end()
		if newStart == lastEnd && uint64(len(last.data))+uint64(len(data)) <= maxDataExtent {
			need := len(last.data) + len(data)
			if need > cap(last.data) {
				newCap := max(cap(last.data)*2, appendGrowMinCap)
				if newCap < need {
					newCap = need
				}
				if uint64(newCap) > maxDataExtent {
					newCap = int(maxDataExtent)
				}
				grown := make([]byte, len(last.data), newCap)
				copy(grown, last.data)
				last.data = grown
			}
			last.data = append(last.data, data...)
			df.dirtyBytes += uint64(len(data))
			return int64(df.dirtyBytes) - int64(oldDirty)
		}
		if newStart >= lastEnd {
			cpCap := len(data)
			if cpCap < initialSmallSegCap {
				cpCap = initialSmallSegCap
			}
			cp := make([]byte, len(data), cpCap)
			copy(cp, data)
			df.segs = append(df.segs, dirtySeg{off: newStart, data: cp})
			df.dirtyBytes += uint64(len(data))
			return int64(df.dirtyBytes) - int64(oldDirty)
		}
	}

	if n == 0 {
		cpCap := len(data)
		if cpCap < initialSmallSegCap {
			cpCap = initialSmallSegCap
		}
		cp := make([]byte, len(data), cpCap)
		copy(cp, data)
		df.segs = append(df.segs, dirtySeg{off: newStart, data: cp})
		df.dirtyBytes += uint64(len(data))
		return int64(df.dirtyBytes) - int64(oldDirty)
	}

	// Binary search first segment whose end >= newStart.
	lo := sort.Search(n, func(i int) bool {
		return df.segs[i].end() >= newStart
	})

	// Fast path 2: strictly contained inside an existing segment (repeated random overwrite).
	if lo < n && df.segs[lo].off <= newStart && df.segs[lo].end() >= newEnd {
		copy(df.segs[lo].data[newStart-df.segs[lo].off:], data)
		return 0
	}

	// Avoid coalescing with an adjacent-only left segment if doing so would exceed maxDataExtent.
	if lo < n && df.segs[lo].end() == newStart && uint64(len(df.segs[lo].data))+uint64(len(data)) > maxDataExtent {
		lo++
	}

	// Find hi: first segment whose off > newEnd (or adjacent-only right segment that would exceed maxDataExtent).
	hi := lo
	mergedStart := newStart
	mergedEnd := newEnd
	if lo < n && df.segs[lo].off < mergedStart {
		mergedStart = df.segs[lo].off
	}
	for hi < n {
		seg := df.segs[hi]
		if seg.off > mergedEnd {
			break
		}
		if seg.off == mergedEnd && (seg.end()-mergedStart) > maxDataExtent {
			break
		}
		if seg.end() > mergedEnd {
			mergedEnd = seg.end()
		}
		hi++
	}

	// Subtract replaced segments from dirtyBytes.
	var removedBytes uint64
	for i := lo; i < hi; i++ {
		removedBytes += uint64(len(df.segs[i].data))
	}

	// Assemble merged span [mergedStart, mergedEnd).
	mergedLen := mergedEnd - mergedStart
	merged := make([]byte, mergedLen)
	for i := lo; i < hi; i++ {
		seg := df.segs[i]
		copy(merged[seg.off-mergedStart:], seg.data)
	}
	copy(merged[newStart-mergedStart:], data)

	// Split back into <= maxDataExtent chunks if large random writes bridged multiple segments.
	var replacement []dirtySeg
	for pos := uint64(0); pos < mergedLen; pos += maxDataExtent {
		chunkLen := min(maxDataExtent, mergedLen-pos)
		var chunk []byte
		if pos == 0 && chunkLen == mergedLen {
			chunk = merged
		} else {
			chunk = make([]byte, chunkLen)
			copy(chunk, merged[pos:pos+chunkLen])
		}
		replacement = append(replacement, dirtySeg{
			off:  mergedStart + pos,
			data: chunk,
		})
	}

	// Splice replacement into df.segs[lo:hi].
	tailCount := n - hi
	newN := lo + len(replacement) + tailCount
	if newN <= cap(df.segs) {
		df.segs = df.segs[:newN]
		copy(df.segs[lo+len(replacement):], df.segs[hi:n])
		copy(df.segs[lo:], replacement)
	} else {
		grown := make([]dirtySeg, newN)
		copy(grown[:lo], df.segs[:lo])
		copy(grown[lo:], replacement)
		copy(grown[lo+len(replacement):], df.segs[hi:n])
		df.segs = grown
	}

	df.dirtyBytes = df.dirtyBytes - removedBytes + mergedLen
	return int64(df.dirtyBytes) - int64(oldDirty)
}

// truncate adjusts df to newSize and returns the signed change in dirtyBytes.
func (df *dirtyFile) truncate(newSize uint64, now Timespec) int64 {
	oldDirty := df.dirtyBytes
	if newSize < df.size {
		// Drop or trim segments extending past newSize.
		kept := df.segs[:0]
		var newDirty uint64
		for _, seg := range df.segs {
			if seg.off >= newSize {
				continue
			}
			if seg.end() > newSize {
				seg.data = seg.data[:newSize-seg.off]
			}
			newDirty += uint64(len(seg.data))
			kept = append(kept, seg)
		}
		df.segs = kept
		df.dirtyBytes = newDirty
		if !df.hasTruncate || newSize < df.truncatedTo {
			df.hasTruncate = true
			df.truncatedTo = newSize
		}
	}
	df.size = newSize
	df.mtime = now
	df.ctime = now
	df.hasTimes = true
	return int64(df.dirtyBytes) - int64(oldDirty)
}

// overlayRead overlays all dirty segments overlapping [off, off+len(dst)) onto dst.
func (df *dirtyFile) overlayRead(dst []byte, off uint64) {
	if len(df.segs) == 0 || len(dst) == 0 {
		return
	}
	endOff := off + uint64(len(dst))
	idx := sort.Search(len(df.segs), func(i int) bool {
		return df.segs[i].end() > off
	})
	for i := idx; i < len(df.segs); i++ {
		seg := df.segs[i]
		if seg.off >= endOff {
			break
		}
		ovStart := max(seg.off, off)
		ovEnd := min(seg.end(), endOff)
		copy(dst[ovStart-off:ovEnd-off], seg.data[ovStart-seg.off:ovEnd-seg.off])
	}
}

// fullyCovered returns true if [off, off+length) is completely covered by a single dirty segment.
func (df *dirtyFile) fullyCovered(off, length uint64) ([]byte, bool) {
	if len(df.segs) == 0 || length == 0 {
		return nil, false
	}
	endOff := off + length
	idx := sort.Search(len(df.segs), func(i int) bool {
		return df.segs[i].end() > off
	})
	if idx < len(df.segs) && df.segs[idx].off <= off && df.segs[idx].end() >= endOff {
		rel := off - df.segs[idx].off
		return df.segs[idx].data[rel : rel+length], true
	}
	return nil, false
}

// mergeOlderUnder merges an older failed-flush state underneath this newer dirtyFile
// (newer bytes and newer truncates win). Used only on commit rollback so double-buffered
// same-inode writes never lose in-memory visibility. Returns signed delta in df.dirtyBytes.
func (df *dirtyFile) mergeOlderUnder(older *dirtyFile) int64 {
	if older == nil {
		return 0
	}
	oldNewerBytes := df.dirtyBytes

	// Clip older segments ONLY by the NEWER batch's truncate limit, never by older.truncatedTo
	// (older.segs already reflects writes that happened AFTER older.truncatedTo!).
	newerLimit := uint64(^uint64(0))
	if df.hasTruncate {
		newerLimit = df.truncatedTo
	}
	if older.hasTruncate {
		if !df.hasTruncate || older.truncatedTo < df.truncatedTo {
			df.hasTruncate = true
			df.truncatedTo = older.truncatedTo
		}
	}

	savedNewer := append([]dirtySeg(nil), df.segs...)
	df.segs = df.segs[:0]
	df.dirtyBytes = 0

	curLogicalSize := df.size
	savedHasATime := df.hasATime || older.hasATime
	savedATime := df.atime
	if !df.hasATime {
		savedATime = older.atime
	}
	savedHasTimes := df.hasTimes || older.hasTimes
	savedMTime := df.mtime
	savedCTime := df.ctime
	if !df.hasTimes {
		savedMTime = older.mtime
		savedCTime = older.ctime
	}
	savedExplicitMTime := df.hasExplicitMTime || (!df.hasTimes && older.hasExplicitMTime)
	if !df.hasCompressOverride && older.hasCompressOverride {
		df.hasCompressOverride = true
		df.compressOverride = older.compressOverride
	}

	dummyNow := savedMTime
	for _, seg := range older.segs {
		if seg.off >= newerLimit {
			continue
		}
		keep := uint64(len(seg.data))
		if newerLimit-seg.off < keep {
			keep = newerLimit - seg.off
		}
		if keep > 0 {
			df.write(seg.off, seg.data[:keep], dummyNow)
		}
	}
	for _, seg := range savedNewer {
		df.write(seg.off, seg.data, dummyNow)
	}

	df.size = curLogicalSize
	df.hasATime = savedHasATime
	df.atime = savedATime
	df.hasTimes = savedHasTimes
	df.mtime = savedMTime
	df.ctime = savedCTime
	df.hasExplicitMTime = savedExplicitMTime
	if older.hasBase {
		df.baseInode = older.baseInode
		df.hasBase = true
	}
	return int64(df.dirtyBytes) - int64(oldNewerBytes)
}
