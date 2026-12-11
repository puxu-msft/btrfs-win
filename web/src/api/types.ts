export type EngineName = "go" | "csharp" | "zig";
export type ControlPlaneKind = "go" | "csharp";
export type VolumeKind = "image" | "vhdx" | "physical" | "raid";
export type CreateVolumeKind = "image" | "vhdx" | "physical";
export type ChecksumType = "crc32c" | "xxhash" | "sha256" | "blake2";
export type RaidProfile =
  | "single"
  | "dup"
  | "raid0"
  | "raid1"
  | "raid10"
  | "raid1c3"
  | "raid1c4";

export type CompressionAlgo = "none" | "zlib" | "lzo" | "zstd";
export type ChattrFlag = "+C" | "-C" | "+m" | "-m";

export interface EngineInfo {
  name: EngineName;
  available: boolean;
  path: string;
  sizeBytes: number;
  backendsRaw: string;
  activeIsa: string[];
  supportsMkfs: boolean;
}

export interface SystemInfo {
  controlPlane: ControlPlaneKind;
  version: string;
  listenAddr: string;
  winfspInstalled: boolean;
  winfspVersion: string;
  freeDriveLetters: string[];
  engines: EngineInfo[];
}

export interface DiskPartition {
  number: number;
  devicePath: string;
  driveLetter: string;
  fileSystem: string;
  sizeBytes: number;
  offset: number;
}

export interface PhysicalDisk {
  number: number;
  devicePath: string;
  friendlyName: string;
  busType: string;
  sizeBytes: number;
  isSystem: boolean;
  isBoot: boolean;
  partitions: DiskPartition[];
}

export interface VolumeSummary {
  id: string;
  name: string;
  kind: VolumeKind;
  devices: string[];
  label: string;
  fsid: string;
  totalBytes: number;
  bytesUsed: number;
  csumType: string;
  dataProfiles: string[];
  metaProfiles: string[];
  subvolCount: number;
  mounted: boolean;
  mountId?: string;
  mountPoint?: string;
  mountEngine?: EngineName | string;
}

export interface RegisterVolumeRequest {
  name?: string;
  devices?: string[];
  scanDir?: string;
}

export interface CreateVolumeRequest {
  name: string;
  kind: CreateVolumeKind;
  paths: string[];
  sizeBytes?: number;
  vhdxFixed?: boolean;
  label: string;
  csum: ChecksumType;
  dataProfile: RaidProfile;
  metaProfile: RaidProfile;
  features: string[];
  sectorSize?: number;
  nodeSize?: number;
  engine?: EngineName;
  autoMount?: boolean;
  mountPoint?: string;
  compress?: string;
  discard?: boolean;
}

export type PartitionScheme = "none" | "raw" | "mbr" | "gpt";

export interface ProbedPartition {
  index: number;
  startOffset: number;
  length: number;
  isBtrfs: boolean;
  name?: string;
  label?: string;
  fsid?: string;
}

export interface ProbeVolumeResponse {
  scheme: PartitionScheme;
  partitions: ProbedPartition[];
}

export type PartitionProbeResult = ProbeVolumeResponse;

export interface CheckOpRequest {
  repair: boolean;
  data: boolean;
  engine?: EngineName;
}

export interface SubvolTarget {
  subvolId?: number;
  subvol?: string;
}

export interface DeleteVolumeFileFailure {
  path: string;
  error: string;
}

export interface DeleteVolumeRawResponse {
  ok?: boolean;
  deleted?: boolean;
  id?: string;
  filesDeleted?: boolean;
  deletedFiles?: string[] | null;
  failedFiles?:
    | Array<string | DeleteVolumeFileFailure>
    | Record<string, string>
    | null;
  warning?: string;
  error?: string;
}

export interface DeleteVolumeResult {
  ok: boolean;
  deleted: boolean;
  filesDeleted: boolean;
  deletedFiles: string[];
  failedFiles: DeleteVolumeFileFailure[];
  warning?: string;
}

export interface MountInfo {
  id: string;
  volumeId: string;
  devices: string[];
  mountPoint: string;
  uncPrefix?: string;
  subvol?: string;
  part?: number;
  hideDotFiles?: boolean;
  caseSensitive?: boolean;
  enableStreams?: boolean;
  enableAcl?: boolean;
  engine: EngineName | string;
  readOnly: boolean;
  readOnlyForced?: boolean;
  readOnlyReason?: string;
  sync: boolean;
  compress: string;
  discard: boolean;
  volName: string;
  controlPipe?: string;
  pid: number;
  startedAt: string;
  status: string;
  logs: string[];
}

export interface MountRequest {
  volumeId?: string;
  devices?: string[];
  mountPoint?: string;
  uncPrefix?: string;
  subvol?: string;
  part?: number;
  hideDotFiles?: boolean;
  caseSensitive?: boolean;
  enableStreams?: boolean;
  enableAcl?: boolean;
  engine: EngineName;
  readOnly: boolean;
  sync: boolean;
  compress: string;
  discard: boolean;
  volName?: string;
}

export interface CreateVolumeResponse {
  volume: VolumeSummary;
  mount?: MountInfo;
  mountError?: string;
  autoMountError?: string;
  warning?: string;
}

export interface SuperblockInfo {
  label: string;
  fsid: string;
  generation: number;
  csumType: string;
  sectorSize: number;
  nodeSize: number;
  totalBytes: number;
  bytesUsed: number;
  numDevices: number;
  incompatFlags: string | number;
  compatRoFlags: string | number;
  features: string[];
}

export interface VolumeDeviceInfo {
  devId: number;
  uuid: string;
  totalBytes: number;
  bytesUsed: number;
  path: string;
}

export interface ChunkStripe {
  devId: number;
  offset: number;
}

export interface ChunkInfo {
  logical: number;
  length: number;
  type: string;
  profile: string;
  stripes: ChunkStripe[];
}

export interface BlockGroupInfo {
  start: number;
  length: number;
  used: number;
  kind: string;
  profile: string;
}

export interface SubvolumeInfo {
  id: number;
  parentId: number;
  path: string;
  generation: number;
  readOnly: boolean;
  uuid: string;
  isDefault: boolean;
}

export interface QuotaGroup {
  qgroupid: string;
  referenced: number;
  exclusive: number;
  maxReferenced: number;
  maxExclusive: number;
  path: string;
}

export interface QuotaInfo {
  enabled: boolean;
  mode: string;
  raw?: string;
  groups: QuotaGroup[];
}

export interface VolumeInspect {
  superblock: SuperblockInfo;
  devices: VolumeDeviceInfo[];
  chunks: ChunkInfo[];
  blockGroups: BlockGroupInfo[];
  subvols: SubvolumeInfo[];
  defaultSubvolId: number;
  quota?: QuotaInfo;
}

export type MaintenanceTaskType = "scrub" | "balance" | "discard" | "";
export type MaintenanceTaskState = "idle" | "running" | "completed" | "cancelled" | "failed";

export interface ScrubStatusDetail {
  repair: boolean;
  treeBlocksChecked: number;
  treeReplicasChecked: number;
  dataExtentsChecked: number;
  dataSectorsChecked: number;
  metadataErrors: number;
  dataErrors: number;
  repaired: number;
  unrepairable: number;
  bytesScrubbed: number;
}

export interface BalanceStatusDetail {
  dconvert?: string;
  mconvert?: string;
  dusage: number;
  dataChunksRelocated: number;
  metaChunksRelocated: number;
  extentsMoved: number;
  chunksRemoved: number;
}

export interface DiscardStatusDetail {
  devicesProcessed: number;
  rangesDiscarded: number;
  bytesDiscarded: number;
}

export interface MaintenanceStatus {
  taskId?: string;
  type?: MaintenanceTaskType;
  state: MaintenanceTaskState;
  online: boolean;
  readOnly: boolean;
  repair?: boolean;
  cancelRequested?: boolean;
  startedAt?: string;
  finishedAt?: string;
  durationMs: number;
  totalChunks: number;
  chunksLeft: number;
  progressPct: number;
  bytesProcessed: number;
  summary?: string;
  error?: string;
  errorCode?: string;
  scrub?: ScrubStatusDetail;
  balance?: BalanceStatusDetail;
  discard?: DiscardStatusDetail;
}

export interface OpResult {
  ok: boolean;
  output: string;
  durationMs: number;
  engine?: string;
  repair?: boolean;
  data?: boolean;
  online?: boolean;
  maintenance?: MaintenanceStatus;
  errors?: number | null;
  repaired?: number | null;
  remaining?: number | null;
}

export interface FileEntry {
  name: string;
  path: string;
  type: "file" | "dir" | "symlink" | "subvol";
  size: number;
  mode: string | number;
  mtime: string;
  ino: number;
  nlink: number;
  isSubvol: boolean;
  flags: string;
  verity: boolean;
}

export interface XattrEntry {
  name: string;
  value: string;
}

export interface SendRequest {
  subvolPath: string;
  parentPath?: string;
  proto: 1 | 2;
  compressed: boolean;
  outFile: string;
  engine?: EngineName;
}

export interface SendResponse {
  ok: boolean;
  outFile: string;
  sizeBytes: number;
  output: string;
}

export interface ReceiveRequest {
  targetDir: string;
  inFile: string;
  engine?: EngineName;
}

export interface ReceiveResponse {
  ok: boolean;
  output: string;
}

export interface JobRecord {
  id: string;
  time: string;
  action: string;
  volumeId: string;
  engine: EngineName | string;
  status: "running" | "ok" | "error";
  durationMs: number;
  summary: string;
  output: string;
}

export type DefenderExclusionAction = "add" | "remove";
export type DefenderExclusionKind = "path" | "process";

export interface DefenderStatus {
  available: boolean;
  isAdmin: boolean;
  antivirusEnabled: boolean;
  realTimeProtectionEnabled: boolean;
  tamperProtected: boolean;
  canManage: boolean;
  exclusionPaths: string[];
  exclusionProcesses: string[];
  error?: string;
}

export interface DefenderExclusionRequest {
  action: DefenderExclusionAction;
  kind: DefenderExclusionKind;
  target: string;
  confirmed: boolean;
}

export interface DefenderExclusionResponse {
  ok: boolean;
  action: DefenderExclusionAction;
  kind: DefenderExclusionKind;
  target: string;
  status: DefenderStatus;
}

export interface ApiErrorPayload {
  error: string;
  code?: string;
  mountId?: string;
  canUnmount?: boolean;
  mountPoint?: string;
  volume?: VolumeSummary;
}
