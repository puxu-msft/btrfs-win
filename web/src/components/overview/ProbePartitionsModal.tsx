import { useEffect, useState } from "react";
import { RefreshCw, ScanSearch } from "lucide-react";
import type { ProbeVolumeResponse } from "../../api/types";
import { api } from "../../api/client";
import { formatBytes, formatHex, partitionSchemeBadge } from "../../lib/format";
import { Badge, Button, Modal } from "../ui/Primitives";

export function ProbePartitionsModal({
  open,
  title,
  devicePath,
  onClose,
}: {
  open: boolean;
  title: string;
  devicePath: string;
  onClose: () => void;
}) {
  const [loading, setLoading] = useState(false);
  const [result, setResult] = useState<ProbeVolumeResponse | null>(null);
  const [error, setError] = useState<string | null>(null);

  async function runProbe() {
    if (!devicePath) return;
    setLoading(true);
    setError(null);
    try {
      const res = await api.probeVolume(devicePath);
      setResult(res);
    } catch (err) {
      setResult(null);
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    if (open && devicePath) {
      void runProbe();
    } else if (!open) {
      setResult(null);
      setError(null);
    }
  }, [open, devicePath]);

  const schemeInfo = result ? partitionSchemeBadge(result.scheme) : null;

  return (
    <Modal
      open={open}
      onClose={onClose}
      title={
        <span className="inline-flex items-center gap-2">
          <ScanSearch className="w-4 h-4 text-[var(--accent-primary)]" />
          MBR / GPT 分区探测 — {title}
        </span>
      }
      subtitle={devicePath}
      widthClass="max-w-2xl"
      footer={
        <>
          <Button
            variant="secondary"
            size="sm"
            loading={loading}
            icon={!loading ? <RefreshCw className="w-3.5 h-3.5" /> : undefined}
            onClick={() => void runProbe()}
          >
            重新探测
          </Button>
          <Button variant="primary" size="sm" onClick={onClose}>
            关闭
          </Button>
        </>
      }
    >
      <div className="space-y-3 text-xs">
        {loading && !result && (
          <div className="py-8 text-center text-[var(--text-muted)]">
            正在读取设备扇区并扫描 MBR / GPT 分区表与 Btrfs 签名…
          </div>
        )}

        {error && (
          <div className="rounded-md bg-[var(--status-danger-soft)] border border-[var(--status-danger)]/35 p-3 text-[var(--status-danger)]">
            探测失败：{error}
          </div>
        )}

        {result && schemeInfo && (
          <>
            <div className="flex items-center justify-between p-2.5 rounded-md surface-well">
              <span className="text-[var(--text-secondary)]">识别到的分区表方案</span>
              <Badge tone={schemeInfo.tone} className="font-mono-tech">
                {schemeInfo.label}
              </Badge>
            </div>

            {result.partitions.length === 0 ? (
              <div className="p-6 text-center rounded-lg surface-well text-[var(--text-muted)]">
                {schemeInfo.emptyHint}
              </div>
            ) : (
              <div className="overflow-x-auto rounded-lg border border-[var(--border-subtle)] bg-[var(--bg-surface)]">
                <table className="w-full text-left border-collapse text-xs">
                  <thead>
                    <tr className="border-b border-[var(--border-subtle)] bg-[var(--bg-well)] text-[11px] text-[var(--text-muted)]">
                      <th className="py-2 px-3 font-medium">分区号 / 名称</th>
                      <th className="py-2 px-3 font-medium">起始偏移</th>
                      <th className="py-2 px-3 font-medium">容量</th>
                      <th className="py-2 px-3 font-medium">文件系统 / FSID</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-[var(--border-subtle)] font-mono-tech">
                    {result.partitions.map((p) => (
                      <tr key={p.index} className="hover:bg-[var(--bg-hover)]/40">
                        <td className="py-2 px-3 text-[var(--text-primary)] whitespace-nowrap">
                          <span className="font-semibold">
                            {result.scheme === "raw" && p.index === 0
                              ? "整盘 (RAW)"
                              : `#${p.index}`}
                          </span>
                          {p.name && (
                            <span className="ml-1.5 text-[var(--text-muted)]">{p.name}</span>
                          )}
                        </td>
                        <td className="py-2 px-3 text-[var(--text-secondary)] whitespace-nowrap">
                          {formatHex(p.startOffset)}{" "}
                          <span className="text-[var(--text-muted)]">
                            ({formatBytes(p.startOffset)})
                          </span>
                        </td>
                        <td className="py-2 px-3 text-[var(--text-secondary)] whitespace-nowrap">
                          {formatBytes(p.length)}
                        </td>
                        <td className="py-2 px-3">
                          {p.isBtrfs ? (
                            <div className="flex flex-wrap items-center gap-1.5">
                              <Badge tone="ok">Btrfs</Badge>
                              {p.label && (
                                <span className="text-[var(--text-primary)] font-semibold">
                                  {p.label}
                                </span>
                              )}
                              {p.fsid && (
                                <span className="text-[11px] text-[var(--text-muted)]">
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
          </>
        )}
      </div>
    </Modal>
  );
}
