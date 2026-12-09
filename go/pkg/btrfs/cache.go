package btrfs

import (
	"sync"
	"sync/atomic"
)

const (
	nodeCacheShards         = 64
	nodeCacheHotTableSize   = 512
	defaultNodeCacheCap     = 16384            // 16384 * 16 KiB = 256 MiB max metadata cache
	compCacheShards         = 16
	defaultCompCacheMaxByte = 64 * 1024 * 1024 // 64 MiB max decompressed extent cache
)

// --- Sharded concurrent LRU cache for decoded B-tree nodes ---
// Each shard is padded to a full 64-byte cache line boundary to prevent false sharing
// across concurrent reader goroutines, with a lock-free direct-mapped hot table in front.

type nodeLRUEntry struct {
	key        uint64
	val        *TreeNode
	prev, next *nodeLRUEntry
}

type nodeHotEntry struct {
	key uint64
	val *TreeNode
}

type nodeCacheShard struct {
	mu        sync.Mutex
	cap       int
	entries   map[uint64]*nodeLRUEntry
	head      *nodeLRUEntry // most recently used
	tail      *nodeLRUEntry // least recently used
	hits      atomic.Int64  // shard-local counters eliminate global atomic cacheline ping-pong
	misses    atomic.Int64
	evictions atomic.Int64
	_pad      [64]byte // prevent cross-shard false sharing
}

type shardedNodeCache struct {
	shards   [nodeCacheShards]nodeCacheShard
	hotTable [nodeCacheHotTableSize]atomic.Pointer[nodeHotEntry]
}

func newShardedNodeCache(totalCap int) *shardedNodeCache {
	if totalCap <= 0 {
		totalCap = defaultNodeCacheCap
	}
	perShard := totalCap / nodeCacheShards
	if perShard < 8 {
		perShard = 8
	}
	c := &shardedNodeCache{}
	for i := range c.shards {
		c.shards[i].cap = perShard
		c.shards[i].entries = make(map[uint64]*nodeLRUEntry, perShard)
	}
	return c
}

func mixNodeHash(bytenr uint64) uint64 {
	return (bytenr >> 12) * 11400714819323198485
}

func (c *shardedNodeCache) shardForHash(mixed uint64) *nodeCacheShard {
	return &c.shards[(mixed>>58)&(nodeCacheShards-1)]
}

func (c *shardedNodeCache) shardFor(bytenr uint64) *nodeCacheShard {
	return c.shardForHash(mixNodeHash(bytenr))
}

func (s *nodeCacheShard) moveToFront(e *nodeLRUEntry) {
	if e == s.head {
		return
	}
	s.unlink(e)
	s.pushFront(e)
}

func (s *nodeCacheShard) pushFront(e *nodeLRUEntry) {
	e.prev = nil
	e.next = s.head
	if s.head != nil {
		s.head.prev = e
	}
	s.head = e
	if s.tail == nil {
		s.tail = e
	}
}

func (s *nodeCacheShard) unlink(e *nodeLRUEntry) {
	if e.prev != nil {
		e.prev.next = e.next
	} else if s.head == e {
		s.head = e.next
	}
	if e.next != nil {
		e.next.prev = e.prev
	} else if s.tail == e {
		s.tail = e.prev
	}
	e.prev = nil
	e.next = nil
}

func (c *shardedNodeCache) Get(bytenr uint64) (*TreeNode, bool) {
	mixed := mixNodeHash(bytenr)
	hotIdx := (mixed >> 49) & (nodeCacheHotTableSize - 1)
	s := c.shardForHash(mixed)
	if hot := c.hotTable[hotIdx].Load(); hot != nil && hot.key == bytenr {
		s.hits.Add(1)
		return hot.val, true
	}

	s.mu.Lock()
	e, ok := s.entries[bytenr]
	if !ok {
		s.mu.Unlock()
		s.misses.Add(1)
		return nil, false
	}
	s.moveToFront(e)
	val := e.val
	s.mu.Unlock()
	s.hits.Add(1)
	c.hotTable[hotIdx].Store(&nodeHotEntry{key: bytenr, val: val})
	return val, true
}

func (c *shardedNodeCache) Put(bytenr uint64, node *TreeNode) {
	mixed := mixNodeHash(bytenr)
	hotIdx := (mixed >> 49) & (nodeCacheHotTableSize - 1)
	s := c.shardForHash(mixed)
	s.mu.Lock()
	if e, ok := s.entries[bytenr]; ok {
		e.val = node
		s.moveToFront(e)
		s.mu.Unlock()
		c.hotTable[hotIdx].Store(&nodeHotEntry{key: bytenr, val: node})
		return
	}
	e := &nodeLRUEntry{key: bytenr, val: node}
	s.entries[bytenr] = e
	s.pushFront(e)
	var evicted int64
	for len(s.entries) > s.cap && s.tail != nil {
		ev := s.tail
		s.unlink(ev)
		delete(s.entries, ev.key)
		evicted++
	}
	s.mu.Unlock()
	if evicted > 0 {
		s.evictions.Add(evicted)
	}
	c.hotTable[hotIdx].Store(&nodeHotEntry{key: bytenr, val: node})
}

func (c *shardedNodeCache) Delete(bytenr uint64) {
	mixed := mixNodeHash(bytenr)
	hotIdx := (mixed >> 49) & (nodeCacheHotTableSize - 1)
	if hot := c.hotTable[hotIdx].Load(); hot != nil && hot.key == bytenr {
		c.hotTable[hotIdx].CompareAndSwap(hot, nil)
	}
	s := c.shardForHash(mixed)
	s.mu.Lock()
	if e, ok := s.entries[bytenr]; ok {
		s.unlink(e)
		delete(s.entries, bytenr)
	}
	s.mu.Unlock()
}

func (c *shardedNodeCache) Clear() {
	for i := range c.hotTable {
		c.hotTable[i].Store(nil)
	}
	for i := range c.shards {
		s := &c.shards[i]
		s.mu.Lock()
		s.entries = make(map[uint64]*nodeLRUEntry, s.cap)
		s.head = nil
		s.tail = nil
		s.mu.Unlock()
	}
}

// Stats aggregates shard-local atomic hits, misses, and evictions.
func (c *shardedNodeCache) Stats() (hits, misses, evictions int64) {
	for i := range c.shards {
		hits += c.shards[i].hits.Load()
		misses += c.shards[i].misses.Load()
		evictions += c.shards[i].evictions.Load()
	}
	return hits, misses, evictions
}

// --- Sharded concurrent byte-bounded LRU cache for decompressed data extents ---

type compKey struct {
	diskBytenr   uint64
	diskNumBytes uint64
}

type compLRUEntry struct {
	key        compKey
	plain      []byte
	prev, next *compLRUEntry
}

type compCacheShard struct {
	mu       sync.Mutex
	maxBytes int
	curBytes int
	entries  map[compKey]*compLRUEntry
	head     *compLRUEntry
	tail     *compLRUEntry
	_pad     [64]byte // prevent false sharing across shards
}

type shardedCompCache struct {
	shards [compCacheShards]compCacheShard
}

func newShardedCompCache(totalMaxBytes int) *shardedCompCache {
	perShard := totalMaxBytes / compCacheShards
	if perShard < 256*1024 {
		perShard = 256 * 1024
	}
	c := &shardedCompCache{}
	for i := range c.shards {
		c.shards[i].maxBytes = perShard
		c.shards[i].entries = make(map[compKey]*compLRUEntry)
	}
	return c
}

func (c *shardedCompCache) shardFor(diskBytenr uint64) *compCacheShard {
	h := (diskBytenr >> 12) ^ (diskBytenr >> 20)
	return &c.shards[h&(compCacheShards-1)]
}

func (s *compCacheShard) pushFront(e *compLRUEntry) {
	e.prev = nil
	e.next = s.head
	if s.head != nil {
		s.head.prev = e
	}
	s.head = e
	if s.tail == nil {
		s.tail = e
	}
}

func (s *compCacheShard) unlink(e *compLRUEntry) {
	if e.prev != nil {
		e.prev.next = e.next
	} else if s.head == e {
		s.head = e.next
	}
	if e.next != nil {
		e.next.prev = e.prev
	} else if s.tail == e {
		s.tail = e.prev
	}
	e.prev = nil
	e.next = nil
}

func (s *compCacheShard) moveToFront(e *compLRUEntry) {
	if e == s.head {
		return
	}
	s.unlink(e)
	s.pushFront(e)
}

func (c *shardedCompCache) Get(diskBytenr, diskNumBytes uint64) ([]byte, bool) {
	s := c.shardFor(diskBytenr)
	k := compKey{diskBytenr: diskBytenr, diskNumBytes: diskNumBytes}
	s.mu.Lock()
	e, ok := s.entries[k]
	if !ok {
		s.mu.Unlock()
		return nil, false
	}
	s.moveToFront(e)
	plain := e.plain
	s.mu.Unlock()
	return plain, true
}

func (c *shardedCompCache) Put(diskBytenr, diskNumBytes uint64, plain []byte) {
	if len(plain) == 0 {
		return
	}
	s := c.shardFor(diskBytenr)
	if len(plain) > s.maxBytes {
		return
	}
	k := compKey{diskBytenr: diskBytenr, diskNumBytes: diskNumBytes}
	s.mu.Lock()
	if e, ok := s.entries[k]; ok {
		s.curBytes -= len(e.plain)
		e.plain = plain
		s.curBytes += len(plain)
		s.moveToFront(e)
	} else {
		e := &compLRUEntry{key: k, plain: plain}
		s.entries[k] = e
		s.pushFront(e)
		s.curBytes += len(plain)
	}
	for s.curBytes > s.maxBytes && s.tail != nil {
		ev := s.tail
		s.unlink(ev)
		delete(s.entries, ev.key)
		s.curBytes -= len(ev.plain)
	}
	s.mu.Unlock()
}

func (c *shardedCompCache) EvictBytenr(diskBytenr uint64) {
	s := c.shardFor(diskBytenr)
	s.mu.Lock()
	for k, e := range s.entries {
		if k.diskBytenr == diskBytenr {
			s.unlink(e)
			delete(s.entries, k)
			s.curBytes -= len(e.plain)
		}
	}
	s.mu.Unlock()
}

func (c *shardedCompCache) Clear() {
	for i := range c.shards {
		s := &c.shards[i]
		s.mu.Lock()
		s.entries = make(map[compKey]*compLRUEntry)
		s.head = nil
		s.tail = nil
		s.curBytes = 0
		s.mu.Unlock()
	}
}

// --- Pooled temporary I/O buffers ---

var (
	pool4K   = sync.Pool{New: func() any { b := make([]byte, 4*1024); return &b }}
	pool16K  = sync.Pool{New: func() any { b := make([]byte, 16*1024); return &b }}
	pool64K  = sync.Pool{New: func() any { b := make([]byte, 64*1024); return &b }}
	pool256K = sync.Pool{New: func() any { b := make([]byte, 256*1024); return &b }}
)

func getIOBuf(size int) (*[]byte, []byte) {
	switch {
	case size <= 4*1024:
		p := pool4K.Get().(*[]byte)
		return p, (*p)[:size]
	case size <= 16*1024:
		p := pool16K.Get().(*[]byte)
		return p, (*p)[:size]
	case size <= 64*1024:
		p := pool64K.Get().(*[]byte)
		return p, (*p)[:size]
	case size <= 256*1024:
		p := pool256K.Get().(*[]byte)
		return p, (*p)[:size]
	default:
		b := make([]byte, size)
		return nil, b
	}
}

func putIOBuf(p *[]byte) {
	if p == nil {
		return
	}
	switch cap(*p) {
	case 4 * 1024:
		pool4K.Put(p)
	case 16 * 1024:
		pool16K.Put(p)
	case 64 * 1024:
		pool64K.Put(p)
	case 256 * 1024:
		pool256K.Put(p)
	}
}
