import { useState } from "react";
import {
  Camera,
  Download,
  GitBranch,
  Lock,
  Plus,
  Star,
  Trash2,
  Unlock,
  Upload,
} from "lucide-react";
import type { EngineName, SubvolumeInfo } from "../../api/types";
import { api } from "../../api/client";
import { formatBytes } from "../../lib/format";
import {
  Badge,
  Button,
  FieldLabel,
  Modal,
  SectionCard,
  inputBaseCls,
} from "../ui/Primitives";
import { ConfirmDialog } from "../ui/ConfirmDialog";

export function SubvolsTab({
  volumeId,
  engine,
  subvols,
  defaultSubvolId,
  runAction,
  onReload,
}: {
  volumeId: string;
  engine: EngineName;
  subvols: SubvolumeInfo[];
  defaultSubvolId: number;
  runAction: (
    actionLabel: string,
    fn: () => Promise<string | void>,
  ) => Promise<boolean>;
  onReload: () => Promise<void>;
}) {
  // Modals state
  const [createOpen, setCreateOpen] = useState(false);
  const [newSubvolPath, setNewSubvolPath] = useState("");

  const [snapSource, setSnapSource] = useState<string | null>(null);
  const [snapDst, setSnapDst] = useState("");
  const [snapRo, setSnapRo] = useState(true);

  const [deleteTarget, setDeleteTarget] = useState<SubvolumeInfo | null>(null);

  const [sendTarget, setSendTarget] = useState<SubvolumeInfo | null>(null);
  const [sendParent, setSendParent] = useState("");
  const [sendProto, setSendProto] = useState<1 | 2>(2);
  const [sendCompressed, setSendCompressed] = useState(true);
  const [sendOutFile, setSendOutFile] = useState("");
  const [sendResult, setSendResult] = useState<string | null>(null);

  const [receiveOpen, setReceiveOpen] = useState(false);
  const [receiveDir, setReceiveDir] = useState("/");
  const [receiveInFile, setReceiveInFile] = useState("");
  const [receiveResult, setReceiveResult] = useState<string | null>(null);

  const [busy, setBusy] = useState(false);

  const roSubvols = subvols.filter((s) => s.readOnly);

  async function handleCreateSubvol() {
    const clean = newSubvolPath.trim();
    if (!clean) return;
    setBusy(true);
    try {
      const ok = await runAction(`创建子卷 ${clean}`, async () => {
        await api.createSubvol(volumeId, clean, engine);
        return `子卷 ${clean} 创建成功`;
      });
      if (ok) {
        setCreateOpen(false);
        setNewSubvolPath("");
        await onReload();
      }
    } finally {
      setBusy(false);
    }
  }

  async function handleCreateSnapshot() {
    if (!snapSource || !snapDst.trim()) return;
    setBusy(true);
    try {
      const dst = snapDst.trim();
      const ok = await runAction(`创建快照 ${dst}`, async () => {
        await api.createSnapshot(volumeId, {
          srcPath: snapSource,
          dstPath: dst,
          readOnly: snapRo,
          engine,
        });
        return `已从 ${snapSource} 创建${snapRo ? "只读" : "读写"}快照 ${dst}`;
      });
      if (ok) {
        setSnapSource(null);
        setSnapDst("");
        await onReload();
      }
    } finally {
      setBusy(false);
    }
  }

  async function handleToggleRo(sv: SubvolumeInfo) {
    const nextRo = !sv.readOnly;
    const ok = await runAction(`切换子卷 ${sv.path} 为 ${nextRo ? "RO" : "RW"}`, async () => {
      await api.setSubvolReadOnly(volumeId, {
        path: sv.path,
        readOnly: nextRo,
        engine,
      });
      return `子卷 ${sv.path} 已设为 ${nextRo ? "只读 (RO)" : "读写 (RW)"}`;
    });
    if (ok) await onReload();
  }

  async function handleSetDefault(sv: SubvolumeInfo) {
    const ok = await runAction(`设默认子卷 #${sv.id} (${sv.path})`, async () => {
      await api.setDefaultSubvol(volumeId, { target: sv.id, engine });
      return `已将默认挂载子卷设为 #${sv.id} (${sv.path})`;
    });
    if (ok) await onReload();
  }

  async function handleSend() {
    if (!sendTarget || !sendOutFile.trim()) return;
    setBusy(true);
    setSendResult(null);
    try {
      await runAction(`Send 导出流 ${sendTarget.path}`, async () => {
        const res = await api.sendSubvol(volumeId, {
          subvolPath: sendTarget.path,
          parentPath: sendParent.trim() || undefined,
          proto: sendProto,
          compressed: sendCompressed,
          outFile: sendOutFile.trim(),
          engine,
        });
        setSendResult(
          `导出完成：${res.outFile}（${formatBytes(res.sizeBytes)}）\n${res.output || ""}`.trim(),
        );
        return `已导出流至 ${res.outFile} (${formatBytes(res.sizeBytes)})`;
      });
    } finally {
      setBusy(false);
    }
  }

  async function handleReceive() {
    if (!receiveInFile.trim()) return;
    setBusy(true);
    setReceiveResult(null);
    try {
      const ok = await runAction(`Receive 导入流 ${receiveInFile.trim()}`, async () => {
        const res = await api.receiveSubvol(volumeId, {
          targetDir: receiveDir.trim() || "/",
          inFile: receiveInFile.trim(),
          engine,
        });
        setReceiveResult(res.output || "流导入成功");
        return `已导入流至 ${receiveDir.trim() || "/"}`;
      });
      if (ok) await onReload();
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="space-y-4 animate-panel-reveal">
      <SectionCard
        title={`Subvolumes & Snapshots (${subvols.length})`}
        subtitle={`当前默认挂载子卷 ID: #${defaultSubvolId || 5} · 支持瞬时 CoW 快照、增量 Send v2 与 Receive 导入`}
        icon={<GitBranch className="w-4 h-4" />}
        actions={
          <div className="flex flex-wrap items-center gap-1.5">
            <Button
              variant="secondary"
              size="xs"
              icon={<Upload className="w-3.5 h-3.5" />}
              onClick={() => {
                setReceiveResult(null);
                setReceiveOpen(true);
              }}
            >
              Receive 导入流
            </Button>
            <Button
              variant="primary"
              size="xs"
              icon={<Plus className="w-3.5 h-3.5" />}
              onClick={() => setCreateOpen(true)}
            >
              新建子卷
            </Button>
          </div>
        }
        bodyClassName="p-0"
      >
        {subvols.length === 0 ? (
          <div className="p-8 text-center text-xs text-[var(--text-muted)]">
            当前卷仅包含根子卷（ID 5），可点击右上角“新建子卷”创建 `@`、`@home` 或工作区子卷。
          </div>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse text-xs">
              <thead>
                <tr className="border-b border-[var(--border-subtle)] bg-[var(--bg-well)] text-[11px] text-[var(--text-muted)]">
                  <th className="py-2.5 px-4 font-medium">ID / 父ID</th>
                  <th className="py-2.5 px-4 font-medium">路径与状态</th>
                  <th className="py-2.5 px-4 font-medium">Generation</th>
                  <th className="py-2.5 px-4 font-medium">UUID</th>
                  <th className="py-2.5 px-4 font-medium text-right">操作</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-[var(--border-subtle)]">
                {subvols.map((sv) => {
                  const isDefault = sv.isDefault || sv.id === defaultSubvolId;
                  const isRootTree = sv.id === 5 || sv.path === "/";
                  return (
                    <tr key={sv.id} className="hover:bg-[var(--bg-hover)]/45">
                      <td className="py-2.5 px-4 font-mono-tech whitespace-nowrap">
                        <span className="font-semibold text-[var(--text-primary)]">#{sv.id}</span>
                        <span className="text-[var(--text-muted)] ml-1.5">← #{sv.parentId}</span>
                      </td>
                      <td className="py-2.5 px-4">
                        <div className="flex flex-wrap items-center gap-1.5">
                          <span className="font-mono-tech font-semibold text-[var(--text-primary)]">
                            {sv.path || "/"}
                          </span>
                          {isDefault && <Badge tone="accent">Default</Badge>}
                          <Badge tone={sv.readOnly ? "warn" : "ok"}>
                            {sv.readOnly ? "RO" : "RW"}
                          </Badge>
                        </div>
                      </td>
                      <td className="py-2.5 px-4 font-mono-tech text-[var(--text-secondary)]">
                        {sv.generation}
                      </td>
                      <td className="py-2.5 px-4 font-mono-tech text-[11px] text-[var(--text-muted)] max-w-[200px] truncate" title={sv.uuid}>
                        {sv.uuid || "-"}
                      </td>
                      <td className="py-2.5 px-4">
                        <div className="flex items-center justify-end gap-1 flex-wrap">
                          <Button
                            variant="ghost"
                            size="xs"
                            icon={<Camera className="w-3.5 h-3.5" />}
                            onClick={() => {
                              const base = (sv.path || "root").replace(/^\/+/, "") || "root";
                              const stamp = new Date().toISOString().slice(0, 10).replace(/-/g, "");
                              setSnapSource(sv.path || "/");
                              setSnapDst(`snapshots/${base}-${stamp}`);
                              setSnapRo(true);
                            }}
                          >
                            快照
                          </Button>
                          {!isRootTree && (
                            <Button
                              variant="ghost"
                              size="xs"
                              icon={
                                sv.readOnly ? (
                                  <Unlock className="w-3.5 h-3.5" />
                                ) : (
                                  <Lock className="w-3.5 h-3.5" />
                                )
                              }
                              onClick={() => void handleToggleRo(sv)}
                            >
                              {sv.readOnly ? "转 RW" : "转 RO"}
                            </Button>
                          )}
                          {!isDefault && (
                            <Button
                              variant="ghost"
                              size="xs"
                              icon={<Star className="w-3.5 h-3.5" />}
                              onClick={() => void handleSetDefault(sv)}
                            >
                              设默认
                            </Button>
                          )}
                          <Button
                            variant="ghost"
                            size="xs"
                            disabled={!sv.readOnly}
                            title={
                              sv.readOnly
                                ? "使用 btrfs send 导出该只读快照流"
                                : "仅只读 (RO) 子卷/快照可执行 Send 导出"
                            }
                            icon={<Download className="w-3.5 h-3.5" />}
                            onClick={() => {
                              setSendTarget(sv);
                              setSendParent("");
                              setSendProto(2);
                              setSendCompressed(true);
                              setSendOutFile(
                                `C:\\BtrfsStreams\\${(sv.path || `subvol-${sv.id}`).replace(/[^a-zA-Z0-9_-]/g, "_")}.btrfs-send`,
                              );
                              setSendResult(null);
                            }}
                          >
                            Send
                          </Button>
                          {!isRootTree && (
                            <Button
                              variant="ghost"
                              size="xs"
                              onClick={() => setDeleteTarget(sv)}
                              aria-label={`删除子卷 ${sv.path}`}
                            >
                              <Trash2 className="w-3.5 h-3.5 text-[var(--status-danger)]" />
                            </Button>
                          )}
                        </div>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </SectionCard>

      {/* Create Subvol Modal */}
      <Modal
        open={createOpen}
        onClose={() => setCreateOpen(false)}
        title="新建 Btrfs 子卷 (Subvolume)"
        footer={
          <>
            <Button variant="secondary" size="sm" onClick={() => setCreateOpen(false)}>
              取消
            </Button>
            <Button
              variant="primary"
              size="sm"
              loading={busy}
              disabled={!newSubvolPath.trim()}
              onClick={() => void handleCreateSubvol()}
            >
              创建子卷
            </Button>
          </>
        }
      >
        <FieldLabel label="子卷路径" hint="相对于卷根，如 @work 或 snapshots">
          <input
            type="text"
            className={`${inputBaseCls} font-mono-tech`}
            placeholder="例如 @dev 或 projects/repo-a"
            value={newSubvolPath}
            onChange={(e) => setNewSubvolPath(e.target.value)}
            autoFocus
          />
        </FieldLabel>
      </Modal>

      {/* Create Snapshot Modal */}
      <Modal
        open={Boolean(snapSource)}
        onClose={() => setSnapSource(null)}
        title="创建瞬时 CoW 快照 (Snapshot)"
        subtitle={`源子卷：${snapSource ?? ""}`}
        footer={
          <>
            <Button variant="secondary" size="sm" onClick={() => setSnapSource(null)}>
              取消
            </Button>
            <Button
              variant="primary"
              size="sm"
              loading={busy}
              disabled={!snapDst.trim()}
              onClick={() => void handleCreateSnapshot()}
            >
              立即打快照
            </Button>
          </>
        }
      >
        <div className="space-y-3.5">
          <FieldLabel label="目标快照路径">
            <input
              type="text"
              className={`${inputBaseCls} font-mono-tech`}
              value={snapDst}
              onChange={(e) => setSnapDst(e.target.value)}
              autoFocus
            />
          </FieldLabel>
          <label className="flex items-center gap-2 text-xs text-[var(--text-primary)] cursor-pointer p-2.5 rounded-md surface-well">
            <input
              type="checkbox"
              checked={snapRo}
              onChange={(e) => setSnapRo(e.target.checked)}
              className="accent-sky-500"
            />
            <span>创建为只读快照 (RO) — 推荐，可直接用于 Send 增量备份流</span>
          </label>
        </div>
      </Modal>

      {/* Send Modal */}
      <Modal
        open={Boolean(sendTarget)}
        onClose={() => setSendTarget(null)}
        title={`Send 导出子卷流 — ${sendTarget?.path ?? ""}`}
        subtitle="支持 Btrfs Send v1 / v2（压缩直通）以及基于父快照的增量流"
        footer={
          <>
            <Button variant="secondary" size="sm" onClick={() => setSendTarget(null)}>
              关闭
            </Button>
            <Button
              variant="primary"
              size="sm"
              loading={busy}
              disabled={!sendOutFile.trim()}
              onClick={() => void handleSend()}
            >
              执行 Send 导出
            </Button>
          </>
        }
      >
        <div className="space-y-3.5">
          <FieldLabel label="父快照路径（可选，填写即导出增量流）">
            <select
              className={`${inputBaseCls} font-mono-tech`}
              value={sendParent}
              onChange={(e) => setSendParent(e.target.value)}
            >
              <option value="">（完整全量流 — 不指定父快照）</option>
              {roSubvols
                .filter((s) => s.path !== sendTarget?.path)
                .map((s) => (
                  <option key={s.id} value={s.path}>
                    #{s.id} {s.path}
                  </option>
                ))}
            </select>
          </FieldLabel>

          <div className="grid grid-cols-2 gap-3">
            <FieldLabel label="协议版本">
              <select
                className={`${inputBaseCls} font-mono-tech`}
                value={sendProto}
                onChange={(e) => setSendProto(Number(e.target.value) as 1 | 2)}
              >
                <option value={2}>Send v2（推荐）</option>
                <option value={1}>Send v1（兼容模式）</option>
              </select>
            </FieldLabel>
            <div className="flex items-end pb-1.5">
              <label className="inline-flex items-center gap-2 text-xs text-[var(--text-primary)] cursor-pointer">
                <input
                  type="checkbox"
                  checked={sendCompressed}
                  onChange={(e) => setSendCompressed(e.target.checked)}
                  disabled={sendProto === 1}
                  className="accent-sky-500"
                />
                <span>保留压缩块直通 (v2)</span>
              </label>
            </div>
          </div>

          <FieldLabel label="宿主输出流文件路径">
            <input
              type="text"
              className={`${inputBaseCls} font-mono-tech`}
              value={sendOutFile}
              onChange={(e) => setSendOutFile(e.target.value)}
            />
          </FieldLabel>

          {sendResult && (
            <pre className="p-3 rounded-md bg-[var(--bg-canvas)] border border-[var(--border-subtle)] text-xs font-mono-tech text-[var(--status-ok)] whitespace-pre-wrap break-all m-0">
              {sendResult}
            </pre>
          )}
        </div>
      </Modal>

      {/* Receive Modal */}
      <Modal
        open={receiveOpen}
        onClose={() => setReceiveOpen(false)}
        title="Receive 导入子卷流"
        subtitle="将导出的 Btrfs Send 流文件还原到当前卷的指定目录"
        footer={
          <>
            <Button variant="secondary" size="sm" onClick={() => setReceiveOpen(false)}>
              关闭
            </Button>
            <Button
              variant="primary"
              size="sm"
              loading={busy}
              disabled={!receiveInFile.trim()}
              onClick={() => void handleReceive()}
            >
              执行 Receive 导入
            </Button>
          </>
        }
      >
        <div className="space-y-3.5">
          <FieldLabel label="目标接收目录（卷内路径）">
            <input
              type="text"
              className={`${inputBaseCls} font-mono-tech`}
              value={receiveDir}
              onChange={(e) => setReceiveDir(e.target.value)}
              placeholder="/ 或 /backups"
            />
          </FieldLabel>
          <FieldLabel label="宿主输入流文件路径">
            <input
              type="text"
              className={`${inputBaseCls} font-mono-tech`}
              value={receiveInFile}
              onChange={(e) => setReceiveInFile(e.target.value)}
              placeholder="C:\BtrfsStreams\backup.btrfs-send"
            />
          </FieldLabel>
          {receiveResult && (
            <pre className="p-3 rounded-md bg-[var(--bg-canvas)] border border-[var(--border-subtle)] text-xs font-mono-tech text-[var(--status-ok)] whitespace-pre-wrap break-all m-0">
              {receiveResult}
            </pre>
          )}
        </div>
      </Modal>

      {/* Delete Subvol Secondary Confirm */}
      <ConfirmDialog
        open={Boolean(deleteTarget)}
        onClose={() => setDeleteTarget(null)}
        onConfirm={async () => {
          if (!deleteTarget) return;
          const ok = await runAction(`删除子卷 ${deleteTarget.path}`, async () => {
            await api.deleteSubvol(volumeId, { path: deleteTarget.path, engine });
            return `已删除子卷 ${deleteTarget.path}`;
          });
          if (ok) await onReload();
        }}
        title={`高危操作：删除子卷 ${deleteTarget?.path ?? ""}`}
        description="删除子卷将回收其独占数据块与目录树。该操作不可撤销！"
        details={
          deleteTarget
            ? [
                `Subvolume ID: #${deleteTarget.id}`,
                `路径：${deleteTarget.path}`,
                `UUID：${deleteTarget.uuid || "-"}`,
              ]
            : undefined
        }
        confirmLabel="确认永久删除子卷"
        danger
        requireText={deleteTarget?.path}
        requireTextLabel="二次确认：请输入待删除的子卷路径"
      />
    </div>
  );
}
