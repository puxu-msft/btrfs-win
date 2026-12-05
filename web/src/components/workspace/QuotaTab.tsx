import { useEffect, useState } from "react";
import { Gauge, Pencil, Power, RefreshCw } from "lucide-react";
import type { EngineName, QuotaGroup, QuotaInfo, SubvolumeInfo } from "../../api/types";
import { api } from "../../api/client";
import { formatBytes, parseSizeInputToBytes, percent } from "../../lib/format";
import {
  Badge,
  Button,
  CapacityBar,
  FieldLabel,
  Modal,
  SectionCard,
  inputBaseCls,
} from "../ui/Primitives";

export function QuotaTab({
  volumeId,
  engine,
  subvols,
  initialQuota,
  runAction,
}: {
  volumeId: string;
  engine: EngineName;
  subvols: SubvolumeInfo[];
  initialQuota?: QuotaInfo;
  runAction: (
    actionLabel: string,
    fn: () => Promise<string | void>,
  ) => Promise<boolean>;
}) {
  const [quota, setQuota] = useState<QuotaInfo | null>(initialQuota ?? null);
  const [loading, setLoading] = useState(false);
  const [enabling, setEnabling] = useState(false);

  const [editOpen, setEditOpen] = useState(false);
  const [editPath, setEditPath] = useState("");
  const [refAmount, setRefAmount] = useState<number>(1);
  const [refUnit, setRefUnit] = useState<"MiB" | "GiB" | "TiB">("GiB");
  const [unlimitedRef, setUnlimitedRef] = useState(false);
  const [exclAmount, setExclAmount] = useState<number>(0);
  const [exclUnit, setExclUnit] = useState<"MiB" | "GiB" | "TiB">("GiB");
  const [useExcl, setUseExcl] = useState(false);
  const [saving, setSaving] = useState(false);

  async function loadQuota() {
    setLoading(true);
    try {
      const q = await api.getQuota(volumeId, engine);
      setQuota(q);
    } catch {
      // keep existing state if backend returns error while uninitialized
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    void loadQuota();
  }, [volumeId, engine]);

  async function handleEnableSquota() {
    setEnabling(true);
    try {
      const ok = await runAction("启用 Simple Quota (squota)", async () => {
        await api.enableQuota(volumeId, { simple: true, engine });
        return "已启用 Simple Quota (squota)";
      });
      if (ok) await loadQuota();
    } finally {
      setEnabling(false);
    }
  }

  function openEditModal(group?: QuotaGroup) {
    const targetPath = group?.path || subvols[0]?.path || "/";
    setEditPath(targetPath);
    if (group && group.maxReferenced > 0) {
      setUnlimitedRef(false);
      if (group.maxReferenced >= 1024 ** 3) {
        setRefAmount(Number((group.maxReferenced / 1024 ** 3).toFixed(2)));
        setRefUnit("GiB");
      } else {
        setRefAmount(Math.max(1, Math.round(group.maxReferenced / 1024 ** 2)));
        setRefUnit("MiB");
      }
    } else {
      setUnlimitedRef(false);
      setRefAmount(2);
      setRefUnit("GiB");
    }
    if (group && group.maxExclusive > 0) {
      setUseExcl(true);
      setExclAmount(Number((group.maxExclusive / 1024 ** 3).toFixed(2)));
      setExclUnit("GiB");
    } else {
      setUseExcl(false);
      setExclAmount(1);
      setExclUnit("GiB");
    }
    setEditOpen(true);
  }

  async function handleSaveLimit() {
    if (!editPath.trim()) return;
    setSaving(true);
    try {
      const maxReferenced = unlimitedRef ? 0 : parseSizeInputToBytes(refAmount, refUnit);
      const maxExclusive = useExcl ? parseSizeInputToBytes(exclAmount, exclUnit) : undefined;
      const ok = await runAction(`设置子卷配额 ${editPath.trim()}`, async () => {
        await api.setQuotaLimit(volumeId, {
          subvolPath: editPath.trim(),
          maxReferenced,
          maxExclusive,
          engine,
        });
        return `已更新 ${editPath.trim()} 的配额上限`;
      });
      if (ok) {
        setEditOpen(false);
        await loadQuota();
      }
    } finally {
      setSaving(false);
    }
  }

  const enabled = quota?.enabled ?? false;
  const groups = quota?.groups ?? [];

  return (
    <div className="space-y-5 animate-panel-reveal">
      <SectionCard
        title="Quotas / Simple Quota (`squota`)"
        subtitle="按子卷实时统计 referenced（总引用）与 exclusive（独占）空间，并配置软硬容量上限"
        icon={<Gauge className="w-4 h-4" />}
        actions={
          <div className="flex items-center gap-1.5">
            {!enabled && (
              <Button
                variant="primary"
                size="xs"
                loading={enabling}
                icon={<Power className="w-3.5 h-3.5" />}
                onClick={() => void handleEnableSquota()}
              >
                一键启用 squota
              </Button>
            )}
            {enabled && (
              <Button
                variant="primary"
                size="xs"
                icon={<Pencil className="w-3.5 h-3.5" />}
                onClick={() => openEditModal()}
              >
                配置子卷上限
              </Button>
            )}
            <Button
              variant="ghost"
              size="xs"
              loading={loading}
              onClick={() => void loadQuota()}
              aria-label="刷新配额"
            >
              {!loading && <RefreshCw className="w-3.5 h-3.5" />}
            </Button>
          </div>
        }
      >
        <div className="space-y-4">
          <div className="flex flex-wrap items-center gap-3 p-3 rounded-lg surface-well text-xs">
            <span className="text-[var(--text-muted)]">配额引擎状态：</span>
            <Badge tone={enabled ? "ok" : "neutral"}>
              {enabled ? "已启用" : "未启用"}
            </Badge>
            <span className="text-[var(--text-muted)]">记账模式：</span>
            <span className="font-mono-tech font-semibold text-[var(--text-primary)]">
              {quota?.mode || (enabled ? "squota" : "disabled")}
            </span>
          </div>

          {!enabled ? (
            <div className="py-8 text-center space-y-3">
              <Gauge className="w-8 h-8 mx-auto text-[var(--text-muted)] opacity-45" />
              <div className="text-sm text-[var(--text-secondary)]">
                当前卷尚未启用配额记账
              </div>
              <p className="text-xs text-[var(--text-muted)] max-w-md mx-auto">
                推荐使用现代 Btrfs Simple Quota (`squota`)，在极低写入开销下为每个子卷提供精确容量追踪与上限控制。
              </p>
              <Button
                variant="primary"
                size="sm"
                loading={enabling}
                icon={<Power className="w-3.5 h-3.5" />}
                onClick={() => void handleEnableSquota()}
              >
                立即启用 Simple Quota (`squota`)
              </Button>
            </div>
          ) : groups.length === 0 ? (
            <div className="py-6 text-center text-xs text-[var(--text-muted)]">
              已启用配额，当前尚未报告 qgroup 条目。
            </div>
          ) : (
            <div className="space-y-3">
              {groups.map((g) => {
                const refPct =
                  g.maxReferenced > 0 ? percent(g.referenced, g.maxReferenced) : 0;
                const exclPct =
                  g.maxExclusive > 0 ? percent(g.exclusive, g.maxExclusive) : 0;
                return (
                  <div
                    key={g.qgroupid}
                    className="rounded-lg surface-elevated p-4 space-y-3"
                  >
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <div className="flex items-center gap-2 font-mono-tech">
                        <Badge tone="accent">{g.qgroupid}</Badge>
                        <span className="text-sm font-semibold text-[var(--text-primary)]">
                          {g.path || "(未映射路径)"}
                        </span>
                      </div>
                      <Button
                        variant="secondary"
                        size="xs"
                        icon={<Pencil className="w-3 h-3" />}
                        onClick={() => openEditModal(g)}
                      >
                        编辑上限
                      </Button>
                    </div>

                    <div className="grid grid-cols-1 md:grid-cols-2 gap-4 text-xs">
                      <div className="space-y-1.5">
                        <div className="flex items-center justify-between font-mono-tech">
                          <span className="text-[var(--text-muted)]">Referenced（总引用）</span>
                          <span className="text-[var(--text-primary)]">
                            {formatBytes(g.referenced)} /{" "}
                            {g.maxReferenced > 0
                              ? `${formatBytes(g.maxReferenced)} (${refPct.toFixed(1)}%)`
                              : "无限制"}
                          </span>
                        </div>
                        <CapacityBar
                          used={g.referenced}
                          total={g.maxReferenced > 0 ? g.maxReferenced : Math.max(g.referenced, 1)}
                          accent={g.maxReferenced > 0 ? "auto" : "data"}
                        />
                      </div>

                      <div className="space-y-1.5">
                        <div className="flex items-center justify-between font-mono-tech">
                          <span className="text-[var(--text-muted)]">Exclusive（独占空间）</span>
                          <span className="text-[var(--text-primary)]">
                            {formatBytes(g.exclusive)} /{" "}
                            {g.maxExclusive > 0
                              ? `${formatBytes(g.maxExclusive)} (${exclPct.toFixed(1)}%)`
                              : "无限制"}
                          </span>
                        </div>
                        <CapacityBar
                          used={g.exclusive}
                          total={g.maxExclusive > 0 ? g.maxExclusive : Math.max(g.exclusive, 1)}
                          accent={g.maxExclusive > 0 ? "auto" : "meta"}
                        />
                      </div>
                    </div>
                  </div>
                );
              })}
            </div>
          )}

          {quota?.raw && (
            <details className="rounded-lg surface-well p-3 text-xs">
              <summary className="cursor-pointer font-medium text-[var(--text-secondary)]">
                查看原始配额输出
              </summary>
              <pre className="mt-2 p-2.5 rounded bg-[var(--bg-canvas)] border border-[var(--border-subtle)] font-mono-tech text-[11px] text-[var(--text-muted)] whitespace-pre-wrap break-all m-0">
                {quota.raw}
              </pre>
            </details>
          )}
        </div>
      </SectionCard>

      <Modal
        open={editOpen}
        onClose={() => setEditOpen(false)}
        title="编辑子卷配额上限"
        subtitle="限制子卷可引用的最大容量（Referenced）及可选独占容量（Exclusive）"
        footer={
          <>
            <Button variant="secondary" size="sm" onClick={() => setEditOpen(false)}>
              取消
            </Button>
            <Button
              variant="primary"
              size="sm"
              loading={saving}
              disabled={!editPath.trim()}
              onClick={() => void handleSaveLimit()}
            >
              保存配额上限
            </Button>
          </>
        }
      >
        <div className="space-y-4">
          <FieldLabel label="目标子卷路径">
            <div className="flex gap-2">
              {subvols.length > 0 && (
                <select
                  className={`${inputBaseCls} font-mono-tech w-40 shrink-0`}
                  value={subvols.some((s) => s.path === editPath) ? editPath : ""}
                  onChange={(e) => {
                    if (e.target.value) setEditPath(e.target.value);
                  }}
                >
                  <option value="">选择子卷…</option>
                  {subvols.map((s) => (
                    <option key={s.id} value={s.path}>
                      #{s.id} {s.path}
                    </option>
                  ))}
                </select>
              )}
              <input
                type="text"
                className={`${inputBaseCls} font-mono-tech`}
                value={editPath}
                onChange={(e) => setEditPath(e.target.value)}
                placeholder="例如 @work"
              />
            </div>
          </FieldLabel>

          <div className="space-y-2">
            <div className="flex items-center justify-between">
              <span className="text-xs font-medium text-[var(--text-secondary)]">
                最大引用上限 (maxReferenced)
              </span>
              <label className="inline-flex items-center gap-1.5 text-xs cursor-pointer">
                <input
                  type="checkbox"
                  checked={unlimitedRef}
                  onChange={(e) => setUnlimitedRef(e.target.checked)}
                  className="accent-sky-500"
                />
                <span>取消限制 (0)</span>
              </label>
            </div>
            {!unlimitedRef && (
              <div className="flex gap-2">
                <input
                  type="number"
                  min={1}
                  step={0.5}
                  className={`${inputBaseCls} font-mono-tech`}
                  value={refAmount}
                  onChange={(e) => setRefAmount(Math.max(0.1, Number(e.target.value) || 1))}
                />
                <select
                  className={`${inputBaseCls} font-mono-tech w-24 shrink-0`}
                  value={refUnit}
                  onChange={(e) => setRefUnit(e.target.value as "MiB" | "GiB" | "TiB")}
                >
                  <option value="MiB">MiB</option>
                  <option value="GiB">GiB</option>
                  <option value="TiB">TiB</option>
                </select>
              </div>
            )}
          </div>

          <div className="space-y-2 pt-2 border-t border-[var(--border-subtle)]">
            <label className="inline-flex items-center gap-2 text-xs text-[var(--text-primary)] cursor-pointer">
              <input
                type="checkbox"
                checked={useExcl}
                onChange={(e) => setUseExcl(e.target.checked)}
                className="accent-sky-500"
              />
              <span>同时设置独占空间上限 (maxExclusive，可选)</span>
            </label>
            {useExcl && (
              <div className="flex gap-2">
                <input
                  type="number"
                  min={1}
                  step={0.5}
                  className={`${inputBaseCls} font-mono-tech`}
                  value={exclAmount}
                  onChange={(e) => setExclAmount(Math.max(0.1, Number(e.target.value) || 1))}
                />
                <select
                  className={`${inputBaseCls} font-mono-tech w-24 shrink-0`}
                  value={exclUnit}
                  onChange={(e) => setExclUnit(e.target.value as "MiB" | "GiB" | "TiB")}
                >
                  <option value="MiB">MiB</option>
                  <option value="GiB">GiB</option>
                  <option value="TiB">TiB</option>
                </select>
              </div>
            )}
          </div>
        </div>
      </Modal>
    </div>
  );
}
