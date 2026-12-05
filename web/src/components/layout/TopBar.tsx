import {
  Activity,
  Cpu,
  HardDrive,
  Menu,
  Moon,
  RefreshCw,
  Server,
  ShieldCheck,
  ShieldX,
  Sun,
} from "lucide-react";
import type { JobRecord, SystemInfo } from "../../api/types";
import { Badge, Button, EngineBadge } from "../ui/Primitives";

export function TopBar({
  system,
  jobs,
  theme,
  loading,
  onToggleTheme,
  onRefresh,
  onToggleJobs,
  onToggleMobileNav,
  onGoHome,
}: {
  system: SystemInfo | null;
  jobs: JobRecord[];
  theme: "dark" | "light";
  loading: boolean;
  onToggleTheme: () => void;
  onRefresh: () => void;
  onToggleJobs: () => void;
  onToggleMobileNav: () => void;
  onGoHome: () => void;
}) {
  const runningJobs = jobs.filter((j) => j.status === "running").length;
  const failedJobs = jobs.filter((j) => j.status === "error").length;

  const cpLabel =
    system?.controlPlane === "csharp"
      ? `C# .NET 11 NativeAOT`
      : system?.controlPlane === "go"
        ? `Go 控制面`
        : "连接后端中…";

  const activeIsas = Array.from(
    new Set(
      (system?.engines ?? [])
        .filter((e) => e.available)
        .flatMap((e) => e.activeIsa ?? []),
    ),
  ).slice(0, 4);

  return (
    <header className="h-13 shrink-0 border-b border-[var(--border-subtle)] bg-[var(--bg-surface)]/95 backdrop-blur-md px-3 lg:px-4 flex items-center justify-between gap-3 z-30">
      <div className="flex items-center gap-2.5 min-w-0">
        <button
          type="button"
          onClick={onToggleMobileNav}
          className="lg:hidden p-1.5 rounded-md text-[var(--text-secondary)] hover:bg-[var(--bg-hover)] cursor-pointer"
          aria-label="打开导航菜单"
        >
          <Menu className="w-4 h-4" />
        </button>

        <button
          type="button"
          onClick={onGoHome}
          className="flex items-center gap-2.5 text-left group cursor-pointer"
        >
          <div className="w-7 h-7 rounded-md bg-[var(--bg-well)] border border-[var(--border-strong)] flex items-center justify-center relative overflow-hidden">
            <HardDrive className="w-4 h-4 text-[var(--accent-primary)]" />
            <span className="absolute bottom-0.5 right-0.5 w-1.5 h-1.5 rounded-full bg-[var(--status-ok)]" />
          </div>
          <div className="leading-none">
            <div className="text-sm font-semibold tracking-tight text-[var(--text-primary)] group-hover:text-[var(--accent-primary)] transition-colors">
              Btrfs-Win 控制台
            </div>
            <div className="text-[10px] text-[var(--text-muted)] font-mono-tech mt-0.5 hidden sm:block">
              STORAGE &amp; DEVDRIVE CONSOLE
            </div>
          </div>
        </button>

        <div className="hidden md:flex items-center gap-1.5 pl-2 ml-1 border-l border-[var(--border-subtle)]">
          <Badge tone="accent" className="font-mono-tech">
            <Server className="w-3 h-3" />
            <span>{cpLabel}</span>
            {system?.version && <span className="opacity-75">{system.version}</span>}
          </Badge>
          {system?.listenAddr && (
            <span
              className="text-[11px] font-mono-tech text-[var(--text-muted)] hidden xl:inline"
              title={`API 控制面监听地址：${system.listenAddr}`}
            >
              {system.listenAddr}
            </span>
          )}
        </div>
      </div>

      <div className="flex items-center gap-2 overflow-x-auto">
        <div className="hidden lg:flex items-center gap-1.5">
          {(system?.engines ?? []).map((eng) => (
            <div
              key={eng.name}
              title={
                eng.available
                  ? `${eng.name}: ${eng.path}\nISA: ${(eng.activeIsa ?? []).join(", ") || "标量"}`
                  : `${eng.name}: 未检测到可执行文件`
              }
            >
              <EngineBadge engine={eng.name} available={eng.available} compact />
            </div>
          ))}
        </div>

        {activeIsas.length > 0 && (
          <div
            className="hidden xl:flex items-center gap-1 pl-2 border-l border-[var(--border-subtle)]"
            title={`已激活 SIMD 指令集：${activeIsas.join(", ")}`}
          >
            <Cpu className="w-3.5 h-3.5 text-[var(--text-muted)]" />
            {activeIsas.map((isa) => (
              <span
                key={isa}
                className="px-1.5 py-0.5 text-[10px] font-mono-tech font-medium rounded bg-[var(--accent-soft)] text-[var(--accent-primary)] border border-[var(--accent-primary)]/20"
              >
                {isa}
              </span>
            ))}
          </div>
        )}

        <div className="hidden sm:flex items-center pl-2 border-l border-[var(--border-subtle)]">
          {system ? (
            system.winfspInstalled ? (
              <Badge tone="ok" className="font-mono-tech">
                <ShieldCheck className="w-3 h-3" />
                <span>WinFsp {system.winfspVersion || "已就绪"}</span>
              </Badge>
            ) : (
              <Badge tone="danger">
                <ShieldX className="w-3 h-3" />
                <span>未检测到 WinFsp</span>
              </Badge>
            )
          ) : (
            <Badge tone="neutral">检测驱动中…</Badge>
          )}
        </div>

        <Button
          variant="secondary"
          size="xs"
          onClick={onToggleJobs}
          className="font-mono-tech"
          title="打开活动与任务控制台"
        >
          <Activity
            className={`w-3.5 h-3.5 ${
              runningJobs > 0
                ? "text-[var(--accent-primary)] animate-pulse"
                : failedJobs > 0
                  ? "text-[var(--status-danger)]"
                  : "text-[var(--text-muted)]"
            }`}
          />
          <span className="hidden sm:inline">任务</span>
          <span className="px-1 rounded bg-[var(--bg-well)] text-[10px] text-[var(--text-primary)]">
            {runningJobs > 0 ? `${runningJobs} 运行中` : jobs.length}
          </span>
        </Button>

        <Button
          variant="ghost"
          size="xs"
          onClick={onRefresh}
          loading={loading}
          title="刷新系统、卷与挂载状态"
          aria-label="刷新状态"
        >
          {!loading && <RefreshCw className="w-3.5 h-3.5" />}
        </Button>

        <Button
          variant="ghost"
          size="xs"
          onClick={onToggleTheme}
          title={theme === "dark" ? "切换到浅色主题" : "切换到深色主题"}
          aria-label="切换主题"
        >
          {theme === "dark" ? <Sun className="w-3.5 h-3.5" /> : <Moon className="w-3.5 h-3.5" />}
        </Button>
      </div>
    </header>
  );
}
