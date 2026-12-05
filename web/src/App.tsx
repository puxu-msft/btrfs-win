import { useCallback, useEffect, useState } from "react";
import { AlertCircle } from "lucide-react";
import { api } from "./api/client";
import type {
  CreateVolumeRequest,
  DefenderExclusionRequest,
  DefenderStatus,
  EngineName,
  JobRecord,
  MountInfo,
  MountRequest,
  RegisterVolumeRequest,
  SystemInfo,
  VolumeSummary,
} from "./api/types";
import { formatDefenderErrorMessage } from "./lib/defender";
import { type AppRoute, parseRoute, routeToPath } from "./lib/route";
import { TopBar } from "./components/layout/TopBar";
import { Sidebar } from "./components/layout/Sidebar";
import { JobsDrawer } from "./components/layout/JobsDrawer";
import { OverviewPage } from "./components/overview/OverviewPage";
import { CreateVolumeWizard } from "./components/wizard/CreateVolumeWizard";
import { VolumeWorkspace } from "./components/workspace/VolumeWorkspace";
import {
  type MountedConflictState,
  MountedRetryModal,
} from "./components/ui/MountedRetryModal";
import { type ToastItem, ToastStack } from "./components/ui/ToastStack";
import { Button } from "./components/ui/Primitives";

function getInitialTheme(): "dark" | "light" {
  try {
    const saved = localStorage.getItem("btrfs-win-theme");
    if (saved === "light" || saved === "dark") return saved;
  } catch {
    // ignore storage restrictions
  }
  return "dark";
}

export function App() {
  const [theme, setTheme] = useState<"dark" | "light">(getInitialTheme);
  const [route, setRoute] = useState<AppRoute>(() =>
    parseRoute(window.location.pathname),
  );
  const [mobileNavOpen, setMobileNavOpen] = useState(false);
  const [jobsOpen, setJobsOpen] = useState(false);

  const [system, setSystem] = useState<SystemInfo | null>(null);
  const [volumes, setVolumes] = useState<VolumeSummary[]>([]);
  const [mounts, setMounts] = useState<MountInfo[]>([]);
  const [jobs, setJobs] = useState<JobRecord[]>([]);
  const [defenderStatus, setDefenderStatus] = useState<DefenderStatus | null>(null);
  const [defenderLoading, setDefenderLoading] = useState(false);
  const [preferredEngine, setPreferredEngine] = useState<EngineName>("go");
  const [loading, setLoading] = useState(false);
  const [bootError, setBootError] = useState<string | null>(null);

  const [toasts, setToasts] = useState<ToastItem[]>([]);
  const [mountedConflict, setMountedConflict] =
    useState<MountedConflictState | null>(null);

  const pushToast = useCallback(
    (tone: "ok" | "error" | "info", title: string, detail?: string) => {
      const id = `${Date.now()}-${Math.random().toString(36).slice(2, 7)}`;
      setToasts((prev) => [{ id, tone, title, detail }, ...prev].slice(0, 5));
      window.setTimeout(() => {
        setToasts((prev) => prev.filter((t) => t.id !== id));
      }, 5000);
    },
    [],
  );

  useEffect(() => {
    document.documentElement.classList.toggle("dark", theme === "dark");
    try {
      localStorage.setItem("btrfs-win-theme", theme);
    } catch {
      // ignore
    }
  }, [theme]);

  useEffect(() => {
    const onPop = () => setRoute(parseRoute(window.location.pathname));
    window.addEventListener("popstate", onPop);
    return () => window.removeEventListener("popstate", onPop);
  }, []);

  const navigate = useCallback((next: AppRoute) => {
    setRoute(next);
    const nextPath = routeToPath(next);
    if (window.location.pathname !== nextPath) {
      window.history.pushState({}, "", nextPath);
    }
  }, []);

  const refreshDefender = useCallback(async (silent = false) => {
    if (!silent) setDefenderLoading(true);
    try {
      const def = await api.getDefenderStatus();
      setDefenderStatus(def);
    } catch (err) {
      if (!silent) {
        setDefenderStatus({
          available: false,
          isAdmin: false,
          antivirusEnabled: false,
          realTimeProtectionEnabled: false,
          tamperProtected: false,
          canManage: false,
          exclusionPaths: [],
          exclusionProcesses: [],
          error: err instanceof Error ? err.message : String(err),
        });
      }
    } finally {
      if (!silent) setDefenderLoading(false);
    }
  }, []);

  const refreshAll = useCallback(async (silent = false) => {
    if (!silent) setLoading(true);
    try {
      const [sysRes, volRes, mntRes, jobRes] = await Promise.all([
        api.getSystem(),
        api.getVolumes(),
        api.getMounts(),
        api.getJobs(),
      ]);
      setSystem(sysRes);
      setVolumes(volRes);
      setMounts(mntRes);
      setJobs(jobRes);
      setBootError(null);
      setPreferredEngine((curr) => {
        if (sysRes.engines.some((e) => e.name === curr && e.available)) {
          return curr;
        }
        const firstAvail = sysRes.engines.find((e) => e.available);
        return firstAvail ? firstAvail.name : curr;
      });
      void refreshDefender(silent);
    } catch (err) {
      if (!silent) {
        setBootError(
          err instanceof Error
            ? err.message
            : "无法连接到 Btrfs-Win 后端控制面 (/api/v1)",
        );
      }
    } finally {
      if (!silent) setLoading(false);
    }
  }, [refreshDefender]);

  const refreshJobsOnly = useCallback(async () => {
    try {
      const list = await api.getJobs();
      setJobs(list);
    } catch {
      // ignore background poll failures
    }
  }, []);

  useEffect(() => {
    void refreshAll();
  }, [refreshAll]);

  // Lightweight live poll: faster when jobs are running, gentle otherwise
  const hasRunningJobs = jobs.some((j) => j.status === "running");
  useEffect(() => {
    const intervalMs = hasRunningJobs ? 3000 : 12000;
    const timer = window.setInterval(() => {
      void refreshAll(true);
    }, intervalMs);
    return () => window.clearInterval(timer);
  }, [hasRunningJobs, refreshAll]);

  async function handleMount(req: MountRequest) {
    try {
      const mnt = await api.createMount(req);
      pushToast("ok", `已挂载至 ${mnt.mountPoint}`, `引擎：${mnt.engine} · PID ${mnt.pid}`);
      await refreshAll(true);
    } catch (err) {
      pushToast("error", "挂载失败", err instanceof Error ? err.message : String(err));
      throw err;
    }
  }

  async function handleUnmount(mount: MountInfo) {
    try {
      await api.unmount(mount.id);
      pushToast("ok", `已安全卸载 ${mount.mountPoint}`);
      await refreshAll(true);
    } catch (err) {
      pushToast("error", "卸载失败", err instanceof Error ? err.message : String(err));
      throw err;
    }
  }

  async function handleRegister(req: RegisterVolumeRequest) {
    try {
      const discovered = await api.registerVolumes(req);
      pushToast(
        "ok",
        `已发现并登记 ${discovered.length} 个卷`,
        discovered.map((v) => v.label || v.name).join(", "),
      );
      await refreshAll(true);
    } catch (err) {
      pushToast("error", "登记卷失败", err instanceof Error ? err.message : String(err));
      throw err;
    }
  }

  async function handleDeleteVolume(vol: VolumeSummary, deleteFiles: boolean) {
    try {
      await api.deleteVolume(vol.id, deleteFiles);
      pushToast(
        "ok",
        deleteFiles ? `已删除卷与底层镜像 ${vol.label || vol.name}` : `已移出登记表 ${vol.label || vol.name}`,
      );
      if (route.page === "volume" && route.volumeId === vol.id) {
        navigate({ page: "overview" });
      }
      await refreshAll(true);
    } catch (err) {
      pushToast("error", "移除卷失败", err instanceof Error ? err.message : String(err));
      throw err;
    }
  }

  async function handleCreateVolume(req: CreateVolumeRequest) {
    try {
      const res = await api.createVolume(req);
      pushToast(
        "ok",
        `已创建 Btrfs 卷 ${res.volume.label || res.volume.name}`,
        res.mount ? `并自动挂载至 ${res.mount.mountPoint}` : undefined,
      );
      await refreshAll(true);
      navigate({ page: "volume", volumeId: res.volume.id, tab: "overview" });
    } catch (err) {
      pushToast("error", "创建卷失败", err instanceof Error ? err.message : String(err));
      throw err;
    }
  }

  async function handleUpdateDefenderExclusion(req: DefenderExclusionRequest) {
    try {
      const res = await api.updateDefenderExclusion(req);
      setDefenderStatus(res.status);
      pushToast(
        "ok",
        req.action === "add"
          ? `已按需添加 Defender 排除`
          : `已撤销 Defender 排除并恢复防护`,
        `${req.kind === "path" ? "路径" : "进程"}：${res.target || req.target}`,
      );
      void refreshJobsOnly();
    } catch (err) {
      pushToast(
        "error",
        req.action === "add" ? "添加 Defender 排除失败" : "撤销 Defender 排除失败",
        formatDefenderErrorMessage(err),
      );
      throw err;
    }
  }

  async function handleUnmountAndRetry(conflict: MountedConflictState) {
    if (!conflict.mount) return;
    await handleUnmount(conflict.mount);
    setMountedConflict(null);
    await conflict.retry();
  }

  const currentVolume =
    route.page === "volume"
      ? volumes.find((v) => v.id === route.volumeId)
      : undefined;
  const currentMount =
    route.page === "volume"
      ? mounts.find(
          (m) => m.volumeId === route.volumeId || m.id === currentVolume?.mountId,
        )
      : undefined;

  return (
    <div className="h-screen flex flex-col overflow-hidden console-atmosphere text-[var(--text-primary)]">
      <TopBar
        system={system}
        jobs={jobs}
        theme={theme}
        loading={loading}
        onToggleTheme={() => setTheme((t) => (t === "dark" ? "light" : "dark"))}
        onRefresh={() => void refreshAll()}
        onToggleJobs={() => setJobsOpen((o) => !o)}
        onToggleMobileNav={() => setMobileNavOpen((o) => !o)}
        onGoHome={() => navigate({ page: "overview" })}
      />

      <div className="flex-1 min-h-0 flex overflow-hidden">
        <Sidebar
          route={route}
          volumes={volumes}
          engines={system?.engines ?? []}
          preferredEngine={preferredEngine}
          mobileOpen={mobileNavOpen}
          onCloseMobile={() => setMobileNavOpen(false)}
          onNavigate={navigate}
          onSelectEngine={setPreferredEngine}
        />

        <main className="flex-1 min-w-0 overflow-y-auto p-4 sm:p-6">
          <div className="max-w-[1440px] mx-auto space-y-4">
            {bootError && (
              <div className="rounded-lg border border-[var(--status-danger)]/40 bg-[var(--status-danger-soft)] p-3.5 flex flex-wrap items-center justify-between gap-3 text-xs text-[var(--status-danger)]">
                <div className="flex items-center gap-2">
                  <AlertCircle className="w-4 h-4 shrink-0" />
                  <span>
                    后端控制面暂不可达（<code>/api/v1</code>）：{bootError}
                  </span>
                </div>
                <Button variant="secondary" size="xs" onClick={() => void refreshAll()}>
                  重新连接
                </Button>
              </div>
            )}

            {route.page === "overview" && (
              <OverviewPage
                system={system}
                volumes={volumes}
                mounts={mounts}
                defenderStatus={defenderStatus}
                defenderLoading={defenderLoading}
                preferredEngine={preferredEngine}
                onNavigate={navigate}
                onMount={handleMount}
                onUnmount={handleUnmount}
                onRegister={handleRegister}
                onDeleteVolume={handleDeleteVolume}
                onRefreshDefender={() => refreshDefender(false)}
                onUpdateDefenderExclusion={handleUpdateDefenderExclusion}
              />
            )}

            {route.page === "create" && (
              <CreateVolumeWizard
                system={system}
                preferredEngine={preferredEngine}
                onCreate={handleCreateVolume}
                onCancel={() => navigate({ page: "overview" })}
              />
            )}

            {route.page === "volume" && (
              <VolumeWorkspace
                volumeId={route.volumeId}
                tab={route.tab}
                volume={currentVolume}
                activeMount={currentMount}
                system={system}
                preferredEngine={preferredEngine}
                onSelectTab={(nextTab) =>
                  navigate({
                    page: "volume",
                    volumeId: route.volumeId,
                    tab: nextTab,
                  })
                }
                onBack={() => navigate({ page: "overview" })}
                onMount={handleMount}
                onUnmount={handleUnmount}
                onRefreshAll={() => refreshAll(true)}
                onToast={pushToast}
                onMountedConflict={setMountedConflict}
              />
            )}
          </div>
        </main>
      </div>

      <JobsDrawer
        jobs={jobs}
        open={jobsOpen}
        onToggle={() => setJobsOpen((o) => !o)}
        onRefresh={() => void refreshJobsOnly()}
      />

      <MountedRetryModal
        conflict={mountedConflict}
        onClose={() => setMountedConflict(null)}
        onUnmountAndRetry={handleUnmountAndRetry}
      />

      <ToastStack
        toasts={toasts}
        onDismiss={(id) => setToasts((prev) => prev.filter((t) => t.id !== id))}
      />
    </div>
  );
}

export default App;
