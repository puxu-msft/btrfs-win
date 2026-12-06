import {
  ChevronRight,
  Database,
  HardDrive,
  LayoutDashboard,
  PlusCircle,
  X,
} from "lucide-react";
import type { EngineInfo, EngineName, VolumeSummary } from "../../api/types";
import type { AppRoute } from "../../lib/route";
import { engineDisplayName, formatBytes, volumeKindLabel } from "../../lib/format";

export function Sidebar({
  route,
  volumes,
  engines,
  preferredEngine,
  mobileOpen,
  onCloseMobile,
  onNavigate,
  onSelectEngine,
}: {
  route: AppRoute;
  volumes: VolumeSummary[];
  engines: EngineInfo[];
  preferredEngine: EngineName;
  mobileOpen: boolean;
  onCloseMobile: () => void;
  onNavigate: (route: AppRoute) => void;
  onSelectEngine: (engine: EngineName) => void;
}) {
  const navItems = [
    {
      id: "overview",
      label: "总览与挂载",
      sub: "仪表盘 · 活跃盘符 · 引擎矩阵",
      icon: LayoutDashboard,
      active: route.page === "overview",
      onClick: () => {
        onNavigate({ page: "overview" });
        onCloseMobile();
      },
    },
    {
      id: "create",
      label: "构造 Btrfs 卷",
      sub: "镜像 / VHDX / 物理盘 DevDrive",
      icon: PlusCircle,
      active: route.page === "create",
      onClick: () => {
        onNavigate({ page: "create" });
        onCloseMobile();
      },
    },
  ];

  const content = (
    <aside className="w-64 shrink-0 h-full bg-[var(--bg-surface)] border-r border-[var(--border-subtle)] flex flex-col">
      <div className="p-3 space-y-1">
        <div className="flex items-center justify-between px-2 pb-1.5">
          <span className="text-[11px] font-semibold uppercase tracking-wider text-[var(--text-muted)]">
            控制台视图
          </span>
          <button
            type="button"
            onClick={onCloseMobile}
            className="lg:hidden p-1 text-[var(--text-muted)] hover:text-[var(--text-primary)] cursor-pointer"
            aria-label="关闭侧边栏"
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        {navItems.map((item) => {
          const Icon = item.icon;
          return (
            <button
              key={item.id}
              type="button"
              onClick={item.onClick}
              className={`w-full text-left px-3 py-2 rounded-lg flex items-start gap-2.5 transition-colors cursor-pointer border ${
                item.active
                  ? "bg-[var(--accent-soft)] border-[var(--accent-primary)]/35 text-[var(--text-primary)]"
                  : "border-transparent text-[var(--text-secondary)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
              }`}
            >
              <Icon
                className={`w-4 h-4 mt-0.5 shrink-0 ${
                  item.active ? "text-[var(--accent-primary)]" : "text-[var(--text-muted)]"
                }`}
              />
              <div className="min-w-0">
                <div className="text-sm font-medium leading-tight">{item.label}</div>
                <div className="text-[11px] text-[var(--text-muted)] mt-0.5 truncate">
                  {item.sub}
                </div>
              </div>
            </button>
          );
        })}
      </div>

      <div className="px-3 py-2.5 border-y border-[var(--border-subtle)] bg-[var(--bg-well)]/50">
        <div className="text-[11px] font-semibold uppercase tracking-wider text-[var(--text-muted)] px-1 mb-2">
          默认执行引擎
        </div>
        <div className="grid grid-cols-3 gap-1">
          {(["go", "csharp", "zig"] as EngineName[]).map((engName) => {
            const info = engines.find((e) => e.name === engName);
            const available = info ? info.available : true;
            const selected = preferredEngine === engName;
            const dotColor =
              engName === "go"
                ? "var(--engine-go)"
                : engName === "csharp"
                  ? "var(--engine-csharp)"
                  : "var(--engine-zig)";
            return (
              <button
                key={engName}
                type="button"
                onClick={() => onSelectEngine(engName)}
                disabled={!available}
                title={
                  available
                    ? `切换默认执行引擎为 ${engineDisplayName(engName)}`
                    : `${engineDisplayName(engName)} 不可用`
                }
                className={`px-2 py-1.5 rounded text-xs font-mono-tech flex items-center justify-center gap-1 border transition-colors cursor-pointer disabled:opacity-35 disabled:cursor-not-allowed ${
                  selected
                    ? "bg-[var(--bg-surface)] border-[var(--accent-primary)] text-[var(--text-primary)] font-semibold shadow-xs"
                    : "bg-transparent border-[var(--border-subtle)] text-[var(--text-secondary)] hover:bg-[var(--bg-hover)]"
                }`}
              >
                <span
                  className="w-1.5 h-1.5 rounded-full shrink-0"
                  style={{ backgroundColor: dotColor }}
                />
                <span>{engName === "csharp" ? "C#" : engName === "go" ? "Go" : "Zig"}</span>
              </button>
            );
          })}
        </div>
      </div>

      <div className="flex-1 overflow-y-auto p-3">
        <div className="flex items-center justify-between px-2 mb-2">
          <span className="text-[11px] font-semibold uppercase tracking-wider text-[var(--text-muted)]">
            已登记卷 ({volumes.length})
          </span>
        </div>

        {volumes.length === 0 ? (
          <div className="px-2 py-6 text-center rounded-lg border border-dashed border-[var(--border-subtle)] text-xs text-[var(--text-muted)]">
            <Database className="w-5 h-5 mx-auto mb-1.5 opacity-50" />
            尚无已登记的 Btrfs 卷
          </div>
        ) : (
          <div className="space-y-1">
            {volumes.map((vol) => {
              const active = route.page === "volume" && route.volumeId === vol.id;
              return (
                <button
                  key={vol.id}
                  type="button"
                  onClick={() => {
                    onNavigate({ page: "volume", volumeId: vol.id, tab: "overview" });
                    onCloseMobile();
                  }}
                  className={`w-full text-left px-2.5 py-2 rounded-lg border transition-colors cursor-pointer group ${
                    active
                      ? "bg-[var(--accent-soft)] border-[var(--accent-primary)]/40 text-[var(--text-primary)]"
                      : "border-transparent hover:bg-[var(--bg-hover)] text-[var(--text-secondary)]"
                  }`}
                >
                  <div className="flex items-center justify-between gap-2">
                    <div className="flex items-center gap-1.5 min-w-0">
                      <HardDrive
                        className={`w-3.5 h-3.5 shrink-0 ${
                          vol.mounted ? "text-[var(--status-ok)]" : "text-[var(--text-muted)]"
                        }`}
                      />
                      <span className="text-xs font-semibold truncate text-[var(--text-primary)]">
                        {vol.label || vol.name || vol.id}
                      </span>
                    </div>
                    {vol.mounted ? (
                      <span className="px-1.5 py-0.2 rounded text-[10px] font-mono-tech font-semibold bg-[var(--status-ok-soft)] text-[var(--status-ok)] border border-[var(--status-ok)]/25 shrink-0 max-w-[96px] truncate">
                        {vol.mountPoint || "UNC"}
                      </span>
                    ) : (
                      <ChevronRight className="w-3.5 h-3.5 text-[var(--text-muted)] opacity-0 group-hover:opacity-100 shrink-0" />
                    )}
                  </div>
                  <div className="mt-1 flex items-center justify-between text-[10px] text-[var(--text-muted)] font-mono-tech">
                    <span>{volumeKindLabel(vol.kind)}</span>
                    <span>{formatBytes(vol.totalBytes)}</span>
                  </div>
                </button>
              );
            })}
          </div>
        )}
      </div>
    </aside>
  );

  return (
    <>
      <div className="hidden lg:block h-full">{content}</div>
      {mobileOpen && (
        <div
          className="fixed inset-0 z-40 lg:hidden bg-black/55 backdrop-blur-[1px] flex"
          onMouseDown={(e) => {
            if (e.target === e.currentTarget) onCloseMobile();
          }}
        >
          {content}
        </div>
      )}
    </>
  );
}
