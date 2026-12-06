import { useState } from "react";
import {
  ArrowRight,
  Cpu,
  Database,
  FolderSearch,
  HardDrive,
  HardDriveDownload,
  HardDriveUpload,
  Layers,
  Network,
  PlusCircle,
  ScanSearch,
  Terminal,
  Trash2,
} from "lucide-react";
import type {
  DefenderExclusionRequest,
  DefenderStatus,
  EngineName,
  MountInfo,
  MountRequest,
  RegisterVolumeRequest,
  SystemInfo,
  VolumeSummary,
} from "../../api/types";
import type { AppRoute } from "../../lib/route";
import { isMountExcluded } from "../../lib/defender";
import {
  engineDisplayName,
  formatBytes,
  formatMountTarget,
  formatUncDisplayPath,
  formatUptime,
  isEffectiveReadOnly,
  isUncMount,
  percent,
  volumeKindLabel,
} from "../../lib/format";
import {
  Badge,
  Button,
  CapacityBar,
  EngineBadge,
  SectionCard,
} from "../ui/Primitives";
import { ConfirmDialog } from "../ui/ConfirmDialog";
import { MountModal } from "./MountModal";
import { MountLogsModal } from "./MountLogsModal";
import { RegisterVolumeModal } from "./RegisterVolumeModal";
import { DefenderPolicyCard } from "./DefenderPolicyCard";
import { ProbePartitionsModal } from "./ProbePartitionsModal";

export function OverviewPage({
  system,
  volumes,
  mounts,
  defenderStatus,
  defenderLoading,
  preferredEngine,
  onNavigate,
  onMount,
  onUnmount,
  onRegister,
  onDeleteVolume,
  onRefreshDefender,
  onUpdateDefenderExclusion,
}: {
  system: SystemInfo | null;
  volumes: VolumeSummary[];
  mounts: MountInfo[];
  defenderStatus: DefenderStatus | null;
  defenderLoading: boolean;
  preferredEngine: EngineName;
  onNavigate: (route: AppRoute) => void;
  onMount: (req: MountRequest) => Promise<void>;
  onUnmount: (mount: MountInfo) => Promise<void>;
  onRegister: (req: RegisterVolumeRequest) => Promise<void>;
  onDeleteVolume: (vol: VolumeSummary, deleteFiles: boolean) => Promise<void>;
  onRefreshDefender: () => Promise<void>;
  onUpdateDefenderExclusion: (req: DefenderExclusionRequest) => Promise<void>;
}) {
  const [mountTarget, setMountTarget] = useState<VolumeSummary | null>(null);
  const [logsMount, setLogsMount] = useState<MountInfo | null>(null);
  const [registerOpen, setRegisterOpen] = useState(false);
  const [unmountTarget, setUnmountTarget] = useState<MountInfo | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<VolumeSummary | null>(null);
  const [deleteFilesFlag, setDeleteFilesFlag] = useState(false);
  const [probeTarget, setProbeTarget] = useState<{ title: string; path: string } | null>(null);

  const totalCapacity = volumes.reduce((acc, v) => acc + (v.totalBytes || 0), 0);
  const totalUsed = volumes.reduce((acc, v) => acc + (v.bytesUsed || 0), 0);
  const readyEngines = (system?.engines ?? []).filter((e) => e.available).length;

  return (
    <div className="space-y-5 animate-panel-reveal">
      {/* Hero Telemetry Strip */}
      <div className="flex flex-col md:flex-row md:items-end justify-between gap-4 pb-1">
        <div>
          <div className="text-[11px] font-mono-tech uppercase tracking-widest text-[var(--accent-primary)]">
            WINDOWS BTRFS CONTROL PLANE
          </div>
          <h1 className="text-xl sm:text-2xl font-semibold tracking-tight text-[var(--text-primary)] mt-0.5">
            存储卷与 DevDrive 总览
          </h1>
          <p className="text-xs sm:text-sm text-[var(--text-muted)] mt-1">
            统一管理虚拟镜像、VHDX、物理磁盘与多盘 RAID 卷，自由切换 Go / C# / Zig 引擎经 WinFsp 挂载。
          </p>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <Button
            variant="secondary"
            size="sm"
            icon={<FolderSearch className="w-3.5 h-3.5" />}
            onClick={() => setRegisterOpen(true)}
          >
            扫描 / 登记已有卷
          </Button>
          <Button
            variant="primary"
            size="sm"
            icon={<PlusCircle className="w-3.5 h-3.5" />}
            onClick={() => onNavigate({ page: "create" })}
          >
            构造新 Btrfs 卷
          </Button>
        </div>
      </div>

      {/* Compact Metric Rail */}
      <div className="grid grid-cols-2 lg:grid-cols-4 gap-3">
        <div className="surface-card rounded-lg px-4 py-3">
          <div className="text-[11px] text-[var(--text-muted)]">活跃 WinFsp 挂载</div>
          <div className="mt-1 flex items-baseline gap-2">
            <span className="text-2xl font-semibold font-mono-tech text-[var(--text-primary)]">
              {mounts.length}
            </span>
            <span className="text-xs text-[var(--status-ok)] font-mono-tech truncate">
              {mounts.map((m) => formatMountTarget(m)).join(" ") || "无挂载盘符"}
            </span>
          </div>
        </div>

        <div className="surface-card rounded-lg px-4 py-3">
          <div className="text-[11px] text-[var(--text-muted)]">已登记 Btrfs 卷</div>
          <div className="mt-1 flex items-baseline gap-2">
            <span className="text-2xl font-semibold font-mono-tech text-[var(--text-primary)]">
              {volumes.length}
            </span>
            <span className="text-xs text-[var(--text-muted)] font-mono-tech">
              {volumes.reduce((s, v) => s + (v.subvolCount || 0), 0)} 个子卷
            </span>
          </div>
        </div>

        <div className="surface-card rounded-lg px-4 py-3">
          <div className="text-[11px] text-[var(--text-muted)]">池总容量 / 已用</div>
          <div className="mt-1 flex items-baseline gap-1.5 font-mono-tech">
            <span className="text-lg font-semibold text-[var(--text-primary)]">
              {formatBytes(totalUsed)}
            </span>
            <span className="text-xs text-[var(--text-muted)]">/ {formatBytes(totalCapacity)}</span>
          </div>
        </div>

        <div className="surface-card rounded-lg px-4 py-3">
          <div className="text-[11px] text-[var(--text-muted)]">可用原生引擎</div>
          <div className="mt-1 flex items-baseline gap-2">
            <span className="text-2xl font-semibold font-mono-tech text-[var(--text-primary)]">
              {readyEngines}
              <span className="text-sm text-[var(--text-muted)]">/3</span>
            </span>
            <span className="text-xs text-[var(--text-muted)]">
              空闲盘符 {system?.freeDriveLetters.length ?? 0}
            </span>
          </div>
        </div>
      </div>

      {/* Main Asymmetric Grid: Left 8 cols (Active Mounts + Volumes), Right 4 cols (Engine Comparison) */}
      <div className="grid grid-cols-1 xl:grid-cols-12 gap-5 items-start">
        <div className="xl:col-span-8 space-y-5">
          {/* Active Mounts */}
          <SectionCard
            title="活跃挂载（WinFsp）"
            subtitle="实时运行的盘符挂载实例，支持查看引擎输出日志与安全卸载"
            icon={<HardDrive className="w-4 h-4" />}
          >
            {mounts.length === 0 ? (
              <div className="py-8 text-center text-xs text-[var(--text-muted)]">
                当前没有处于活跃挂载状态的卷。可从下方卷列表中一键挂载到空闲盘符（如{" "}
                <span className="font-mono-tech text-[var(--text-primary)]">
                  {system?.freeDriveLetters[0] ?? "Z:"}
                </span>
                ）。
              </div>
            ) : (
              <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
                {mounts.map((m) => {
                  const uncMode = isUncMount(m);
                  const uncDisplay = m.uncPrefix
                    ? formatUncDisplayPath(m.uncPrefix)
                    : m.mountPoint.startsWith("\\\\")
                      ? m.mountPoint
                      : "";
                  const hasDriveBadge = Boolean(
                    m.mountPoint && !m.mountPoint.startsWith("\\\\"),
                  );
                  return (
                    <div
                      key={m.id}
                      className="rounded-lg surface-elevated p-3.5 flex flex-col justify-between gap-3 border-l-[3px]"
                      style={{ borderLeftColor: "var(--status-ok)" }}
                    >
                      <div className="flex items-start justify-between gap-2">
                        <div className="flex items-center gap-2.5 min-w-0">
                          <div
                            className="w-11 h-11 rounded-lg bg-[var(--status-ok-soft)] border border-[var(--status-ok)]/30 flex items-center justify-center font-mono-tech font-bold text-base text-[var(--status-ok)] shrink-0"
                            title={formatMountTarget(m)}
                          >
                            {hasDriveBadge ? (
                              m.mountPoint
                            ) : (
                              <Network className="w-5 h-5" />
                            )}
                          </div>
                          <div className="min-w-0">
                            <div className="text-sm font-semibold text-[var(--text-primary)] truncate">
                              {m.volName || m.volumeId}
                            </div>
                            <div className="flex flex-wrap items-center gap-1.5 mt-1">
                              {uncDisplay && (
                                <Badge tone="accent" className="font-mono-tech">
                                  <Network className="w-3 h-3" />
                                  {uncDisplay}
                                </Badge>
                              )}
                              <EngineBadge engine={m.engine} compact />
                              {m.readOnlyForced ? (
                                <Badge
                                  tone="warn"
                                  title={
                                    m.readOnlyReason ||
                                    "因文件系统特性或兼容性限制已自动降级为只读"
                                  }
                                >
                                  强制只读
                                </Badge>
                              ) : (
                                <Badge tone={isEffectiveReadOnly(m) ? "warn" : "ok"}>
                                  {isEffectiveReadOnly(m) ? "RO" : "RW"}
                                </Badge>
                              )}
                              {m.subvol && (
                                <Badge tone="neutral" className="font-mono-tech">
                                  subvol={m.subvol}
                                </Badge>
                              )}
                              {m.part && m.part > 0 && (
                                <Badge tone="neutral" className="font-mono-tech">
                                  part #{m.part}
                                </Badge>
                              )}
                              {m.compress && m.compress !== "none" && (
                                <Badge tone="accent">{m.compress}</Badge>
                              )}
                              {m.enableAcl && <Badge tone="warn">ACL</Badge>}
                              {m.enableStreams && <Badge tone="neutral">ADS</Badge>}
                              {m.caseSensitive && <Badge tone="neutral">Case-Sensitive</Badge>}
                              {m.hideDotFiles && <Badge tone="neutral">HideDot</Badge>}
                              {!uncMode &&
                                defenderStatus?.available &&
                                (isMountExcluded(m.mountPoint, defenderStatus) ? (
                                  <Badge
                                    tone="warn"
                                    title="该挂载盘符已按需加入 Windows Defender 性能排除"
                                  >
                                    Defender 已排除
                                  </Badge>
                                ) : (
                                  <Badge
                                    tone="neutral"
                                    title="该挂载盘符处于 Windows Defender 默认实时扫描保护中"
                                  >
                                    Defender 扫描中
                                  </Badge>
                                ))}
                            </div>
                          </div>
                        </div>
                        <span className="text-[11px] font-mono-tech text-[var(--text-muted)] shrink-0">
                          PID {m.pid}
                        </span>
                      </div>

                      {m.readOnlyForced && m.readOnlyReason && (
                        <div className="text-[11px] rounded px-2.5 py-1.5 bg-[var(--status-warn-soft)] border border-[var(--status-warn)]/35 text-[var(--status-warn)]">
                          强制只读原因：{m.readOnlyReason}
                        </div>
                      )}

                      <div className="text-[11px] font-mono-tech text-[var(--text-muted)] flex items-center justify-between gap-2 px-2 py-1.5 rounded bg-[var(--bg-well)]">
                        <span className="truncate">{(m.devices ?? [])[0] || "-"}</span>
                        <span className="shrink-0">运行 {formatUptime(m.startedAt)}</span>
                      </div>

                      <div className="flex items-center justify-between gap-2 pt-0.5">
                        <div className="flex items-center gap-1.5">
                          <Button
                            variant="ghost"
                            size="xs"
                            icon={<Terminal className="w-3.5 h-3.5" />}
                            onClick={() => setLogsMount(m)}
                          >
                            日志 ({(m.logs ?? []).length})
                          </Button>
                          {m.volumeId && (
                            <Button
                              variant="ghost"
                              size="xs"
                              icon={<ArrowRight className="w-3.5 h-3.5" />}
                              onClick={() =>
                                onNavigate({
                                  page: "volume",
                                  volumeId: m.volumeId,
                                  tab: "overview",
                                })
                              }
                            >
                              工作台
                            </Button>
                          )}
                        </div>
                        <Button
                          variant="warning"
                          size="xs"
                          icon={<HardDriveDownload className="w-3.5 h-3.5" />}
                          onClick={() => setUnmountTarget(m)}
                        >
                          安全卸载
                        </Button>
                      </div>
                    </div>
                  );
                })}
              </div>
            )}
          </SectionCard>

          {/* Registered Volumes */}
          <SectionCard
            title="已登记 / 发现的 Btrfs 卷"
            subtitle="查看各卷容量、RAID 冗余策略与校验和算法，进入工作台管理子卷与文件"
            icon={<Database className="w-4 h-4" />}
            actions={
              <Button
                variant="secondary"
                size="xs"
                icon={<FolderSearch className="w-3.5 h-3.5" />}
                onClick={() => setRegisterOpen(true)}
              >
                发现卷
              </Button>
            }
          >
            {volumes.length === 0 ? (
              <div className="py-10 text-center space-y-3">
                <Database className="w-8 h-8 mx-auto text-[var(--text-muted)] opacity-45" />
                <div className="text-sm text-[var(--text-secondary)]">尚未登记任何 Btrfs 卷</div>
                <div className="flex items-center justify-center gap-2">
                  <Button
                    variant="primary"
                    size="sm"
                    icon={<PlusCircle className="w-3.5 h-3.5" />}
                    onClick={() => onNavigate({ page: "create" })}
                  >
                    立即构造新卷
                  </Button>
                  <Button
                    variant="secondary"
                    size="sm"
                    icon={<FolderSearch className="w-3.5 h-3.5" />}
                    onClick={() => setRegisterOpen(true)}
                  >
                    扫描目录
                  </Button>
                </div>
              </div>
            ) : (
              <div className="space-y-3">
                {volumes.map((vol) => {
                  const pct = percent(vol.bytesUsed, vol.totalBytes);
                  const activeMount = mounts.find(
                    (m) => m.id === vol.mountId || m.volumeId === vol.id,
                  );
                  return (
                    <div
                      key={vol.id}
                      className="rounded-lg surface-elevated p-4 hover:border-[var(--border-strong)] transition-colors space-y-3"
                    >
                      <div className="flex flex-col sm:flex-row sm:items-start justify-between gap-3">
                        <div className="min-w-0">
                          <div className="flex flex-wrap items-center gap-2">
                            <button
                              type="button"
                              onClick={() =>
                                onNavigate({
                                  page: "volume",
                                  volumeId: vol.id,
                                  tab: "overview",
                                })
                              }
                              className="text-sm font-semibold text-[var(--text-primary)] hover:text-[var(--accent-primary)] transition-colors cursor-pointer truncate"
                            >
                              {vol.label || vol.name || vol.id}
                            </button>
                            <Badge tone="neutral">{volumeKindLabel(vol.kind)}</Badge>
                            {vol.csumType && (
                              <Badge tone="accent" className="font-mono-tech uppercase">
                                {vol.csumType}
                              </Badge>
                            )}
                            {vol.mounted && (activeMount || vol.mountPoint) && (
                              <Badge tone="ok" className="font-mono-tech">
                                已挂载 {activeMount ? formatMountTarget(activeMount) : vol.mountPoint}
                              </Badge>
                            )}
                          </div>
                          <div className="mt-1 text-[11px] font-mono-tech text-[var(--text-muted)] truncate">
                            FSID: {vol.fsid || "-"} · {(vol.devices ?? []).length} 设备 (
                            {(vol.devices ?? [])[0] || "-"}
                            {(vol.devices ?? []).length > 1
                              ? ` 等 ${(vol.devices ?? []).length} 盘`
                              : ""}
                            )
                          </div>
                        </div>

                        <div className="flex flex-wrap items-center gap-1.5 shrink-0">
                          {vol.mounted && activeMount ? (
                            <Button
                              variant="warning"
                              size="xs"
                              icon={<HardDriveDownload className="w-3.5 h-3.5" />}
                              onClick={() => setUnmountTarget(activeMount)}
                            >
                              卸载 {formatMountTarget(activeMount)}
                            </Button>
                          ) : (
                            <Button
                              variant="primary"
                              size="xs"
                              icon={<HardDriveUpload className="w-3.5 h-3.5" />}
                              onClick={() => setMountTarget(vol)}
                            >
                              挂载
                            </Button>
                          )}
                          {(vol.devices ?? []).length > 0 && (
                            <Button
                              variant="ghost"
                              size="xs"
                              icon={<ScanSearch className="w-3.5 h-3.5" />}
                              onClick={() =>
                                setProbeTarget({
                                  title: vol.label || vol.name || vol.id,
                                  path: vol.devices[0],
                                })
                              }
                              title="探测该设备 MBR/GPT 分区布局"
                            >
                              探测分区
                            </Button>
                          )}
                          <Button
                            variant="secondary"
                            size="xs"
                            icon={<ArrowRight className="w-3.5 h-3.5" />}
                            onClick={() =>
                              onNavigate({
                                page: "volume",
                                volumeId: vol.id,
                                tab: "overview",
                              })
                            }
                          >
                            详情工作台
                          </Button>
                          <Button
                            variant="ghost"
                            size="xs"
                            onClick={() => {
                              setDeleteFilesFlag(false);
                              setDeleteTarget(vol);
                            }}
                            title="移除或删除卷"
                            aria-label={`移除卷 ${vol.label || vol.name}`}
                          >
                            <Trash2 className="w-3.5 h-3.5 text-[var(--status-danger)]" />
                          </Button>
                        </div>
                      </div>

                      <div className="space-y-1.5">
                        <div className="flex items-center justify-between text-xs font-mono-tech">
                          <span className="text-[var(--text-secondary)]">
                            已用 {formatBytes(vol.bytesUsed)} / {formatBytes(vol.totalBytes)}
                          </span>
                          <span className="text-[var(--text-muted)]">{pct.toFixed(1)}%</span>
                        </div>
                        <CapacityBar used={vol.bytesUsed} total={vol.totalBytes} />
                      </div>

                      <div className="flex flex-wrap items-center justify-between gap-2 text-[11px] pt-0.5">
                        <div className="flex flex-wrap items-center gap-1.5">
                          <span className="text-[var(--text-muted)]">Data:</span>
                          {(vol.dataProfiles.length > 0 ? vol.dataProfiles : ["single"]).map(
                            (p) => (
                              <Badge key={`d-${p}`} tone="neutral" className="font-mono-tech uppercase">
                                {p}
                              </Badge>
                            ),
                          )}
                          <span className="text-[var(--text-muted)] ml-1">Meta:</span>
                          {(vol.metaProfiles.length > 0 ? vol.metaProfiles : ["dup"]).map(
                            (p) => (
                              <Badge key={`m-${p}`} tone="neutral" className="font-mono-tech uppercase">
                                {p}
                              </Badge>
                            ),
                          )}
                        </div>
                        <span className="inline-flex items-center gap-1 text-[var(--text-muted)] font-mono-tech">
                          <Layers className="w-3 h-3" />
                          {vol.subvolCount} 子卷
                        </span>
                      </div>
                    </div>
                  );
                })}
              </div>
            )}
          </SectionCard>

          {/* On-demand Windows Defender Performance & Security Policy */}
          <DefenderPolicyCard
            status={defenderStatus}
            loading={defenderLoading}
            mounts={mounts}
            volumes={volumes}
            engines={system?.engines ?? []}
            onRefresh={onRefreshDefender}
            onUpdateExclusion={onUpdateDefenderExclusion}
          />
        </div>

        {/* Right 4 cols: Three-Engine Capability Matrix */}
        <div className="xl:col-span-4 space-y-5">
          <SectionCard
            title="三大引擎能力矩阵"
            subtitle="Go / C# (.NET 11 NativeAOT) / Zig 实机 SIMD 与后端对比"
            icon={<Cpu className="w-4 h-4" />}
          >
            <div className="space-y-3">
              {(["go", "csharp", "zig"] as EngineName[]).map((engName) => {
                const eng = system?.engines.find((e) => e.name === engName);
                const avail = eng?.available ?? false;
                return (
                  <div
                    key={engName}
                    className={`rounded-lg p-3.5 border transition-colors ${
                      avail
                        ? "surface-elevated"
                        : "bg-[var(--bg-well)]/60 border-dashed border-[var(--border-subtle)] opacity-70"
                    }`}
                  >
                    <div className="flex items-center justify-between gap-2">
                      <EngineBadge engine={engName} available={avail} />
                      <div className="flex items-center gap-1.5">
                        {eng?.supportsMkfs && <Badge tone="accent">mkfs</Badge>}
                        <Badge tone={avail ? "ok" : "danger"}>
                          {avail ? "就绪" : "未就绪"}
                        </Badge>
                      </div>
                    </div>

                    {eng && avail ? (
                      <div className="mt-2.5 space-y-2 text-xs">
                        <div className="flex items-center justify-between font-mono-tech">
                          <span className="text-[var(--text-muted)]">二进制体积</span>
                          <span className="text-[var(--text-primary)] font-semibold">
                            {formatBytes(eng.sizeBytes)}
                          </span>
                        </div>

                        <div>
                          <div className="text-[11px] text-[var(--text-muted)] mb-1">
                            激活 SIMD ISA
                          </div>
                          <div className="flex flex-wrap gap-1">
                            {eng.activeIsa.length > 0 ? (
                              eng.activeIsa.map((isa) => (
                                <span
                                  key={isa}
                                  className="px-1.5 py-0.5 text-[10px] font-mono-tech rounded bg-[var(--accent-soft)] text-[var(--accent-primary)] border border-[var(--accent-primary)]/20"
                                >
                                  {isa}
                                </span>
                              ))
                            ) : (
                              <span className="text-[11px] font-mono-tech text-[var(--text-muted)]">
                                标量 / 默认
                              </span>
                            )}
                          </div>
                        </div>

                        {eng.backendsRaw && (
                          <div>
                            <div className="text-[11px] text-[var(--text-muted)] mb-1">
                              CodecBackend / HashBackend
                            </div>
                            <pre className="p-2 rounded bg-[var(--bg-canvas)] border border-[var(--border-subtle)] text-[10px] font-mono-tech text-[var(--text-secondary)] whitespace-pre-wrap break-all m-0 max-h-24 overflow-y-auto">
                              {eng.backendsRaw}
                            </pre>
                          </div>
                        )}

                        <div
                          className="text-[10px] font-mono-tech text-[var(--text-muted)] truncate pt-0.5"
                          title={eng.path}
                        >
                          {eng.path}
                        </div>
                      </div>
                    ) : (
                      <div className="mt-2 text-xs text-[var(--text-muted)]">
                        未检测到 {engineDisplayName(engName)} 可执行文件。
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          </SectionCard>
        </div>
      </div>

      {/* Modals */}
      <MountModal
        open={Boolean(mountTarget)}
        volume={mountTarget}
        freeDriveLetters={system?.freeDriveLetters ?? []}
        engines={system?.engines ?? []}
        defaultEngine={preferredEngine}
        onClose={() => setMountTarget(null)}
        onSubmit={onMount}
      />

      <MountLogsModal mount={logsMount} onClose={() => setLogsMount(null)} />

      <RegisterVolumeModal
        open={registerOpen}
        onClose={() => setRegisterOpen(false)}
        onSubmit={onRegister}
      />

      <ProbePartitionsModal
        open={Boolean(probeTarget)}
        title={probeTarget?.title ?? ""}
        devicePath={probeTarget?.path ?? ""}
        onClose={() => setProbeTarget(null)}
      />

      <ConfirmDialog
        open={Boolean(unmountTarget)}
        onClose={() => setUnmountTarget(null)}
        onConfirm={async () => {
          if (unmountTarget) await onUnmount(unmountTarget);
        }}
        title={`安全卸载 ${unmountTarget ? formatMountTarget(unmountTarget) : ""}`}
        description="卸载会通知 WinFsp 刷新脏数据并释放该盘符或网络共享句柄。请确保没有终端或程序占用其中的打开文件。"
        details={
          unmountTarget
            ? [
                `挂载目标：${formatMountTarget(unmountTarget)}`,
                `引擎：${engineDisplayName(unmountTarget.engine)} (PID ${unmountTarget.pid})`,
              ]
            : undefined
        }
        confirmLabel="确认安全卸载"
        danger={false}
      />

      <ConfirmDialog
        open={Boolean(deleteTarget)}
        onClose={() => setDeleteTarget(null)}
        onConfirm={async () => {
          if (deleteTarget) await onDeleteVolume(deleteTarget, deleteFilesFlag);
        }}
        title={`移除卷：${deleteTarget?.label || deleteTarget?.name || ""}`}
        description={
          deleteFilesFlag
            ? "高危操作：将从登记表中移除并永久删除底层镜像文件，数据不可恢复！"
            : "默认仅从控制台登记表中移除该卷，不会删除磁盘上的原始镜像或物理分区数据。"
        }
        details={deleteTarget?.devices}
        confirmLabel={deleteFilesFlag ? "确认删除镜像文件" : "确认移出登记表"}
        danger={deleteFilesFlag}
        requireText={
          deleteFilesFlag
            ? deleteTarget?.label || deleteTarget?.name || deleteTarget?.id
            : undefined
        }
        requireTextLabel="永久删除镜像文件二次确认：请输入卷名"
        extraCheckboxLabel={
          deleteTarget && deleteTarget.kind !== "physical"
            ? "同时从磁盘永久删除底层 .img / .vhdx 文件（不可恢复）"
            : undefined
        }
        extraCheckboxChecked={deleteFilesFlag}
        onExtraCheckboxChange={setDeleteFilesFlag}
      />
    </div>
  );
}
