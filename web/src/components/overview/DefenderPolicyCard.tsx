import { useMemo, useState } from "react";
import {
  Cpu,
  Database,
  HardDrive,
  Lock,
  Plus,
  RefreshCw,
  ShieldAlert,
  ShieldCheck,
  ShieldOff,
  Undo2,
} from "lucide-react";
import type {
  DefenderExclusionKind,
  DefenderExclusionRequest,
  DefenderStatus,
  EngineInfo,
  MountInfo,
  VolumeSummary,
} from "../../api/types";
import {
  buildDefenderCandidates,
  findMatchedPathExclusion,
  findMatchedProcessExclusion,
} from "../../lib/defender";
import { Badge, Button, SectionCard, inputBaseCls } from "../ui/Primitives";
import { ConfirmDialog } from "../ui/ConfirmDialog";

interface PendingAddState {
  kind: DefenderExclusionKind;
  target: string;
  label?: string;
}

export function DefenderPolicyCard({
  status,
  loading,
  mounts,
  volumes,
  engines,
  onRefresh,
  onUpdateExclusion,
}: {
  status: DefenderStatus | null;
  loading: boolean;
  mounts: MountInfo[];
  volumes: VolumeSummary[];
  engines: EngineInfo[];
  onRefresh: () => Promise<void>;
  onUpdateExclusion: (req: DefenderExclusionRequest) => Promise<void>;
}) {
  const [pendingAdd, setPendingAdd] = useState<PendingAddState | null>(null);
  const [busyKey, setBusyKey] = useState<string | null>(null);
  const [customKind, setCustomKind] = useState<DefenderExclusionKind>("path");
  const [customTarget, setCustomTarget] = useState("");

  const candidates = useMemo(
    () => buildDefenderCandidates(mounts, volumes, engines, status),
    [mounts, volumes, engines, status],
  );

  const canWrite = Boolean(status?.available && status?.canManage);

  async function handleConfirmAdd() {
    if (!pendingAdd) return;
    const key = `add:${pendingAdd.kind}:${pendingAdd.target}`;
    setBusyKey(key);
    try {
      await onUpdateExclusion({
        action: "add",
        kind: pendingAdd.kind,
        target: pendingAdd.target,
        confirmed: true,
      });
      if (
        customTarget.trim().toLowerCase() === pendingAdd.target.trim().toLowerCase()
      ) {
        setCustomTarget("");
      }
    } finally {
      setBusyKey(null);
    }
  }

  async function handleRemove(kind: DefenderExclusionKind, target: string) {
    if (!canWrite || busyKey) return;
    const key = `remove:${kind}:${target}`;
    setBusyKey(key);
    try {
      await onUpdateExclusion({
        action: "remove",
        kind,
        target,
        confirmed: true,
      });
    } finally {
      setBusyKey(null);
    }
  }

  function handleRequestCustomAdd() {
    const trimmed = customTarget.trim();
    if (!trimmed || !canWrite) return;
    setPendingAdd({
      kind: customKind,
      target: trimmed,
      label: customKind === "path" ? `自定义路径 ${trimmed}` : `自定义进程 ${trimmed}`,
    });
  }

  const customAlreadyExcluded = Boolean(
    status?.available &&
      customTarget.trim() &&
      (customKind === "path"
        ? findMatchedPathExclusion(customTarget.trim(), status.exclusionPaths)
        : findMatchedProcessExclusion(
            customTarget.trim(),
            undefined,
            status.exclusionProcesses,
          )),
  );

  const totalExclusions =
    (status?.exclusionPaths.length ?? 0) + (status?.exclusionProcesses.length ?? 0);

  return (
    <>
      <SectionCard
        title="性能与安全策略（Windows Defender，默认关闭）"
        subtitle="绝不默认修改系统安全策略；如需降低高频小文件实时扫描开销，请了解风险后按需手动配置"
        icon={<ShieldCheck className="w-4 h-4" />}
        actions={
          <Button
            variant="ghost"
            size="xs"
            loading={loading}
            onClick={() => void onRefresh()}
            aria-label="刷新 Defender 状态"
            title="刷新 Windows Defender 状态"
          >
            {!loading && <RefreshCw className="w-3.5 h-3.5" />}
          </Button>
        }
      >
        {!status ? (
          <div className="py-6 text-center text-xs text-[var(--text-muted)]">
            正在读取 Windows Defender 安全状态…
          </div>
        ) : !status.available ? (
          <div className="rounded-lg border border-[var(--border-subtle)] bg-[var(--bg-well)] p-3.5 flex items-start gap-2.5 text-xs text-[var(--text-secondary)]">
            <ShieldOff className="w-4 h-4 text-[var(--text-muted)] shrink-0 mt-0.5" />
            <div className="space-y-1">
              <div className="font-semibold text-[var(--text-primary)]">
                当前环境不可管理 Windows Defender
              </div>
              <div className="text-[var(--text-muted)]">
                {status.error || "未检测到 Windows Defender 服务或后端未开启此接口。"}
              </div>
            </div>
          </div>
        ) : (
          <div className="space-y-4">
            {/* Read-only Defender Status Strip */}
            <div className="flex flex-wrap items-center gap-2 p-3 rounded-lg surface-well text-xs">
              <Badge tone={status.realTimeProtectionEnabled ? "ok" : "warn"}>
                {status.realTimeProtectionEnabled
                  ? "实时保护：开启"
                  : "实时保护：关闭"}
              </Badge>
              <Badge tone={status.antivirusEnabled ? "ok" : "warn"}>
                {status.antivirusEnabled ? "防病毒：启用" : "防病毒：停用"}
              </Badge>
              <Badge tone={status.tamperProtected ? "accent" : "neutral"}>
                {status.tamperProtected ? "防篡改保护：开启" : "防篡改保护：关闭"}
              </Badge>
              <Badge tone={status.isAdmin ? "ok" : "warn"}>
                {status.isAdmin ? "管理员权限" : "非管理员（只读）"}
              </Badge>
              <span className="ml-auto text-[11px] font-mono-tech text-[var(--text-muted)]">
                已有排除：{status.exclusionPaths.length} 路径 /{" "}
                {status.exclusionProcesses.length} 进程
              </span>
            </div>

            {/* Non-admin / Non-manageable Banner */}
            {!status.canManage && (
              <div
                role="status"
                className="rounded-lg border border-[var(--status-warn)]/40 bg-[var(--status-warn-soft)] p-3 flex items-start gap-2.5 text-xs"
              >
                <Lock className="w-4 h-4 text-[var(--status-warn)] shrink-0 mt-0.5" />
                <div className="space-y-0.5">
                  <div className="font-semibold text-[var(--text-primary)]">
                    {!status.isAdmin
                      ? "需要管理员权限才可变更排除策略"
                      : "当前系统策略不允许修改 Defender 排除项"}
                  </div>
                  <div className="text-[var(--text-secondary)] leading-relaxed">
                    {!status.isAdmin
                      ? "当前后端控制面未以管理员身份运行，下方按钮已禁用（仅只读查看）。如需按需启用或撤销排除，请以管理员权限启动控制面。"
                      : status.error ||
                        "请检查 Windows 安全中心防篡改保护或组策略设置。"}
                  </div>
                </div>
              </div>
            )}

            {/* Candidate Targets (Mounts / Volumes / Engines) */}
            <div className="space-y-2">
              <div className="flex items-center justify-between text-xs">
                <span className="font-semibold text-[var(--text-primary)]">
                  受控对象状态（活跃挂载盘符 / 卷容器 / 引擎进程）
                </span>
                <span className="text-[11px] text-[var(--text-muted)]">
                  默认保持实时扫描
                </span>
              </div>

              {candidates.length === 0 ? (
                <div className="p-4 rounded-lg surface-well text-center text-xs text-[var(--text-muted)]">
                  当前尚无活跃挂载、镜像卷或已检测到的引擎进程，可在下方手动输入路径或进程名。
                </div>
              ) : (
                <div className="divide-y divide-[var(--border-subtle)] rounded-lg border border-[var(--border-subtle)] overflow-hidden bg-[var(--bg-elevated)]">
                  {candidates.map((item) => {
                    const CategoryIcon =
                      item.category === "mount"
                        ? HardDrive
                        : item.category === "volume"
                          ? Database
                          : Cpu;
                    const categoryLabel =
                      item.category === "mount"
                        ? "盘符"
                        : item.category === "volume"
                          ? "卷容器"
                          : "引擎";
                    const removeTarget = item.matchedEntry || item.target;
                    const isBusy =
                      busyKey === `remove:${item.kind}:${removeTarget}` ||
                      busyKey === `add:${item.kind}:${item.target}`;

                    return (
                      <div
                        key={item.id}
                        className="px-3.5 py-2.5 flex flex-col sm:flex-row sm:items-center justify-between gap-2.5 hover:bg-[var(--bg-hover)]/40 transition-colors"
                      >
                        <div className="flex items-start gap-2.5 min-w-0">
                          <CategoryIcon className="w-4 h-4 text-[var(--text-muted)] shrink-0 mt-0.5" />
                          <div className="min-w-0">
                            <div className="flex flex-wrap items-center gap-1.5">
                              <Badge tone="neutral">{categoryLabel}</Badge>
                              <span className="text-xs font-mono-tech font-semibold text-[var(--text-primary)] break-all">
                                {item.target}
                              </span>
                              <Badge tone={item.excluded ? "warn" : "ok"}>
                                {item.excluded ? "已按需排除" : "实时扫描中"}
                              </Badge>
                            </div>
                            <div className="text-[11px] text-[var(--text-muted)] truncate mt-0.5">
                              {item.detail}
                            </div>
                          </div>
                        </div>

                        <div className="flex items-center gap-1.5 shrink-0">
                          {item.excluded ? (
                            <Button
                              variant="secondary"
                              size="xs"
                              loading={isBusy}
                              disabled={!canWrite || Boolean(busyKey)}
                              icon={<Undo2 className="w-3 h-3" />}
                              onClick={() =>
                                void handleRemove(item.kind, removeTarget)
                              }
                            >
                              撤销排除
                            </Button>
                          ) : (
                            <Button
                              variant="warning"
                              size="xs"
                              loading={isBusy}
                              disabled={!canWrite || Boolean(busyKey)}
                              icon={<ShieldAlert className="w-3 h-3" />}
                              onClick={() =>
                                setPendingAdd({
                                  kind: item.kind,
                                  target: item.target,
                                  label: item.label,
                                })
                              }
                            >
                              按需添加排除
                            </Button>
                          )}
                        </div>
                      </div>
                    );
                  })}
                </div>
              )}
            </div>

            {/* Manual Custom Target Input */}
            <div className="p-3 rounded-lg surface-well space-y-2">
              <div className="text-xs font-medium text-[var(--text-secondary)]">
                手动添加自定义排除目标（禁止添加系统盘根目录）
              </div>
              <div className="flex flex-col sm:flex-row gap-2">
                <select
                  aria-label="自定义排除类型"
                  className={`${inputBaseCls} font-mono-tech sm:w-36 shrink-0`}
                  value={customKind}
                  disabled={!canWrite}
                  onChange={(e) =>
                    setCustomKind(e.target.value as DefenderExclusionKind)
                  }
                >
                  <option value="path">路径 (path)</option>
                  <option value="process">进程 (process)</option>
                </select>
                <input
                  type="text"
                  aria-label="自定义排除目标"
                  className={`${inputBaseCls} font-mono-tech`}
                  disabled={!canWrite}
                  value={customTarget}
                  onChange={(e) => setCustomTarget(e.target.value)}
                  placeholder={
                    customKind === "path"
                      ? "例如 Z:\\ 或 D:\\BtrfsVolumes\\dev.vhdx"
                      : "例如 btrfs-win-go.exe"
                  }
                />
                <Button
                  variant="warning"
                  size="sm"
                  disabled={
                    !canWrite ||
                    !customTarget.trim() ||
                    customAlreadyExcluded ||
                    Boolean(busyKey)
                  }
                  icon={<Plus className="w-3.5 h-3.5" />}
                  onClick={handleRequestCustomAdd}
                >
                  {customAlreadyExcluded ? "已在排除列表" : "按需添加排除"}
                </Button>
              </div>
            </div>

            {/* Existing Defender Exclusions Readout */}
            <details className="rounded-lg surface-well p-3 text-xs">
              <summary className="cursor-pointer font-medium text-[var(--text-secondary)] select-none">
                查看系统当前全部 Defender 排除项（{totalExclusions} 项）
              </summary>
              <div className="mt-3 grid grid-cols-1 md:grid-cols-2 gap-3">
                <div className="space-y-1.5">
                  <div className="text-[11px] font-semibold text-[var(--text-muted)]">
                    路径排除 ({status.exclusionPaths.length})
                  </div>
                  {status.exclusionPaths.length === 0 ? (
                    <div className="text-[11px] text-[var(--text-muted)]">（无）</div>
                  ) : (
                    <ul className="space-y-1 m-0 p-0 list-none">
                      {status.exclusionPaths.map((p) => (
                        <li
                          key={p}
                          className="flex items-center justify-between gap-2 px-2 py-1 rounded bg-[var(--bg-surface)] border border-[var(--border-subtle)] font-mono-tech text-[11px]"
                        >
                          <span className="truncate" title={p}>
                            {p}
                          </span>
                          <Button
                            variant="ghost"
                            size="xs"
                            disabled={!canWrite || Boolean(busyKey)}
                            onClick={() => void handleRemove("path", p)}
                          >
                            撤销
                          </Button>
                        </li>
                      ))}
                    </ul>
                  )}
                </div>

                <div className="space-y-1.5">
                  <div className="text-[11px] font-semibold text-[var(--text-muted)]">
                    进程排除 ({status.exclusionProcesses.length})
                  </div>
                  {status.exclusionProcesses.length === 0 ? (
                    <div className="text-[11px] text-[var(--text-muted)]">（无）</div>
                  ) : (
                    <ul className="space-y-1 m-0 p-0 list-none">
                      {status.exclusionProcesses.map((proc) => (
                        <li
                          key={proc}
                          className="flex items-center justify-between gap-2 px-2 py-1 rounded bg-[var(--bg-surface)] border border-[var(--border-subtle)] font-mono-tech text-[11px]"
                        >
                          <span className="truncate" title={proc}>
                            {proc}
                          </span>
                          <Button
                            variant="ghost"
                            size="xs"
                            disabled={!canWrite || Boolean(busyKey)}
                            onClick={() => void handleRemove("process", proc)}
                          >
                            撤销
                          </Button>
                        </li>
                      ))}
                    </ul>
                  )}
                </div>
              </div>
            </details>
          </div>
        )}
      </SectionCard>

      <ConfirmDialog
        open={Boolean(pendingAdd)}
        onClose={() => setPendingAdd(null)}
        onConfirm={handleConfirmAdd}
        title="风险确认：按需添加 Windows Defender 排除"
        description="添加排除后，Windows Defender 将跳过该路径或进程的实时防病毒扫描与拦截，从而降低高频小文件读写开销，但同时也会减弱该目标的实时安全防护。仅建议用于您完全信任的本地开发或构建卷；后续可随时在本面板一键撤销恢复默认防护。"
        details={
          pendingAdd
            ? [
                `排除类型：${pendingAdd.kind === "path" ? "路径排除 (path)" : "进程排除 (process)"}`,
                `目标对象：${pendingAdd.target}`,
              ]
            : undefined
        }
        confirmLabel="我了解风险，确认添加排除"
        danger={false}
      />
    </>
  );
}
