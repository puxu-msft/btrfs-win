package winfsp

import (
	"strings"
	"sync"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

const (
	DefaultDirCaseCacheMaxDirs    = 1024
	DefaultDirCaseCacheMaxEntries = 262144
)

type dirCacheKey struct {
	subvolID uint64
	dirIno   uint64
}

type caseBucket struct {
	primary    string
	collisions []string
}

func (b *caseBucket) match(requested string) string {
	if len(b.collisions) == 0 || b.primary == requested {
		return b.primary
	}
	for _, c := range b.collisions {
		if c == requested {
			return c
		}
	}
	return b.primary
}

type dirCacheEntry struct {
	key           dirCacheKey
	stamp         btrfs.DirStamp
	caseSensitive bool
	byLower       map[string]caseBucket
	entryCount    int
	prev, next    *dirCacheEntry
}

// DirCaseCache is a bounded LRU directory case-folding index cache for WinFsp case-insensitive
// path resolution. Eliminates O(M^2) full-directory scans during bulk creates/lookups while
// guaranteeing strict consistency via incremental mutation sync and per-directory DirStamp checks.
type DirCaseCache struct {
	mu              sync.Mutex
	dirs            map[dirCacheKey]*dirCacheEntry
	metrics         *btrfs.WinFspMetrics
	maxDirs         int
	maxTotalEntries int
	head            *dirCacheEntry
	tail            *dirCacheEntry
	totalEntries    int64
}

// NewDirCaseCache creates a bounded LRU DirCaseCache reporting stats to metrics (may be nil).
func NewDirCaseCache(metrics *btrfs.WinFspMetrics, maxDirs, maxTotalEntries int) *DirCaseCache {
	if maxDirs < 1 {
		maxDirs = DefaultDirCaseCacheMaxDirs
	}
	if maxTotalEntries < 1 {
		maxTotalEntries = DefaultDirCaseCacheMaxEntries
	}
	return &DirCaseCache{
		dirs:            make(map[dirCacheKey]*dirCacheEntry),
		metrics:         metrics,
		maxDirs:         maxDirs,
		maxTotalEntries: maxTotalEntries,
	}
}

func (c *DirCaseCache) setMetricsEntries(n int64) {
	if c.metrics != nil {
		c.metrics.CaseCacheEntries.Store(n)
	}
}

// CachedDirCount returns the number of cached directories.
func (c *DirCaseCache) CachedDirCount() int {
	c.mu.Lock()
	n := len(c.dirs)
	c.mu.Unlock()
	return n
}

// TotalEntryCount returns the total number of cached filename entries across all cached directories.
func (c *DirCaseCache) TotalEntryCount() int64 {
	c.mu.Lock()
	n := c.totalEntries
	c.mu.Unlock()
	return n
}

// LookupOrLoad resolves requestedName case-insensitively inside (subvolID, dirIno),
// validating currentStamp and falling back to scanDirNames outside the cache lock on miss/stale.
func (c *DirCaseCache) LookupOrLoad(
	subvolID, dirIno uint64,
	currentStamp btrfs.DirStamp,
	requestedName string,
	scanDirNames func() ([]string, error),
) (string, bool, error) {
	matched, found, _, err := c.LookupOrLoadWithCaseFlag(subvolID, dirIno, currentStamp, requestedName, nil, scanDirNames)
	return matched, found, err
}

// LookupOrLoadWithCaseFlag resolves requestedName inside (subvolID, dirIno) while caching the
// directory's persisted per-directory caseSensitive boolean alongside its DirStamp-validated
// lowercase lookup table. Eliminates per-lookup xattr reads on hot paths.
func (c *DirCaseCache) LookupOrLoadWithCaseFlag(
	subvolID, dirIno uint64,
	currentStamp btrfs.DirStamp,
	requestedName string,
	loadCaseSensitive func() (bool, error),
	scanDirNames func() ([]string, error),
) (string, bool, bool, error) {
	key := dirCacheKey{subvolID: subvolID, dirIno: dirIno}
	lowerReq := strings.ToLower(requestedName)

	c.mu.Lock()
	if existing, ok := c.dirs[key]; ok {
		if existing.stamp == currentStamp {
			c.moveToHeadLocked(existing)
			if existing.caseSensitive {
				c.mu.Unlock()
				if c.metrics != nil {
					c.metrics.CaseCacheHits.Add(1)
				}
				return "", false, true, nil
			}
			var matched string
			var found bool
			if bucket, ok := existing.byLower[lowerReq]; ok {
				matched = bucket.match(requestedName)
				found = true
			}
			c.mu.Unlock()
			if c.metrics != nil {
				c.metrics.CaseCacheHits.Add(1)
			}
			return matched, found, false, nil
		}
		// Stamp changed externally: evict stale entry.
		c.removeEntryLocked(existing)
		c.setMetricsEntries(c.totalEntries)
	}
	c.mu.Unlock()

	if c.metrics != nil {
		c.metrics.CaseCacheMisses.Add(1)
	}

	dirCS := false
	if loadCaseSensitive != nil {
		cs, err := loadCaseSensitive()
		if err != nil {
			return "", false, false, err
		}
		dirCS = cs
	}

	if dirCS {
		c.mu.Lock()
		if raceEntry, ok := c.dirs[key]; ok {
			if raceEntry.stamp == currentStamp {
				c.moveToHeadLocked(raceEntry)
				c.mu.Unlock()
				return "", false, raceEntry.caseSensitive, nil
			}
			if raceEntry.stamp.InodeGen == currentStamp.InodeGen && raceEntry.stamp.Sequence > currentStamp.Sequence {
				c.mu.Unlock()
				return "", false, true, nil
			}
			c.removeEntryLocked(raceEntry)
		}
		newEntry := &dirCacheEntry{
			key:           key,
			stamp:         currentStamp,
			caseSensitive: true,
		}
		c.dirs[key] = newEntry
		c.addToHeadLocked(newEntry)
		c.evictIfOverBudgetLocked(newEntry)
		c.setMetricsEntries(c.totalEntries)
		c.mu.Unlock()
		return "", false, true, nil
	}

	if c.metrics != nil {
		c.metrics.CaseCacheDirScans.Add(1)
	}

	// Scan B-tree directory entries and build case map completely outside c.mu!
	names, err := scanDirNames()
	if err != nil {
		return "", false, false, err
	}
	capHint := len(names)
	if capHint < 8 {
		capHint = 8
	}
	byLower := make(map[string]caseBucket, capHint)
	entryCount := 0
	for _, nm := range names {
		if addNameToCaseMap(byLower, nm) {
			entryCount++
		}
	}

	var matched string
	var found bool
	if bucket, ok := byLower[lowerReq]; ok {
		matched = bucket.match(requestedName)
		found = true
	}

	if entryCount > c.maxTotalEntries {
		return matched, found, false, nil
	}

	c.mu.Lock()
	if raceEntry, ok := c.dirs[key]; ok {
		if raceEntry.stamp == currentStamp {
			c.moveToHeadLocked(raceEntry)
			c.mu.Unlock()
			return matched, found, false, nil
		}
		if raceEntry.stamp.InodeGen == currentStamp.InodeGen && raceEntry.stamp.Sequence > currentStamp.Sequence {
			// Another goroutine already published a strictly newer stamp; preserve it.
			c.mu.Unlock()
			return matched, found, false, nil
		}
		c.removeEntryLocked(raceEntry)
	}
	newEntry := &dirCacheEntry{
		key:           key,
		stamp:         currentStamp,
		caseSensitive: false,
		byLower:       byLower,
		entryCount:    entryCount,
	}
	c.dirs[key] = newEntry
	c.addToHeadLocked(newEntry)
	c.totalEntries += int64(entryCount)
	c.evictIfOverBudgetLocked(newEntry)
	c.setMetricsEntries(c.totalEntries)
	c.mu.Unlock()
	return matched, found, false, nil
}

// OnEntryAdded incrementally updates a cached directory after Create/Mkdir/Symlink, or evicts on sequence gap.
func (c *DirCaseCache) OnEntryAdded(mut btrfs.DirMutationStamp, exactName string) {
	if exactName == "" {
		return
	}
	key := dirCacheKey{subvolID: mut.SubvolID, dirIno: mut.DirIno}
	c.mu.Lock()
	entry, ok := c.dirs[key]
	if !ok {
		c.mu.Unlock()
		return
	}
	if entry.stamp.InodeGen != mut.NewStamp.InodeGen || entry.stamp.Sequence != mut.PrevSeq {
		c.removeEntryLocked(entry)
		c.setMetricsEntries(c.totalEntries)
		c.mu.Unlock()
		return
	}
	if entry.caseSensitive {
		entry.stamp = mut.NewStamp
		c.moveToHeadLocked(entry)
		c.mu.Unlock()
		return
	}
	if addNameToCaseMap(entry.byLower, exactName) {
		entry.entryCount++
		c.totalEntries++
	}
	entry.stamp = mut.NewStamp
	c.moveToHeadLocked(entry)
	if entry.entryCount > c.maxTotalEntries {
		c.removeEntryLocked(entry)
	} else {
		c.evictIfOverBudgetLocked(entry)
	}
	c.setMetricsEntries(c.totalEntries)
	c.mu.Unlock()
}

// OnEntryRemoved incrementally updates a cached directory after Unlink/Rmdir, or evicts on sequence gap.
func (c *DirCaseCache) OnEntryRemoved(mut btrfs.DirMutationStamp, exactName string) {
	if exactName == "" {
		return
	}
	key := dirCacheKey{subvolID: mut.SubvolID, dirIno: mut.DirIno}
	c.mu.Lock()
	entry, ok := c.dirs[key]
	if !ok {
		c.mu.Unlock()
		return
	}
	if entry.stamp.InodeGen != mut.NewStamp.InodeGen || entry.stamp.Sequence != mut.PrevSeq {
		c.removeEntryLocked(entry)
		c.setMetricsEntries(c.totalEntries)
		c.mu.Unlock()
		return
	}
	if entry.caseSensitive {
		entry.stamp = mut.NewStamp
		c.moveToHeadLocked(entry)
		c.mu.Unlock()
		return
	}
	if removeNameFromCaseMap(entry.byLower, exactName) {
		entry.entryCount--
		c.totalEntries--
	}
	entry.stamp = mut.NewStamp
	c.moveToHeadLocked(entry)
	c.setMetricsEntries(c.totalEntries)
	c.mu.Unlock()
}

// OnEntryRenamedSameDir updates a cached directory after an in-place same-directory rename.
func (c *DirCaseCache) OnEntryRenamedSameDir(mut btrfs.DirMutationStamp, oldExactName, newExactName string) {
	key := dirCacheKey{subvolID: mut.SubvolID, dirIno: mut.DirIno}
	c.mu.Lock()
	entry, ok := c.dirs[key]
	if !ok {
		c.mu.Unlock()
		return
	}
	if entry.stamp.InodeGen != mut.NewStamp.InodeGen || entry.stamp.Sequence != mut.PrevSeq {
		c.removeEntryLocked(entry)
		c.setMetricsEntries(c.totalEntries)
		c.mu.Unlock()
		return
	}
	if entry.caseSensitive {
		entry.stamp = mut.NewStamp
		c.moveToHeadLocked(entry)
		c.mu.Unlock()
		return
	}
	if oldExactName != "" && removeNameFromCaseMap(entry.byLower, oldExactName) {
		entry.entryCount--
		c.totalEntries--
	}
	if newExactName != "" && addNameToCaseMap(entry.byLower, newExactName) {
		entry.entryCount++
		c.totalEntries++
	}
	entry.stamp = mut.NewStamp
	c.moveToHeadLocked(entry)
	if entry.entryCount > c.maxTotalEntries {
		c.removeEntryLocked(entry)
	} else {
		c.evictIfOverBudgetLocked(entry)
	}
	c.setMetricsEntries(c.totalEntries)
	c.mu.Unlock()
}

// OnEntryReplacedSameName advances a directory's stamp after an in-place reparse/symlink replacement.
func (c *DirCaseCache) OnEntryReplacedSameName(mut btrfs.DirMutationStamp) {
	key := dirCacheKey{subvolID: mut.SubvolID, dirIno: mut.DirIno}
	c.mu.Lock()
	entry, ok := c.dirs[key]
	if !ok {
		c.mu.Unlock()
		return
	}
	if entry.stamp.InodeGen != mut.NewStamp.InodeGen || entry.stamp.Sequence != mut.PrevSeq {
		c.removeEntryLocked(entry)
		c.setMetricsEntries(c.totalEntries)
		c.mu.Unlock()
		return
	}
	entry.stamp = mut.NewStamp
	c.moveToHeadLocked(entry)
	c.mu.Unlock()
}

// InvalidateDir removes a single directory from the cache.
func (c *DirCaseCache) InvalidateDir(subvolID, dirIno uint64) {
	key := dirCacheKey{subvolID: subvolID, dirIno: dirIno}
	c.mu.Lock()
	if entry, ok := c.dirs[key]; ok {
		c.removeEntryLocked(entry)
		c.setMetricsEntries(c.totalEntries)
	}
	c.mu.Unlock()
}

// Clear evicts all cached directories.
func (c *DirCaseCache) Clear() {
	c.mu.Lock()
	clear(c.dirs)
	c.head = nil
	c.tail = nil
	c.totalEntries = 0
	c.setMetricsEntries(0)
	c.mu.Unlock()
}

func addNameToCaseMap(m map[string]caseBucket, exactName string) bool {
	lk := strings.ToLower(exactName)
	bucket, exists := m[lk]
	if !exists {
		m[lk] = caseBucket{primary: exactName}
		return true
	}
	if bucket.primary == exactName {
		return false
	}
	for _, existing := range bucket.collisions {
		if existing == exactName {
			return false
		}
	}
	bucket.collisions = append(bucket.collisions, exactName)
	m[lk] = bucket
	return true
}

func removeNameFromCaseMap(m map[string]caseBucket, exactName string) bool {
	lk := strings.ToLower(exactName)
	bucket, exists := m[lk]
	if !exists {
		return false
	}
	if bucket.primary == exactName {
		if len(bucket.collisions) > 0 {
			nextPrimary := bucket.collisions[0]
			rest := bucket.collisions[1:]
			if len(rest) == 0 {
				rest = nil
			}
			m[lk] = caseBucket{primary: nextPrimary, collisions: rest}
			return true
		}
		delete(m, lk)
		return true
	}
	for i, existing := range bucket.collisions {
		if existing == exactName {
			bucket.collisions = append(bucket.collisions[:i], bucket.collisions[i+1:]...)
			if len(bucket.collisions) == 0 {
				bucket.collisions = nil
			}
			m[lk] = bucket
			return true
		}
	}
	return false
}

func (c *DirCaseCache) addToHeadLocked(e *dirCacheEntry) {
	e.prev = nil
	e.next = c.head
	if c.head != nil {
		c.head.prev = e
	} else {
		c.tail = e
	}
	c.head = e
}

func (c *DirCaseCache) moveToHeadLocked(e *dirCacheEntry) {
	if c.head == e {
		return
	}
	c.unlinkLocked(e)
	c.addToHeadLocked(e)
}

func (c *DirCaseCache) unlinkLocked(e *dirCacheEntry) {
	if e.prev != nil {
		e.prev.next = e.next
	} else {
		c.head = e.next
	}
	if e.next != nil {
		e.next.prev = e.prev
	} else {
		c.tail = e.prev
	}
	e.prev = nil
	e.next = nil
}

func (c *DirCaseCache) removeEntryLocked(e *dirCacheEntry) {
	delete(c.dirs, e.key)
	c.unlinkLocked(e)
	c.totalEntries -= int64(e.entryCount)
	if c.totalEntries < 0 {
		c.totalEntries = 0
	}
}

func (c *DirCaseCache) evictIfOverBudgetLocked(protect *dirCacheEntry) {
	for (len(c.dirs) > c.maxDirs || c.totalEntries > int64(c.maxTotalEntries)) && c.tail != nil {
		victim := c.tail
		if victim == protect {
			victim = victim.prev
			if victim == nil {
				break
			}
		}
		c.removeEntryLocked(victim)
	}
}
