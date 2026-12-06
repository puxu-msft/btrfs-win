import { useEffect, useState } from "react";
import { HardDriveDownload, RefreshCw, ShieldAlert } from "lucide-react";
import type { MountInfo } from "../../api/types";
import { api } from "../../api/client";
import { formatMountTarget, isEffectiveReadOnly } from "../../lib/format";
import { Badge, Button, EngineBadge, Modal } from "./Primitives";

export interface MountedConflictState {
  actionLabel: string;
  message: string;
  volumeId: string;
  volumeName: string;
  /** Mount ID explicitly returned by server's 409 VOLUME_MOUNTED payload. */
  mountId?: string;
  /** Whether server indicated this conflict mount can be unmounted via API. */
  canUnmount?: boolean;
  mountPoint?: string;
  /** Optional snapshot mount object for display (never trusted as sole unmount ID). */
  mount?: MountInfo;
  retry: () => Promise<void>;
}

function findMatchingMount(
  mounts: MountInfo[],
  conflict: MountedConflictState,
): MountInfo | undefined {
  if (conflict.mountId) {
    const byId = mounts.find((m) => m.id === conflict.mountId);
    if (byId) return byId;
  }
  const byVol = mounts.find((m) => m.volumeId === conflict.volumeId);
  if (byVol) return byVol;
  if (conflict.mountPoint) {
    return mounts.find(
      (m) =>
        m.mountPoint.toLowerCase() === conflict.mountPoint?.toLowerCase() ||
        formatMountTarget(m).toLowerCase() === conflict.mountPoint?.toLowerCase(),
    );
  }
  return undefined;
}

export function MountedRetryModal({
  conflict,
  onClose,
  onUnmountAndRetry,
}: {
  conflict: MountedConflictState | null;
  onClose: () => void;
  onUnmountAndRetry: (
    conflict: MountedConflictState,
    resolvedMountId: string,
    resolvedMount?: MountInfo,
  ) => Promise<void>;
}) {
  const [busy, setBusy] = useState(false);
  const [resolving, setResolving] = useState(false);
  const [liveMount, setLiveMount] = useState<MountInfo | undefined>(conflict?.mount);
  const [resolveError, setResolveError] = useState<string | null>(null);

  useEffect(() => {
    if (!conflict) {
      setLiveMount(undefined);
      setResolveError(null);
      setResolving(false);
      setBusy(false);
      return;
    }

    setLiveMount(conflict.mount);
    setResolveError(null);

    if (conflict.canUnmount === false) {
      setResolving(false);
      return;
    }

    let cancelled = false;
    setResolving(true);
    api
      .getMounts()
      .then((list) => {
        if (cancelled) return;
        const matched = findMatchingMount(list, conflict);
        if (matched) {
          setLiveMount(matched);
        } else if (!conflict.mountId) {
          setLiveMount(undefined);
        }
      })
      .catch(() => {
        // Keep server-provided mountId fallback if live refresh transiently fails
      })
      .finally(() => {
        if (!cancelled) setResolving(false);
      });

    return () => {
      cancelled = true;
    };
  }, [conflict]);

  if (!conflict) return null;

  const explicitlyForbidden = conflict.canUnmount === false;
  const effectiveMountId = liveMount?.id || conflict.mountId;
  const displayTarget = liveMount
    ? formatMountTarget(liveMount)
    : conflict.mountPoint || (effectiveMountId ? `Mount ${effectiveMountId}` : "");

  async function handleRun() {
    if (!conflict || busy || explicitlyForbidden) return;
    setBusy(true);
    setResolveError(null);
    try {
      // Always re-query /api/v1/mounts right before unmounting to avoid stale closure mount IDs.
      let freshMounts: MountInfo[] = [];
      try {
        freshMounts = await api.getMounts();
      } catch {
        freshMounts = [];
      }

      const freshMatched = findMatchingMount(freshMounts, conflict);
      const targetId = freshMatched?.id || conflict.mountId;

      if (!targetId) {
        setResolveError(
          "实时查询活动挂载列表后未找到可自动卸载的冲突挂载实例，请检查是否由外部进程挂载并在外部卸载后重试。",
        );
        return;
      }

      setLiveMount(freshMatched ?? liveMount);
      await onUnmountAndRetry(conflict, targetId, freshMatched ?? liveMount);
    } catch (err) {
      setResolveError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  }

  const buttonDisabled =
    explicitlyForbidden || resolving || (!effectiveMountId && !resolving);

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
            loading={busy || resolving}
            disabled={buttonDisabled}
            icon={<HardDriveDownload className="w-3.5 h-3.5" />}
            onClick={() => void handleRun()}
          >
            一键卸载并立即重试
          </Button>
        </>
      }
    >
      <div className="space-y-3 text-sm text-[var(--text-secondary)]">
        <p className="leading-relaxed">
          操作 <strong className="text-[var(--text-primary)]">{conflict.actionLabel}</strong>{" "}
          需要独占离线访问卷{" "}
          <span className="font-mono-tech text-[var(--text-primary)]">{conflict.volumeName}</span>
          ，以防止与活跃 WinFsp 挂载发生元数据竞态。
        </p>

        <div className="rounded-md surface-well p-3 space-y-1.5 text-xs">
          <div className="text-[var(--status-warn)] font-mono-tech break-all">
            {conflict.message}
          </div>

          {resolving ? (
            <div className="flex items-center gap-1.5 pt-1 text-[var(--text-muted)]">
              <RefreshCw className="w-3 h-3 animate-spin" />
              <span>正在实时查询最新冲突挂载信息…</span>
            </div>
          ) : explicitlyForbidden ? (
            <div className="text-[var(--status-danger)] pt-1">
              服务端标识该冲突挂载不可由控制面自动卸载（可能由外部进程持有），请手动安全卸载后再重试。
            </div>
          ) : effectiveMountId ? (
            <div className="flex flex-wrap items-center gap-2 pt-1 text-[var(--text-muted)]">
              <span>最新冲突挂载：</span>
              {displayTarget && (
                <span className="font-mono-tech text-[var(--text-primary)] font-semibold">
                  {displayTarget}
                </span>
              )}
              <span className="font-mono-tech text-[11px]">ID {effectiveMountId}</span>
              {liveMount && <EngineBadge engine={liveMount.engine} compact />}
              {liveMount && isEffectiveReadOnly(liveMount) && (
                <Badge tone="warn">
                  {liveMount.readOnlyForced ? "强制只读" : "RO"}
                </Badge>
              )}
              {liveMount && (
                <span className="font-mono-tech">PID {liveMount.pid}</span>
              )}
            </div>
          ) : (
            <div className="text-[var(--text-muted)] pt-1">
              未在控制面活动挂载列表中找到对应 Mount ID，请先在外部安全卸载后再重试。
            </div>
          )}
        </div>

        {resolveError && (
          <div className="rounded-md bg-[var(--status-danger-soft)] border border-[var(--status-danger)]/35 p-2.5 text-xs text-[var(--status-danger)]">
            {resolveError}
          </div>
        )}
      </div>
    </Modal>
  );
}
