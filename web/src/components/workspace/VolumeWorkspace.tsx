import { useCallback, useEffect, useState } from "react";
import {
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
import { engineDisplayName, formatBytes } from "../../lib/format";
import { Badge, Button, EngineBadge } from "../ui/Primitives";
import type { MountedConflictState } from "../ui/MountedRetryModal";
import { MountModal } from "../overview/MountModal";
import { OverviewChunksTab } from "./OverviewChunksTab";
import { SubvolsTab } from "./SubvolsTab";
import { FilesIntegrityTab } from "./FilesIntegrityTab";
import { MaintenanceTab } from "./MaintenanceTab";
import { QuotaTab } from "./QuotaTab";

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
  onToast: (tone: "ok" | "error" | "info", title: string, detail?: string) => void;
  onMountedConflict: (conflict: MountedConflictState) => void;
}) {
  const [engine, setEngine] = useState<EngineName>(preferredEngine);
  const [inspect, setInspect] = useState<VolumeInspect | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [mountModalOpen, setMountModalOpen] = useState(false);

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

  const runAction = useCallback(
    async (actionLabel: string, fn: () => Promise<string | void>): Promise<boolean> => {
      try {
        const msg = await fn();
        onToast("ok", actionLabel, typeof msg === "string" ? msg : "操作已完成");
        void onRefreshAll();
        return true;
      } catch (err) {
        if (isVolumeMountedError(err)) {
          onMountedConflict({
            actionLabel,
            message: err.message,
            volumeName: volume?.label || volume?.name || volumeId,
            mount: activeMount,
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
    [activeMount, loadInspect, onMountedConflict, onRefreshAll, onToast, volume, volumeId],
  );

  const title =
    inspect?.superblock.label || volume?.label || volume?.name || volumeId;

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
                  <Badge tone="ok" className="font-mono-tech">
                    已挂载 {activeMount.mountPoint} ({activeMount.readOnly ? "RO" : "RW"})
                  </Badge>
                ) : (
                  <Badge tone="neutral">未挂载 (离线)</Badge>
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
                卸载 {activeMount.mountPoint}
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
        onClose={() => setMountModalOpen(false)}
        onSubmit={onMount}
      />
    </div>
  );
}
