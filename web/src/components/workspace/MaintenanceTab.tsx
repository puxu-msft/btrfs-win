import { useState } from "react";
import {
  AlertTriangle,
  CheckCircle2,
  HardDriveDownload,
  Scale,
  Scissors,
  ShieldAlert,
  ShieldCheck,
  Terminal,
  Wrench,
  XCircle,
} from "lucide-react";
import type { EngineName, MountInfo, OpResult } from "../../api/types";
import { api } from "../../api/client";
import { getAllowedProfiles } from "../../lib/raid";
import { formatDuration } from "../../lib/format";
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
  result: OpResult;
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
  runAction: (
    actionLabel: string,
    fn: () => Promise<string | void>,
  ) => Promise<boolean>;
  onReload: () => Promise<void>;
}) {
  const [busyOp, setBusyOp] = useState<string | null>(null);
  const [lastOp, setLastOp] = useState<LastOpState | null>(null);

  // Balance controls
  const allowedProfiles = getAllowedProfiles(Math.max(1, deviceCount));
  const [dconvert, setDconvert] = useState<string>("");
  const [mconvert, setMconvert] = useState<string>("");
  const [useDusage, setUseDusage] = useState<boolean>(true);
  const [dusage, setDusage] = useState<number>(50);

  // Confirmations
  const [repairConfirmOpen, setRepairConfirmOpen] = useState(false);
  const [unmounting, setUnmounting] = useState(false);

  async function execOp(opKey: string, label: string, fn: () => Promise<OpResult>) {
    setBusyOp(opKey);
    try {
      const ok = await runAction(label, async () => {
        const res = await fn();
        setLastOp({ name: label, result: res });
        return `${label}${res.ok ? "完成" : "失败"} (${formatDuration(res.durationMs)})`;
      });
      if (ok) await onReload();
    } finally {
      setBusyOp(null);
    }
  }

  async function handleUnmountAndRun(
    opKey: string,
    label: string,
    fn: () => Promise<OpResult>,
  ) {
    if (activeMount) {
      setUnmounting(true);
      try {
        await onUnmount(activeMount);
      } finally {
        setUnmounting(false);
      }
    }
    await execOp(opKey, label, fn);
  }

  return (
    <div className="space-y-5 animate-panel-reveal">
      {activeMount && (
        <div className="rounded-lg border border-[var(--status-warn)]/40 bg-[var(--status-warn-soft)] p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3">
          <div className="flex items-start gap-2.5">
            <AlertTriangle className="w-4 h-4 text-[var(--status-warn)] shrink-0 mt-0.5" />
            <div className="text-xs leading-relaxed">
              <div className="font-semibold text-[var(--text-primary)]">
                当前卷正处于 {activeMount.readOnly ? "只读 (RO)" : "读写 (RW)"} 挂载状态（
                <span className="font-mono-tech">{activeMount.mountPoint}</span>）
              </div>
              <div className="text-[var(--text-secondary)] mt-0.5">
                {activeMount.readOnly
                  ? "写入类维护操作（Scrub 修复 / Balance / Discard）需要离线独占访问；如触发 HTTP 409 冲突保护可一键卸载并重试。"
                  : "读写挂载期间执行离线写维护（Scrub 修复 / Balance / Discard）会被控制面拦截（HTTP 409 VOLUME_MOUNTED）。建议先安全卸载，或点击操作后通过弹窗一键卸载并执行。"}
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
            安全卸载 {activeMount.mountPoint}
          </Button>
        </div>
      )}

      <div className="grid grid-cols-1 lg:grid-cols-2 gap-5">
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
          subtitle={`耗时 ${formatDuration(lastOp.result.durationMs)}`}
          icon={<Terminal className="w-4 h-4" />}
          actions={
            <Badge tone={lastOp.result.ok ? "ok" : "danger"}>
              {lastOp.result.ok ? (
                <>
                  <CheckCircle2 className="w-3 h-3" />
                  成功
                </>
              ) : (
                <>
                  <XCircle className="w-3 h-3" />
                  异常
                </>
              )}
            </Badge>
          }
        >
          <pre className="rounded-lg bg-[var(--bg-canvas)] border border-[var(--border-subtle)] p-3.5 text-xs font-mono-tech text-[var(--text-secondary)] max-h-80 overflow-auto whitespace-pre-wrap break-all leading-relaxed m-0">
            {lastOp.result.output || "(命令完成，无额外标准输出)"}
          </pre>
        </SectionCard>
      )}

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
