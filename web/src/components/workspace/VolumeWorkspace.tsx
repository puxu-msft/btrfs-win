import { useCallback, useEffect, useRef, useState } from "react";
import {
  AlertTriangle,
  ArrowLeft,
  Folder,
  Gauge,
  GitBranch,
  HardDriveDownload,
  HardDriveUpload,
  Layers,
  RefreshCw,
  Wrench,
} from "lucide-react";
import type {
  EngineName,
  MountInfo,
  MountRequest,
  SystemInfo,
  VolumeInspect,
  VolumeSummary,
} from "../../api/types";
import { api, isVolumeMountedError } from "../../api/client";
import type { VolumeTab } from "../../lib/route";
import {
  engineDisplayName,
  formatBytes,
  formatMountTarget,
  isEffectiveReadOnly,
} from "../../lib/format";
import { Badge, Button, EngineBadge } from "../ui/Primitives";
import type { MountedConflictState } from "../ui/MountedRetryModal";
import type { ToastTone } from "../ui/ToastStack";
import { MountModal } from "../overview/MountModal";
import { OverviewChunksTab } from "./OverviewChunksTab";
import { SubvolsTab } from "./SubvolsTab";
import { FilesIntegrityTab } from "./FilesIntegrityTab";
import { MaintenanceTab } from "./MaintenanceTab";
import { QuotaTab } from "./QuotaTab";

export interface ActionFeedback {
  tone: ToastTone;
  title?: string;
  detail?: string;
}

export type RunActionFn = (
  actionLabel: string,
  fn: () => Promise<string | ActionFeedback | void>,
) => Promise<boolean>;

const TABS: Array<{ id: VolumeTab; label: string; icon: typeof Layers }> = [
  { id: "overview", label: "空间与 RAID 拓扑", icon: Layers },
  { id: "subvols", label: "子卷与快照", icon: GitBranch },
  { id: "files", label: "文件与完整性", icon: Folder },
  { id: "maintenance", label: "维护与自愈", icon: Wrench },
  { id: "quota", label: "配额 (squota)", icon: Gauge },
];

export function VolumeWorkspace({
  volumeId,
  tab,
  volume,
  activeMount,
  system,
  preferredEngine,
  onSelectTab,
  onBack,
  onMount,
  onUnmount,
  onRefreshAll,
  onToast,
  onMountedConflict,
}: {
  volumeId: string;
  tab: VolumeTab;
  volume: VolumeSummary | undefined;
  activeMount: MountInfo | undefined;
  system: SystemInfo | null;
  preferredEngine: EngineName;
  onSelectTab: (tab: VolumeTab) => void;
  onBack: () => void;
  onMount: (req: MountRequest) => Promise<void>;
  onUnmount: (mount: MountInfo) => Promise<void>;
  onRefreshAll: () => Promise<void>;
  onToast: (tone: ToastTone, title: string, detail?: string) => void;
  onMountedConflict: (conflict: MountedConflictState) => void;
}) {
  const [engine, setEngine] = useState<EngineName>(preferredEngine);
  const [inspect, setInspect] = useState<VolumeInspect | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [mountModalOpen, setMountModalOpen] = useState(false);

  // Keep latest mount & volume refs so recursive 409 retries never read stale closures
  const activeMountRef = useRef<MountInfo | undefined>(activeMount);
  activeMountRef.current = activeMount;
  const volumeRef = useRef<VolumeSummary | undefined>(volume);
  volumeRef.current = volume;

  useEffect(() => {
    setEngine(preferredEngine);
  }, [preferredEngine]);

  const loadInspect = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const data = await api.inspectVolume(volumeId, engine);
      setInspect(data);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setLoading(false);
    }
  }, [volumeId, engine]);

  useEffect(() => {
    void loadInspect();
  }, [loadInspect]);

  const runAction: RunActionFn = useCallback(
    async (actionLabel, fn) => {
      try {
        const result = await fn();
        if (result && typeof result === "object") {
          onToast(
            result.tone,
            result.title ?? actionLabel,
            result.detail,
          );
        } else {
          onToast("ok", actionLabel, typeof result === "string" ? result : "操作已完成");
        }
        void onRefreshAll();
        return true;
      } catch (err) {
        if (isVolumeMountedError(err)) {
          const latestMount = activeMountRef.current;
          const latestVol = volumeRef.current;
          onMountedConflict({
            actionLabel,
            message: err.message,
            volumeId,
            volumeName: latestVol?.label || latestVol?.name || volumeId,
            mountId: err.mountId,
            canUnmount: err.canUnmount,
            mountPoint: err.mountPoint,
            mount:
              err.mountId && latestMount && latestMount.id !== err.mountId
                ? undefined
                : latestMount,
            retry: async () => {
              const ok = await runAction(actionLabel, fn);
              if (ok) await loadInspect();
            },
          });
          return false;
        }
        onToast("error", `${actionLabel}失败`, err instanceof Error ? err.message : String(err));
        return false;
      }
    },
    [loadInspect, onMountedConflict, onRefreshAll, onToast, volumeId],
  );

  const title =
    inspect?.superblock.label || volume?.label || volume?.name || volumeId;
  const effectiveRo = activeMount ? isEffectiveReadOnly(activeMount) : false;

  return (
    <div className="space-y-5 animate-panel-reveal">
      {/* Workspace Header */}
      <div className="surface-card rounded-xl p-4 space-y-4">
        <div className="flex flex-col lg:flex-row lg:items-center justify-between gap-3">
          <div className="flex items-start gap-3 min-w-0">
            <Button
              variant="ghost"
              size="xs"
              icon={<ArrowLeft className="w-3.5 h-3.5" />}
              onClick={onBack}
              className="mt-0.5 shrink-0"
            >
              返回总览
            </Button>
            <div className="min-w-0">
              <div className="flex flex-wrap items-center gap-2">
                <h1 className="text-lg font-semibold tracking-tight text-[var(--text-primary)] truncate">
                  {title}
                </h1>
                {activeMount ? (
                  <>
                    <Badge tone={activeMount.readOnlyForced ? "warn" : "ok"} className="font-mono-tech">
                      已挂载 {formatMountTarget(activeMount)} (
                      {activeMount.readOnlyForced
                        ? "强制只读"
                        : effectiveRo
                          ? "RO"
                          : "RW"}
                      )
                    </Badge>
                    {activeMount.readOnlyForced && (
                      <Badge
                        tone="warn"
                        title={
                          activeMount.readOnlyReason ||
                          "因文件系统特性或兼容性限制已自动降级为只读"
                        }
                      >
                        强制只读
                      </Badge>
                    )}
                  </>
                ) : (
                  <Badge tone="neutral">未挂载 (离线)</Badge>
                )}
                {activeMount?.subvol && (
                  <Badge tone="neutral" className="font-mono-tech">
                    subvol={activeMount.subvol}
                  </Badge>
                )}
                {inspect?.superblock.csumType && (
                  <Badge tone="accent" className="font-mono-tech uppercase">
                    {inspect.superblock.csumType}
                  </Badge>
                )}
              </div>
              <div className="text-[11px] font-mono-tech text-[var(--text-muted)] mt-1 flex flex-wrap gap-x-3 gap-y-0.5">
                <span>ID: {volumeId}</span>
                {inspect?.superblock.fsid && <span>FSID: {inspect.superblock.fsid}</span>}
                {inspect && (
                  <span>
                    {formatBytes(inspect.superblock.bytesUsed)} /{" "}
                    {formatBytes(inspect.superblock.totalBytes)} · {inspect.devices.length} 盘
                  </span>
                )}
              </div>
            </div>
          </div>

          <div className="flex flex-wrap items-center gap-2 shrink-0">
            <div className="inline-flex items-center gap-1.5 px-2 py-1 rounded-md surface-well text-xs">
              <span className="text-[var(--text-muted)]">工作台引擎</span>
              <select
                className="bg-transparent font-mono-tech font-semibold text-[var(--text-primary)] focus:outline-none cursor-pointer"
                value={engine}
                onChange={(e) => setEngine(e.target.value as EngineName)}
              >
                {(["go", "csharp", "zig"] as EngineName[]).map((engName) => {
                  const info = system?.engines.find((e) => e.name === engName);
                  const avail = info ? info.available : true;
                  return (
                    <option key={engName} value={engName} disabled={!avail} className="bg-[var(--bg-surface)]">
                      {engineDisplayName(engName)}
                    </option>
                  );
                })}
              </select>
              <EngineBadge engine={engine} compact />
            </div>

            {activeMount ? (
              <Button
                variant="warning"
                size="xs"
                icon={<HardDriveDownload className="w-3.5 h-3.5" />}
                onClick={() => void onUnmount(activeMount)}
              >
                卸载 {formatMountTarget(activeMount)}
              </Button>
            ) : (
              volume && (
                <Button
                  variant="primary"
                  size="xs"
                  icon={<HardDriveUpload className="w-3.5 h-3.5" />}
                  onClick={() => setMountModalOpen(true)}
                >
                  挂载此卷
                </Button>
              )
            )}

            <Button
              variant="secondary"
              size="xs"
              loading={loading}
              icon={!loading ? <RefreshCw className="w-3.5 h-3.5" /> : undefined}
              onClick={() => void loadInspect()}
            >
              刷新
            </Button>
          </div>
        </div>

        {/* Forced Read-Only Degradation Banner */}
        {activeMount?.readOnlyForced && (
          <div
            role="status"
            className="rounded-lg border border-[var(--status-warn)]/40 bg-[var(--status-warn-soft)] px-3 py-2 flex items-start gap-2 text-xs text-[var(--text-secondary)]"
          >
            <AlertTriangle className="w-4 h-4 text-[var(--status-warn)] shrink-0 mt-0.5" />
            <div>
              <span className="font-semibold text-[var(--text-primary)]">
                当前挂载已被引擎自动降级为强制只读：
              </span>
              <span>
                {activeMount.readOnlyReason ||
                  "卷包含只读兼容限制或不支持安全写入的特性，写入操作已被保护性禁用。"}
              </span>
            </div>
          </div>
        )}

        {/* Navigation Tabs */}
        <div className="flex items-center gap-1 overflow-x-auto border-t border-[var(--border-subtle)] pt-3 -mb-1">
          {TABS.map((t) => {
            const Icon = t.icon;
            const active = tab === t.id;
            return (
              <button
                key={t.id}
                type="button"
                onClick={() => onSelectTab(t.id)}
                className={`inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md text-xs font-medium whitespace-nowrap transition-colors cursor-pointer border ${
                  active
                    ? "bg-[var(--accent-soft)] border-[var(--accent-primary)]/40 text-[var(--accent-primary)]"
                    : "border-transparent text-[var(--text-secondary)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                }`}
              >
                <Icon className="w-3.5 h-3.5" />
                <span>{t.label}</span>
              </button>
            );
          })}
        </div>
      </div>

      {error && (
        <div className="p-4 rounded-lg bg-[var(--status-danger-soft)] border border-[var(--status-danger)]/40 text-xs text-[var(--status-danger)] flex items-center justify-between gap-3">
          <span>解析卷元数据失败：{error}</span>
          <Button variant="secondary" size="xs" onClick={() => void loadInspect()}>
            重试
          </Button>
        </div>
      )}

      {loading && !inspect ? (
        <div className="surface-card rounded-lg p-12 text-center text-xs text-[var(--text-muted)]">
          正在通过 {engineDisplayName(engine)} 引擎读取卷 Superblock、Chunks 与子卷树…
        </div>
      ) : inspect ? (
        <>
          {tab === "overview" && <OverviewChunksTab inspect={inspect} />}
          {tab === "subvols" && (
            <SubvolsTab
              volumeId={volumeId}
              engine={engine}
              subvols={inspect.subvols}
              defaultSubvolId={inspect.defaultSubvolId}
              runAction={runAction}
              onReload={loadInspect}
            />
          )}
          {tab === "files" && (
            <FilesIntegrityTab
              volumeId={volumeId}
              volumeLabel={title}
              defaultSubvolId={inspect.defaultSubvolId}
              engine={engine}
              subvols={inspect.subvols}
              runAction={runAction}
            />
          )}
          {tab === "maintenance" && (
            <MaintenanceTab
              volumeId={volumeId}
              deviceCount={inspect.devices.length || volume?.devices.length || 1}
              engine={engine}
              activeMount={activeMount}
              onUnmount={onUnmount}
              runAction={runAction}
              onReload={loadInspect}
            />
          )}
          {tab === "quota" && (
            <QuotaTab
              volumeId={volumeId}
              engine={engine}
              subvols={inspect.subvols}
              initialQuota={inspect.quota}
              runAction={runAction}
            />
          )}
        </>
      ) : null}

      <MountModal
        open={mountModalOpen}
        volume={volume ?? null}
        freeDriveLetters={system?.freeDriveLetters ?? []}
        engines={system?.engines ?? []}
        defaultEngine={engine}
        subvols={inspect?.subvols}
        onClose={() => setMountModalOpen(false)}
        onSubmit={onMount}
      />
    </div>
  );
}
