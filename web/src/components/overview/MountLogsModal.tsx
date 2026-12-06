import { Copy, Network, Terminal } from "lucide-react";
import { useState } from "react";
import type { MountInfo } from "../../api/types";
import {
  formatMountTarget,
  formatTimestamp,
  formatUncDisplayPath,
  formatUptime,
  isEffectiveReadOnly,
} from "../../lib/format";
import { Badge, Button, EngineBadge, Modal } from "../ui/Primitives";

export function MountLogsModal({
  mount,
  onClose,
}: {
  mount: MountInfo | null;
  onClose: () => void;
}) {
  const [copied, setCopied] = useState(false);

  if (!mount) return null;

  const logText = (mount.logs ?? []).join("\n") || "(当前挂载进程尚无输出日志)";
  const targetLabel = formatMountTarget(mount);

  async function handleCopy() {
    try {
      await navigator.clipboard.writeText(logText);
      setCopied(true);
      setTimeout(() => setCopied(false), 1500);
    } catch {
      // ignore
    }
  }

  return (
    <Modal
      open={Boolean(mount)}
      onClose={onClose}
      title={
        <span className="inline-flex items-center gap-2">
          <Terminal className="w-4 h-4 text-[var(--accent-primary)]" />
          挂载进程实时日志 — {targetLabel}
        </span>
      }
      subtitle={`PID ${mount.pid} · 启动于 ${formatTimestamp(mount.startedAt)} · 运行 ${formatUptime(mount.startedAt)}`}
      widthClass="max-w-3xl"
      footer={
        <>
          <Button variant="secondary" size="sm" icon={<Copy className="w-3.5 h-3.5" />} onClick={handleCopy}>
            {copied ? "已复制" : "复制日志"}
          </Button>
          <Button variant="primary" size="sm" onClick={onClose}>
            关闭
          </Button>
        </>
      }
    >
      <div className="space-y-3">
        <div className="flex flex-wrap items-center gap-2 text-xs">
          <EngineBadge engine={mount.engine} />
          {mount.readOnlyForced ? (
            <Badge
              tone="warn"
              title={mount.readOnlyReason || "引擎已自动降级为只读"}
            >
              强制只读
            </Badge>
          ) : (
            <Badge tone={isEffectiveReadOnly(mount) ? "warn" : "ok"}>
              {isEffectiveReadOnly(mount) ? "RO 只读" : "RW 读写"}
            </Badge>
          )}
          {mount.uncPrefix && (
            <Badge tone="accent" className="font-mono-tech">
              <Network className="w-3 h-3" />
              {formatUncDisplayPath(mount.uncPrefix)}
            </Badge>
          )}
          {mount.subvol && (
            <Badge tone="neutral" className="font-mono-tech">
              subvol={mount.subvol}
            </Badge>
          )}
          {mount.part && mount.part > 0 && (
            <Badge tone="neutral" className="font-mono-tech">
              part=#{mount.part}
            </Badge>
          )}
          {mount.compress && mount.compress !== "none" && (
            <Badge tone="accent">compress={mount.compress}</Badge>
          )}
          {mount.discard && <Badge tone="neutral">discard</Badge>}
          {mount.sync && <Badge tone="neutral">sync</Badge>}
          {mount.hideDotFiles && <Badge tone="neutral">hide-dot-files</Badge>}
          {mount.caseSensitive && <Badge tone="neutral">case-sensitive</Badge>}
          {mount.enableStreams && <Badge tone="neutral">streams</Badge>}
          {mount.enableAcl && <Badge tone="warn">acl</Badge>}
        </div>

        {mount.readOnlyForced && mount.readOnlyReason && (
          <div className="rounded-md bg-[var(--status-warn-soft)] border border-[var(--status-warn)]/35 p-2.5 text-xs text-[var(--status-warn)]">
            强制只读降级原因：{mount.readOnlyReason}
          </div>
        )}

        <div className="rounded-md surface-well p-2.5 text-xs font-mono-tech text-[var(--text-muted)]">
          设备成员：{(mount.devices ?? []).join(" , ") || "-"}
        </div>

        <pre className="rounded-lg bg-[var(--bg-canvas)] border border-[var(--border-subtle)] p-3.5 text-xs font-mono-tech text-[var(--text-secondary)] max-h-96 overflow-auto whitespace-pre-wrap break-all leading-relaxed m-0">
          {logText}
        </pre>
      </div>
    </Modal>
  );
}
