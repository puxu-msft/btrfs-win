import { useCallback, useEffect, useState } from "react";
import { AlertCircle } from "lucide-react";
import { ApiError, api } from "./api/client";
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
import { formatMountTarget } from "./lib/format";
import { type AppRoute, parseRoute, routeToPath } from "./lib/route";
import { TopBar } from "./components/layout/TopBar";
import { Sidebar } from "./components/layout/Sidebar";
import { JobsDrawer } from "./components/layout/JobsDrawer";
import { OverviewPage } from "./components/overview/OverviewPage";
import {
  type CreateVolumeOutcome,
  CreateVolumeWizard,
} from "./components/wizard/CreateVolumeWizard";
import { VolumeWorkspace } from "./components/workspace/VolumeWorkspace";
import {
  type MountedConflictState,
  MountedRetryModal,
} from "./components/ui/MountedRetryModal";
import {
  type ToastItem,
  type ToastTone,
  ToastStack,
} from "./components/ui/ToastStack";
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
    (tone: ToastTone, title: string, detail?: string) => {
      const id = `${Date.now()}-${Math.random().toString(36).slice(2, 7)}`;
      setToasts((prev) => [{ id, tone, title, detail }, ...prev].slice(0, 5));
      window.setTimeout(() => {
        setToasts((prev) => prev.filter((t) => t.id !== id));
      }, 6000);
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
      pushToast("ok", `已挂载至 ${formatMountTarget(mnt)}`, `引擎：${mnt.engine} · PID ${mnt.pid}`);
      await refreshAll(true);
    } catch (err) {
      pushToast("error", "挂载失败", err instanceof Error ? err.message : String(err));
      throw err;
    }
  }

  async function handleUnmount(mount: MountInfo) {
    try {
      await api.unmount(mount.id);
      pushToast("ok", `已安全卸载 ${formatMountTarget(mount)}`);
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
      const res = await api.deleteVolume(vol.id, deleteFiles);
      const displayName = vol.label || vol.name || vol.id;

      if (res.failedFiles.length > 0) {
        const failureLines = res.failedFiles
          .map((f) => `${f.path}: ${f.error}`)
          .join("\n");
        const partialTitle = res.deleted
          ? `卷 ${displayName} 已移出登记表，但部分底层镜像删除失败`
          : `删除卷 ${displayName} 的底层镜像失败`;
        pushToast(
          res.deleted ? "warn" : "error",
          partialTitle,
          res.warning ? `${res.warning}\n${failureLines}` : failureLines,
        );
      } else if (deleteFiles && (!res.filesDeleted || !res.ok)) {
        pushToast(
          "warn",
          `卷 ${displayName} 已移出登记表，但底层镜像文件未确认全部删除`,
          res.warning || "请检查宿主机磁盘上是否存在残留的 .img / .vhdx 文件。",
        );
      } else if (!res.ok) {
        pushToast(
          "warn",
          `移除卷 ${displayName} 未完全成功`,
          res.warning || "请刷新确认卷状态。",
        );
      } else {
        pushToast(
          "ok",
          deleteFiles
            ? `已删除卷与底层镜像 ${displayName}`
            : `已移出登记表 ${displayName}`,
        );
      }

      if (res.deleted && route.page === "volume" && route.volumeId === vol.id) {
        navigate({ page: "overview" });
      }
      await refreshAll(true);
    } catch (err) {
      pushToast("error", "移除卷失败", err instanceof Error ? err.message : String(err));
      throw err;
    }
  }

  async function handleCreateVolume(
    req: CreateVolumeRequest,
  ): Promise<CreateVolumeOutcome | void> {
    try {
      const res = await api.createVolume(req);
      const displayName = res.volume.label || res.volume.name || req.label || req.name;
      const mountErr = res.mountError || res.autoMountError;
      const autoMountIncomplete = Boolean(req.autoMount && (!res.mount || mountErr));

      await refreshAll(true);

      if (autoMountIncomplete) {
        const reason =
          mountErr ||
          res.warning ||
          "卷已创建并登记，但自动挂载未能完成；请检查 WinFsp 或盘符占用后手动挂载。";
        pushToast("warn", `卷 ${displayName} 已创建成功，但自动挂载失败`, reason);
        return { volume: res.volume, mountError: reason };
      }

      pushToast(
        "ok",
        `已创建 Btrfs 卷 ${displayName}`,
        res.mount ? `并自动挂载至 ${formatMountTarget(res.mount)}` : undefined,
      );
      navigate({ page: "volume", volumeId: res.volume.id, tab: "overview" });
      return { volume: res.volume };
    } catch (err) {
      const isPartialAutoMountFailure =
        err instanceof ApiError &&
        (err.code === "AUTO_MOUNT_FAILED" ||
          (req.autoMount && err.code === "ENGINE_NOT_AVAILABLE") ||
          Boolean(err.volume));

      if (isPartialAutoMountFailure) {
        let createdVolume = err.volume;
        await refreshAll(true);
        if (!createdVolume) {
          try {
            const latestVols = await api.getVolumes();
            setVolumes(latestVols);
            createdVolume = latestVols.find(
              (v) =>
                v.label === req.label ||
                v.name === req.name ||
                (req.paths.length > 0 &&
                  v.devices.some(
                    (d) => d.toLowerCase() === req.paths[0].toLowerCase(),
                  )),
            );
          } catch {
            // keep refreshed state
          }
        }
        const displayName =
          createdVolume?.label || createdVolume?.name || req.label || req.name;
        pushToast("warn", `卷 ${displayName} 已创建成功，但自动挂载失败`, err.message);
        return { volume: createdVolume, mountError: err.message };
      }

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

  async function handleUnmountAndRetry(
    conflict: MountedConflictState,
    resolvedMountId: string,
    resolvedMount?: MountInfo,
  ) {
    if (!resolvedMountId) {
      throw new Error("缺少有效的冲突挂载 ID，无法执行自动卸载。");
    }
    const targetLabel = resolvedMount
      ? formatMountTarget(resolvedMount)
      : conflict.mountPoint || resolvedMountId;
    try {
      const unmountRes = await api.unmount(resolvedMountId);
      if (unmountRes && unmountRes.ok === false) {
        throw new Error(`卸载 ${targetLabel} 未确认成功，已中止离线重试`);
      }
      pushToast("ok", `已安全卸载 ${targetLabel}`);
      await refreshAll(true);
    } catch (err) {
      pushToast(
        "error",
        `卸载 ${targetLabel} 失败，已中止重试`,
        err instanceof Error ? err.message : String(err),
      );
      throw err;
    }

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
                onOpenVolume={(volumeId) =>
                  navigate({ page: "volume", volumeId, tab: "overview" })
                }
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
