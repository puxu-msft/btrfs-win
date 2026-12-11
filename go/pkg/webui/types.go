package webui

import "github.com/puxu/btrfs-win/go/pkg/btrfs"

// ControlPlaneVersion is reported by GET / and GET /api/v1/system.
const ControlPlaneVersion = "0.7.0"

// --- System & Disk discovery types (exact REST API v1 JSON contract) ---

type EngineInfo struct {
	Name         string   `json:"name"`
	Available    bool     `json:"available"`
	Path         string   `json:"path"`
	SizeBytes    int64    `json:"sizeBytes"`
	BackendsRaw  string   `json:"backendsRaw"`
	ActiveISA    []string `json:"activeIsa"`
	SupportsMkfs bool     `json:"supportsMkfs"`
}

type SystemInfo struct {
	ControlPlane     string       `json:"controlPlane"`
	Version          string       `json:"version"`
	ListenAddr       string       `json:"listenAddr"`
	WinFspInstalled  bool         `json:"winfspInstalled"`
	WinFspVersion    string       `json:"winfspVersion"`
	FreeDriveLetters []string     `json:"freeDriveLetters"`
	Engines          []EngineInfo `json:"engines"`
}

type DiskPartition struct {
	Number      int    `json:"number"`
	DevicePath  string `json:"devicePath"`
	DriveLetter string `json:"driveLetter"`
	FileSystem  string `json:"fileSystem"`
	SizeBytes   uint64 `json:"sizeBytes"`
	Offset      uint64 `json:"offset"`
}

type PhysicalDisk struct {
	Number       int             `json:"number"`
	DevicePath   string          `json:"devicePath"`
	FriendlyName string          `json:"friendlyName"`
	BusType      string          `json:"busType"`
	SizeBytes    uint64          `json:"sizeBytes"`
	IsSystem     bool            `json:"isSystem"`
	IsBoot       bool            `json:"isBoot"`
	Partitions   []DiskPartition `json:"partitions"`
}

// --- Volume registry & inspect types ---

type VolumeRecord struct {
	ID      string   `json:"id"`
	Name    string   `json:"name"`
	Kind    string   `json:"kind"` // image | vhdx | physical | raid
	Devices []string `json:"devices"`
	FSID    string   `json:"fsid,omitempty"`
}

type VolumeSummary struct {
	ID           string   `json:"id"`
	Name         string   `json:"name"`
	Kind         string   `json:"kind"`
	Devices      []string `json:"devices"`
	Label        string   `json:"label"`
	FSID         string   `json:"fsid"`
	TotalBytes   uint64   `json:"totalBytes"`
	BytesUsed    uint64   `json:"bytesUsed"`
	CsumType     string   `json:"csumType"`
	DataProfiles []string `json:"dataProfiles"`
	MetaProfiles []string `json:"metaProfiles"`
	SubvolCount  int      `json:"subvolCount"`
	Mounted      bool     `json:"mounted"`
	MountID      string   `json:"mountId,omitempty"`
	MountPoint   string   `json:"mountPoint,omitempty"`
	MountEngine  string   `json:"mountEngine,omitempty"`
}

type RegisterVolumeRequest struct {
	Name    string   `json:"name"`
	Devices []string `json:"devices"`
	ScanDir string   `json:"scanDir"`
}

type ProbeVolumeRequest struct {
	Path string `json:"path"`
}

type ProbePartitionInfo struct {
	Index       int    `json:"index"`
	StartOffset int64  `json:"startOffset"`
	Length      int64  `json:"length"`
	IsBtrfs     bool   `json:"isBtrfs"`
	Name        string `json:"name"`
	Label       string `json:"label"`
	FSID        string `json:"fsid"`
}

type ProbeVolumeResponse struct {
	Scheme     string               `json:"scheme"`
	Partitions []ProbePartitionInfo `json:"partitions"`
}

type CreateVolumeRequest struct {
	Name        string   `json:"name"`
	Kind        string   `json:"kind"` // image | vhdx | physical
	Paths       []string `json:"paths"`
	SizeBytes   uint64   `json:"sizeBytes"`
	VHDXFixed   bool     `json:"vhdxFixed"`
	Label       string   `json:"label"`
	Csum        string   `json:"csum"`
	DataProfile string   `json:"dataProfile"`
	MetaProfile string   `json:"metaProfile"`
	Features    []string `json:"features"`
	SectorSize  uint32   `json:"sectorSize"`
	NodeSize    uint32   `json:"nodeSize"`
	Engine      string   `json:"engine"`
	AutoMount   bool     `json:"autoMount"`
	MountPoint  string   `json:"mountPoint"`
	Compress    string   `json:"compress"`
	Discard     bool     `json:"discard"`
}

type CreateVolumeResponse struct {
	Volume     VolumeSummary `json:"volume"`
	Mount      *MountInfo    `json:"mount,omitempty"`
	MountError string        `json:"mountError,omitempty"`
}

type SuperblockInfo struct {
	Label         string   `json:"label"`
	FSID          string   `json:"fsid"`
	Generation    uint64   `json:"generation"`
	CsumType      string   `json:"csumType"`
	SectorSize    uint32   `json:"sectorSize"`
	NodeSize      uint32   `json:"nodeSize"`
	TotalBytes    uint64   `json:"totalBytes"`
	BytesUsed     uint64   `json:"bytesUsed"`
	NumDevices    uint64   `json:"numDevices"`
	IncompatFlags string   `json:"incompatFlags"`
	CompatROFlags string   `json:"compatRoFlags"`
	Features      []string `json:"features"`
}

type VolumeDeviceInfo struct {
	DevID      uint64 `json:"devId"`
	UUID       string `json:"uuid"`
	TotalBytes uint64 `json:"totalBytes"`
	BytesUsed  uint64 `json:"bytesUsed"`
	Path       string `json:"path"`
}

type ChunkStripe struct {
	DevID  uint64 `json:"devId"`
	Offset uint64 `json:"offset"`
}

type ChunkInfo struct {
	Logical uint64        `json:"logical"`
	Length  uint64        `json:"length"`
	Type    string        `json:"type"`
	Profile string        `json:"profile"`
	Stripes []ChunkStripe `json:"stripes"`
}

type BlockGroupInfo struct {
	Start   uint64 `json:"start"`
	Length  uint64 `json:"length"`
	Used    uint64 `json:"used"`
	Kind    string `json:"kind"`
	Profile string `json:"profile"`
}

type SubvolumeInfo struct {
	ID         uint64 `json:"id"`
	ParentID   uint64 `json:"parentId"`
	Path       string `json:"path"`
	Generation uint64 `json:"generation"`
	ReadOnly   bool   `json:"readOnly"`
	UUID       string `json:"uuid"`
	IsDefault  bool   `json:"isDefault"`
}

type QuotaGroup struct {
	QgroupID      string `json:"qgroupid"`
	Referenced    uint64 `json:"referenced"`
	Exclusive     uint64 `json:"exclusive"`
	MaxReferenced uint64 `json:"maxReferenced"`
	MaxExclusive  uint64 `json:"maxExclusive"`
	Path          string `json:"path"`
}

type QuotaInfo struct {
	Enabled bool         `json:"enabled"`
	Mode    string       `json:"mode"`
	Raw     string       `json:"raw,omitempty"`
	Groups  []QuotaGroup `json:"groups"`
}

type VolumeInspect struct {
	Superblock      SuperblockInfo     `json:"superblock"`
	Devices         []VolumeDeviceInfo `json:"devices"`
	Chunks          []ChunkInfo        `json:"chunks"`
	BlockGroups     []BlockGroupInfo   `json:"blockGroups"`
	Subvols         []SubvolumeInfo    `json:"subvols"`
	DefaultSubvolID uint64             `json:"defaultSubvolId"`
	Quota           *QuotaInfo         `json:"quota,omitempty"`
}

// --- Mounts, Files, Operations, Send/Receive, Jobs ---

type MountInfo struct {
	ID            string   `json:"id"`
	VolumeID      string   `json:"volumeId"`
	Devices       []string `json:"devices"`
	MountPoint    string   `json:"mountPoint"`
	UncPrefix     string   `json:"uncPrefix,omitempty"`
	Subvol        string   `json:"subvol,omitempty"`
	Part           int      `json:"part,omitempty"`
	Engine         string   `json:"engine"`
	ReadOnly       bool     `json:"readOnly"`
	ReadOnlyForced bool     `json:"readOnlyForced,omitempty"`
	ReadOnlyReason string   `json:"readOnlyReason,omitempty"`
	Sync           bool     `json:"sync"`
	Compress       string   `json:"compress"`
	Discard        bool     `json:"discard"`
	HideDotFiles   bool     `json:"hideDotFiles,omitempty"`
	CaseSensitive  bool     `json:"caseSensitive,omitempty"`
	EnableStreams  bool     `json:"enableStreams"`
	EnableAcl      bool     `json:"enableAcl,omitempty"`
	VolName        string   `json:"volName"`
	ControlPipe    string   `json:"controlPipe,omitempty"`
	PID            int      `json:"pid"`
	StartedAt     string   `json:"startedAt"`
	Status        string   `json:"status"` // mounting | mounted | stopping | stopped | error
	Logs          []string `json:"logs"`
}

type MountRequest struct {
	VolumeID      string   `json:"volumeId"`
	Devices       []string `json:"devices"`
	MountPoint    string   `json:"mountPoint"`
	UncPrefix     string   `json:"uncPrefix,omitempty"`
	Subvol        string   `json:"subvol,omitempty"`
	Part          int      `json:"part,omitempty"`
	Engine        string   `json:"engine"`
	ReadOnly      bool     `json:"readOnly"`
	Sync          bool     `json:"sync"`
	Compress      string   `json:"compress"`
	Discard       bool     `json:"discard"`
	HideDotFiles  bool     `json:"hideDotFiles,omitempty"`
	CaseSensitive bool     `json:"caseSensitive,omitempty"`
	EnableStreams *bool    `json:"enableStreams,omitempty"`
	EnableAcl     bool     `json:"enableAcl,omitempty"`
	VolName       string   `json:"volName"`
}

type OpResult struct {
	OK          bool                     `json:"ok"`
	Output      string                   `json:"output"`
	DurationMs  int64                    `json:"durationMs"`
	Online      bool                     `json:"online,omitempty"`
	Maintenance *btrfs.MaintenanceStatus `json:"maintenance,omitempty"`
}

type FileEntry struct {
	Name     string `json:"name"`
	Path     string `json:"path"`
	Type     string `json:"type"` // file | dir | symlink | subvol
	Size     uint64 `json:"size"`
	Mode     string `json:"mode"`
	MTime    string `json:"mtime"`
	Ino      uint64 `json:"ino"`
	NLink    uint32 `json:"nlink"`
	IsSubvol bool   `json:"isSubvol"`
	Flags    string `json:"flags"`
	Verity   bool   `json:"verity"`
}

type XattrEntry struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

type SendRequest struct {
	SubvolPath string `json:"subvolPath"`
	ParentPath string `json:"parentPath"`
	Proto      uint32 `json:"proto"`
	Compressed bool   `json:"compressed"`
	OutFile    string `json:"outFile"`
	Engine     string `json:"engine"`
}

type SendResponse struct {
	OK        bool   `json:"ok"`
	OutFile   string `json:"outFile"`
	SizeBytes int64  `json:"sizeBytes"`
	Output    string `json:"output"`
}

type ReceiveRequest struct {
	TargetDir string `json:"targetDir"`
	InFile    string `json:"inFile"`
	Engine    string `json:"engine"`
}

type ReceiveResponse struct {
	OK     bool   `json:"ok"`
	Output string `json:"output"`
}

type JobRecord struct {
	ID         string `json:"id"`
	Time       string `json:"time"`
	Action     string `json:"action"`
	VolumeID   string `json:"volumeId"`
	Engine     string `json:"engine"`
	Status     string `json:"status"` // running | ok | error
	DurationMs int64  `json:"durationMs"`
	Summary    string `json:"summary"`
	Output     string `json:"output"`
}

type APIErrorPayload struct {
	Error      string `json:"error"`
	Code       string `json:"code,omitempty"`
	MountID    string `json:"mountId,omitempty"`
	CanUnmount bool   `json:"canUnmount,omitempty"`
}

type DeleteVolumeFileFailure struct {
	Path  string `json:"path"`
	Error string `json:"error"`
}

type DeleteVolumeResponse struct {
	OK           bool                      `json:"ok"`
	Deleted      bool                      `json:"deleted"`
	ID           string                    `json:"id"`
	FilesDeleted bool                      `json:"filesDeleted"`
	DeletedFiles []string                  `json:"deletedFiles"`
	FailedFiles  []DeleteVolumeFileFailure `json:"failedFiles"`
	Error        string                    `json:"error,omitempty"`
	Code         string                    `json:"code,omitempty"`
}
