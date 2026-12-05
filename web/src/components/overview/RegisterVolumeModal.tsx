import { useState } from "react";
import { FolderSearch, Plus, Trash2 } from "lucide-react";
import type { RegisterVolumeRequest } from "../../api/types";
import { Button, FieldLabel, Modal, inputBaseCls } from "../ui/Primitives";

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
      subtitle="扫描本地目录自动识别 .img / .vhdx 卷，或手动登记单盘/多盘 RAID 成员设备"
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
                  成员设备路径（支持多盘 RAID）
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
          </div>
        )}
      </div>
    </Modal>
  );
}
