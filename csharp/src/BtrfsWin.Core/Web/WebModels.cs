using System.Text.Json.Serialization;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.Web;

// --- Common / Health / Error ---

public sealed class HealthResponse
{
    public string Service { get; init; } = "btrfs-win-api";
    public string ControlPlane { get; init; } = "csharp";
    public string Version { get; init; } = "0.7.0";
    public string Status { get; init; } = "ok";
}

public sealed class ApiErrorResponse
{
    public required string Error { get; init; }
    public string? Code { get; init; }
    public string? MountId { get; init; }
    public bool? CanUnmount { get; init; }
}

// --- GET /api/v1/system ---

public sealed class SystemInfoResponse
{
    public string ControlPlane { get; init; } = "csharp";
    public string Version { get; init; } = "0.7.0";
    public required string ListenAddr { get; init; }
    [JsonPropertyName("winfspInstalled")]
    public bool WinFspInstalled { get; init; }
    [JsonPropertyName("winfspVersion")]
    public string WinFspVersion { get; init; } = string.Empty;
    public required List<string> FreeDriveLetters { get; init; }
    public required List<EngineInfoDto> Engines { get; init; }
}

public sealed class EngineInfoDto
{
    public required string Name { get; init; }
    public bool Available { get; init; }
    public string Path { get; init; } = string.Empty;
    public long SizeBytes { get; init; }
    public string BackendsRaw { get; init; } = string.Empty;
    public List<string> ActiveIsa { get; init; } = [];
    public bool SupportsMkfs { get; init; }
}

// --- GET /api/v1/disks ---

public sealed class DisksResponse
{
    public required List<PhysicalDiskDto> Disks { get; init; }
}

public sealed class PhysicalDiskDto
{
    public int Number { get; init; }
    public required string DevicePath { get; init; }
    public string FriendlyName { get; init; } = string.Empty;
    public long SizeBytes { get; init; }
    public string BusType { get; init; } = string.Empty;
    public string PartitionStyle { get; init; } = string.Empty;
    public bool IsSystem { get; init; }
    public bool IsBoot { get; init; }
    public bool IsOffline { get; init; }
    public bool IsReadOnly { get; init; }
    public List<PartitionDto> Partitions { get; init; } = [];
}

public sealed class PartitionDto
{
    public int Number { get; init; }
    public string DevicePath { get; init; } = string.Empty;
    public string DriveLetter { get; init; } = string.Empty;
    public long Offset { get; init; }
    public long SizeBytes { get; init; }
    public string Type { get; init; } = string.Empty;
    public string FileSystem { get; init; } = string.Empty;
    public string Label { get; init; } = string.Empty;
    public bool IsSystem { get; init; }
    public bool IsBoot { get; init; }
}

// --- Volumes ---

public sealed class VolumeRecord
{
    public required string Id { get; init; }
    public required string Name { get; set; }
    public string Kind { get; set; } = "image"; // "image" | "vhdx" | "physical" | "raid"
    public required List<string> Devices { get; set; }
    public string Fsid { get; set; } = string.Empty;
    public string Label { get; set; } = string.Empty;
    public ulong NumDevices { get; set; }
    public ulong TotalBytes { get; set; }
    public DateTime CreatedAt { get; init; }
    public DateTime UpdatedAt { get; set; }
}

public sealed class VolumeViewDto
{
    public required string Id { get; init; }
    public required string Name { get; init; }
    public required string Kind { get; init; }
    public required List<string> Devices { get; init; }
    public string Label { get; init; } = string.Empty;
    public string Fsid { get; init; } = string.Empty;
    public ulong TotalBytes { get; init; }
    public ulong BytesUsed { get; init; }
    public string CsumType { get; init; } = string.Empty;
    public List<string> DataProfiles { get; init; } = [];
    public List<string> MetaProfiles { get; init; } = [];
    public int SubvolCount { get; init; }
    public ulong NumDevices { get; init; }
    public bool Mounted { get; init; }
    public string? MountId { get; init; }
    public string? MountPoint { get; init; }
    public string? MountEngine { get; init; }
}

public sealed class VolumesListResponse
{
    public required List<VolumeViewDto> Volumes { get; init; }
}

public sealed class RegisterVolumeRequest
{
    public string? Name { get; init; }
    public string? Path { get; init; }
    public List<string>? Devices { get; init; }
    public string? ScanDir { get; init; }
    public string? Kind { get; init; }
}

public sealed class CreateVolumeRequest
{
    public string? Name { get; init; }
    public string? Kind { get; init; } // "image" | "vhdx" | "physical" | "raw"
    public List<string>? Paths { get; init; }
    public string? Path { get; init; }
    public List<string>? Devices { get; init; }
    public long SizeMiB { get; init; }
    public long SizeBytes { get; init; }
    public string? Label { get; init; }
    public string? DataProfile { get; init; }
    public string? MetaProfile { get; init; }
    public string? MetadataProfile { get; init; }
    public string? Csum { get; init; }
    public string? CsumType { get; init; }
    public int SectorSize { get; init; }
    public int NodeSize { get; init; }
    public bool Mixed { get; init; }
    public List<string>? Features { get; init; }
    public bool VhdxFixed { get; init; }
    public bool Force { get; init; }
    public string? Engine { get; init; }
    public bool AutoMount { get; init; }
    public string? MountPoint { get; init; }
    public string? MountEngine { get; init; }
    public bool ReadOnly { get; init; }
    public string? Compress { get; init; }
    public bool Sync { get; init; }
    public bool Discard { get; init; }
}

public sealed class CreateVolumeResponse
{
    public required VolumeViewDto Volume { get; init; }
    public MountDto? Mount { get; init; }
    public string? MkfsEngine { get; init; }
    public string? Output { get; init; }
}

public sealed class DeleteVolumeResponse
{
    public bool Ok { get; init; } = true;
    public bool Deleted { get; init; } = true;
    public required string Id { get; init; }
    public bool FilesDeleted { get; init; }
    public List<string> FailedFiles { get; init; } = [];
}

// --- Volume Inspect ---

public sealed class VolumeInspectResponse
{
    public required string VolumeId { get; init; }
    public required string Engine { get; init; }
    public required SuperblockDto Superblock { get; init; }
    public required List<MemberDeviceDto> Devices { get; init; }
    public required List<ChunkDto> Chunks { get; init; }
    public required List<BlockGroupDto> BlockGroups { get; init; }
    public required List<SubvolDto> Subvols { get; init; }
    public ulong DefaultSubvolId { get; init; }
    public QuotaResponse? Quota { get; init; }
    public string? RawOutput { get; init; }
}

public sealed class SuperblockDto
{
    public string Label { get; init; } = string.Empty;
    public string Fsid { get; init; } = string.Empty;
    public ulong Generation { get; init; }
    public string CsumType { get; init; } = string.Empty;
    public uint SectorSize { get; init; }
    public uint NodeSize { get; init; }
    public ulong TotalBytes { get; init; }
    public ulong BytesUsed { get; init; }
    public ulong NumDevices { get; init; }
    public string IncompatFlags { get; init; } = "0x0";
    public string CompatRoFlags { get; init; } = "0x0";
    public List<string> Features { get; init; } = [];
}

public sealed class MemberDeviceDto
{
    public ulong DevId { get; init; }
    public string Uuid { get; init; } = string.Empty;
    public ulong TotalBytes { get; init; }
    public ulong BytesUsed { get; init; }
    public string Path { get; init; } = string.Empty;
}

public sealed class ChunkStripeDto
{
    public ulong DevId { get; init; }
    public ulong Offset { get; init; }
}

public sealed class ChunkDto
{
    public ulong Logical { get; init; }
    public ulong Length { get; init; }
    public string Type { get; init; } = string.Empty;
    public string Profile { get; init; } = string.Empty;
    public List<ChunkStripeDto> Stripes { get; init; } = [];
}

public sealed class BlockGroupDto
{
    public ulong Start { get; init; }
    public ulong Length { get; init; }
    public ulong Used { get; init; }
    public string Kind { get; init; } = string.Empty;
    public string Profile { get; init; } = string.Empty;
}

// --- Mounts ---

public sealed class MountReadyPayload
{
    public required string MountPoint { get; init; }
    public bool ReadOnly { get; init; }
    public bool RequestedReadOnly { get; init; }
    public string? ReadOnlyReason { get; init; }
}

public sealed class MountDto
{
    public required string Id { get; init; }
    public required string VolumeId { get; init; }
    public required List<string> Devices { get; init; }
    public required string MountPoint { get; init; }
    public required string Engine { get; init; }
    public bool ReadOnly { get; init; }
    public bool RequestedReadOnly { get; init; }
    public string? ReadOnlyReason { get; init; }
    public bool Sync { get; init; }
    public string Compress { get; init; } = "none";
    public bool Discard { get; init; }
    public string VolName { get; init; } = string.Empty;
    public string? UncPrefix { get; init; }
    public string? Subvol { get; init; }
    public int Part { get; init; }
    public bool HideDotFiles { get; init; }
    public bool CaseSensitive { get; init; }
    public bool EnableStreams { get; init; } = true;
    public bool EnableAcl { get; init; }
    public string? ControlPipe { get; init; }
    public int Pid { get; init; }
    public required string StartedAt { get; init; }
    public required string Status { get; init; }
    public string? Error { get; init; }
    public required List<string> Logs { get; init; }
}

public sealed class MountsListResponse
{
    public required List<MountDto> Mounts { get; init; }
}

public sealed class CreateMountResponse
{
    public required MountDto Mount { get; init; }
}

public sealed class CreateMountRequest
{
    public string? VolumeId { get; init; }
    public List<string>? Devices { get; init; }
    public string? MountPoint { get; init; }
    public string? Engine { get; init; }
    public bool ReadOnly { get; init; }
    public bool Sync { get; init; }
    public bool Discard { get; init; }
    public string? Compress { get; init; }
    public string? VolName { get; init; }
    public string? VolumeName { get; init; }
    public string? UncPrefix { get; init; }
    public string? Subvol { get; init; }
    public int Part { get; init; }
    public bool HideDotFiles { get; init; }
    public bool CaseSensitive { get; init; }
    public bool? EnableStreams { get; init; }
    public bool EnableAcl { get; init; }
}

// --- Probe Partitions ---

public sealed class ProbeVolumeRequest
{
    public string? Path { get; init; }
}

public sealed class ProbedPartitionDto
{
    public int Index { get; init; }
    public long StartOffset { get; init; }
    public long Length { get; init; }
    public bool IsBtrfs { get; init; }
    public string Name { get; init; } = string.Empty;
    public string Label { get; init; } = string.Empty;
    public string Fsid { get; init; } = string.Empty;
}

public sealed class ProbeVolumeResponse
{
    public required string Scheme { get; init; }
    public required List<ProbedPartitionDto> Partitions { get; init; }
}

// --- Subvolumes & Snapshots ---

public sealed class SubvolDto
{
    public ulong Id { get; init; }
    public ulong ParentId { get; init; }
    public string Path { get; init; } = string.Empty;
    public ulong Generation { get; init; }
    public bool ReadOnly { get; init; }
    public string Uuid { get; init; } = string.Empty;
    public bool IsDefault { get; init; }
}

public sealed class SubvolsResponse
{
    public ulong DefaultSubvolId { get; init; }
    public string DefaultSubvolPath { get; init; } = "(FS_TREE)";
    public required List<SubvolDto> Subvols { get; init; }
}

public sealed class CreateSubvolRequest
{
    public required string Path { get; init; }
    public string? Engine { get; init; }
}

public sealed class CreateSnapshotRequest
{
    public required string SrcPath { get; init; }
    public required string DstPath { get; init; }
    public bool ReadOnly { get; init; }
    public string? Engine { get; init; }
}

public sealed class SetSubvolRoRequest
{
    public required string Path { get; init; }
    public bool ReadOnly { get; init; }
    public string? Engine { get; init; }
}

public sealed class SetDefaultSubvolRequest
{
    public string? Target { get; init; }
    public string? Subvol { get; init; }
    public string? Path { get; init; }
    public ulong? Id { get; init; }
    public string? Engine { get; init; }
}

public sealed class DefaultSubvolResponse
{
    public ulong DefaultSubvolId { get; init; }
    public string DefaultSubvolPath { get; init; } = string.Empty;
}

// --- Maintenance Ops ---

public sealed class MaintenanceCancelRequest
{
    public string? Type { get; init; }
}

public sealed class ScrubRequest
{
    public bool? Repair { get; init; }
    public bool Async { get; init; }
    public string? Engine { get; init; }
}

public sealed class ScrubOpResponse
{
    public bool Ok { get; init; }
    public string Output { get; init; } = string.Empty;
    public long DurationMs { get; init; }
    public required string Engine { get; init; }
    public bool Repair { get; init; }
    public bool Online { get; init; }
    public MaintenanceStatus? Maintenance { get; init; }
    public int? TreeBlocksChecked { get; init; }
    public int? TreeReplicasChecked { get; init; }
    public int? DataExtentsChecked { get; init; }
    public long? DataSectorsChecked { get; init; }
    public int? MetadataErrors { get; init; }
    public int? DataErrors { get; init; }
    public int? RepairedCount { get; init; }
    public int? UnrepairableCount { get; init; }
}

public sealed class BalanceRequest
{
    public string? DataConvert { get; init; }
    public string? Dconvert { get; init; }
    public string? MetadataConvert { get; init; }
    public string? Mconvert { get; init; }
    public int? DataUsage { get; init; }
    public int? Dusage { get; init; }
    public bool Async { get; init; }
    public string? Engine { get; init; }
}

public sealed class BalanceOpResponse
{
    public bool Ok { get; init; } = true;
    public string Output { get; init; } = string.Empty;
    public long DurationMs { get; init; }
    public required string Engine { get; init; }
    public bool Online { get; init; }
    public MaintenanceStatus? Maintenance { get; init; }
    public int DataChunksRelocated { get; init; }
    public int DataExtentsRelocated { get; init; }
    public int MetadataChunksRelocated { get; init; }
    public int MetadataBlocksRelocated { get; init; }
    public int SystemChunksRelocated { get; init; }
    public int ChunksRemoved { get; init; }
}

public sealed class DiscardRequest
{
    public bool Async { get; init; }
    public string? Engine { get; init; }
}

public sealed class DiscardOpResponse
{
    public bool Ok { get; init; } = true;
    public string Output { get; init; } = string.Empty;
    public long DurationMs { get; init; }
    public required string Engine { get; init; }
    public bool Online { get; init; }
    public MaintenanceStatus? Maintenance { get; init; }
    public int RangesDiscarded { get; init; }
    public int RangesSkipped { get; init; }
    public ulong BytesDiscarded { get; init; }
}

public sealed class VerifyRequest
{
    public string? Engine { get; init; }
}

public sealed class VerifyOpResponse
{
    public bool Ok { get; init; } = true;
    public string Output { get; init; } = string.Empty;
    public long DurationMs { get; init; }
    public required string Engine { get; init; }
    public int RootsChecked { get; init; }
    public int TreeBlocksChecked { get; init; }
    public int FilesChecked { get; init; }
    public int DataSectorsChecked { get; init; }
}

public sealed class CheckRequest
{
    public bool? Repair { get; init; }
    public bool? Data { get; init; }
    public string? Engine { get; init; }
}

public sealed class CheckOpResponse
{
    public bool Ok { get; init; }
    public string Output { get; init; } = string.Empty;
    public long DurationMs { get; init; }
    public required string Engine { get; init; }
    public bool Repair { get; init; }
    public bool Data { get; init; }
    public int? Errors { get; init; }
    public int? Repaired { get; init; }
    public int? Remaining { get; init; }
}

// --- Quotas ---

public sealed class QuotaResponse
{
    public bool Enabled { get; init; }
    public string Mode { get; init; } = "disabled";
    public string? Raw { get; init; }
    public required List<QgroupDto> Groups { get; init; }
}

public sealed class QgroupDto
{
    public string Qgroupid { get; init; } = string.Empty;
    public ulong SubvolId { get; init; }
    public string Path { get; init; } = string.Empty;
    public ulong Referenced { get; init; }
    public ulong Exclusive { get; init; }
    public ulong MaxReferenced { get; init; }
    public ulong MaxExclusive { get; init; }
}

public sealed class QuotaEnableRequest
{
    public bool Simple { get; init; } = true;
    public string? Engine { get; init; }
}

public sealed class QuotaLimitRequest
{
    public string? SubvolPath { get; init; }
    public string? Subvol { get; init; }
    public string? Path { get; init; }
    public ulong? MaxReferenced { get; init; }
    public ulong? MaxRefBytes { get; init; }
    public ulong? MaxExclusive { get; init; }
    public ulong? MaxExclBytes { get; init; }
    public string? Engine { get; init; }
}

// --- Files / Xattr / Chattr / Verity / Reflink ---

public sealed class FileEntryDto
{
    public required string Name { get; init; }
    public required string Path { get; init; }
    public required string Type { get; init; } // "file" | "dir" | "symlink" | "subvol"
    public ulong Size { get; init; }
    public string Mode { get; init; } = "0644";
    public string Mtime { get; init; } = string.Empty;
    public ulong Ino { get; init; }
    public uint Nlink { get; init; }
    public bool IsSubvol { get; init; }
    public string Flags { get; init; } = string.Empty;
    public bool Verity { get; init; }
    public bool NoCow { get; init; }
    public bool NoCompress { get; init; }
    public string? Target { get; init; }
}

public sealed class FileListResponse
{
    public required string Path { get; init; }
    public ulong SubvolId { get; init; }
    public required List<FileEntryDto> Entries { get; init; }
}

public sealed class PathRequest
{
    public required string Path { get; init; }
    public string? Subvol { get; init; }
    public ulong? SubvolId { get; init; }
    public string? Engine { get; init; }
}

public sealed class ReflinkRequest
{
    public required string SrcPath { get; init; }
    public required string DstPath { get; init; }
    public string? Subvol { get; init; }
    public ulong? SubvolId { get; init; }
    public ulong? SrcOff { get; init; }
    public ulong? DstOff { get; init; }
    public ulong? SrcOffset { get; init; }
    public ulong? DstOffset { get; init; }
    public ulong? Length { get; init; }
    public string? Engine { get; init; }
}

public sealed class XattrEntryDto
{
    public required string Name { get; init; }
    public required string Value { get; init; }
    public required string ValueBase64 { get; init; }
    public int Length { get; init; }
}

public sealed class XattrsResponse
{
    public required string Path { get; init; }
    public required List<XattrEntryDto> Xattrs { get; init; }
}

public sealed class SetXattrRequest
{
    public required string Path { get; init; }
    public required string Name { get; init; }
    public string? Value { get; init; }
    public string? ValueBase64 { get; init; }
    public string? Subvol { get; init; }
    public ulong? SubvolId { get; init; }
    public string? Engine { get; init; }
}

public sealed class DeleteXattrRequest
{
    public required string Path { get; init; }
    public required string Name { get; init; }
    public string? Subvol { get; init; }
    public ulong? SubvolId { get; init; }
    public string? Engine { get; init; }
}

public sealed class ChattrRequest
{
    public required string Path { get; init; }
    public string? Flag { get; init; }
    public string? Spec { get; init; }
    public string? Mode { get; init; }
    public string? Flags { get; init; }
    public string? Subvol { get; init; }
    public ulong? SubvolId { get; init; }
    public string? Engine { get; init; }
}

public sealed class VerityResponse
{
    public required string Path { get; init; }
    public required string Digest { get; init; }
}

public sealed class UploadFileResponse
{
    public bool Ok { get; init; } = true;
    public required string Path { get; init; }
    public long BytesWritten { get; init; }
    public string Compress { get; init; } = "none";
    public bool NoCow { get; init; }
}

// --- Send / Receive ---

public sealed class SendRequest
{
    public string? SubvolPath { get; init; }
    public string? Path { get; init; }
    public string? ParentPath { get; init; }
    public string? Parent { get; init; }
    public int Proto { get; init; } = 2;
    public bool Compressed { get; init; }
    public string? OutFile { get; init; }
    public string? Engine { get; init; }
}

public sealed class SendFileResponse
{
    public bool Ok { get; init; } = true;
    public required string OutFile { get; init; }
    public long SizeBytes { get; init; }
    public string Output { get; init; } = string.Empty;
}

public sealed class ReceiveRequest
{
    public string? TargetDir { get; init; }
    public string? InFile { get; init; }
    public string? Engine { get; init; }
}

public sealed class ReceiveOpResponse
{
    public bool Ok { get; init; } = true;
    public required string Engine { get; init; }
    public ulong SubvolId { get; init; }
    public string SubvolPath { get; init; } = string.Empty;
    public int CommandsProcessed { get; init; }
    public int EncodedWritesApplied { get; init; }
    public int ClonesApplied { get; init; }
    public string Output { get; init; } = string.Empty;
}

// --- Windows Defender (Opt-In Only) ---

public sealed class DefenderStatusDto
{
    public bool Available { get; init; }
    public bool IsAdmin { get; init; }
    public bool AntivirusEnabled { get; init; }
    public bool RealTimeProtectionEnabled { get; init; }
    public bool TamperProtected { get; init; }
    public bool CanManage { get; init; }
    public List<string> ExclusionPaths { get; init; } = [];
    public List<string> ExclusionProcesses { get; init; } = [];
    public string? Error { get; init; }
}

public sealed class DefenderExclusionRequest
{
    public string? Action { get; init; } // "add" | "remove"
    public string? Kind { get; init; }   // "path" | "process"
    public string? Target { get; init; }
    public bool Confirmed { get; init; }
}

public sealed class DefenderExclusionResponse
{
    public bool Ok { get; init; } = true;
    public required string Action { get; init; }
    public required string Kind { get; init; }
    public required string Target { get; init; }
    public required DefenderStatusDto Status { get; init; }
}

// --- Jobs ---

public sealed class JobRecord
{
    public required string Id { get; init; }
    public required string Time { get; init; }
    public required string Action { get; init; }
    public string VolumeId { get; init; } = string.Empty;
    public string Engine { get; init; } = "csharp";
    public required string Status { get; set; } // "running" | "ok" | "error"
    public long DurationMs { get; set; }
    public string Summary { get; set; } = string.Empty;
    public string Output { get; set; } = string.Empty;
    [JsonIgnore] public DateTime StartedAtUtc { get; init; }
}

public sealed class JobsListResponse
{
    public required List<JobRecord> Jobs { get; init; }
}

public sealed class SimpleOkResponse
{
    public bool Ok { get; init; } = true;
    public string? Message { get; init; }
}

// --- Internal state persistence & PowerShell disk probe models ---

public sealed class PersistedControlPlaneState
{
    public int Version { get; init; } = 1;
    public List<VolumeRecord> Volumes { get; init; } = [];
}

internal sealed class PsDiskProbeRoot
{
    public List<PhysicalDiskDto>? Disks { get; init; }
}

[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    PropertyNameCaseInsensitive = true,
    DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    WriteIndented = false)]
[JsonSerializable(typeof(HealthResponse))]
[JsonSerializable(typeof(ApiErrorResponse))]
[JsonSerializable(typeof(SystemInfoResponse))]
[JsonSerializable(typeof(EngineInfoDto))]
[JsonSerializable(typeof(DisksResponse))]
[JsonSerializable(typeof(PhysicalDiskDto))]
[JsonSerializable(typeof(PartitionDto))]
[JsonSerializable(typeof(PsDiskProbeRoot))]
[JsonSerializable(typeof(PersistedControlPlaneState))]
[JsonSerializable(typeof(VolumeRecord))]
[JsonSerializable(typeof(VolumeViewDto))]
[JsonSerializable(typeof(VolumesListResponse))]
[JsonSerializable(typeof(RegisterVolumeRequest))]
[JsonSerializable(typeof(CreateVolumeRequest))]
[JsonSerializable(typeof(CreateVolumeResponse))]
[JsonSerializable(typeof(DeleteVolumeResponse))]
[JsonSerializable(typeof(VolumeInspectResponse))]
[JsonSerializable(typeof(SuperblockDto))]
[JsonSerializable(typeof(MemberDeviceDto))]
[JsonSerializable(typeof(ChunkStripeDto))]
[JsonSerializable(typeof(ChunkDto))]
[JsonSerializable(typeof(BlockGroupDto))]
[JsonSerializable(typeof(MountReadyPayload))]
[JsonSerializable(typeof(MountDto))]
[JsonSerializable(typeof(MountsListResponse))]
[JsonSerializable(typeof(CreateMountResponse))]
[JsonSerializable(typeof(CreateMountRequest))]
[JsonSerializable(typeof(ProbeVolumeRequest))]
[JsonSerializable(typeof(ProbedPartitionDto))]
[JsonSerializable(typeof(ProbeVolumeResponse))]
[JsonSerializable(typeof(SubvolDto))]
[JsonSerializable(typeof(SubvolsResponse))]
[JsonSerializable(typeof(CreateSubvolRequest))]
[JsonSerializable(typeof(CreateSnapshotRequest))]
[JsonSerializable(typeof(SetSubvolRoRequest))]
[JsonSerializable(typeof(SetDefaultSubvolRequest))]
[JsonSerializable(typeof(DefaultSubvolResponse))]
[JsonSerializable(typeof(ScrubRequest))]
[JsonSerializable(typeof(ScrubOpResponse))]
[JsonSerializable(typeof(BalanceRequest))]
[JsonSerializable(typeof(BalanceOpResponse))]
[JsonSerializable(typeof(DiscardRequest))]
[JsonSerializable(typeof(DiscardOpResponse))]
[JsonSerializable(typeof(MaintenanceCancelRequest))]
[JsonSerializable(typeof(MaintenanceStatus))]
[JsonSerializable(typeof(ScrubStatusDetail))]
[JsonSerializable(typeof(BalanceStatusDetail))]
[JsonSerializable(typeof(DiscardStatusDetail))]
[JsonSerializable(typeof(VerifyRequest))]
[JsonSerializable(typeof(VerifyOpResponse))]
[JsonSerializable(typeof(CheckRequest))]
[JsonSerializable(typeof(CheckOpResponse))]
[JsonSerializable(typeof(QuotaResponse))]
[JsonSerializable(typeof(QgroupDto))]
[JsonSerializable(typeof(QuotaEnableRequest))]
[JsonSerializable(typeof(QuotaLimitRequest))]
[JsonSerializable(typeof(FileEntryDto))]
[JsonSerializable(typeof(FileListResponse))]
[JsonSerializable(typeof(PathRequest))]
[JsonSerializable(typeof(ReflinkRequest))]
[JsonSerializable(typeof(XattrEntryDto))]
[JsonSerializable(typeof(XattrsResponse))]
[JsonSerializable(typeof(SetXattrRequest))]
[JsonSerializable(typeof(DeleteXattrRequest))]
[JsonSerializable(typeof(ChattrRequest))]
[JsonSerializable(typeof(VerityResponse))]
[JsonSerializable(typeof(UploadFileResponse))]
[JsonSerializable(typeof(SendRequest))]
[JsonSerializable(typeof(SendFileResponse))]
[JsonSerializable(typeof(ReceiveRequest))]
[JsonSerializable(typeof(ReceiveOpResponse))]
[JsonSerializable(typeof(DefenderStatusDto))]
[JsonSerializable(typeof(DefenderExclusionRequest))]
[JsonSerializable(typeof(DefenderExclusionResponse))]
[JsonSerializable(typeof(JobRecord))]
[JsonSerializable(typeof(JobsListResponse))]
[JsonSerializable(typeof(SimpleOkResponse))]
internal sealed partial class BtrfsWebJsonContext : JsonSerializerContext;
