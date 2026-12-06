import { useEffect, useState } from "react";
import { FolderSearch, Plus, ScanSearch, Trash2 } from "lucide-react";
import type { ProbeVolumeResponse, RegisterVolumeRequest } from "../../api/types";
import { api } from "../../api/client";
import { formatBytes, formatHex, partitionSchemeBadge } from "../../lib/format";
import { Badge, Button, FieldLabel, Modal, inputBaseCls } from "../ui/Primitives";

export function RegisterVolumeModal({
  open,
  onClose,
  onSubmit,
}: {
  open: boolean;
  onClose: () => void;
  onSubmit: (req: RegisterVolumeRequest) => Promise<void>;
}) {
  const [mode, setMode] = useState<"scan" | "manual">("scan");
  const [scanDir, setScanDir] = useState("");
  const [name, setName] = useState("");
  const [devices, setDevices] = useState<string[]>([""]);
  const [busy, setBusy] = useState(false);

  const [probingIdx, setProbingIdx] = useState<number | null>(null);
  const [probePath, setProbePath] = useState<string>("");
  const [probeResult, setProbeResult] = useState<ProbeVolumeResponse | null>(null);
  const [probeError, setProbeError] = useState<string | null>(null);

  useEffect(() => {
    if (open) {
      setProbingIdx(null);
      setProbePath("");
      setProbeResult(null);
      setProbeError(null);
    }
  }, [open]);

  async function handleProbe(idx: number) {
    const target = (devices[idx] ?? "").trim();
    if (!target || probingIdx !== null) return;
    setProbingIdx(idx);
    setProbePath(target);
    setProbeError(null);
    try {
      const res = await api.probeVolume(target);
      setProbeResult(res);
      if (!name.trim()) {
        const firstLabeled = res.partitions.find((p) => p.isBtrfs && p.label);
        if (firstLabeled?.label) {
          setName(firstLabeled.label);
        }
      }
    } catch (err) {
      setProbeResult(null);
      setProbeError(err instanceof Error ? err.message : String(err));
    } finally {
      setProbingIdx(null);
    }
  }

  async function handleSubmit() {
    if (busy) return;
    setBusy(true);
    try {
      if (mode === "scan") {
        if (!scanDir.trim()) return;
        await onSubmit({ scanDir: scanDir.trim() });
      } else {
        const clean = devices.map((d) => d.trim()).filter(Boolean);
        if (clean.length === 0) return;
        await onSubmit({
          name: name.trim() || undefined,
          devices: clean,
        });
      }
      onClose();
    } finally {
      setBusy(false);
    }
  }

  const canSubmit =
    mode === "scan"
      ? scanDir.trim().length > 0
      : devices.some((d) => d.trim().length > 0);

  return (
    <Modal
      open={open}
      onClose={busy ? () => {} : onClose}
      title="发现或登记已有 Btrfs 卷"
      subtitle="扫描本地目录自动识别 .img / .vhdx 卷，或手动登记单盘/多盘 RAID 与物理盘并探测 MBR/GPT 分区"
      widthClass="max-w-xl"
      footer={
        <>
          <Button variant="secondary" size="sm" onClick={onClose} disabled={busy}>
            取消
          </Button>
          <Button
            variant="primary"
            size="sm"
            loading={busy}
            disabled={!canSubmit}
            icon={<FolderSearch className="w-3.5 h-3.5" />}
            onClick={handleSubmit}
          >
            {mode === "scan" ? "扫描并登记" : "登记卷"}
          </Button>
        </>
      }
    >
      <div className="space-y-4">
        <div className="grid grid-cols-2 gap-1.5 p-1 rounded-lg surface-well">
          <button
            type="button"
            onClick={() => setMode("scan")}
            className={`py-1.5 rounded-md text-xs font-medium cursor-pointer transition-colors ${
              mode === "scan"
                ? "bg-[var(--bg-surface)] text-[var(--text-primary)] shadow-xs border border-[var(--border-subtle)]"
                : "text-[var(--text-muted)] hover:text-[var(--text-primary)]"
            }`}
          >
            扫描目录自动发现
          </button>
          <button
            type="button"
            onClick={() => setMode("manual")}
            className={`py-1.5 rounded-md text-xs font-medium cursor-pointer transition-colors ${
              mode === "manual"
                ? "bg-[var(--bg-surface)] text-[var(--text-primary)] shadow-xs border border-[var(--border-subtle)]"
                : "text-[var(--text-muted)] hover:text-[var(--text-primary)]"
            }`}
          >
            手动登记单盘 / 多盘
          </button>
        </div>

        {mode === "scan" ? (
          <FieldLabel
            label="待扫描目录路径"
            hint="自动扫描 .img、.raw、.vhdx 并读取 Btrfs Superblock"
          >
            <input
              type="text"
              className={`${inputBaseCls} font-mono-tech`}
              placeholder="例如 D:\BtrfsImages"
              value={scanDir}
              onChange={(e) => setScanDir(e.target.value)}
            />
          </FieldLabel>
        ) : (
          <div className="space-y-3">
            <FieldLabel label="卷显示名称" hint="可选，留空则读取 Superblock 卷标">
              <input
                type="text"
                className={inputBaseCls}
                placeholder="例如 devdrive-raid1"
                value={name}
                onChange={(e) => setName(e.target.value)}
              />
            </FieldLabel>

            <div className="space-y-2">
              <div className="flex items-center justify-between">
                <span className="text-xs font-medium text-[var(--text-secondary)]">
                  成员设备路径（支持整盘 .img / .vhdx / 物理盘）
                </span>
                <Button
                  variant="ghost"
                  size="xs"
                  icon={<Plus className="w-3 h-3" />}
                  onClick={() => setDevices((prev) => [...prev, ""])}
                >
                  添加成员盘
                </Button>
              </div>
              {devices.map((dev, idx) => (
                <div key={idx} className="flex items-center gap-2">
                  <span className="text-[11px] font-mono-tech text-[var(--text-muted)] w-8 shrink-0">
                    #{idx + 1}
                  </span>
                  <input
                    type="text"
                    className={`${inputBaseCls} font-mono-tech`}
                    placeholder="D:\vols\disk1.img 或 \\.\PhysicalDrive2"
                    value={dev}
                    onChange={(e) =>
                      setDevices((prev) => prev.map((v, i) => (i === idx ? e.target.value : v)))
                    }
                  />
                  <Button
                    variant="secondary"
                    size="xs"
                    loading={probingIdx === idx}
                    disabled={!dev.trim() || probingIdx !== null}
                    icon={<ScanSearch className="w-3.5 h-3.5" />}
                    onClick={() => void handleProbe(idx)}
                    title="探测该镜像或物理盘的 MBR/GPT 分区与 Btrfs 签名"
                  >
                    探测 MBR/GPT 分区
                  </Button>
                  {devices.length > 1 && (
                    <Button
                      variant="ghost"
                      size="xs"
                      onClick={() => setDevices((prev) => prev.filter((_, i) => i !== idx))}
                      aria-label="删除成员盘"
                    >
                      <Trash2 className="w-3.5 h-3.5 text-[var(--status-danger)]" />
                    </Button>
                  )}
                </div>
              ))}
            </div>

            {probeError && (
              <div className="rounded-md bg-[var(--status-danger-soft)] border border-[var(--status-danger)]/35 px-3 py-2 text-xs text-[var(--status-danger)]">
                分区探测失败（{probePath}）：{probeError}
              </div>
            )}

            {probeResult && (() => {
              const schemeInfo = partitionSchemeBadge(probeResult.scheme);
              return (
                <div className="rounded-lg surface-well p-3 space-y-2.5 text-xs">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <div className="min-w-0">
                      <span className="font-semibold text-[var(--text-primary)]">
                        分区探测结果
                      </span>
                      <span className="ml-2 font-mono-tech text-[11px] text-[var(--text-muted)] break-all">
                        {probePath}
                      </span>
                    </div>
                    <Badge tone={schemeInfo.tone} className="font-mono-tech">
                      {schemeInfo.label}
                    </Badge>
                  </div>

                  {probeResult.partitions.length === 0 ? (
                    <div className="text-[11px] text-[var(--text-muted)]">
                      {schemeInfo.emptyHint}
                    </div>
                  ) : (
                    <div className="overflow-x-auto rounded border border-[var(--border-subtle)] bg-[var(--bg-surface)]">
                      <table className="w-full text-left border-collapse text-[11px]">
                        <thead>
                          <tr className="border-b border-[var(--border-subtle)] bg-[var(--bg-elevated)] text-[var(--text-muted)]">
                            <th className="py-1.5 px-2.5 font-medium">分区</th>
                            <th className="py-1.5 px-2.5 font-medium">起始偏移</th>
                            <th className="py-1.5 px-2.5 font-medium">大小</th>
                            <th className="py-1.5 px-2.5 font-medium">Btrfs 识别 / 卷标</th>
                          </tr>
                        </thead>
                        <tbody className="divide-y divide-[var(--border-subtle)] font-mono-tech">
                          {probeResult.partitions.map((p) => (
                            <tr key={p.index} className="hover:bg-[var(--bg-hover)]/40">
                              <td className="py-1.5 px-2.5 text-[var(--text-primary)] whitespace-nowrap">
                                <span className="font-semibold">
                                  {probeResult.scheme === "raw" && p.index === 0
                                    ? "整盘 (RAW)"
                                    : `#${p.index}`}
                                </span>
                                {p.name && (
                                  <span className="ml-1.5 text-[var(--text-muted)]">{p.name}</span>
                                )}
                              </td>
                              <td className="py-1.5 px-2.5 text-[var(--text-secondary)] whitespace-nowrap">
                                {formatHex(p.startOffset)}
                                <span className="text-[var(--text-muted)] ml-1">
                                  ({formatBytes(p.startOffset)})
                                </span>
                              </td>
                              <td className="py-1.5 px-2.5 text-[var(--text-secondary)] whitespace-nowrap">
                                {formatBytes(p.length)}
                              </td>
                              <td className="py-1.5 px-2.5">
                                {p.isBtrfs ? (
                                  <div className="flex flex-wrap items-center gap-1.5">
                                    <Badge tone="ok">Btrfs</Badge>
                                    {p.label && (
                                      <span className="text-[var(--text-primary)] font-semibold">
                                        {p.label}
                                      </span>
                                    )}
                                    {p.fsid && (
                                      <span
                                        className="text-[10px] text-[var(--text-muted)] truncate max-w-[140px]"
                                        title={p.fsid}
                                      >
                                        {p.fsid}
                                      </span>
                                    )}
                                  </div>
                                ) : (
                                  <span className="text-[var(--text-muted)]">非 Btrfs</span>
                                )}
                              </td>
                            </tr>
                          ))}
                        </tbody>
                      </table>
                    </div>
                  )}
                </div>
              );
            })()}
          </div>
        )}
      </div>
    </Modal>
  );
}
