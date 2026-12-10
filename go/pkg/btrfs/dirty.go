package btrfs

import (
	"sort"
	"sync"
)

// Tiered writeback buffer pools covering 4 KiB up to maxDataExtent (8 MiB).
// Small files (< 64 KiB) start at 4 KiB without wasting RAM, while sequential multi-MiB streams
// reuse already-faulted physical pages across commits without heap churn or Go zero-fill stalls.
var dirtySegTierSizes = [...]int{
	4 * 1024,        // tier 0: 4 KiB
	16 * 1024,       // tier 1: 16 KiB
	64 * 1024,       // tier 2: 64 KiB
	256 * 1024,      // tier 3: 256 KiB
	1 * 1024 * 1024, // tier 4: 1 MiB
	2 * 1024 * 1024, // tier 5: 2 MiB
	4 * 1024 * 1024, // tier 6: 4 MiB
	8 * 1024 * 1024, // tier 7: 8 MiB (maxDataExtent)
}

var dirtySegPools [len(dirtySegTierSizes)]sync.Pool

func init() {
	for i, sz := range dirtySegTierSizes {
		size := sz
		dirtySegPools[i] = sync.Pool{
			New: func() any {
				b := make([]byte, size)
				return &b
			},
		}
	}
}

func dirtySegTierFor(need int) int {
	for i, sz := range dirtySegTierSizes {
		if need <= sz {
			return i
		}
	}
	return -1
}

func dirtySegTierExact(capacity int) int {
	for i, sz := range dirtySegTierSizes {
		if capacity == sz {
			return i
		}
	}
	return -1
}

func getDirtyBuf(length, minCap int) (*[]byte, []byte) {
	wantCap := max(length, minCap)
	idx := dirtySegTierFor(wantCap)
	if idx < 0 {
		// Never pool oversized buffers (> 8 MiB).
		return nil, make([]byte, length, wantCap)
	}
	p := dirtySegPools[idx].Get().(*[]byte)
	return p, (*p)[:length]
}

func putDirtyBuf(p *[]byte) {
	if p == nil {
		return
	}
	idx := dirtySegTierExact(cap(*p))
	if idx < 0 {
		return
	}
	*p = (*p)[:cap(*p)]
	dirtySegPools[idx].Put(p)
}

type inodeKey struct {
	subvolID uint64
	ino      uint64
}

type dirtySeg struct {
	off     uint64
	data    []byte
	poolPtr *[]byte // non-nil iff data is backed by a dirtySegPools buffer owned exclusively by this dirtySeg
}

func (s dirtySeg) end() uint64 {
	return s.off + uint64(len(s.data))
}

func (s *dirtySeg) release() {
	if s.poolPtr != nil {
		putDirtyBuf(s.poolPtr)
		s.poolPtr = nil
	}
	s.data = nil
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
	streamContinuation  bool // true only when created via double-buffering from an in-flight >= 1 MiB stream
}

func newDirtyFile(in InodeItem) *dirtyFile {
	return &dirtyFile{
		size:        in.Size,
		truncatedTo: in.Size,
		baseInode:   in,
		hasBase:     true,
	}
}

// release returns all exclusively owned pooled segment buffers back to dirtySegPools.
// Must ONLY be called after df is completely detached from dirtyFiles, flushingFiles, and pendingDataIO.
func (df *dirtyFile) release() {
	if df == nil {
		return
	}
	for i := range df.segs {
		df.segs[i].release()
	}
	df.segs = nil
}

func releaseDirtyBatch(batch map[inodeKey]*dirtyFile) {
	for _, df := range batch {
		df.release()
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
	initialSmallSegCap        = 4 * 1024
	appendGrowMinCap          = 64 * 1024
	directMaxExtentWriteLen   = 2 * 1024 * 1024 // bulk writes >= 2 MiB (e.g. WinFsp 2.67/4 MiB) borrow warm 8 MiB pool directly
	streamDirectMaxExtentOff  = 1 * 1024 * 1024 // post-swap continuations >= 1 MiB with >= 64 KiB writes borrow 8 MiB directly
	streamGrowJumpThreshold   = 1 * 1024 * 1024 // once a tail segment exceeds 1 MiB, jump straight to warm 8 MiB pool
	streamMinChunkForDirect8M = 64 * 1024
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
				if need > streamGrowJumpThreshold {
					newCap = int(maxDataExtent)
				}
				if newCap < need {
					newCap = need
				}
				if uint64(newCap) > maxDataExtent {
					newCap = int(maxDataExtent)
				}
				newPtr, grown := getDirtyBuf(len(last.data), newCap)
				copy(grown, last.data)
				oldPtr := last.poolPtr
				last.data = grown
				last.poolPtr = newPtr
				putDirtyBuf(oldPtr)
			}
			last.data = append(last.data, data...)
			df.dirtyBytes += uint64(len(data))
			return int64(df.dirtyBytes) - int64(oldDirty)
		}
		if newStart >= lastEnd {
			minCap := len(data)
			if (newStart == lastEnd && uint64(len(last.data))+uint64(len(data)) > maxDataExtent) || len(data) >= directMaxExtentWriteLen {
				// Sequential streaming overflowing an 8 MiB segment (or bulk >= 2 MiB write):
				// borrow a warm 8 MiB pooled buffer directly to avoid intermediate growth copies.
				minCap = int(maxDataExtent)
			} else if minCap < initialSmallSegCap {
				minCap = initialSmallSegCap
			}
			p, cp := getDirtyBuf(len(data), minCap)
			copy(cp, data)
			df.segs = append(df.segs, dirtySeg{off: newStart, data: cp, poolPtr: p})
			df.dirtyBytes += uint64(len(data))
			return int64(df.dirtyBytes) - int64(oldDirty)
		}
	}

	if n == 0 {
		minCap := len(data)
		if len(data) >= directMaxExtentWriteLen ||
			(df.streamContinuation && len(data) >= streamMinChunkForDirect8M && newStart == df.baseInode.Size) {
			minCap = int(maxDataExtent)
		} else if minCap < initialSmallSegCap {
			minCap = initialSmallSegCap
		}
		p, cp := getDirtyBuf(len(data), minCap)
		copy(cp, data)
		df.segs = append(df.segs, dirtySeg{off: newStart, data: cp, poolPtr: p})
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

	// Assemble merged span [mergedStart, mergedEnd) and return replaced pooled buffers.
	mergedLen := mergedEnd - mergedStart
	var replacement []dirtySeg
	if mergedLen <= maxDataExtent {
		mp, merged := getDirtyBuf(int(mergedLen), int(mergedLen))
		for i := lo; i < hi; i++ {
			seg := df.segs[i]
			copy(merged[seg.off-mergedStart:], seg.data)
		}
		copy(merged[newStart-mergedStart:], data)
		for i := lo; i < hi; i++ {
			df.segs[i].release()
		}
		replacement = []dirtySeg{{
			off:     mergedStart,
			data:    merged,
			poolPtr: mp,
		}}
	} else {
		merged := make([]byte, mergedLen)
		for i := lo; i < hi; i++ {
			seg := df.segs[i]
			copy(merged[seg.off-mergedStart:], seg.data)
		}
		copy(merged[newStart-mergedStart:], data)
		for i := lo; i < hi; i++ {
			df.segs[i].release()
		}
		for pos := uint64(0); pos < mergedLen; pos += maxDataExtent {
			chunkLen := min(maxDataExtent, mergedLen-pos)
			cpPtr, chunk := getDirtyBuf(int(chunkLen), int(chunkLen))
			copy(chunk, merged[pos:pos+chunkLen])
			replacement = append(replacement, dirtySeg{
				off:     mergedStart + pos,
				data:    chunk,
				poolPtr: cpPtr,
			})
		}
	}

	// Splice replacement into df.segs[lo:hi].
	tailCount := n - hi
	newN := lo + len(replacement) + tailCount
	if newN <= cap(df.segs) {
		oldLen := len(df.segs)
		df.segs = df.segs[:newN]
		copy(df.segs[lo+len(replacement):], df.segs[hi:n])
		copy(df.segs[lo:], replacement)
		if newN < oldLen {
			clear(df.segs[newN:oldLen])
		}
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
		// Drop or trim segments extending past newSize, returning dropped pooled buffers immediately.
		oldLen := len(df.segs)
		kept := df.segs[:0]
		var newDirty uint64
		for i := range df.segs {
			seg := df.segs[i]
			if seg.off >= newSize {
				seg.release()
				continue
			}
			if seg.end() > newSize {
				seg.data = seg.data[:newSize-seg.off]
			}
			newDirty += uint64(len(seg.data))
			kept = append(kept, seg)
		}
		clear(df.segs[len(kept):oldLen])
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
	clear(df.segs)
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
	// Release replaced savedNewer and consumed older pooled buffers now that all bytes are copied.
	for i := range savedNewer {
		savedNewer[i].release()
	}
	older.release()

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
