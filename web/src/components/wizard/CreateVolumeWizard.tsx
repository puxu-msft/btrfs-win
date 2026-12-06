import { useEffect, useMemo, useState } from "react";
import {
  AlertTriangle,
  Check,
  Cpu,
  Disc3,
  HardDrive,
  HardDriveUpload,
  Layers,
  Lock,
  RefreshCw,
  ShieldCheck,
  Sparkles,
} from "lucide-react";
import type {
  ChecksumType,
  CreateVolumeKind,
  CreateVolumeRequest,
  EngineName,
  PhysicalDisk,
  RaidProfile,
  SystemInfo,
  VolumeSummary,
} from "../../api/types";
import { api } from "../../api/client";
import {
  BTRFS_FEATURES,
  CHECKSUM_OPTIONS,
  COMPRESSION_OPTIONS,
  RAID_PROFILES,
  RAID_PROFILE_MAP,
  coerceProfileForDiskCount,
  estimateUsableBytes,
  isProfileAllowedForDiskCount,
  pickDefaultProfiles,
} from "../../lib/raid";
import {
  engineDisplayName,
  formatBytes,
  parseSizeInputToBytes,
} from "../../lib/format";
import {
  Badge,
  Button,
  EngineBadge,
  FieldLabel,
  SectionCard,
  inputBaseCls,
} from "../ui/Primitives";
import { ConfirmDialog } from "../ui/ConfirmDialog";

const SIZE_PRESETS: Array<{ label: string; amount: number; unit: "MiB" | "GiB" }> = [
  { label: "256 MiB", amount: 256, unit: "MiB" },
  { label: "1 GiB", amount: 1, unit: "GiB" },
  { label: "4 GiB", amount: 4, unit: "GiB" },
  { label: "16 GiB", amount: 16, unit: "GiB" },
  { label: "64 GiB", amount: 64, unit: "GiB" },
];

function buildDefaultPaths(baseDir: string, baseName: string, kind: "image" | "vhdx", count: number): string[] {
  const cleanDir = baseDir.replace(/[\\/]+$/, "") || "C:\\BtrfsVolumes";
  const slug = (baseName || "devdrive").replace(/[^a-zA-Z0-9_-]/g, "-") || "devdrive";
  const ext = kind === "vhdx" ? "vhdx" : "img";
  if (count === 1) {
    return [`${cleanDir}\\${slug}.${ext}`];
  }
  return Array.from({ length: count }, (_, i) => `${cleanDir}\\${slug}-disk${i + 1}.${ext}`);
}

export interface CreateVolumeOutcome {
  volume?: VolumeSummary;
  mountError?: string;
}

export function CreateVolumeWizard({
  system,
  preferredEngine,
  onCreate,
  onOpenVolume,
  onCancel,
}: {
  system: SystemInfo | null;
  preferredEngine: EngineName;
  onCreate: (req: CreateVolumeRequest) => Promise<CreateVolumeOutcome | void>;
  onOpenVolume?: (volumeId: string) => void;
  onCancel: () => void;
}) {
  const [kind, setKind] = useState<CreateVolumeKind>("image");
  const [name, setName] = useState("devdrive-01");
  const [label, setLabel] = useState("DevDriveBtrfs");
  const [baseDir, setBaseDir] = useState("C:\\BtrfsVolumes");
  const [diskCount, setDiskCount] = useState(1);
  const [paths, setPaths] = useState<string[]>(() =>
    buildDefaultPaths("C:\\BtrfsVolumes", "devdrive-01", "image", 1),
  );
  const [sizeAmount, setSizeAmount] = useState(1);
  const [sizeUnit, setSizeUnit] = useState<"MiB" | "GiB" | "TiB">("GiB");
  const [vhdxFixed, setVhdxFixed] = useState(false);

  // Physical disks state
  const [disks, setDisks] = useState<PhysicalDisk[]>([]);
  const [disksLoading, setDisksLoading] = useState(false);
  const [disksError, setDisksError] = useState<string | null>(null);
  const [selectedPhysicalPaths, setSelectedPhysicalPaths] = useState<string[]>([]);

  // Filesystem parameters
  const [csum, setCsum] = useState<ChecksumType>("crc32c");
  const [dataProfile, setDataProfile] = useState<RaidProfile>("single");
  const [metaProfile, setMetaProfile] = useState<RaidProfile>("dup");
  const [features, setFeatures] = useState<string[]>(() =>
    BTRFS_FEATURES.filter((f) => f.defaultEnabled).map((f) => f.id),
  );
  const [sectorSize, setSectorSize] = useState(4096);
  const [nodeSize, setNodeSize] = useState(16384);

  // Execution & auto-mount
  const mkfsEngineDefault = useMemo<EngineName>(() => {
    const engines = system?.engines ?? [];
    const pref = engines.find((e) => e.name === preferredEngine && e.available && e.supportsMkfs);
    if (pref) return pref.name;
    const anyMkfs = engines.find((e) => e.available && e.supportsMkfs);
    return anyMkfs?.name ?? preferredEngine;
  }, [system, preferredEngine]);

  const [engine, setEngine] = useState<EngineName>(mkfsEngineDefault);
  const [autoMount, setAutoMount] = useState(true);
  const [mountPoint, setMountPoint] = useState(system?.freeDriveLetters[0] ?? "Z:");
  const [compress, setCompress] = useState("zstd");
  const [discard, setDiscard] = useState(true);

  const [submitting, setSubmitting] = useState(false);
  const [physicalConfirmOpen, setPhysicalConfirmOpen] = useState(false);
  const [validationError, setValidationError] = useState<string | null>(null);
  const [partialMountFailure, setPartialMountFailure] = useState<{
    volume?: VolumeSummary;
    label: string;
    reason: string;
  } | null>(null);

  useEffect(() => {
    setEngine(mkfsEngineDefault);
  }, [mkfsEngineDefault]);

  useEffect(() => {
    if (system?.freeDriveLetters && system.freeDriveLetters.length > 0) {
      setMountPoint((prev) =>
        system.freeDriveLetters.includes(prev) ? prev : system.freeDriveLetters[0],
      );
    }
  }, [system]);

  async function loadPhysicalDisks() {
    setDisksLoading(true);
    setDisksError(null);
    try {
      const list = await api.getDisks();
      setDisks(list);
    } catch (err) {
      setDisksError(err instanceof Error ? err.message : String(err));
    } finally {
      setDisksLoading(false);
    }
  }

  useEffect(() => {
    if (kind === "physical" && disks.length === 0 && !disksLoading) {
      void loadPhysicalDisks();
    }
  }, [kind]);

  const effectiveDiskCount =
    kind === "physical" ? Math.max(1, selectedPhysicalPaths.length) : diskCount;

  useEffect(() => {
    setDataProfile((curr) => coerceProfileForDiskCount(curr, effectiveDiskCount, "data"));
    setMetaProfile((curr) => coerceProfileForDiskCount(curr, effectiveDiskCount, "meta"));
  }, [effectiveDiskCount]);

  const mixedBgEnabled = features.includes("mixed-bg");
  useEffect(() => {
    if (mixedBgEnabled && dataProfile !== metaProfile) {
      setMetaProfile(dataProfile);
    }
  }, [mixedBgEnabled, dataProfile, metaProfile]);

  function handleKindChange(nextKind: CreateVolumeKind) {
    setKind(nextKind);
    setValidationError(null);
    if (nextKind === "vhdx") {
      setDiskCount(1);
      setPaths(buildDefaultPaths(baseDir, name, "vhdx", 1));
    } else if (nextKind === "image") {
      setPaths(buildDefaultPaths(baseDir, name, "image", diskCount));
    }
  }

  function handleDiskCountChange(count: number) {
    setDiskCount(count);
    if (kind === "image" || kind === "vhdx") {
      setPaths(buildDefaultPaths(baseDir, name, kind, count));
    }
    const recommended = pickDefaultProfiles(count);
    setDataProfile(recommended.dataProfile);
    setMetaProfile(mixedBgEnabled ? recommended.dataProfile : recommended.metaProfile);
  }

  function regeneratePaths(nextDir: string, nextName: string) {
    if (kind === "image" || kind === "vhdx") {
      setPaths(buildDefaultPaths(nextDir, nextName, kind, diskCount));
    }
  }

  function toggleFeature(id: string) {
    setFeatures((prev) =>
      prev.includes(id) ? prev.filter((f) => f !== id) : [...prev, id],
    );
  }

  function togglePhysicalTarget(devicePath: string) {
    setSelectedPhysicalPaths((prev) =>
      prev.includes(devicePath)
        ? prev.filter((p) => p !== devicePath)
        : [...prev, devicePath],
    );
  }

  const sizeBytes = parseSizeInputToBytes(sizeAmount, sizeUnit);
  const physicalTotalRawBytes = useMemo(() => {
    let total = 0;
    for (const target of selectedPhysicalPaths) {
      for (const d of disks) {
        if (d.devicePath === target) {
          total += d.sizeBytes;
        } else {
          const part = d.partitions.find((p) => p.devicePath === target);
          if (part) total += part.sizeBytes;
        }
      }
    }
    return total;
  }, [selectedPhysicalPaths, disks]);

  const estimatedUsable =
    kind === "physical"
      ? Math.floor(physicalTotalRawBytes / (RAID_PROFILE_MAP[dataProfile]?.capacityDivisor || 1))
      : estimateUsableBytes(sizeBytes, diskCount, dataProfile);

  const activePaths =
    kind === "physical"
      ? selectedPhysicalPaths
      : paths.map((p) => p.trim()).filter(Boolean);

  function buildPayload(): CreateVolumeRequest | null {
    setValidationError(null);
    const trimmedLabel = label.trim();
    const trimmedName = name.trim() || trimmedLabel;
    if (!trimmedLabel) {
      setValidationError("请填写卷标（Label）。");
      return null;
    }
    if (activePaths.length === 0) {
      setValidationError(
        kind === "physical"
          ? "请至少选择一个非系统物理磁盘或分区。"
          : "请填写至少一个有效镜像/VHDX 输出路径。",
      );
      return null;
    }
    if (kind !== "physical" && sizeBytes < 64 * 1024 * 1024) {
      setValidationError("单盘容量至少需要 64 MiB，推荐 256 MiB 及以上。");
      return null;
    }
    if (!isProfileAllowedForDiskCount(dataProfile, activePaths.length)) {
      setValidationError(`当前盘数 (${activePaths.length}) 不满足 Data Profile (${dataProfile}) 的最小盘数要求。`);
      return null;
    }
    if (!isProfileAllowedForDiskCount(metaProfile, activePaths.length)) {
      setValidationError(`当前盘数 (${activePaths.length}) 不满足 Metadata Profile (${metaProfile}) 的最小盘数要求。`);
      return null;
    }
    if (autoMount && !mountPoint.trim()) {
      setValidationError("已启用自动挂载，请指定目标盘符（例如 Z:）。");
      return null;
    }

    return {
      name: trimmedName,
      kind,
      paths: activePaths,
      sizeBytes: kind === "physical" ? undefined : sizeBytes,
      vhdxFixed: kind === "vhdx" ? vhdxFixed : undefined,
      label: trimmedLabel,
      csum,
      dataProfile,
      metaProfile: mixedBgEnabled ? dataProfile : metaProfile,
      features,
      sectorSize,
      nodeSize,
      engine,
      autoMount,
      mountPoint: autoMount ? mountPoint.trim() : undefined,
      compress: autoMount ? compress : undefined,
      discard: autoMount ? discard : undefined,
    };
  }

  async function executeCreate(payload: CreateVolumeRequest) {
    setSubmitting(true);
    setPartialMountFailure(null);
    try {
      const outcome = await onCreate(payload);
      if (outcome && outcome.mountError) {
        setPartialMountFailure({
          volume: outcome.volume,
          label: outcome.volume?.label || outcome.volume?.name || payload.label || payload.name,
          reason: outcome.mountError,
        });
      }
    } finally {
      setSubmitting(false);
    }
  }

  function handlePrimarySubmit() {
    const payload = buildPayload();
    if (!payload) return;
    if (kind === "physical") {
      setPhysicalConfirmOpen(true);
      return;
    }
    void executeCreate(payload);
  }

  const dataSpec = RAID_PROFILE_MAP[dataProfile];
  const metaSpec = RAID_PROFILE_MAP[metaProfile];

  return (
    <div className="space-y-5 animate-panel-reveal">
      <div className="flex flex-col sm:flex-row sm:items-end justify-between gap-3">
        <div>
          <div className="text-[11px] font-mono-tech uppercase tracking-widest text-[var(--accent-primary)]">
            CREATE &amp; FORMAT VOLUME · DEVDRIVE WIZARD
          </div>
          <h1 className="text-xl sm:text-2xl font-semibold tracking-tight text-[var(--text-primary)] mt-0.5">
            构造 Btrfs 卷 / 类 DevDrive 向导
          </h1>
          <p className="text-xs sm:text-sm text-[var(--text-muted)] mt-1">
            无需依赖 Windows 标准卷构造工具，直接构建单盘/多盘 RAID 虚拟镜像、VHDX 或实体物理盘并一键挂载。
          </p>
        </div>
        <Button variant="secondary" size="sm" onClick={onCancel}>
          返回总览
        </Button>
      </div>

      <div className="grid grid-cols-1 xl:grid-cols-12 gap-5 items-start">
        {/* Left 8 cols: Steps */}
        <div className="xl:col-span-8 space-y-5">
          {/* Step 1: Carrier Selection */}
          <SectionCard
            title="1. 选择底层存储载体"
            subtitle="Raw .img 支持 1–4 块镜像直接组建真实多盘 Btrfs RAID；VHDX 适配 Windows 原生虚拟盘；物理盘支持真机分区"
            icon={<HardDrive className="w-4 h-4" />}
          >
            <div className="grid grid-cols-1 md:grid-cols-3 gap-3 mb-4">
              {(
                [
                  {
                    id: "image" as const,
                    title: "虚拟镜像 (Raw .img)",
                    desc: "稀疏文件极速创建，支持 1–4 块镜像组建多盘 RAID。",
                    badge: "多盘 RAID 推荐",
                  },
                  {
                    id: "vhdx" as const,
                    title: "Windows 虚拟磁盘 (.vhdx)",
                    desc: "原生动态扩展或固定分配 VHDX，类似 DevDrive 体验。",
                    badge: "类 DevDrive",
                  },
                  {
                    id: "physical" as const,
                    title: "实体物理磁盘 / 分区",
                    desc: "直接格式化非系统物理盘或分区，自动锁定系统盘防误选。",
                    badge: "高危直通",
                  },
                ]
              ).map((item) => {
                const selected = kind === item.id;
                return (
                  <button
                    key={item.id}
                    type="button"
                    onClick={() => handleKindChange(item.id)}
                    className={`text-left p-3.5 rounded-lg border transition-all cursor-pointer ${
                      selected
                        ? "bg-[var(--accent-soft)] border-[var(--accent-primary)] shadow-xs"
                        : "surface-elevated hover:border-[var(--border-strong)]"
                    }`}
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-sm font-semibold text-[var(--text-primary)]">
                        {item.title}
                      </span>
                      <Badge tone={item.id === "physical" ? "danger" : selected ? "accent" : "neutral"}>
                        {item.badge}
                      </Badge>
                    </div>
                    <p className="text-xs text-[var(--text-muted)] mt-1.5 leading-relaxed">
                      {item.desc}
                    </p>
                  </button>
                );
              })}
            </div>

            {kind !== "physical" ? (
              <div className="space-y-4 pt-2 border-t border-[var(--border-subtle)]">
                <div className="grid grid-cols-1 sm:grid-cols-3 gap-3.5">
                  <FieldLabel label="卷名（控制台标识）">
                    <input
                      type="text"
                      className={inputBaseCls}
                      value={name}
                      onChange={(e) => {
                        setName(e.target.value);
                        regeneratePaths(baseDir, e.target.value);
                      }}
                    />
                  </FieldLabel>
                  <FieldLabel label="文件系统卷标 (Label)">
                    <input
                      type="text"
                      className={inputBaseCls}
                      value={label}
                      onChange={(e) => setLabel(e.target.value)}
                    />
                  </FieldLabel>
                  <FieldLabel label="镜像存放目录">
                    <input
                      type="text"
                      className={`${inputBaseCls} font-mono-tech`}
                      value={baseDir}
                      onChange={(e) => {
                        setBaseDir(e.target.value);
                        regeneratePaths(e.target.value, name);
                      }}
                    />
                  </FieldLabel>
                </div>

                <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
                  <div className="space-y-2">
                    <div className="flex items-center justify-between">
                      <span className="text-xs font-medium text-[var(--text-secondary)]">
                        成员盘数量（{kind === "image" ? "支持多盘 RAID" : "VHDX 盘数"}）
                      </span>
                      <span className="text-[11px] font-mono-tech text-[var(--accent-primary)]">
                        {diskCount} 块设备
                      </span>
                    </div>
                    <div className="grid grid-cols-4 gap-1.5">
                      {[1, 2, 3, 4].map((cnt) => (
                        <button
                          key={cnt}
                          type="button"
                          onClick={() => handleDiskCountChange(cnt)}
                          className={`py-1.5 rounded-md border text-xs font-mono-tech cursor-pointer transition-colors ${
                            diskCount === cnt
                              ? "bg-[var(--accent-soft)] border-[var(--accent-primary)] text-[var(--accent-primary)] font-semibold"
                              : "surface-well text-[var(--text-secondary)] hover:bg-[var(--bg-hover)]"
                          }`}
                        >
                          {cnt} 盘{cnt > 1 ? " RAID" : ""}
                        </button>
                      ))}
                    </div>
                  </div>

                  <div className="space-y-2">
                    <div className="flex items-center justify-between">
                      <span className="text-xs font-medium text-[var(--text-secondary)]">
                        单盘容量
                      </span>
                      <div className="flex gap-1">
                        {SIZE_PRESETS.map((p) => (
                          <button
                            key={p.label}
                            type="button"
                            onClick={() => {
                              setSizeAmount(p.amount);
                              setSizeUnit(p.unit);
                            }}
                            className="px-1.5 py-0.5 text-[10px] font-mono-tech rounded surface-well hover:bg-[var(--bg-hover)] text-[var(--text-secondary)] cursor-pointer"
                          >
                            {p.label}
                          </button>
                        ))}
                      </div>
                    </div>
                    <div className="flex gap-2">
                      <input
                        type="number"
                        min={1}
                        step={1}
                        className={`${inputBaseCls} font-mono-tech`}
                        value={sizeAmount}
                        onChange={(e) => setSizeAmount(Math.max(1, Number(e.target.value) || 1))}
                      />
                      <select
                        className={`${inputBaseCls} font-mono-tech w-24 shrink-0`}
                        value={sizeUnit}
                        onChange={(e) => setSizeUnit(e.target.value as "MiB" | "GiB" | "TiB")}
                      >
                        <option value="MiB">MiB</option>
                        <option value="GiB">GiB</option>
                        <option value="TiB">TiB</option>
                      </select>
                    </div>
                  </div>
                </div>

                {kind === "vhdx" && (
                  <div className="flex items-center gap-3 p-3 rounded-lg surface-well">
                    <span className="text-xs font-medium text-[var(--text-secondary)]">
                      VHDX 分配模式：
                    </span>
                    <label className="inline-flex items-center gap-1.5 text-xs cursor-pointer">
                      <input
                        type="radio"
                        name="vhdx-mode"
                        checked={!vhdxFixed}
                        onChange={() => setVhdxFixed(false)}
                        className="accent-sky-500"
                      />
                      <span>动态扩展（按需占用宿主空间）</span>
                    </label>
                    <label className="inline-flex items-center gap-1.5 text-xs cursor-pointer">
                      <input
                        type="radio"
                        name="vhdx-mode"
                        checked={vhdxFixed}
                        onChange={() => setVhdxFixed(true)}
                        className="accent-sky-500"
                      />
                      <span>固定大小（连续块分配，更稳 IOPS）</span>
                    </label>
                  </div>
                )}

                <div className="space-y-2">
                  <div className="text-xs font-medium text-[var(--text-secondary)]">
                    输出文件路径（可逐项微调）
                  </div>
                  {paths.map((p, idx) => (
                    <div key={idx} className="flex items-center gap-2">
                      <span className="text-[11px] font-mono-tech text-[var(--text-muted)] w-12 shrink-0">
                        Dev #{idx + 1}
                      </span>
                      <input
                        type="text"
                        className={`${inputBaseCls} font-mono-tech`}
                        value={p}
                        onChange={(e) =>
                          setPaths((prev) => prev.map((v, i) => (i === idx ? e.target.value : v)))
                        }
                      />
                    </div>
                  ))}
                </div>
              </div>
            ) : (
              /* Physical Disk Selector */
              <div className="space-y-3.5 pt-2 border-t border-[var(--border-subtle)]">
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-3.5">
                  <FieldLabel label="卷名（控制台标识）">
                    <input
                      type="text"
                      className={inputBaseCls}
                      value={name}
                      onChange={(e) => setName(e.target.value)}
                    />
                  </FieldLabel>
                  <FieldLabel label="文件系统卷标 (Label)" hint="提交前需二次键入该卷标确认">
                    <input
                      type="text"
                      className={inputBaseCls}
                      value={label}
                      onChange={(e) => setLabel(e.target.value)}
                    />
                  </FieldLabel>
                </div>

                <div className="flex items-center justify-between">
                  <div className="text-xs text-[var(--text-secondary)] flex items-center gap-1.5">
                    <AlertTriangle className="w-3.5 h-3.5 text-[var(--status-danger)]" />
                    <span>
                      系统盘与启动盘已强制锁定禁止勾选；仅允许对非系统物理盘或空闲分区执行格式化。
                    </span>
                  </div>
                  <Button
                    variant="secondary"
                    size="xs"
                    loading={disksLoading}
                    icon={<RefreshCw className="w-3 h-3" />}
                    onClick={() => void loadPhysicalDisks()}
                  >
                    重新探测磁盘
                  </Button>
                </div>

                {disksError && (
                  <div className="p-3 rounded-md bg-[var(--status-danger-soft)] border border-[var(--status-danger)]/35 text-xs text-[var(--status-danger)]">
                    获取物理磁盘列表失败：{disksError}
                  </div>
                )}

                {disks.length === 0 && !disksLoading ? (
                  <div className="p-6 text-center text-xs text-[var(--text-muted)] surface-well rounded-lg">
                    未探测到物理磁盘（请确认后端控制面以管理员权限运行）。
                  </div>
                ) : (
                  <div className="space-y-2.5">
                    {disks.map((disk) => {
                      const locked = disk.isSystem || disk.isBoot;
                      const diskSelected = selectedPhysicalPaths.includes(disk.devicePath);
                      return (
                        <div
                          key={disk.devicePath}
                          className={`rounded-lg border p-3.5 transition-colors ${
                            locked
                              ? "border-[var(--status-danger)]/35 bg-[var(--status-danger-soft)]/50 opacity-85"
                              : diskSelected
                                ? "border-[var(--accent-primary)] bg-[var(--accent-soft)]"
                                : "surface-elevated"
                          }`}
                        >
                          <div className="flex flex-wrap items-center justify-between gap-2">
                            <label
                              className={`flex items-center gap-2.5 ${
                                locked ? "cursor-not-allowed" : "cursor-pointer"
                              }`}
                            >
                              <input
                                type="checkbox"
                                disabled={locked}
                                checked={diskSelected}
                                onChange={() => togglePhysicalTarget(disk.devicePath)}
                                className="accent-sky-500"
                              />
                              <Disc3 className="w-4 h-4 text-[var(--text-muted)] shrink-0" />
                              <div>
                                <div className="text-sm font-semibold text-[var(--text-primary)] flex flex-wrap items-center gap-2">
                                  <span>
                                    Disk {disk.number}: {disk.friendlyName}
                                  </span>
                                  <Badge tone="neutral" className="font-mono-tech">
                                    {disk.busType || "DISK"}
                                  </Badge>
                                  {locked && (
                                    <Badge tone="danger">
                                      <Lock className="w-3 h-3" />
                                      系统盘/启动盘（禁止选择）
                                    </Badge>
                                  )}
                                </div>
                                <div className="text-[11px] font-mono-tech text-[var(--text-muted)] mt-0.5">
                                  {disk.devicePath} · {formatBytes(disk.sizeBytes)}
                                </div>
                              </div>
                            </label>
                          </div>

                          {disk.partitions.length > 0 && (
                            <div className="mt-2.5 pl-6 space-y-1.5">
                              {disk.partitions.map((part) => {
                                const partSelected = selectedPhysicalPaths.includes(
                                  part.devicePath,
                                );
                                return (
                                  <label
                                    key={part.devicePath}
                                    className={`flex items-center justify-between gap-2 px-2.5 py-1.5 rounded border text-xs ${
                                      locked
                                        ? "border-[var(--border-subtle)] bg-[var(--bg-well)]/50 cursor-not-allowed text-[var(--text-muted)]"
                                        : partSelected
                                          ? "border-[var(--accent-primary)] bg-[var(--bg-surface)] cursor-pointer"
                                          : "border-[var(--border-subtle)] bg-[var(--bg-well)] hover:bg-[var(--bg-hover)] cursor-pointer"
                                    }`}
                                  >
                                    <span className="flex items-center gap-2 min-w-0 font-mono-tech">
                                      <input
                                        type="checkbox"
                                        disabled={locked}
                                        checked={partSelected}
                                        onChange={() => togglePhysicalTarget(part.devicePath)}
                                        className="accent-sky-500"
                                      />
                                      <span className="truncate">
                                        分区 #{part.number} ({part.devicePath})
                                      </span>
                                      {part.driveLetter && (
                                        <Badge tone="warn">{part.driveLetter}</Badge>
                                      )}
                                      {part.fileSystem && (
                                        <Badge tone="neutral">{part.fileSystem}</Badge>
                                      )}
                                    </span>
                                    <span className="font-mono-tech text-[var(--text-muted)] shrink-0">
                                      {formatBytes(part.sizeBytes)}
                                    </span>
                                  </label>
                                );
                              })}
                            </div>
                          )}
                        </div>
                      );
                    })}
                  </div>
                )}
              </div>
            )}
          </SectionCard>

          {/* Step 2: RAID Profile & Checksum */}
          <SectionCard
            title="2. RAID 冗余布局与数据校验和"
            subtitle={`已按当前盘数 (${effectiveDiskCount} 盘) 自动过滤合法 Profile，不满足最小盘数的选项已置灰`}
            icon={<Layers className="w-4 h-4" />}
          >
            <div className="space-y-4">
              <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
                <div className="space-y-2">
                  <div className="flex items-center justify-between">
                    <span className="text-xs font-semibold text-[var(--text-primary)]">
                      Data Profile（数据块策略）
                    </span>
                    <Badge tone={dataSpec.faultTolerance > 0 ? "ok" : "neutral"}>
                      {dataSpec.faultSummary}
                    </Badge>
                  </div>
                  <div className="grid grid-cols-2 gap-1.5">
                    {RAID_PROFILES.map((spec) => {
                      const allowed = isProfileAllowedForDiskCount(spec.id, effectiveDiskCount);
                      const active = dataProfile === spec.id;
                      return (
                        <button
                          key={`data-${spec.id}`}
                          type="button"
                          disabled={!allowed}
                          onClick={() => setDataProfile(spec.id)}
                          className={`text-left px-2.5 py-2 rounded-md border transition-colors cursor-pointer disabled:opacity-35 disabled:cursor-not-allowed ${
                            active
                              ? "bg-[var(--accent-soft)] border-[var(--accent-primary)] text-[var(--text-primary)]"
                              : "surface-well text-[var(--text-secondary)] hover:bg-[var(--bg-hover)]"
                          }`}
                        >
                          <div className="flex items-center justify-between font-mono-tech text-xs font-semibold">
                            <span>{spec.label}</span>
                            <span className="text-[10px] text-[var(--text-muted)]">
                              ≥{spec.minDisks}盘
                            </span>
                          </div>
                          <div className="text-[10px] text-[var(--text-muted)] mt-0.5 truncate">
                            {spec.faultSummary}
                          </div>
                        </button>
                      );
                    })}
                  </div>
                </div>

                <div className="space-y-2">
                  <div className="flex items-center justify-between">
                    <span className="text-xs font-semibold text-[var(--text-primary)]">
                      Metadata Profile（元数据策略）
                    </span>
                    <Badge tone={metaSpec.faultTolerance > 0 || metaProfile === "dup" ? "ok" : "warn"}>
                      {mixedBgEnabled ? "跟随 Data (mixed-bg)" : metaSpec.faultSummary}
                    </Badge>
                  </div>
                  <div className="grid grid-cols-2 gap-1.5">
                    {RAID_PROFILES.map((spec) => {
                      const allowed =
                        !mixedBgEnabled &&
                        isProfileAllowedForDiskCount(spec.id, effectiveDiskCount);
                      const active = (mixedBgEnabled ? dataProfile : metaProfile) === spec.id;
                      return (
                        <button
                          key={`meta-${spec.id}`}
                          type="button"
                          disabled={!allowed}
                          onClick={() => setMetaProfile(spec.id)}
                          className={`text-left px-2.5 py-2 rounded-md border transition-colors cursor-pointer disabled:opacity-35 disabled:cursor-not-allowed ${
                            active
                              ? "bg-[var(--accent-soft)] border-[var(--accent-primary)] text-[var(--text-primary)]"
                              : "surface-well text-[var(--text-secondary)] hover:bg-[var(--bg-hover)]"
                          }`}
                        >
                          <div className="flex items-center justify-between font-mono-tech text-xs font-semibold">
                            <span>{spec.label}</span>
                            <span className="text-[10px] text-[var(--text-muted)]">
                              ≥{spec.minDisks}盘
                            </span>
                          </div>
                          <div className="text-[10px] text-[var(--text-muted)] mt-0.5 truncate">
                            {spec.faultSummary}
                          </div>
                        </button>
                      );
                    })}
                  </div>
                </div>
              </div>

              <div className="pt-3 border-t border-[var(--border-subtle)] space-y-2">
                <div className="text-xs font-semibold text-[var(--text-primary)]">
                  端到端校验和算法 (Checksum)
                </div>
                <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-2">
                  {CHECKSUM_OPTIONS.map((opt) => {
                    const selected = csum === opt.id;
                    return (
                      <button
                        key={opt.id}
                        type="button"
                        onClick={() => setCsum(opt.id)}
                        className={`text-left p-2.5 rounded-lg border transition-colors cursor-pointer ${
                          selected
                            ? "bg-[var(--accent-soft)] border-[var(--accent-primary)]"
                            : "surface-well hover:bg-[var(--bg-hover)]"
                        }`}
                      >
                        <div className="flex items-center justify-between">
                          <span className="text-xs font-mono-tech font-semibold text-[var(--text-primary)]">
                            {opt.label}
                          </span>
                          <span className="text-[10px] font-mono-tech text-[var(--accent-primary)]">
                            {opt.digestBits}b
                          </span>
                        </div>
                        <div className="text-[10px] font-mono-tech text-[var(--text-muted)] mt-0.5">
                          {opt.hwAccel}
                        </div>
                        <div className="text-[11px] text-[var(--text-secondary)] mt-1 leading-snug">
                          {opt.summary}
                        </div>
                      </button>
                    );
                  })}
                </div>
              </div>
            </div>
          </SectionCard>

          {/* Step 3: Modern Features & Auto-Mount */}
          <SectionCard
            title="3. 现代特性开关与创建后挂载"
            subtitle="启用 Btrfs 现代磁盘格式特性，并可选直接以选定引擎挂载至 Windows 盘符"
            icon={<Sparkles className="w-4 h-4" />}
          >
            <div className="space-y-4">
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
                {BTRFS_FEATURES.map((feat) => {
                  const checked = features.includes(feat.id);
                  return (
                    <label
                      key={feat.id}
                      className={`flex items-start gap-2.5 p-2.5 rounded-lg border cursor-pointer transition-colors ${
                        checked
                          ? "bg-[var(--accent-soft)] border-[var(--accent-primary)]/50"
                          : "surface-well hover:bg-[var(--bg-hover)]"
                      }`}
                    >
                      <input
                        type="checkbox"
                        checked={checked}
                        onChange={() => toggleFeature(feat.id)}
                        className="mt-0.5 accent-sky-500"
                      />
                      <div className="min-w-0">
                        <div className="flex items-center gap-1.5">
                          <span className="text-xs font-mono-tech font-semibold text-[var(--text-primary)]">
                            {feat.label}
                          </span>
                          <Badge tone={feat.defaultEnabled ? "ok" : "neutral"}>{feat.badge}</Badge>
                        </div>
                        <p className="text-[11px] text-[var(--text-muted)] mt-0.5 leading-snug">
                          {feat.description}
                        </p>
                      </div>
                    </label>
                  );
                })}
              </div>

              <div className="grid grid-cols-1 sm:grid-cols-3 gap-3 pt-2 border-t border-[var(--border-subtle)]">
                <FieldLabel label="mkfs / 挂载引擎">
                  <select
                    className={`${inputBaseCls} font-mono-tech`}
                    value={engine}
                    onChange={(e) => setEngine(e.target.value as EngineName)}
                  >
                    {(["go", "csharp", "zig"] as EngineName[]).map((nameOption) => {
                      const info = system?.engines.find((e) => e.name === nameOption);
                      const avail = info ? info.available && info.supportsMkfs : true;
                      return (
                        <option key={nameOption} value={nameOption} disabled={!avail}>
                          {engineDisplayName(nameOption)} {!avail ? "(不支持 mkfs)" : ""}
                        </option>
                      );
                    })}
                  </select>
                </FieldLabel>

                <FieldLabel label="Sector Size" hint="默认 4096">
                  <select
                    className={`${inputBaseCls} font-mono-tech`}
                    value={sectorSize}
                    onChange={(e) => setSectorSize(Number(e.target.value))}
                  >
                    <option value={4096}>4096 B (4 KiB)</option>
                    <option value={16384}>16384 B (16 KiB)</option>
                  </select>
                </FieldLabel>

                <FieldLabel label="Node Size" hint="B-Tree 节点大小">
                  <select
                    className={`${inputBaseCls} font-mono-tech`}
                    value={nodeSize}
                    onChange={(e) => setNodeSize(Number(e.target.value))}
                  >
                    <option value={4096}>4096 B (4 KiB)</option>
                    <option value={8192}>8192 B (8 KiB)</option>
                    <option value={16384}>16384 B (16 KiB 默认)</option>
                    <option value={32768}>32768 B (32 KiB)</option>
                    <option value={65536}>65536 B (64 KiB)</option>
                  </select>
                </FieldLabel>
              </div>

              <div className="p-3.5 rounded-lg surface-elevated space-y-3">
                <label className="flex items-center justify-between gap-2 cursor-pointer">
                  <div className="flex items-center gap-2">
                    <HardDriveUpload className="w-4 h-4 text-[var(--accent-primary)]" />
                    <div>
                      <div className="text-xs font-semibold text-[var(--text-primary)]">
                        创建并格式化完成后自动挂载
                      </div>
                      <div className="text-[11px] text-[var(--text-muted)]">
                        立即通过 WinFsp 呈现为 Windows 盘符，开箱即用
                      </div>
                    </div>
                  </div>
                  <input
                    type="checkbox"
                    checked={autoMount}
                    onChange={(e) => setAutoMount(e.target.checked)}
                    className="w-4 h-4 accent-sky-500"
                  />
                </label>

                {autoMount && (
                  <div className="grid grid-cols-1 sm:grid-cols-3 gap-3 pt-2 border-t border-[var(--border-subtle)]">
                    <FieldLabel label="挂载盘符">
                      <select
                        className={`${inputBaseCls} font-mono-tech`}
                        value={mountPoint}
                        onChange={(e) => setMountPoint(e.target.value)}
                      >
                        {(system?.freeDriveLetters.length
                          ? system.freeDriveLetters
                          : ["Z:", "Y:", "X:", "W:"]
                        ).map((l) => (
                          <option key={l} value={l}>
                            {l}
                          </option>
                        ))}
                      </select>
                    </FieldLabel>

                    <FieldLabel label="透明写入压缩">
                      <select
                        className={inputBaseCls}
                        value={compress}
                        onChange={(e) => setCompress(e.target.value)}
                      >
                        {COMPRESSION_OPTIONS.map((c) => (
                          <option key={c.id} value={c.id}>
                            {c.label}
                          </option>
                        ))}
                      </select>
                    </FieldLabel>

                    <div className="flex items-end pb-1.5">
                      <label className="inline-flex items-center gap-2 text-xs text-[var(--text-primary)] cursor-pointer">
                        <input
                          type="checkbox"
                          checked={discard}
                          onChange={(e) => setDiscard(e.target.checked)}
                          className="accent-sky-500"
                        />
                        <span>启用 Discard / TRIM</span>
                      </label>
                    </div>
                  </div>
                )}

                <p className="text-[11px] leading-relaxed text-[var(--text-muted)] pt-1 m-0">
                  安全策略提示：创建与挂载默认不更改 Windows Defender 排除项；如需降低高频小文件实时扫描开销，可在总览页「性能与安全策略」面板中按需手动配置。
                </p>
              </div>
            </div>
          </SectionCard>
        </div>

        {/* Right 4 cols: Live Configuration Summary Rail */}
        <div className="xl:col-span-4 space-y-4 xl:sticky xl:top-4">
          <SectionCard
            title="构建规格预览"
            subtitle="实时校验拓扑容量与安全约束"
            icon={<ShieldCheck className="w-4 h-4" />}
          >
            <div className="space-y-3 text-xs">
              <div className="p-3 rounded-lg surface-well space-y-2 font-mono-tech">
                <div className="flex justify-between">
                  <span className="text-[var(--text-muted)]">卷标 Label</span>
                  <span className="text-[var(--text-primary)] font-semibold">{label || "-"}</span>
                </div>
                <div className="flex justify-between">
                  <span className="text-[var(--text-muted)]">载体类型</span>
                  <span className="text-[var(--text-primary)]">
                    {kind === "image"
                      ? `Raw .img × ${diskCount}`
                      : kind === "vhdx"
                        ? `VHDX (${vhdxFixed ? "固定" : "动态"}) × ${diskCount}`
                        : `物理设备 × ${selectedPhysicalPaths.length}`}
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-[var(--text-muted)]">预估可用数据容量</span>
                  <span className="text-[var(--accent-primary)] font-semibold">
                    {formatBytes(estimatedUsable)}
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-[var(--text-muted)]">Data / Meta</span>
                  <span className="text-[var(--text-primary)] uppercase">
                    {dataProfile} / {mixedBgEnabled ? dataProfile : metaProfile}
                  </span>
                </div>
                <div className="flex justify-between">
                  <span className="text-[var(--text-muted)]">Checksum</span>
                  <span className="text-[var(--text-primary)] uppercase">{csum}</span>
                </div>
                <div className="flex justify-between items-center">
                  <span className="text-[var(--text-muted)]">执行引擎</span>
                  <EngineBadge engine={engine} compact />
                </div>
                {autoMount && (
                  <div className="flex justify-between">
                    <span className="text-[var(--text-muted)]">自动挂载</span>
                    <span className="text-[var(--status-ok)] font-semibold">
                      {mountPoint} ({compress})
                    </span>
                  </div>
                )}
              </div>

              <div>
                <div className="text-[11px] text-[var(--text-muted)] mb-1.5">已选特性 ({features.length})</div>
                <div className="flex flex-wrap gap-1">
                  {features.length > 0 ? (
                    features.map((f) => (
                      <Badge key={f} tone="accent" className="font-mono-tech">
                        <Check className="w-2.5 h-2.5" />
                        {f}
                      </Badge>
                    ))
                  ) : (
                    <span className="text-[var(--text-muted)]">默认基础特性</span>
                  )}
                </div>
              </div>

              {kind === "physical" && (
                <div className="p-2.5 rounded-md bg-[var(--status-danger-soft)] border border-[var(--status-danger)]/35 text-[var(--status-danger)] leading-relaxed">
                  格式化实体物理磁盘/分区会清空目标设备上的全部既有数据，提交时将弹出卷标输入二次确认窗口。
                </div>
              )}

              {partialMountFailure && (
                <div
                  role="alert"
                  className="p-3 rounded-md bg-[var(--status-warn-soft)] border border-[var(--status-warn)]/45 space-y-2 text-xs"
                >
                  <div className="font-semibold text-[var(--text-primary)] flex items-center gap-1.5">
                    <AlertTriangle className="w-4 h-4 text-[var(--status-warn)] shrink-0" />
                    <span>卷「{partialMountFailure.label}」已创建成功，但自动挂载失败</span>
                  </div>
                  <div className="text-[var(--text-secondary)] font-mono-tech break-all">
                    挂载失败原因：{partialMountFailure.reason}
                  </div>
                  <div className="text-[11px] text-[var(--text-muted)]">
                    卷列表已自动刷新并保留该新卷，无需重新格式化；您可以直接进入卷详情或返回总览调整盘符/引擎后手动挂载。
                  </div>
                  <div className="flex flex-wrap gap-2 pt-0.5">
                    {partialMountFailure.volume && onOpenVolume && (
                      <Button
                        variant="primary"
                        size="xs"
                        onClick={() => onOpenVolume(partialMountFailure.volume!.id)}
                      >
                        进入新卷工作台
                      </Button>
                    )}
                    <Button variant="secondary" size="xs" onClick={onCancel}>
                      返回总览查看已创建卷
                    </Button>
                  </div>
                </div>
              )}

              {validationError && (
                <div className="p-2.5 rounded-md bg-[var(--status-danger-soft)] border border-[var(--status-danger)]/40 text-[var(--status-danger)]">
                  {validationError}
                </div>
              )}

              <Button
                variant={kind === "physical" ? "danger" : "primary"}
                size="md"
                loading={submitting}
                icon={<Cpu className="w-4 h-4" />}
                className="w-full"
                onClick={handlePrimarySubmit}
              >
                {kind === "physical"
                  ? "格式化所选物理盘并创建 Btrfs 卷"
                  : autoMount
                    ? `创建卷并挂载到 ${mountPoint}`
                    : "创建并格式化 Btrfs 卷"}
              </Button>
            </div>
          </SectionCard>
        </div>
      </div>

      <ConfirmDialog
        open={physicalConfirmOpen}
        onClose={() => setPhysicalConfirmOpen(false)}
        onConfirm={async () => {
          const payload = buildPayload();
          if (payload) await executeCreate(payload);
        }}
        title="高危操作：格式化实体物理磁盘 / 分区"
        description="您正在对实体硬件设备执行 mkfs.btrfs，目标设备上的既有分区表或文件系统数据将被不可逆地覆盖清除！"
        details={[
          ...selectedPhysicalPaths.map((p) => `目标设备：${p}`),
          `布局：Data=${dataProfile.toUpperCase()} / Meta=${(mixedBgEnabled ? dataProfile : metaProfile).toUpperCase()} · Checksum=${csum.toUpperCase()}`,
        ]}
        confirmLabel="确认永久格式化并构建 Btrfs"
        danger
        requireText={label.trim()}
        requireTextLabel="二次确认：请输入上方设定的卷标 (Label)"
      />
    </div>
  );
}
