import { useState } from "react";
import {
  Activity,
  CheckCircle2,
  ChevronDown,
  ChevronUp,
  Copy,
  Loader2,
  RefreshCw,
  Terminal,
  XCircle,
} from "lucide-react";
import type { JobRecord } from "../../api/types";
import { formatDuration, formatTimestamp } from "../../lib/format";
import { Badge, Button, EngineBadge } from "../ui/Primitives";

export function JobsDrawer({
  jobs,
  open,
  onToggle,
  onRefresh,
}: {
  jobs: JobRecord[];
  open: boolean;
  onToggle: () => void;
  onRefresh: () => void;
}) {
  const [filter, setFilter] = useState<"all" | "running" | "ok" | "error">("all");
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);

  const filtered = jobs.filter((j) => (filter === "all" ? true : j.status === filter));
  const selectedJob =
    filtered.find((j) => j.id === selectedId) ?? filtered[0] ?? null;
  const latest = jobs[0];
  const runningCount = jobs.filter((j) => j.status === "running").length;

  async function copyOutput(text: string) {
    try {
      await navigator.clipboard.writeText(text);
      setCopied(true);
      setTimeout(() => setCopied(false), 1500);
    } catch {
      // ignore clipboard errors
    }
  }

  return (
    <div className="shrink-0 border-t border-[var(--border-subtle)] bg-[var(--bg-surface)] z-20">
      <div
        role="button"
        tabIndex={0}
        onClick={onToggle}
        onKeyDown={(e) => {
          if (e.key === "Enter" || e.key === " ") {
            e.preventDefault();
            onToggle();
          }
        }}
        className="h-9 px-4 flex items-center justify-between gap-3 cursor-pointer hover:bg-[var(--bg-hover)]/60 transition-colors select-none"
      >
        <div className="flex items-center gap-2.5 min-w-0 text-xs">
          <Terminal className="w-3.5 h-3.5 text-[var(--accent-primary)] shrink-0" />
          <span className="font-semibold text-[var(--text-primary)] shrink-0">
            活动与任务控制台
          </span>
          {runningCount > 0 && (
            <Badge tone="accent" className="font-mono-tech">
              <Loader2 className="w-3 h-3 animate-spin" />
              {runningCount} 运行中
            </Badge>
          )}
          {latest ? (
            <span className="text-[var(--text-muted)] truncate font-mono-tech hidden sm:inline">
              最近：{latest.action} — {latest.summary || latest.status} (
              {formatDuration(latest.durationMs)})
            </span>
          ) : (
            <span className="text-[var(--text-muted)] hidden sm:inline">暂无历史操作</span>
          )}
        </div>
        <div className="flex items-center gap-2 text-xs text-[var(--text-muted)] shrink-0">
          <span className="font-mono-tech">{jobs.length} 条记录</span>
          {open ? <ChevronDown className="w-4 h-4" /> : <ChevronUp className="w-4 h-4" />}
        </div>
      </div>

      {open && (
        <div className="h-72 border-t border-[var(--border-subtle)] flex flex-col bg-[var(--bg-well)] animate-panel-reveal">
          <div className="px-4 py-2 border-b border-[var(--border-subtle)] bg-[var(--bg-elevated)] flex items-center justify-between gap-2">
            <div className="flex items-center gap-1">
              {(
                [
                  ["all", "全部"],
                  ["running", "运行中"],
                  ["ok", "成功"],
                  ["error", "失败"],
                ] as const
              ).map(([key, label]) => (
                <button
                  key={key}
                  type="button"
                  onClick={() => setFilter(key)}
                  className={`px-2 py-1 rounded text-xs cursor-pointer transition-colors ${
                    filter === key
                      ? "bg-[var(--accent-soft)] text-[var(--accent-primary)] font-medium"
                      : "text-[var(--text-muted)] hover:text-[var(--text-primary)]"
                  }`}
                >
                  {label}
                </button>
              ))}
            </div>
            <Button
              variant="ghost"
              size="xs"
              icon={<RefreshCw className="w-3 h-3" />}
              onClick={onRefresh}
            >
              刷新日志
            </Button>
          </div>

          <div className="flex-1 min-h-0 grid grid-cols-1 md:grid-cols-12">
            <div className="md:col-span-5 border-b md:border-b-0 md:border-r border-[var(--border-subtle)] overflow-y-auto divide-y divide-[var(--border-subtle)]">
              {filtered.length === 0 ? (
                <div className="p-6 text-center text-xs text-[var(--text-muted)]">
                  <Activity className="w-5 h-5 mx-auto mb-1.5 opacity-40" />
                  当前筛选下无任务记录
                </div>
              ) : (
                filtered.map((job) => {
                  const active = selectedJob?.id === job.id;
                  return (
                    <button
                      key={job.id}
                      type="button"
                      onClick={() => setSelectedId(job.id)}
                      className={`w-full text-left px-3.5 py-2.5 flex items-start gap-2.5 cursor-pointer transition-colors ${
                        active ? "bg-[var(--accent-soft)]" : "hover:bg-[var(--bg-hover)]/60"
                      }`}
                    >
                      {job.status === "running" ? (
                        <Loader2 className="w-3.5 h-3.5 text-[var(--accent-primary)] animate-spin mt-0.5 shrink-0" />
                      ) : job.status === "ok" ? (
                        <CheckCircle2 className="w-3.5 h-3.5 text-[var(--status-ok)] mt-0.5 shrink-0" />
                      ) : (
                        <XCircle className="w-3.5 h-3.5 text-[var(--status-danger)] mt-0.5 shrink-0" />
                      )}
                      <div className="min-w-0 flex-1">
                        <div className="flex items-center justify-between gap-2">
                          <span className="text-xs font-semibold font-mono-tech text-[var(--text-primary)] truncate">
                            {job.action}
                          </span>
                          <span className="text-[10px] font-mono-tech text-[var(--text-muted)] shrink-0">
                            {formatDuration(job.durationMs)}
                          </span>
                        </div>
                        <div className="text-[11px] text-[var(--text-secondary)] truncate mt-0.5">
                          {job.summary || job.volumeId || "-"}
                        </div>
                        <div className="flex items-center gap-2 mt-1 text-[10px] text-[var(--text-muted)] font-mono-tech">
                          <span>{formatTimestamp(job.time)}</span>
                          {job.engine && <EngineBadge engine={job.engine} compact />}
                        </div>
                      </div>
                    </button>
                  );
                })
              )}
            </div>

            <div className="md:col-span-7 flex flex-col min-h-0 bg-[var(--bg-canvas)]/70">
              {selectedJob ? (
                <>
                  <div className="px-3.5 py-2 border-b border-[var(--border-subtle)] flex items-center justify-between gap-2 text-xs">
                    <div className="flex items-center gap-2 min-w-0 font-mono-tech">
                      <span className="font-semibold text-[var(--text-primary)] truncate">
                        {selectedJob.action}
                      </span>
                      {selectedJob.volumeId && (
                        <span className="text-[var(--text-muted)] truncate">
                          卷 {selectedJob.volumeId}
                        </span>
                      )}
                    </div>
                    <Button
                      variant="ghost"
                      size="xs"
                      icon={<Copy className="w-3 h-3" />}
                      onClick={() => copyOutput(selectedJob.output || selectedJob.summary || "")}
                    >
                      {copied ? "已复制" : "复制输出"}
                    </Button>
                  </div>
                  <pre className="flex-1 p-3.5 overflow-auto text-xs font-mono-tech text-[var(--text-secondary)] whitespace-pre-wrap break-all leading-relaxed m-0">
                    {selectedJob.output || selectedJob.summary || "(无输出日志)"}
                  </pre>
                </>
              ) : (
                <div className="flex-1 flex items-center justify-center text-xs text-[var(--text-muted)]">
                  选择左侧任务以查看命令输出与诊断详情
                </div>
              )}
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
