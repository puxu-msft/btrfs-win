package btrfs

import (
	"math/bits"
	"sort"
)

const (
	stagedNodeShards    = 64
	stagedNodeShardMask = stagedNodeShards - 1
)

type stagedNodeEntry struct {
	key uint64
	val *TreeNode
}

// StagedNodeMap is an immutable, lock-free 64-shard copy-on-write map for staged B-tree nodes.
// Updating t touched nodes copies only the t affected shards rather than cloning the entire dirty-node
// table, keeping per-operation staging O(t) while allowing concurrent lock-free O(1) shard + binary-search reads.
type StagedNodeMap struct {
	shards [stagedNodeShards][]stagedNodeEntry
}

// EmptyStagedNodeMap is the shared empty StagedNodeMap instance.
var EmptyStagedNodeMap = &StagedNodeMap{}

func stagedShardIndex(logical uint64) int {
	// Node addresses are aligned to 4 KiB / 16 KiB; mix with Knuth multiplicative hash.
	h := (logical >> 12) * 11400714819323198485
	return int((h >> 58) & stagedNodeShardMask)
}

// Get performs a lock-free O(1) shard + binary-search lookup for logical.
func (m *StagedNodeMap) Get(logical uint64) (*TreeNode, bool) {
	if m == nil {
		return nil, false
	}
	shard := m.shards[stagedShardIndex(logical)]
	if len(shard) == 0 {
		return nil, false
	}
	lo, hi := 0, len(shard)-1
	for lo <= hi {
		mid := lo + ((hi - lo) >> 1)
		k := shard[mid].key
		if k == logical {
			return shard[mid].val, true
		}
		if k < logical {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return nil, false
}

// Len returns the total number of entries across all 64 shards.
func (m *StagedNodeMap) Len() int {
	if m == nil {
		return 0
	}
	total := 0
	for i := range m.shards {
		total += len(m.shards[i])
	}
	return total
}

// WithUpdates publishes a new immutable StagedNodeMap by cloning only nodes in touched
// (still present in liveDirtyNodes) and removing any keys in freed. Untouched shards are
// shared by slice header reference with the previous snapshot (O(t) per operation).
func (m *StagedNodeMap) WithUpdates(
	touched map[uint64]struct{},
	freed map[uint64]struct{},
	liveDirtyNodes map[uint64]*TreeNode,
) *StagedNodeMap {
	if len(touched) == 0 && len(freed) == 0 {
		if m == nil {
			return EmptyStagedNodeMap
		}
		return m
	}

	var dirtyShardMask uint64
	for b := range touched {
		dirtyShardMask |= 1 << uint(stagedShardIndex(b))
	}
	for b := range freed {
		dirtyShardMask |= 1 << uint(stagedShardIndex(b))
	}
	if dirtyShardMask == 0 {
		if m == nil {
			return EmptyStagedNodeMap
		}
		return m
	}

	next := &StagedNodeMap{}
	if m != nil {
		next.shards = m.shards
	}

	for mask := dirtyShardMask; mask != 0; mask &= mask - 1 {
		sIdx := bits.TrailingZeros64(mask)
		var oldShard []stagedNodeEntry
		if m != nil {
			oldShard = m.shards[sIdx]
		}
		updated := make([]stagedNodeEntry, 0, len(oldShard)+2)
		for _, e := range oldShard {
			if _, isFreed := freed[e.key]; isFreed {
				if _, stillLive := liveDirtyNodes[e.key]; !stillLive {
					continue
				}
			}
			if _, isTouched := touched[e.key]; isTouched {
				continue // replaced below with fresh immutable clone if still live
			}
			updated = append(updated, e)
		}
		for b := range touched {
			if stagedShardIndex(b) != sIdx {
				continue
			}
			if live, ok := liveDirtyNodes[b]; ok {
				updated = append(updated, stagedNodeEntry{key: b, val: cloneTreeNode(live)})
			}
		}
		if len(updated) == 0 {
			next.shards[sIdx] = nil
		} else {
			sort.Slice(updated, func(i, j int) bool { return updated[i].key < updated[j].key })
			next.shards[sIdx] = updated
		}
	}
	return next
}
