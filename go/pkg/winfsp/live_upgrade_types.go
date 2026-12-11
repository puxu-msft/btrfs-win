package winfsp

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

const (
	LiveUpgradeProtocolVersion = 1
	MaxControlFrameBytes       = 512 * 1024 * 1024 // 512 MiB chunked length-prefixed framing
	controlPipeChunkBytes      = 1024 * 1024       // 1 MiB write/read chunks
)

var takeoverPrefixBytes = []byte("TAKEOVER\t")

// ParseFileInfoTimeoutMs parses -file-info-timeout-ms values ("infinite" or non-negative uint32 ms).
func ParseFileInfoTimeoutMs(s string) (uint32, error) {
	v := strings.ToLower(strings.TrimSpace(s))
	switch v {
	case "infinite", "inf", "max":
		return btrfs.FileInfoTimeoutInfinite, nil
	}
	n, err := strconv.ParseUint(v, 10, 32)
	if err != nil {
		return 0, fmt.Errorf("winfsp: invalid file-info-timeout-ms %q (expected non-negative ms or 'infinite')", s)
	}
	return uint32(n), nil
}

// OpenHandleState is the serialized per-FileNode state transferred during Option D live upgrade.
type OpenHandleState struct {
	ID                int64   `json:"id"`
	Path              string  `json:"path"`
	Name              string  `json:"name"`
	SubvolID          uint64  `json:"subvolId"`
	Ino               uint64  `json:"ino"`
	IsDir             bool    `json:"isDir"`
	IsSymlink         bool    `json:"isSymlink"`
	IsEmptySubvolStub bool    `json:"isEmptySubvolStub"`
	StreamName        *string `json:"streamName"`
	StreamXattrKey    *string `json:"streamXattrKey"`
	IsOrphaned        bool    `json:"isOrphaned"`
	RefCount          int     `json:"refCount"`
	GrantedAccess     uint32  `json:"grantedAccess,omitempty"`
}

// LiveUpgradeMountConfig captures full mount + Layer 2/3 tuning configuration transferred to standby.
type LiveUpgradeMountConfig struct {
	DeviceSpec             string  `json:"deviceSpec"`
	ScanDir                string  `json:"scanDir,omitempty"`
	Part                   int     `json:"part"`
	MountPoint             string  `json:"mountPoint"`
	VolumeName             string  `json:"volumeName"`
	UncPrefix              string  `json:"uncPrefix"`
	Subvol                 string  `json:"subvol"`
	ReadOnly               bool    `json:"readOnly"`
	Degraded               bool    `json:"degraded,omitempty"`
	DegradedRW             bool    `json:"degradedRw,omitempty"`
	SyncMode               bool    `json:"syncMode"`
	Discard                bool    `json:"discard"`
	VhdxLog                bool    `json:"vhdxLog"`
	HideDotFiles           bool    `json:"hideDotFiles"`
	CaseSensitive          bool    `json:"caseSensitive"`
	EnableStreams          bool    `json:"enableStreams"`
	AdsLayout              string  `json:"adsLayout,omitempty"`
	EnableACL              bool    `json:"enableAcl"`
	DefaultUid             *uint32 `json:"defaultUid,omitempty"`
	DefaultGid             *uint32 `json:"defaultGid,omitempty"`
	UidMapPath             string  `json:"uidMapPath,omitempty"`
	DebugLog               bool    `json:"debugLog"`
	Compression            uint8   `json:"compression"`
	ControlPipe            string  `json:"controlPipe"`
	ReadyFile              string  `json:"readyFile"`
	StopFile               string  `json:"stopFile"`
	MetricsFile            string  `json:"metricsFile"`
	MetricsIntervalSec     int     `json:"metricsIntervalSec"`
	FlushIntervalMs        int     `json:"flushIntervalMs"`
	DirtyMB                int     `json:"dirtyMb"`
	Profile                string  `json:"profile"`
	PostSbSync             string  `json:"postSbSync,omitempty"`
	BackpressureMB         int     `json:"backpressureMb"`
	NodeCacheNodes         int     `json:"nodeCacheNodes"`
	CompCacheMB            int     `json:"compCacheMb"`
	StagedMaxOps           int     `json:"stagedMaxOps"`
	StagedMaxDirtyNodes    int     `json:"stagedMaxDirtyNodes"`
	StagedMaxDelayedRefs   int     `json:"stagedMaxDelayedRefs"`
	FileInfoTimeoutMs      *uint32 `json:"fileInfoTimeoutMs,omitempty"`
	DirCaseCacheMaxDirs    int     `json:"dirCaseCacheMaxDirs"`
	DirCaseCacheMaxEntries int     `json:"dirCaseCacheMaxEntries"`
	EventLog               string  `json:"eventLog"`
}

// EffectiveProfile parses cfg.Profile, falling back to ProfileDefault.
func (c LiveUpgradeMountConfig) EffectiveProfile() btrfs.TuningProfile {
	p, err := btrfs.ParseTuningProfile(c.Profile)
	if err != nil {
		return btrfs.ProfileDefault
	}
	return p
}

// EffectivePostSbSync parses cfg.PostSbSync, falling back to PostSbSyncAlways when unset.
func (c LiveUpgradeMountConfig) EffectivePostSbSync() btrfs.PostSbSyncMode {
	if strings.TrimSpace(c.PostSbSync) == "" {
		return btrfs.PostSbSyncAlways
	}
	m, err := btrfs.ParsePostSbSyncMode(c.PostSbSync)
	if err != nil {
		return btrfs.PostSbSyncAlways
	}
	return m
}

// EffectiveAdsLayout parses cfg.AdsLayout, falling back to AdsLayoutDefault when unset.
func (c LiveUpgradeMountConfig) EffectiveAdsLayout() btrfs.AdsLayout {
	l, err := btrfs.ParseAdsLayout(c.AdsLayout)
	if err != nil {
		return btrfs.AdsLayoutDefault
	}
	return l
}

// BuildFSOptions resolves Layer 2 FSOptions following explicit override > profile > default.
func (c LiveUpgradeMountConfig) BuildFSOptions(evLog *btrfs.EventLog) btrfs.FSOptions {
	return btrfs.ResolveFSOptions(btrfs.ResolveOptionsInput{
		Profile:              c.EffectiveProfile(),
		PostSbSync:           c.EffectivePostSbSync(),
		ReadOnly:             c.ReadOnly || (c.Degraded && !c.DegradedRW),
		SyncMode:             c.SyncMode,
		Compression:          c.Compression,
		Discard:              c.Discard,
		Degraded:             c.Degraded || c.DegradedRW,
		DegradedRW:           !c.ReadOnly && c.DegradedRW,
		DirtyMB:              c.DirtyMB,
		BackpressureMB:       c.BackpressureMB,
		FlushIntervalMs:      c.FlushIntervalMs,
		NodeCacheNodes:       c.NodeCacheNodes,
		CompCacheMB:          c.CompCacheMB,
		StagedMaxOps:         c.StagedMaxOps,
		StagedMaxDirtyNodes:  c.StagedMaxDirtyNodes,
		StagedMaxDelayedRefs: c.StagedMaxDelayedRefs,
		EventLog:             evLog,
	})
}

// ResolveWinFspTuning resolves FileInfoTimeoutMs and DirCaseCache limits from explicit override > profile > default.
func (c LiveUpgradeMountConfig) ResolveWinFspTuning() (fileInfoTimeout *uint32, maxDirs, maxEntries int) {
	preset := btrfs.GetTuningPreset(c.EffectiveProfile())
	if c.FileInfoTimeoutMs != nil {
		v := *c.FileInfoTimeoutMs
		fileInfoTimeout = &v
	} else if preset.FileInfoTimeoutMs != nil {
		v := *preset.FileInfoTimeoutMs
		fileInfoTimeout = &v
	}
	maxDirs = preset.DirCaseCacheMaxDirs
	if c.DirCaseCacheMaxDirs > 0 {
		maxDirs = c.DirCaseCacheMaxDirs
	}
	maxEntries = preset.DirCaseCacheMaxEntries
	if c.DirCaseCacheMaxEntries > 0 {
		maxEntries = c.DirCaseCacheMaxEntries
	}
	return fileInfoTimeout, maxDirs, maxEntries
}

// ApplyOverrides returns a copy of c with any non-nil overrides from req applied.
func (c LiveUpgradeMountConfig) ApplyOverrides(req *LiveUpgradeHandoffRequest, effectiveMountPoint string) LiveUpgradeMountConfig {
	out := c
	if effectiveMountPoint != "" {
		out.MountPoint = effectiveMountPoint
	}
	if req == nil {
		return out
	}
	if req.OverrideVolumeName != nil && *req.OverrideVolumeName != "" {
		out.VolumeName = *req.OverrideVolumeName
	}
	if req.OverrideCompression != nil {
		out.Compression = *req.OverrideCompression
	}
	if req.OverrideMetricsFile != nil {
		out.MetricsFile = *req.OverrideMetricsFile
	}
	if req.OverrideMetricsIntervalSec != nil {
		out.MetricsIntervalSec = *req.OverrideMetricsIntervalSec
	}
	if req.OverrideFlushIntervalMs != nil {
		out.FlushIntervalMs = *req.OverrideFlushIntervalMs
	}
	if req.OverrideDirtyMB != nil {
		out.DirtyMB = *req.OverrideDirtyMB
	}
	if req.OverrideProfile != nil {
		out.Profile = *req.OverrideProfile
	}
	if req.OverridePostSbSync != nil {
		out.PostSbSync = *req.OverridePostSbSync
	}
	if req.OverrideBackpressureMB != nil {
		out.BackpressureMB = *req.OverrideBackpressureMB
	}
	if req.OverrideNodeCacheNodes != nil {
		out.NodeCacheNodes = *req.OverrideNodeCacheNodes
	}
	if req.OverrideCompCacheMB != nil {
		out.CompCacheMB = *req.OverrideCompCacheMB
	}
	if req.OverrideStagedMaxOps != nil {
		out.StagedMaxOps = *req.OverrideStagedMaxOps
	}
	if req.OverrideStagedMaxDirtyNodes != nil {
		out.StagedMaxDirtyNodes = *req.OverrideStagedMaxDirtyNodes
	}
	if req.OverrideStagedMaxDelayedRefs != nil {
		out.StagedMaxDelayedRefs = *req.OverrideStagedMaxDelayedRefs
	}
	if req.OverrideFileInfoTimeoutMs != nil {
		v := *req.OverrideFileInfoTimeoutMs
		out.FileInfoTimeoutMs = &v
	}
	if req.OverrideDirCaseCacheMaxDirs != nil {
		out.DirCaseCacheMaxDirs = *req.OverrideDirCaseCacheMaxDirs
	}
	if req.OverrideDirCaseCacheMaxEntries != nil {
		out.DirCaseCacheMaxEntries = *req.OverrideDirCaseCacheMaxEntries
	}
	if req.OverrideEventLog != nil {
		out.EventLog = *req.OverrideEventLog
	}
	if req.OverrideDefaultUid != nil {
		v := *req.OverrideDefaultUid
		out.DefaultUid = &v
	}
	if req.OverrideDefaultGid != nil {
		v := *req.OverrideDefaultGid
		out.DefaultGid = &v
	}
	if req.OverrideUidMapPath != nil {
		out.UidMapPath = *req.OverrideUidMapPath
	}
	return out
}

// LiveUpgradeHandoffPayload is sent from active process to standby process over the takeover pipe.
type LiveUpgradeHandoffPayload struct {
	ProtocolVersion         int                    `json:"protocolVersion"`
	OldPid                  int                    `json:"oldPid"`
	VolumeHandle            int64                  `json:"volumeHandle"`
	MountHandle             int64                  `json:"mountHandle"`
	VolumeName              string                 `json:"volumeName"`
	MountPoint              string                 `json:"mountPoint"`
	VolumeLabel             string                 `json:"volumeLabel"`
	NextHandleID            int64                  `json:"nextHandleId"`
	Handles                 []OpenHandleState      `json:"handles"`
	Config                  LiveUpgradeMountConfig `json:"config"`
	SimulateTakeoverFailure bool                   `json:"simulateTakeoverFailure"`
	RequestDetailedTiming   bool                   `json:"requestDetailedTiming"`
}

// StandbyTakeoverTimings captures the 6 standby sub-stage timings returned to the active process.
type StandbyTakeoverTimings struct {
	StandbyRecvMs          float64 `json:"standbyRecvMs"`
	StandbyDecodeMs        float64 `json:"standbyDecodeMs"`
	StandbyVhdxOpenMs      float64 `json:"standbyVhdxOpenMs"`
	StandbyFsOpenMs        float64 `json:"standbyFsOpenMs"`
	StandbyImportHandlesMs float64 `json:"standbyImportHandlesMs"`
	StandbyStartThreadsMs  float64 `json:"standbyStartThreadsMs"`
	PayloadBytes           int64   `json:"payloadBytes"`
	HandlesTransferred     int     `json:"handlesTransferred"`
}

// LiveUpgradeStatusResponse is returned by the control pipe STATUS command.
type LiveUpgradeStatusResponse struct {
	Pid                  int                     `json:"pid"`
	MountPoint           string                  `json:"mountPoint"`
	ControlPipe          string                  `json:"controlPipe"`
	LiveUpgradeActive    bool                    `json:"liveUpgradeActive"`
	FallbackReason       string                  `json:"fallbackReason"`
	OpenHandles          int                     `json:"openHandles"`
	WinFspServiceVersion uint32                  `json:"winFspServiceVersion"`
	DeviceSpec           string                  `json:"deviceSpec"`
	PostSbSync           string                  `json:"postSbSync,omitempty"`
	AdsLayout            string                  `json:"adsLayout,omitempty"`
	LastTakeover         *StandbyTakeoverTimings `json:"lastTakeover,omitempty"`
}

// LiveUpgradeHandoffRequest is sent to the control pipe HANDOFF command and standby OVERRIDES command.
type LiveUpgradeHandoffRequest struct {
	TakeoverPipe                   string  `json:"takeoverPipe"`
	TargetPid                      uint32  `json:"targetPid"`
	SimulateFailure                bool    `json:"simulateFailure"`
	OverrideVolumeName             *string `json:"overrideVolumeName,omitempty"`
	OverrideCompression            *uint8  `json:"overrideCompression,omitempty"`
	OverrideMetricsFile            *string `json:"overrideMetricsFile,omitempty"`
	OverrideMetricsIntervalSec     *int    `json:"overrideMetricsIntervalSec,omitempty"`
	OverrideFlushIntervalMs        *int    `json:"overrideFlushIntervalMs,omitempty"`
	OverrideDirtyMB                *int    `json:"overrideDirtyMb,omitempty"`
	OverrideProfile                *string `json:"overrideProfile,omitempty"`
	OverridePostSbSync             *string `json:"overridePostSbSync,omitempty"`
	OverrideBackpressureMB         *int    `json:"overrideBackpressureMb,omitempty"`
	OverrideNodeCacheNodes         *int    `json:"overrideNodeCacheNodes,omitempty"`
	OverrideCompCacheMB            *int    `json:"overrideCompCacheMb,omitempty"`
	OverrideStagedMaxOps           *int    `json:"overrideStagedMaxOps,omitempty"`
	OverrideStagedMaxDirtyNodes    *int    `json:"overrideStagedMaxDirtyNodes,omitempty"`
	OverrideStagedMaxDelayedRefs   *int    `json:"overrideStagedMaxDelayedRefs,omitempty"`
	OverrideFileInfoTimeoutMs      *uint32 `json:"overrideFileInfoTimeoutMs,omitempty"`
	OverrideDirCaseCacheMaxDirs    *int    `json:"overrideDirCaseCacheMaxDirs,omitempty"`
	OverrideDirCaseCacheMaxEntries *int    `json:"overrideDirCaseCacheMaxEntries,omitempty"`
	OverrideEventLog               *string `json:"overrideEventLog,omitempty"`
	OverrideDefaultUid             *uint32 `json:"overrideDefaultUid,omitempty"`
	OverrideDefaultGid             *uint32 `json:"overrideDefaultGid,omitempty"`
	OverrideUidMapPath             *string `json:"overrideUidMapPath,omitempty"`
}

// LiveUpgradeHandoffResponse returns full 15-stage timing breakdown and outcome to `upgrade`.
type LiveUpgradeHandoffResponse struct {
	Succeeded              bool    `json:"succeeded"`
	RolledBack             bool    `json:"rolledBack"`
	OldPid                 int     `json:"oldPid"`
	NewPid                 int     `json:"newPid"`
	HandlesTransferred     int     `json:"handlesTransferred"`
	PayloadBytes           int64   `json:"payloadBytes"`
	HasDetailedTimings     bool    `json:"hasDetailedTimings"`
	DrainMs                float64 `json:"drainMs"`
	FlushCloseMs           float64 `json:"flushCloseMs"`
	ExportHandlesMs        float64 `json:"exportHandlesMs"`
	SerializeMs            float64 `json:"serializeMs"`
	PipeSendMs             float64 `json:"pipeSendMs"`
	StandbyRecvMs          float64 `json:"standbyRecvMs"`
	StandbyDecodeMs        float64 `json:"standbyDecodeMs"`
	StandbyVhdxOpenMs      float64 `json:"standbyVhdxOpenMs"`
	StandbyFsOpenMs        float64 `json:"standbyFsOpenMs"`
	StandbyImportHandlesMs float64 `json:"standbyImportHandlesMs"`
	StandbyStartThreadsMs  float64 `json:"standbyStartThreadsMs"`
	TakeoverMs             float64 `json:"takeoverMs"`
	DetachMs               float64 `json:"detachMs"`
	TotalMs                float64 `json:"totalMs"`
	Error                  string  `json:"error"`
}

// DefaultControlPipeName computes a deterministic local NamedPipe name for mountPoint
// (e.g. "U:" -> "btrfs-win-ctrl-U"), matching the C# CLI discovery convention.
func DefaultControlPipeName(mountPoint string) string {
	mp := strings.TrimRight(strings.TrimSpace(mountPoint), `\/`)
	if len(mp) == 2 && ((mp[0] >= 'a' && mp[0] <= 'z') || (mp[0] >= 'A' && mp[0] <= 'Z')) && mp[1] == ':' {
		return fmt.Sprintf("btrfs-win-ctrl-%c", strings.ToUpper(mp[:1])[0])
	}
	if mp == "" {
		return fmt.Sprintf("btrfs-win-ctrl-%d", os.Getpid())
	}
	sum := sha256.Sum256([]byte(strings.ToUpper(mp)))
	return "btrfs-win-ctrl-" + hex.EncodeToString(sum[:8])
}

func writeChunked(w io.Writer, data []byte) error {
	for off := 0; off < len(data); {
		end := off + controlPipeChunkBytes
		if end > len(data) {
			end = len(data)
		}
		n, err := w.Write(data[off:end])
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
		off += n
	}
	return nil
}

// WriteControlFrameBytes writes a 4-byte LE length-prefixed frame split into <=1 MiB chunks (max 512 MiB).
func WriteControlFrameBytes(w io.Writer, prefix, body []byte) error {
	total := int64(len(prefix)) + int64(len(body))
	if total < 0 || total > MaxControlFrameBytes {
		return fmt.Errorf("winfsp: control pipe frame length %d exceeds max %d", total, MaxControlFrameBytes)
	}
	var hdr [4]byte
	binary.LittleEndian.PutUint32(hdr[:], uint32(total))
	if err := writeChunked(w, hdr[:]); err != nil {
		return err
	}
	if len(prefix) > 0 {
		if err := writeChunked(w, prefix); err != nil {
			return err
		}
	}
	if len(body) > 0 {
		if err := writeChunked(w, body); err != nil {
			return err
		}
	}
	return nil
}

// WriteControlFrame writes a UTF-8 string frame.
func WriteControlFrame(w io.Writer, msg string) error {
	return WriteControlFrameBytes(w, nil, []byte(msg))
}

// WriteTakeoverRawFrame writes a "TAKEOVER\t" + UTF-8 JSON payload frame without re-serializing.
func WriteTakeoverRawFrame(w io.Writer, payloadJSON []byte) error {
	return WriteControlFrameBytes(w, takeoverPrefixBytes, payloadJSON)
}

// ReadControlFrameBytes reads a length-prefixed frame (returns nil, nil on clean EOF before header).
func ReadControlFrameBytes(r io.Reader) ([]byte, error) {
	var hdr [4]byte
	got := 0
	for got < 4 {
		n, err := r.Read(hdr[got:])
		if n > 0 {
			got += n
		}
		if err != nil {
			if err == io.EOF && got == 0 {
				return nil, nil
			}
			return nil, err
		}
	}
	length := int(binary.LittleEndian.Uint32(hdr[:]))
	if length < 0 || length > MaxControlFrameBytes {
		return nil, fmt.Errorf("winfsp: invalid control pipe frame length %d (max=%d)", length, MaxControlFrameBytes)
	}
	if length == 0 {
		return []byte{}, nil
	}
	payload := make([]byte, length)
	off := 0
	for off < length {
		toRead := controlPipeChunkBytes
		if length-off < toRead {
			toRead = length - off
		}
		n, err := r.Read(payload[off : off+toRead])
		if n > 0 {
			off += n
		}
		if err != nil {
			if err == io.EOF && off == length {
				break
			}
			return nil, fmt.Errorf("winfsp: read control pipe frame (%d/%d bytes): %w", off, length, err)
		}
	}
	return payload, nil
}

// ReadControlFrame reads a length-prefixed UTF-8 string frame. Returns ("", false, nil) on clean EOF.
func ReadControlFrame(r io.Reader) (string, bool, error) {
	b, err := ReadControlFrameBytes(r)
	if err != nil {
		return "", false, err
	}
	if b == nil {
		return "", false, nil
	}
	return string(b), true, nil
}

// Serialize/Deserialize helpers matching the C# camelCase JSON schema.
func MarshalHandoffPayload(p *LiveUpgradeHandoffPayload) ([]byte, error) { return json.Marshal(p) }
func UnmarshalHandoffPayload(b []byte) (*LiveUpgradeHandoffPayload, error) {
	var p LiveUpgradeHandoffPayload
	if err := json.Unmarshal(b, &p); err != nil {
		return nil, err
	}
	return &p, nil
}
func MarshalStatusResponse(s *LiveUpgradeStatusResponse) ([]byte, error) { return json.Marshal(s) }
func UnmarshalStatusResponse(b []byte) (*LiveUpgradeStatusResponse, error) {
	var s LiveUpgradeStatusResponse
	if err := json.Unmarshal(b, &s); err != nil {
		return nil, err
	}
	return &s, nil
}
func MarshalHandoffRequest(r *LiveUpgradeHandoffRequest) ([]byte, error) { return json.Marshal(r) }
func UnmarshalHandoffRequest(b []byte) (*LiveUpgradeHandoffRequest, error) {
	var r LiveUpgradeHandoffRequest
	if err := json.Unmarshal(b, &r); err != nil {
		return nil, err
	}
	return &r, nil
}
func MarshalHandoffResponse(r *LiveUpgradeHandoffResponse) ([]byte, error) { return json.Marshal(r) }
func UnmarshalHandoffResponse(b []byte) (*LiveUpgradeHandoffResponse, error) {
	var r LiveUpgradeHandoffResponse
	if err := json.Unmarshal(b, &r); err != nil {
		return nil, err
	}
	return &r, nil
}
func MarshalStandbyTimings(t *StandbyTakeoverTimings) ([]byte, error) { return json.Marshal(t) }
func UnmarshalStandbyTimings(b []byte) (*StandbyTakeoverTimings, error) {
	var t StandbyTakeoverTimings
	if err := json.Unmarshal(b, &t); err != nil {
		return nil, err
	}
	return &t, nil
}
