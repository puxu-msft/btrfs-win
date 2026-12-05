import type { ChecksumType, RaidProfile } from "../api/types";

export interface RaidProfileSpec {
  id: RaidProfile;
  label: string;
  minDisks: number;
  faultTolerance: number;
  faultSummary: string;
  capacityDivisor: number;
  description: string;
  recommendedForData?: boolean;
  recommendedForMeta?: boolean;
}

export const RAID_PROFILES: readonly RaidProfileSpec[] = [
  {
    id: "single",
    label: "SINGLE",
    minDisks: 1,
    faultTolerance: 0,
    faultSummary: "容错 0 盘（无冗余）",
    capacityDivisor: 1,
    description: "单份线性/跨盘分配，100% 空间利用率，单盘或开发盘默认 Data 策略。",
    recommendedForData: true,
  },
  {
    id: "dup",
    label: "DUP",
    minDisks: 1,
    faultTolerance: 0,
    faultSummary: "单盘双副本（抗静默坏块，不抗整盘损坏）",
    capacityDivisor: 2,
    description: "在单盘上保存两份独立副本，强烈推荐用于单盘 Metadata 元数据保护。",
    recommendedForMeta: true,
  },
  {
    id: "raid0",
    label: "RAID0",
    minDisks: 2,
    faultTolerance: 0,
    faultSummary: "容错 0 盘（高吞吐条带）",
    capacityDivisor: 1,
    description: "跨多块盘条带化分散读写，最大化吞吐与空间，任意一盘损坏将丢失数据。",
  },
  {
    id: "raid1",
    label: "RAID1",
    minDisks: 2,
    faultTolerance: 1,
    faultSummary: "容错 1 盘（2 份跨盘镜像）",
    capacityDivisor: 2,
    description: "每块 Chunk 保留 2 份跨盘镜像，支持任意 1 块盘损坏后通过 Scrub 自愈。",
  },
  {
    id: "raid1c3",
    label: "RAID1C3",
    minDisks: 3,
    faultTolerance: 2,
    faultSummary: "容错 2 盘（3 份跨盘镜像）",
    capacityDivisor: 3,
    description: "每块 Chunk 保留 3 份跨盘副本，可同时容忍 2 块盘故障，高可靠元数据首选。",
  },
  {
    id: "raid1c4",
    label: "RAID1C4",
    minDisks: 4,
    faultTolerance: 3,
    faultSummary: "容错 3 盘（4 份跨盘镜像）",
    capacityDivisor: 4,
    description: "每块 Chunk 保留 4 份跨盘副本，极致冗余度，可同时容忍 3 块盘故障。",
  },
  {
    id: "raid10",
    label: "RAID10",
    minDisks: 4,
    faultTolerance: 1,
    faultSummary: "容错 ≥1 盘（条带 + 镜像）",
    capacityDivisor: 2,
    description: "先镜像后条带化，兼顾高并发 IOPS 与跨盘冗余，需要至少 4 块成员盘。",
  },
];

export const RAID_PROFILE_MAP: Record<RaidProfile, RaidProfileSpec> = Object.fromEntries(
  RAID_PROFILES.map((p) => [p.id, p]),
) as Record<RaidProfile, RaidProfileSpec>;

export function isProfileAllowedForDiskCount(profile: RaidProfile, diskCount: number): boolean {
  const spec = RAID_PROFILE_MAP[profile];
  if (!spec) return false;
  return diskCount >= spec.minDisks;
}

export function getAllowedProfiles(diskCount: number): RaidProfileSpec[] {
  const safeCount = Math.max(1, Math.floor(diskCount));
  return RAID_PROFILES.filter((p) => safeCount >= p.minDisks);
}

export function pickDefaultProfiles(diskCount: number): {
  dataProfile: RaidProfile;
  metaProfile: RaidProfile;
} {
  if (diskCount >= 3) {
    return { dataProfile: "raid1", metaProfile: "raid1c3" };
  }
  if (diskCount === 2) {
    return { dataProfile: "raid1", metaProfile: "raid1" };
  }
  return { dataProfile: "single", metaProfile: "dup" };
}

export function coerceProfileForDiskCount(
  current: RaidProfile,
  diskCount: number,
  kind: "data" | "meta",
): RaidProfile {
  if (isProfileAllowedForDiskCount(current, diskCount)) {
    return current;
  }
  const defaults = pickDefaultProfiles(diskCount);
  return kind === "data" ? defaults.dataProfile : defaults.metaProfile;
}

export function estimateUsableBytes(
  perDiskSizeBytes: number,
  diskCount: number,
  dataProfile: RaidProfile,
): number {
  const spec = RAID_PROFILE_MAP[dataProfile];
  if (!spec || perDiskSizeBytes <= 0 || diskCount <= 0) return 0;
  const rawTotal = perDiskSizeBytes * diskCount;
  return Math.floor(rawTotal / spec.capacityDivisor);
}

export interface FeatureSpec {
  id: string;
  label: string;
  badge: string;
  description: string;
  defaultEnabled: boolean;
}

export const BTRFS_FEATURES: readonly FeatureSpec[] = [
  {
    id: "free-space-tree",
    label: "free-space-tree",
    badge: "默认推荐",
    description: "Free Space Tree (v2)，显著加速大卷空间分配与挂载速度。",
    defaultEnabled: true,
  },
  {
    id: "no-holes",
    label: "no-holes",
    badge: "默认推荐",
    description: "稀疏文件空洞不占用显式 Extent 项，减小元数据树体积。",
    defaultEnabled: true,
  },
  {
    id: "skinny-metadata",
    label: "skinny-metadata",
    badge: "默认推荐",
    description: "精简元数据 Extent 引用结构，降低树节点开销。",
    defaultEnabled: true,
  },
  {
    id: "block-group-tree",
    label: "block-group-tree",
    badge: "现代内核",
    description: "独立 Block Group 树加速超大容量卷的挂载扫描。",
    defaultEnabled: false,
  },
  {
    id: "squota",
    label: "squota",
    badge: "轻量配额",
    description: "Simple Quota 简化子卷配额记账，极低运行时写入开销。",
    defaultEnabled: false,
  },
  {
    id: "mixed-bg",
    label: "mixed-bg",
    badge: "小卷优化",
    description: "混合 Data/Metadata Block Group（要求 Data 与 Metadata Profile 一致）。",
    defaultEnabled: false,
  },
  {
    id: "raid-stripe-tree",
    label: "raid-stripe-tree",
    badge: "实验特性",
    description: "使用逻辑 RAID Stripe Tree 记录条带映射。",
    defaultEnabled: false,
  },
];

export interface ChecksumSpec {
  id: ChecksumType;
  label: string;
  digestBits: number;
  hwAccel: string;
  summary: string;
}

export const CHECKSUM_OPTIONS: readonly ChecksumSpec[] = [
  {
    id: "crc32c",
    label: "CRC32C",
    digestBits: 32,
    hwAccel: "SSE4.2 / PCLMULQDQ",
    summary: "硬件指令直出，吞吐最高，兼容性最佳，DevDrive 默认首选。",
  },
  {
    id: "xxhash",
    label: "xxHash64",
    digestBits: 64,
    hwAccel: "AVX2 / 标量优化",
    summary: "64 位高速非加密校验和，碰撞率远低于 CRC32C 且开销极低。",
  },
  {
    id: "sha256",
    label: "SHA-256",
    digestBits: 256,
    hwAccel: "SHA-NI / AVX2",
    summary: "密码学级强校验，适合高完整性归档与合规存储场景。",
  },
  {
    id: "blake2",
    label: "BLAKE2b",
    digestBits: 256,
    hwAccel: "AVX2 SIMD",
    summary: "现代密码学哈希，在现代 x86-64 上比 SHA-256 更快。",
  },
];

export const COMPRESSION_OPTIONS = [
  { id: "none", label: "不压缩 (none)", hint: "零 CPU 开销，适合已压缩媒体或数据库" },
  { id: "zstd", label: "Zstd (推荐)", hint: "高压缩比与极快解压，DevDrive 与代码库首选" },
  { id: "lzo", label: "LZO", hint: "极低延迟实时压缩" },
  { id: "zlib", label: "Zlib", hint: "传统通用压缩算法" },
] as const;
