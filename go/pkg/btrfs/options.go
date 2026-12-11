package btrfs

import (
	"fmt"
	"strings"
	"time"
)

// TuningProfile selects a Layer 2 deployment/instance tuning preset kept cleanly separated
// from general Layer 1 engine algorithms.
// Precedence is strictly: explicit CLI/option override > -profile preset > general default.
type TuningProfile int

const (
	ProfileDefault TuningProfile = iota
	ProfileHdd
	ProfileSsd
	ProfileLowMem
)

// PostSbSyncMode controls whether intermediate background/threshold commits execute a post-superblock
// disk barrier immediately ("always") or defer it until the next pre-SB barrier or explicit Flush ("on-flush").
// Pre-superblock durability barrier (pre_sb_sync) and pinnedAwaitingSync crash consistency are ALWAYS enforced.
type PostSbSyncMode int

const (
	PostSbSyncAlways  PostSbSyncMode = iota // default: execute post_sb_sync on every transaction commit
	PostSbSyncOnFlush                       // opt-in throughput mode: defer post_sb_sync on intermediate commits; always sync on Flush/Unmount/Handoff/SyncMode
)

// ParsePostSbSyncMode parses a -post-sb-sync flag value ("on-flush" or "always", case-insensitive).
// Rejects unknown or empty values.
func ParsePostSbSyncMode(s string) (PostSbSyncMode, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "on-flush":
		return PostSbSyncOnFlush, nil
	case "always":
		return PostSbSyncAlways, nil
	default:
		return PostSbSyncAlways, fmt.Errorf("%w: unsupported post-sb-sync mode %q (expected on-flush|always)", ErrInvalidPath, s)
	}
}

// PostSbSyncModeName returns the canonical string name ("always" or "on-flush").
func PostSbSyncModeName(m PostSbSyncMode) string {
	switch m {
	case PostSbSyncOnFlush:
		return "on-flush"
	default:
		return "always"
	}
}

// FileInfoTimeoutInfinite represents an infinite WinFsp FileInfoTimeout (0xFFFFFFFF).
const FileInfoTimeoutInfinite uint32 = 0xFFFFFFFF

// TuningPreset holds all Layer 2 tunable defaults for a TuningProfile.
type TuningPreset struct {
	Profile                  TuningProfile
	DirtyFlushThresholdBytes int64
	DirtyBackpressureBytes   int64
	BackgroundFlushInterval  time.Duration
	NodeCacheCapacity        int
	CompressedExtentCache    int64
	StagedMetaMaxOps         int
	StagedMetaMaxDirtyNodes  int
	StagedMetaMaxDelayedRefs int
	FileInfoTimeoutMs        *uint32
	DirCaseCacheMaxDirs      int
	DirCaseCacheMaxEntries   int
}

// ParseTuningProfile parses a tuning profile name (default|hdd|ssd|low-mem).
func ParseTuningProfile(s string) (TuningProfile, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "default", "balanced":
		return ProfileDefault, nil
	case "hdd":
		return ProfileHdd, nil
	case "ssd", "nvme":
		return ProfileSsd, nil
	case "low-mem", "lowmem", "low_mem":
		return ProfileLowMem, nil
	default:
		return ProfileDefault, fmt.Errorf("%w: unsupported tuning profile %q (expected default|hdd|ssd|low-mem)", ErrInvalidPath, s)
	}
}

// TuningProfileName returns the canonical string name of profile.
func TuningProfileName(p TuningProfile) string {
	switch p {
	case ProfileHdd:
		return "hdd"
	case ProfileSsd:
		return "ssd"
	case ProfileLowMem:
		return "low-mem"
	default:
		return "default"
	}
}

// GetTuningPreset returns the Layer 2 preset values for profile.
func GetTuningPreset(p TuningProfile) TuningPreset {
	switch p {
	case ProfileHdd:
		return TuningPreset{
			Profile:                  ProfileHdd,
			DirtyFlushThresholdBytes: 128 * 1024 * 1024,
			DirtyBackpressureBytes:   384 * 1024 * 1024,
			BackgroundFlushInterval:  15 * time.Second,
			NodeCacheCapacity:        32768,
			CompressedExtentCache:    128 * 1024 * 1024,
			StagedMetaMaxOps:         8192,
			StagedMetaMaxDirtyNodes:  1024,
			StagedMetaMaxDelayedRefs: 4096,
			FileInfoTimeoutMs:        nil,
			DirCaseCacheMaxDirs:      2048,
			DirCaseCacheMaxEntries:   524288,
		}
	case ProfileSsd:
		return TuningPreset{
			Profile:                  ProfileSsd,
			DirtyFlushThresholdBytes: 32 * 1024 * 1024,
			DirtyBackpressureBytes:   128 * 1024 * 1024,
			BackgroundFlushInterval:  2 * time.Second,
			NodeCacheCapacity:        16384,
			CompressedExtentCache:    64 * 1024 * 1024,
			StagedMetaMaxOps:         4096,
			StagedMetaMaxDirtyNodes:  512,
			StagedMetaMaxDelayedRefs: 2048,
			FileInfoTimeoutMs:        nil,
			DirCaseCacheMaxDirs:      1024,
			DirCaseCacheMaxEntries:   262144,
		}
	case ProfileLowMem:
		v := uint32(5000)
		return TuningPreset{
			Profile:                  ProfileLowMem,
			DirtyFlushThresholdBytes: 16 * 1024 * 1024,
			DirtyBackpressureBytes:   48 * 1024 * 1024,
			BackgroundFlushInterval:  3 * time.Second,
			NodeCacheCapacity:        4096,
			CompressedExtentCache:    16 * 1024 * 1024,
			StagedMetaMaxOps:         1024,
			StagedMetaMaxDirtyNodes:  128,
			StagedMetaMaxDelayedRefs: 512,
			FileInfoTimeoutMs:        &v,
			DirCaseCacheMaxDirs:      256,
			DirCaseCacheMaxEntries:   32768,
		}
	default:
		return TuningPreset{
			Profile:                  ProfileDefault,
			DirtyFlushThresholdBytes: 64 * 1024 * 1024,
			DirtyBackpressureBytes:   192 * 1024 * 1024,
			BackgroundFlushInterval:  5 * time.Second,
			NodeCacheCapacity:        16384,
			CompressedExtentCache:    64 * 1024 * 1024,
			StagedMetaMaxOps:         4096,
			StagedMetaMaxDirtyNodes:  512,
			StagedMetaMaxDelayedRefs: 2048,
			FileInfoTimeoutMs:        nil,
			DirCaseCacheMaxDirs:      1024,
			DirCaseCacheMaxEntries:   262144,
		}
	}
}

// FSOptions configures a Btrfs filesystem instance (Layer 2 + Layer 3).
type FSOptions struct {
	Profile                  TuningProfile
	PostSbSync               PostSbSyncMode
	SyncMode                 bool
	DirtyFlushThresholdBytes int64
	DirtyBackpressureBytes   int64
	AsyncWriteback           *bool         // nil = auto (true when BackgroundFlushInterval > 0 && !SyncMode)
	BackgroundFlushInterval  time.Duration // < 0 disables periodic background flush timer; 0 uses default (5s)
	StagedMetaMaxOps         int
	StagedMetaMaxDirtyNodes  int
	StagedMetaMaxDelayedRefs int
	MaxDataExtentBytes       uint64
	NodeCacheCapacity        int
	CompressedExtentCache    int64
	Compression              uint8
	DiscardOnFree            bool
	Degraded                 bool
	DegradedRW               bool
	SuppressSelfHeal         bool
	EventLog                 *EventLog
}

// DefaultFSOptions returns safe general defaults matching ProfileDefault.
func DefaultFSOptions() FSOptions {
	p := GetTuningPreset(ProfileDefault)
	return FSOptions{
		Profile:                  ProfileDefault,
		PostSbSync:               PostSbSyncAlways,
		DirtyFlushThresholdBytes: p.DirtyFlushThresholdBytes,
		DirtyBackpressureBytes:   p.DirtyBackpressureBytes,
		BackgroundFlushInterval:  p.BackgroundFlushInterval,
		StagedMetaMaxOps:         p.StagedMetaMaxOps,
		StagedMetaMaxDirtyNodes:  p.StagedMetaMaxDirtyNodes,
		StagedMetaMaxDelayedRefs: p.StagedMetaMaxDelayedRefs,
		MaxDataExtentBytes:       8 * 1024 * 1024,
		NodeCacheCapacity:        p.NodeCacheCapacity,
		CompressedExtentCache:    p.CompressedExtentCache,
		Compression:              CompressNone,
	}
}

// ResolveOptionsInput holds optional CLI/config overrides to resolve against a TuningProfile.
// Zero values indicate "not explicitly specified", allowing the profile preset to take effect.
type ResolveOptionsInput struct {
	Profile              TuningProfile
	PostSbSync           PostSbSyncMode
	ReadOnly             bool
	SyncMode             bool
	Compression          uint8
	Discard              bool
	Degraded             bool
	DegradedRW           bool
	DirtyMB              int
	BackpressureMB       int
	FlushIntervalMs      int // < 0 disables background timer; 0 uses profile; > 0 sets explicit ms
	NodeCacheNodes       int
	CompCacheMB          int
	StagedMaxOps         int
	StagedMaxDirtyNodes  int
	StagedMaxDelayedRefs int
	AsyncWriteback       *bool
	SuppressSelfHeal     bool
	EventLog             *EventLog
}

// ResolveFSOptions resolves effective FSOptions strictly following:
// explicit override > profile preset > general safe default.
func ResolveFSOptions(in ResolveOptionsInput) FSOptions {
	preset := GetTuningPreset(in.Profile)

	dirtyBytes := preset.DirtyFlushThresholdBytes
	if in.DirtyMB > 0 {
		dirtyBytes = int64(in.DirtyMB) * 1024 * 1024
	}

	var bpBytes int64
	if in.BackpressureMB > 0 {
		bpBytes = int64(in.BackpressureMB) * 1024 * 1024
	} else if in.DirtyMB > 0 {
		bpBytes = dirtyBytes * 3
		if bpBytes < preset.DirtyBackpressureBytes {
			bpBytes = preset.DirtyBackpressureBytes
		}
	} else {
		bpBytes = preset.DirtyBackpressureBytes
	}

	flushInterval := preset.BackgroundFlushInterval
	if in.FlushIntervalMs < 0 {
		flushInterval = -1
	} else if in.FlushIntervalMs > 0 {
		flushInterval = time.Duration(in.FlushIntervalMs) * time.Millisecond
	}

	nodeCache := preset.NodeCacheCapacity
	if in.NodeCacheNodes > 0 {
		nodeCache = in.NodeCacheNodes
	}

	compCache := preset.CompressedExtentCache
	if in.CompCacheMB > 0 {
		compCache = int64(in.CompCacheMB) * 1024 * 1024
	}

	stagedOps := preset.StagedMetaMaxOps
	if in.StagedMaxOps > 0 {
		stagedOps = in.StagedMaxOps
	}
	stagedNodes := preset.StagedMetaMaxDirtyNodes
	if in.StagedMaxDirtyNodes > 0 {
		stagedNodes = in.StagedMaxDirtyNodes
	}
	stagedRefs := preset.StagedMetaMaxDelayedRefs
	if in.StagedMaxDelayedRefs > 0 {
		stagedRefs = in.StagedMaxDelayedRefs
	}

	return FSOptions{
		Profile:                  preset.Profile,
		PostSbSync:               in.PostSbSync,
		SyncMode:                 in.SyncMode,
		Compression:              in.Compression,
		DiscardOnFree:            !in.ReadOnly && in.Discard,
		Degraded:                 in.Degraded || in.DegradedRW,
		DegradedRW:               !in.ReadOnly && in.DegradedRW,
		DirtyFlushThresholdBytes: dirtyBytes,
		DirtyBackpressureBytes:   bpBytes,
		AsyncWriteback:           in.AsyncWriteback,
		BackgroundFlushInterval:  flushInterval,
		NodeCacheCapacity:        nodeCache,
		CompressedExtentCache:    compCache,
		StagedMetaMaxOps:         stagedOps,
		StagedMetaMaxDirtyNodes:  stagedNodes,
		StagedMetaMaxDelayedRefs: stagedRefs,
		MaxDataExtentBytes:       8 * 1024 * 1024,
		SuppressSelfHeal:         in.SuppressSelfHeal,
		EventLog:                 in.EventLog,
	}
}

// EffectiveBackpressureBytes returns the enforced dirty+flushing high watermark.
func (o FSOptions) EffectiveBackpressureBytes() int64 {
	bp := o.DirtyBackpressureBytes
	if bp <= 0 {
		bp = o.DirtyFlushThresholdBytes * 3
		if bp < 192*1024*1024 {
			bp = 192 * 1024 * 1024
		}
	}
	if bp < o.DirtyFlushThresholdBytes {
		bp = o.DirtyFlushThresholdBytes
	}
	return bp
}
