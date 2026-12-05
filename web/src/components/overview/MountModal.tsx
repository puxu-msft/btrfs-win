import { useEffect, useState } from "react";
import { HardDriveUpload } from "lucide-react";
import type { EngineInfo, EngineName, MountRequest, VolumeSummary } from "../../api/types";
import { COMPRESSION_OPTIONS } from "../../lib/raid";
import { engineDisplayName } from "../../lib/format";
import { Button, FieldLabel, Modal, inputBaseCls } from "../ui/Primitives";

export function MountModal({
  open,
  volume,
  freeDriveLetters,
  engines,
  defaultEngine,
  onClose,
  onSubmit,
}: {
  open: boolean;
  volume: VolumeSummary | null;
  freeDriveLetters: string[];
  engines: EngineInfo[];
  defaultEngine: EngineName;
  onClose: () => void;
  onSubmit: (req: MountRequest) => Promise<void>;
}) {
  const [mountPoint, setMountPoint] = useState("Z:");
  const [engine, setEngine] = useState<EngineName>(defaultEngine);
  const [readOnly, setReadOnly] = useState(false);
  const [sync, setSync] = useState(false);
  const [compress, setCompress] = useState("zstd");
  const [discard, setDiscard] = useState(true);
  const [volName, setVolName] = useState("");
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    if (open && volume) {
      const preferredLetter = freeDriveLetters.includes("Z:")
        ? "Z:"
        : freeDriveLetters[0] || "Z:";
      setMountPoint(preferredLetter);
      const avail = engines.find((e) => e.name === defaultEngine && e.available)
        ? defaultEngine
        : (engines.find((e) => e.available)?.name ?? defaultEngine);
      setEngine(avail);
      setReadOnly(false);
      setSync(false);
      setCompress("zstd");
      setDiscard(true);
      setVolName(volume.label || volume.name || "");
      setBusy(false);
    }
  }, [open, volume, freeDriveLetters, engines, defaultEngine]);

  if (!volume) return null;

  async function handleMount() {
    if (!volume || !mountPoint.trim() || busy) return;
    setBusy(true);
    try {
      await onSubmit({
        volumeId: volume.id,
        mountPoint: mountPoint.trim(),
        engine,
        readOnly,
        sync,
        compress,
        discard,
        volName: volName.trim() || undefined,
      });
      onClose();
    } finally {
      setBusy(false);
    }
  }

  return (
    <Modal
      open={open}
      onClose={busy ? () => {} : onClose}
      title="挂载 Btrfs 卷到 Windows 盘符"
      subtitle={`${volume.label || volume.name} (${volume.devices.length} 块设备)`}
      footer={
        <>
          <Button variant="secondary" size="sm" onClick={onClose} disabled={busy}>
            取消
          </Button>
          <Button
            variant="primary"
            size="sm"
            loading={busy}
            icon={<HardDriveUpload className="w-3.5 h-3.5" />}
            onClick={handleMount}
          >
            立即挂载 ({mountPoint})
          </Button>
        </>
      }
    >
      <div className="space-y-4">
        <div className="grid grid-cols-1 sm:grid-cols-2 gap-3.5">
          <FieldLabel label="目标盘符 / 挂载目录" hint="支持盘符 Z: 或空目录">
            <div className="flex gap-2">
              <select
                className={`${inputBaseCls} font-mono-tech w-28 shrink-0`}
                value={freeDriveLetters.includes(mountPoint) ? mountPoint : "__custom__"}
                onChange={(e) => {
                  if (e.target.value !== "__custom__") setMountPoint(e.target.value);
                }}
              >
                {freeDriveLetters.map((letter) => (
                  <option key={letter} value={letter}>
                    {letter}
                  </option>
                ))}
                <option value="__custom__">自定义</option>
              </select>
              <input
                type="text"
                className={`${inputBaseCls} font-mono-tech`}
                value={mountPoint}
                onChange={(e) => setMountPoint(e.target.value)}
                placeholder="Z: 或 C:\mnt\btrfs"
              />
            </div>
          </FieldLabel>

          <FieldLabel label="执行引擎" hint="自由切换三套实现">
            <select
              className={`${inputBaseCls} font-mono-tech`}
              value={engine}
              onChange={(e) => setEngine(e.target.value as EngineName)}
            >
              {(["go", "csharp", "zig"] as EngineName[]).map((name) => {
                const info = engines.find((e) => e.name === name);
                const avail = info ? info.available : true;
                return (
                  <option key={name} value={name} disabled={!avail}>
                    {engineDisplayName(name)} {!avail ? "(不可用)" : ""}
                  </option>
                );
              })}
            </select>
          </FieldLabel>
        </div>

        <div className="grid grid-cols-1 sm:grid-cols-2 gap-3.5">
          <FieldLabel label="透明写入压缩">
            <select
              className={inputBaseCls}
              value={compress}
              onChange={(e) => setCompress(e.target.value)}
              disabled={readOnly}
            >
              {COMPRESSION_OPTIONS.map((opt) => (
                <option key={opt.id} value={opt.id}>
                  {opt.label}
                </option>
              ))}
            </select>
          </FieldLabel>

          <FieldLabel label="Windows 资源管理器卷名" hint="可选">
            <input
              type="text"
              className={inputBaseCls}
              value={volName}
              onChange={(e) => setVolName(e.target.value)}
              placeholder="BtrfsDevDrive"
            />
          </FieldLabel>
        </div>

        <div className="grid grid-cols-1 sm:grid-cols-3 gap-2.5 pt-1">
          <label className="flex items-center gap-2 p-2.5 rounded-md surface-well cursor-pointer text-xs">
            <input
              type="checkbox"
              checked={readOnly}
              onChange={(e) => setReadOnly(e.target.checked)}
              className="accent-sky-500"
            />
            <div>
              <div className="font-medium text-[var(--text-primary)]">只读挂载 (RO)</div>
              <div className="text-[10px] text-[var(--text-muted)]">保护原始镜像</div>
            </div>
          </label>
          <label className="flex items-center gap-2 p-2.5 rounded-md surface-well cursor-pointer text-xs">
            <input
              type="checkbox"
              checked={sync}
              onChange={(e) => setSync(e.target.checked)}
              disabled={readOnly}
              className="accent-sky-500"
            />
            <div>
              <div className="font-medium text-[var(--text-primary)]">同步落盘 (Sync)</div>
              <div className="text-[10px] text-[var(--text-muted)]">每次写入刷事务</div>
            </div>
          </label>
          <label className="flex items-center gap-2 p-2.5 rounded-md surface-well cursor-pointer text-xs">
            <input
              type="checkbox"
              checked={discard}
              onChange={(e) => setDiscard(e.target.checked)}
              disabled={readOnly}
              className="accent-sky-500"
            />
            <div>
              <div className="font-medium text-[var(--text-primary)]">异步 Discard</div>
              <div className="text-[10px] text-[var(--text-muted)]">自动回收稀疏块</div>
            </div>
          </label>
        </div>

        <p className="text-[11px] leading-relaxed text-[var(--text-muted)] rounded-md surface-well px-3 py-2 m-0">
          安全策略提示：挂载过程绝不默认修改 Windows Defender 设置；如需降低高频小文件实时扫描开销，可在总览页「性能与安全策略」面板中按需手动配置并随时撤销。
        </p>
      </div>
    </Modal>
  );
}
