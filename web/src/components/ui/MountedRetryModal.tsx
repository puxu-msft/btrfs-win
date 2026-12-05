import { useState } from "react";
import { HardDriveDownload, ShieldAlert } from "lucide-react";
import type { MountInfo } from "../../api/types";
import { Button, EngineBadge, Modal } from "./Primitives";

export interface MountedConflictState {
  actionLabel: string;
  message: string;
  volumeName: string;
  mount?: MountInfo;
  retry: () => Promise<void>;
}

export function MountedRetryModal({
  conflict,
  onClose,
  onUnmountAndRetry,
}: {
  conflict: MountedConflictState | null;
  onClose: () => void;
  onUnmountAndRetry: (conflict: MountedConflictState) => Promise<void>;
}) {
  const [busy, setBusy] = useState(false);

  if (!conflict) return null;

  async function handleRun() {
    if (!conflict || busy) return;
    setBusy(true);
    try {
      await onUnmountAndRetry(conflict);
    } finally {
      setBusy(false);
    }
  }

  return (
    <Modal
      open={Boolean(conflict)}
      onClose={busy ? () => {} : onClose}
      title={
        <span className="inline-flex items-center gap-2">
          <ShieldAlert className="w-4 h-4 text-[var(--status-warn)]" />
          卷当前已挂载，需要离线执行
        </span>
      }
      subtitle="后端返回 HTTP 409 (VOLUME_MOUNTED) 并发保护拦截"
      widthClass="max-w-md"
      footer={
        <>
          <Button variant="secondary" size="sm" onClick={onClose} disabled={busy}>
            暂不卸载
          </Button>
          <Button
            variant="warning"
            size="sm"
            loading={busy}
            disabled={!conflict.mount}
            icon={<HardDriveDownload className="w-3.5 h-3.5" />}
            onClick={handleRun}
          >
            一键卸载并立即重试
          </Button>
        </>
      }
    >
      <div className="space-y-3 text-sm text-[var(--text-secondary)]">
        <p className="leading-relaxed">
          操作 <strong className="text-[var(--text-primary)]">{conflict.actionLabel}</strong>{" "}
          需要独占离线访问卷 <span className="font-mono-tech text-[var(--text-primary)]">{conflict.volumeName}</span>，以防止与活跃 WinFsp 挂载发生元数据竞态。
        </p>
        <div className="rounded-md surface-well p-3 space-y-1.5 text-xs">
          <div className="text-[var(--status-warn)] font-mono-tech break-all">
            {conflict.message}
          </div>
          {conflict.mount ? (
            <div className="flex flex-wrap items-center gap-2 pt-1 text-[var(--text-muted)]">
              <span>当前挂载点：</span>
              <span className="font-mono-tech text-[var(--text-primary)] font-semibold">
                {conflict.mount.mountPoint}
              </span>
              <EngineBadge engine={conflict.mount.engine} compact />
              <span className="font-mono-tech">PID {conflict.mount.pid}</span>
            </div>
          ) : (
            <div className="text-[var(--text-muted)] pt-1">
              未在当前活动挂载列表中找到对应 Mount ID，请先在外部安全卸载后再重试。
            </div>
          )}
        </div>
      </div>
    </Modal>
  );
}
