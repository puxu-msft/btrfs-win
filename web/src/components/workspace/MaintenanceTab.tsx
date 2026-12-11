import { useCallback, useEffect, useState } from "react";
import {
  Activity,
  AlertTriangle,
  CheckCircle2,
  HardDriveDownload,
  RefreshCw,
  Scale,
  Scissors,
  ShieldAlert,
  ShieldCheck,
  Square,
  Stethoscope,
  Terminal,
  Wrench,
  XCircle,
} from "lucide-react";
import type { EngineName, MaintenanceStatus, MountInfo, OpResult } from "../../api/types";
import { api } from "../../api/client";
import { getAllowedProfiles } from "../../lib/raid";
import {
  formatDuration,
  formatMountTarget,
  isEffectiveReadOnly,
} from "../../lib/format";
import type { RunActionFn } from "./VolumeWorkspace";
import {
  Badge,
  Button,
  FieldLabel,
  SectionCard,
  inputBaseCls,
} from "../ui/Primitives";
import { ConfirmDialog } from "../ui/ConfirmDialog";

interface LastOpState {
  name: string;
  meta?: string;
  result: OpResult;
}

function extractOutputSummary(output: string): string {
  const lines = output
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter(Boolean);
  if (lines.length <= 2) return "";
  return `${lines[0]} … ${lines[lines.length - 1]}`;
}

function firstNonEmptyLine(output: string): string {
  return (
    output
      .split(/\r?\n/)
      .map((l) => l.trim())
      .find(Boolean) ?? ""
  );
}

export function MaintenanceTab({
  volumeId,
  deviceCount,
  engine,
  activeMount,
  onUnmount,
  runAction,
  onReload,
}: {
  volumeId: string;
  deviceCount: number;
  engine: EngineName;
  activeMount?: MountInfo;
  onUnmount: (mount: MountInfo) => Promise<void>;
  runAction: RunActionFn;
  onReload: () => Promise<void>;
}) {
  const [busyOp, setBusyOp] = useState<string | null>(null);
  const [lastOp, setLastOp] = useState<LastOpState | null>(null);
  const [maintStatus, setMaintStatus] = useState<MaintenanceStatus | null>(null);
  const [cancelling, setCancelling] = useState(false);

  // Offline Check controls (Phase 8)
  const [checkData, setCheckData] = useState<boolean>(false);
  const [checkRepairConfirmOpen, setCheckRepairConfirmOpen] = useState(false);

  // Balance controls
  const allowedProfiles = getAllowedProfiles(Math.max(1, deviceCount));
  const [dconvert, setDconvert] = useState<string>("");
  const [mconvert, setMconvert] = useState<string>("");
  const [useDusage, setUseDusage] = useState<boolean>(true);
  const [dusage, setDusage] = useState<number>(50);

  // Confirmations
  const [repairConfirmOpen, setRepairConfirmOpen] = useState(false);
  const [unmounting, setUnmounting] = useState(false);

  const refreshMaintStatus = useCallback(async () => {
    if (!activeMount) {
      setMaintStatus(null);
      return;
    }
    try {
      const st = await api.getMaintenanceStatus(volumeId);
      setMaintStatus(st);
    } catch {
      // keep previous snapshot on transient errors
    }
  }, [activeMount, volumeId]);

  useEffect(() => {
    if (!activeMount) {
      setMaintStatus(null);
      return;
    }
    void refreshMaintStatus();
  }, [activeMount, refreshMaintStatus]);

  useEffect(() => {
    if (!activeMount) return;
    if (maintStatus?.state !== "running" && !busyOp) return;
    const timer = window.setInterval(() => {
      void refreshMaintStatus();
    }, 1000);
    return () => window.clearInterval(timer);
  }, [activeMount, maintStatus?.state, busyOp, refreshMaintStatus]);

  async function handleCancelMaintenance() {
    setCancelling(true);
    try {
      await runAction("取消在线维护", async () => {
        const st = await api.cancelMaintenance(volumeId, maintStatus?.type || undefined);
        setMaintStatus(st);
        return {
          tone: "warn",
          title: "已发送取消请求",
          detail: `任务 ${st.taskId ?? st.type ?? ""} 正在安全中止当前维护`,
        };
      });
    } finally {
      setCancelling(false);
    }
  }

  async function execOp(
    opKey: string,
    label: string,
    fn: () => Promise<OpResult>,
    meta?: string,
  ) {
    setBusyOp(opKey);
    try {
      const ok = await runAction(label, async () => {
        const res = await fn();
        setLastOp({ name: label, meta, result: res });
        if (res.maintenance) {
          setMaintStatus(res.maintenance);
        }
        const dur = formatDuration(res.durationMs);
        if (res.ok) {
          return {
            tone: "ok",
            title: label,
            detail: `${label}${res.online ? "（在线）" : ""}通过 (${dur})`,
          };
        }
        const isReadOnlyDiag =
          opKey === "check-ro" || opKey === "scrub-ro" || opKey === "verify";
        const snippet = firstNonEmptyLine(res.output || "");
        return {
          tone: isReadOnlyDiag ? "warn" : "error",
          title: isReadOnlyDiag ? `${label}发现异常` : `${label}未通过 / 失败`,
          detail: `${snippet || "检测到校验或一致性问题，请查看详细输出"} (${dur})`,
        };
      });
      if (ok) await onReload();
      if (activeMount) await refreshMaintStatus();
    } finally {
      setBusyOp(null);
    }
  }

  async function handleUnmountAndRun(
    opKey: string,
    label: string,
    fn: () => Promise<OpResult>,
    meta?: string,
  ) {
    if (activeMount) {
      setUnmounting(true);
      try {
        await onUnmount(activeMount);
      } finally {
        setUnmounting(false);
      }
    }
    await execOp(opKey, label, fn, meta);
  }

  const mountTargetText = activeMount ? formatMountTarget(activeMount) : "";
  const summaryLine = lastOp ? extractOutputSummary(lastOp.result.output || "") : "";

  return (
    <div className="space-y-5 animate-panel-reveal">
      {activeMount && (
        <div className="rounded-lg border border-[var(--status-warn)]/40 bg-[var(--status-warn-soft)] p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3">
          <div className="flex items-start gap-2.5">
            <AlertTriangle className="w-4 h-4 text-[var(--status-warn)] shrink-0 mt-0.5" />
            <div className="text-xs leading-relaxed">
              <div className="font-semibold text-[var(--text-primary)]">
                当前卷正处于{" "}
                {activeMount.readOnlyForced
                  ? "强制只读（自动降级）"
                  : isEffectiveReadOnly(activeMount)
                    ? "只读 (RO)"
                    : "读写 (RW)"}{" "}
                挂载状态（
                <span className="font-mono-tech">{mountTargetText}</span>）
              </div>
              {activeMount.readOnlyForced && activeMount.readOnlyReason && (
                <div className="text-[var(--status-warn)] mt-0.5">
                  降级原因：{activeMount.readOnlyReason}
                </div>
              )}
              <div className="text-[var(--text-secondary)] mt-0.5">
                {isEffectiveReadOnly(activeMount)
                  ? "只读挂载期间可在线执行只读 Scrub；带写入/修复语义的操作（Scrub 修复 / Balance / Discard / Offline Check 修复）会被只读防护拦截，需以读写模式挂载或先卸载后执行。"
                  : "Scrub / Balance / Discard 支持直接通过控制管道对当前已挂载卷在线执行（无需卸载）；仅 Offline Check 修复等离线操作需要独占卸载访问。"}
              </div>
            </div>
          </div>
          <Button
            variant="warning"
            size="sm"
            loading={unmounting}
            icon={<HardDriveDownload className="w-3.5 h-3.5" />}
            onClick={async () => {
              setUnmounting(true);
              try {
                await onUnmount(activeMount);
              } finally {
                setUnmounting(false);
              }
            }}
            className="shrink-0"
          >
            安全卸载 {mountTargetText}
          </Button>
        </div>
      )}

      {activeMount && maintStatus && maintStatus.state !== "idle" && (
        <SectionCard
          title="在线维护任务状态"
          subtitle={`通过控制管道实时跟踪（${mountTargetText}）`}
          icon={<Activity className="w-4 h-4" />}
          actions={
            <div className="flex items-center gap-1.5">
              <Badge
                tone={
                  maintStatus.state === "running"
                    ? "accent"
                    : maintStatus.state === "completed"
                      ? "ok"
                      : maintStatus.state === "cancelled"
                        ? "warn"
                        : "danger"
                }
                className="font-mono-tech"
              >
                {maintStatus.type ? `${maintStatus.type} · ` : ""}
                {maintStatus.state}
                {maintStatus.state === "running" ? ` (${maintStatus.progressPct}%)` : ""}
              </Badge>
              <Button
                variant="secondary"
                size="sm"
                icon={<RefreshCw className="w-3 h-3" />}
                onClick={() => void refreshMaintStatus()}
              >
                刷新
              </Button>
              {maintStatus.state === "running" && (
                <Button
                  variant="danger"
                  size="sm"
                  loading={cancelling}
                  icon={<Square className="w-3 h-3" />}
                  onClick={() => void handleCancelMaintenance()}
                >
                  取消维护
                </Button>
              )}
            </div>
          }
        >
          <div className="space-y-2 text-xs">
            {maintStatus.state === "running" && (
              <div className="w-full h-2 rounded-full bg-[var(--bg-canvas)] overflow-hidden border border-[var(--border-subtle)]">
                <div
                  className="h-full bg-[var(--accent-primary)] transition-all duration-300"
                  style={{ width: `${Math.min(100, Math.max(4, maintStatus.progressPct))}%` }}
                />
              </div>
            )}
            <div className="flex flex-wrap gap-3 font-mono-tech text-[11px] text-[var(--text-secondary)]">
              {maintStatus.taskId && <span>task={maintStatus.taskId}</span>}
              <span>
                chunks={maintStatus.totalChunks - maintStatus.chunksLeft}/{maintStatus.totalChunks}
              </span>
              <span>耗时 {formatDuration(maintStatus.durationMs)}</span>
              {maintStatus.cancelRequested && (
                <span className="text-[var(--status-warn)]">已请求取消</span>
              )}
            </div>
            {maintStatus.summary && (
              <div className="font-mono-tech text-[11px] text-[var(--text-primary)] break-all">
                {maintStatus.summary}
              </div>
            )}
            {maintStatus.error && (
              <div className="font-mono-tech text-[11px] text-[var(--status-danger)] break-all">
                {maintStatus.error}
              </div>
            )}
          </div>
        </SectionCard>
      )}

      <div className="grid grid-cols-1 lg:grid-cols-2 gap-5">
        {/* Phase 8 Offline Deep Check & Light Repair Card */}
        <SectionCard
          title="深度体检与轻量修复（Offline Check）"
          subtitle="纯 Windows 离线遍历 Superblock、Chunk/Extent/FS/Root 树，支持全盘数据扇区校验 (-data) 与轻量修复 (-repair)"
          icon={<Stethoscope className="w-4 h-4" />}
          className="lg:col-span-2"
        >
          <div className="space-y-3.5 text-xs text-[var(--text-secondary)]">
            <p className="leading-relaxed">
              相比常规 Verify，Offline Check 执行完整的树交叉引用与磁盘结构深度诊断；开启 <code className="font-mono-tech text-[var(--text-primary)]">-data</code> 后额外逐扇区核对全部数据块校验和，发现可安全自愈的元数据问题时可通过 <code className="font-mono-tech text-[var(--text-primary)]">-repair</code> 执行轻量离线修复。
            </p>

            <label className="flex items-center gap-2.5 p-2.5 rounded-md surface-well cursor-pointer">
              <input
                type="checkbox"
                checked={checkData}
                onChange={(e) => setCheckData(e.target.checked)}
                className="accent-sky-500"
              />
              <div>
                <div className="font-medium text-[var(--text-primary)]">
                  校验全盘数据扇区（<code className="font-mono-tech">-data</code>）
                </div>
                <div className="text-[11px] text-[var(--text-muted)]">
                  除全部元数据 B-Tree 外，额外逐块校验所有文件数据的 Checksum（大卷耗时较长）
                </div>
              </div>
            </label>

            <div className="flex flex-wrap gap-2">
              <Button
                variant="primary"
                size="sm"
                loading={busyOp === "check-ro"}
                icon={<Stethoscope className="w-3.5 h-3.5" />}
                onClick={() =>
                  void execOp(
                    "check-ro",
                    "只读深度体检 (Offline Check)",
                    () =>
                      api.runCheck(volumeId, {
                        repair: false,
                        data: checkData,
                        engine,
                      }),
                    checkData ? "只读 · 含数据扇区 (-data)" : "只读 · 元数据树",
                  )
                }
              >
                只读深度体检
              </Button>
              <Button
                variant="warning"
                size="sm"
                loading={busyOp === "check-repair"}
                icon={<Wrench className="w-3.5 h-3.5" />}
                onClick={() => setCheckRepairConfirmOpen(true)}
              >
                体检并轻量修复 (-repair)
              </Button>
              {activeMount && (
                <Button
                  variant="secondary"
                  size="sm"
                  loading={busyOp === "check-ro" || unmounting}
                  icon={<HardDriveDownload className="w-3.5 h-3.5" />}
                  onClick={() =>
                    void handleUnmountAndRun(
                      "check-ro",
                      "只读深度体检 (Offline Check)",
                      () =>
                        api.runCheck(volumeId, {
                          repair: false,
                          data: checkData,
                          engine,
                        }),
                      checkData ? "只读 · 含数据扇区 (-data)" : "只读 · 元数据树",
                    )
                  }
                >
                  卸载并深度体检
                </Button>
              )}
            </div>
          </div>
        </SectionCard>

        {/* Verify Card */}
        <SectionCard
          title="Verify 一致性体检"
          subtitle="离线遍历校验 Superblock、Chunk/Extent/FS B-Tree 节点与元数据校验和"
          icon={<ShieldCheck className="w-4 h-4" />}
        >
          <div className="space-y-3 text-xs text-[var(--text-secondary)]">
            <p className="leading-relaxed">
              不修改磁盘数据，对 Btrfs 全部树根与关键结构进行结构化一致性验证，适合格式化后验收或异常关机后排障。
            </p>
            <div className="flex flex-wrap gap-2">
              <Button
                variant="primary"
                size="sm"
                loading={busyOp === "verify"}
                icon={<ShieldCheck className="w-3.5 h-3.5" />}
                onClick={() =>
                  void execOp("verify", "Verify 一致性体检", () =>
                    api.runVerify(volumeId, { engine }),
                  )
                }
              >
                执行 Verify 体检
              </Button>
            </div>
          </div>
        </SectionCard>

        {/* Scrub & Repair Card */}
        <SectionCard
          title="Scrub 校验和扫描与坏块自愈"
          subtitle="逐块核对数据/元数据 Checksum；RAID1/RAID1C3/RAID1C4/DUP 模式下自动用完好副本覆写修复"
          icon={<ShieldAlert className="w-4 h-4" />}
          actions={activeMount ? <Badge tone="accent">在线支持</Badge> : undefined}
        >
          <div className="space-y-3 text-xs text-[var(--text-secondary)]">
            <p className="leading-relaxed">
              只读体检用于发现静默位翻转（Bit-rot）；自愈修复会从镜像副本恢复损坏的扇区并回写磁盘。
            </p>
            <div className="flex flex-wrap gap-2">
              <Button
                variant="secondary"
                size="sm"
                loading={busyOp === "scrub-ro"}
                icon={<ShieldCheck className="w-3.5 h-3.5" />}
                onClick={() =>
                  void execOp("scrub-ro", "Scrub 只读体检", () =>
                    api.runScrub(volumeId, { repair: false, engine }),
                  )
                }
              >
                Scrub 只读体检
              </Button>
              <Button
                variant="warning"
                size="sm"
                loading={busyOp === "scrub-repair"}
                icon={<Wrench className="w-3.5 h-3.5" />}
                onClick={() => setRepairConfirmOpen(true)}
              >
                Scrub 自愈修复 (-repair)
              </Button>
            </div>
          </div>
        </SectionCard>

        {/* Balance Card */}
        <SectionCard
          title="Balance Chunk 重整与 Profile 转换"
          subtitle="回收低利用率稀疏 Chunk，或将 Data / Metadata 在线转换为新的 RAID Profile"
          icon={<Scale className="w-4 h-4" />}
          actions={
            activeMount && !isEffectiveReadOnly(activeMount) ? (
              <Badge tone="accent">在线支持</Badge>
            ) : undefined
          }
        >
          <div className="space-y-4 text-xs">
            <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
              <FieldLabel label="Data Profile 转换 (-dconvert)" hint={`当前 ${deviceCount} 盘`}>
                <select
                  className={`${inputBaseCls} font-mono-tech`}
                  value={dconvert}
                  onChange={(e) => setDconvert(e.target.value)}
                >
                  <option value="">（保持当前不变）</option>
                  {allowedProfiles.map((p) => (
                    <option key={p.id} value={p.id}>
                      {p.label} ({p.faultSummary})
                    </option>
                  ))}
                </select>
              </FieldLabel>

              <FieldLabel label="Metadata Profile 转换 (-mconvert)">
                <select
                  className={`${inputBaseCls} font-mono-tech`}
                  value={mconvert}
                  onChange={(e) => setMconvert(e.target.value)}
                >
                  <option value="">（保持当前不变）</option>
                  {allowedProfiles.map((p) => (
                    <option key={p.id} value={p.id}>
                      {p.label} ({p.faultSummary})
                    </option>
                  ))}
                </select>
              </FieldLabel>
            </div>

            <div className="p-3 rounded-lg surface-well space-y-2.5">
              <div className="flex items-center justify-between gap-2">
                <label className="inline-flex items-center gap-2 cursor-pointer text-[var(--text-primary)] font-medium">
                  <input
                    type="checkbox"
                    checked={useDusage}
                    onChange={(e) => setUseDusage(e.target.checked)}
                    className="accent-sky-500"
                  />
                  <span>启用 `-dusage` 利用率阈值过滤</span>
                </label>
                <span className="font-mono-tech font-semibold text-[var(--accent-primary)]">
                  {useDusage ? `≤ ${dusage}%` : "全量重整"}
                </span>
              </div>

              {useDusage && (
                <>
                  <input
                    type="range"
                    min={0}
                    max={100}
                    step={5}
                    value={dusage}
                    onChange={(e) => setDusage(Number(e.target.value))}
                    className="w-full accent-sky-500 cursor-pointer"
                  />
                  <div className="flex items-center justify-between text-[11px] font-mono-tech text-[var(--text-muted)]">
                    <span>0% (空 Chunk)</span>
                    <div className="flex gap-1">
                      {[10, 25, 50, 75, 100].map((v) => (
                        <button
                          key={v}
                          type="button"
                          onClick={() => setDusage(v)}
                          className={`px-1.5 py-0.5 rounded cursor-pointer ${
                            dusage === v
                              ? "bg-[var(--accent-soft)] text-[var(--accent-primary)]"
                              : "hover:bg-[var(--bg-hover)]"
                          }`}
                        >
                          {v}%
                        </button>
                      ))}
                    </div>
                  </div>
                </>
              )}
            </div>

            <div className="flex flex-wrap gap-2">
              <Button
                variant="primary"
                size="sm"
                loading={busyOp === "balance"}
                icon={<Scale className="w-3.5 h-3.5" />}
                onClick={() =>
                  void execOp("balance", "Balance 重整", () =>
                    api.runBalance(volumeId, {
                      dconvert: dconvert || undefined,
                      mconvert: mconvert || undefined,
                      dusage: useDusage ? dusage : undefined,
                      engine,
                    }),
                  )
                }
              >
                执行 Balance
              </Button>
              {activeMount && (
                <Button
                  variant="warning"
                  size="sm"
                  loading={busyOp === "balance" || unmounting}
                  icon={<HardDriveDownload className="w-3.5 h-3.5" />}
                  onClick={() =>
                    void handleUnmountAndRun("balance", "Balance 重整", () =>
                      api.runBalance(volumeId, {
                        dconvert: dconvert || undefined,
                        mconvert: mconvert || undefined,
                        dusage: useDusage ? dusage : undefined,
                        engine,
                      }),
                    )
                  }
                >
                  卸载并执行 Balance
                </Button>
              )}
            </div>
          </div>
        </SectionCard>

        {/* Discard / TRIM Card */}
        <SectionCard
          title="Discard / TRIM 空闲空间回收"
          subtitle="向底层 SSD / VHDX / 稀疏镜像发送打洞与 TRIM 指令释放未分配块"
          icon={<Scissors className="w-4 h-4" />}
          actions={
            activeMount && !isEffectiveReadOnly(activeMount) ? (
              <Badge tone="accent">在线支持</Badge>
            ) : undefined
          }
        >
          <div className="space-y-3 text-xs text-[var(--text-secondary)]">
            <p className="leading-relaxed">
              配合 Balance 回收未使用的 Chunk 后，执行 Discard 可显著缩减宿主机上稀疏 `.img` 或动态 `.vhdx` 的实际磁盘占用，并提升 SSD 垃圾回收效率。
            </p>
            <div className="flex flex-wrap gap-2">
              <Button
                variant="secondary"
                size="sm"
                loading={busyOp === "discard"}
                icon={<Scissors className="w-3.5 h-3.5" />}
                onClick={() =>
                  void execOp("discard", "Discard / TRIM 回收", () =>
                    api.runDiscard(volumeId, { engine }),
                  )
                }
              >
                执行 Discard / TRIM
              </Button>
              {activeMount && (
                <Button
                  variant="warning"
                  size="sm"
                  loading={busyOp === "discard" || unmounting}
                  icon={<HardDriveDownload className="w-3.5 h-3.5" />}
                  onClick={() =>
                    void handleUnmountAndRun("discard", "Discard / TRIM 回收", () =>
                      api.runDiscard(volumeId, { engine }),
                    )
                  }
                >
                  卸载并执行 Discard
                </Button>
              )}
            </div>
          </div>
        </SectionCard>
      </div>

      {/* Latest Maintenance Command Output */}
      {lastOp && (
        <SectionCard
          title={`最近维护输出 — ${lastOp.name}`}
          subtitle={
            lastOp.meta
              ? `${lastOp.meta} · 耗时 ${formatDuration(lastOp.result.durationMs)}`
              : `耗时 ${formatDuration(lastOp.result.durationMs)}`
          }
          icon={<Terminal className="w-4 h-4" />}
          actions={
            <div className="flex flex-wrap items-center gap-1.5">
              {lastOp.result.online && (
                <Badge tone="accent">在线执行</Badge>
              )}
              {typeof lastOp.result.errors === "number" && (
                <Badge tone={lastOp.result.errors > 0 ? "danger" : "neutral"} className="font-mono-tech">
                  errors={lastOp.result.errors}
                </Badge>
              )}
              {typeof lastOp.result.repaired === "number" && lastOp.result.repaired > 0 && (
                <Badge tone="accent" className="font-mono-tech">
                  repaired={lastOp.result.repaired}
                </Badge>
              )}
              {typeof lastOp.result.remaining === "number" && lastOp.result.remaining > 0 && (
                <Badge tone="danger" className="font-mono-tech">
                  remaining={lastOp.result.remaining}
                </Badge>
              )}
              <Badge tone={lastOp.result.ok ? "ok" : "danger"}>
                {lastOp.result.ok ? (
                  <>
                    <CheckCircle2 className="w-3 h-3" />
                    通过
                  </>
                ) : (
                  <>
                    <XCircle className="w-3 h-3" />
                    发现异常 / 未通过
                  </>
                )}
              </Badge>
            </div>
          }
        >
          <div className="space-y-2.5">
            {summaryLine && (
              <div className="px-3 py-2 rounded-md surface-well text-xs font-mono-tech text-[var(--text-primary)] truncate" title={summaryLine}>
                摘要：{summaryLine}
              </div>
            )}
            <pre className="rounded-lg bg-[var(--bg-canvas)] border border-[var(--border-subtle)] p-3.5 text-xs font-mono-tech text-[var(--text-secondary)] max-h-80 overflow-auto whitespace-pre-wrap break-all leading-relaxed m-0">
              {lastOp.result.output || "(命令完成，无额外标准输出)"}
            </pre>
          </div>
        </SectionCard>
      )}

      <ConfirmDialog
        open={checkRepairConfirmOpen}
        onClose={() => setCheckRepairConfirmOpen(false)}
        onConfirm={async () => {
          await execOp(
            "check-repair",
            "体检并轻量修复 (Offline Check -repair)",
            () =>
              api.runCheck(volumeId, {
                repair: true,
                data: checkData,
                engine,
              }),
            checkData ? "修复模式 · 含数据扇区 (-data)" : "修复模式 · 元数据树",
          );
        }}
        title="确认执行离线深度体检并轻量修复 (-repair)"
        description="离线轻量修复会直接写回磁盘以修正可安全恢复的元数据/超级块镜像或结构计数偏差。建议先运行只读深度体检或备份重要镜像后再继续；若卷当前已挂载，触发冲突后可一键卸载并重试。"
        details={[
          `修复模式：check -repair${checkData ? " -data" : ""}`,
          `执行引擎：${engine}`,
        ]}
        confirmLabel="确认执行离线轻量修复"
        danger={false}
      />

      <ConfirmDialog
        open={repairConfirmOpen}
        onClose={() => setRepairConfirmOpen(false)}
        onConfirm={async () => {
          await execOp("scrub-repair", "Scrub 坏块自愈修复", () =>
            api.runScrub(volumeId, { repair: true, engine }),
          );
        }}
        title="确认执行 Scrub 坏块自愈修复 (-repair)"
        description="Scrub 修复模式会遍历所有数据与元数据副本，并用校验和完好的镜像直接覆盖损坏块。如果卷处于 RW 挂载状态，可按提示卸载后执行。"
        confirmLabel="开始自愈修复"
        danger={false}
      />
    </div>
  );
}
