import type {
  DefenderExclusionKind,
  DefenderStatus,
  EngineInfo,
  MountInfo,
  VolumeSummary,
} from "../api/types";
import { ApiError } from "../api/client";

export interface DefenderCandidate {
  id: string;
  category: "mount" | "volume" | "engine";
  kind: DefenderExclusionKind;
  /** Canonical target passed when adding an exclusion (e.g. "Z:\\", "D:\\vols\\dev.vhdx", "btrfs-win-go.exe"). */
  target: string;
  /** Exact entry currently matched in Defender exclusion list (used when removing so removal matches verbatim). */
  matchedEntry?: string;
  label: string;
  detail: string;
  excluded: boolean;
}

export function normalizeWindowsPathForCompare(raw: string): string {
  const trimmed = raw.trim().replace(/\//g, "\\");
  if (!trimmed) return "";
  // Drive letter forms: "Z:", "Z:\", "z:\\" -> "z:"
  const driveMatch = trimmed.match(/^([a-zA-Z]):\\*$/);
  if (driveMatch) {
    return `${driveMatch[1].toLowerCase()}:`;
  }
  return trimmed.replace(/\\+$/, "").toLowerCase();
}

export function formatMountExclusionTarget(mountPoint: string): string {
  const trimmed = mountPoint.trim().replace(/\//g, "\\");
  if (/^[a-zA-Z]:$/.test(trimmed)) {
    return `${trimmed.toUpperCase()}\\`;
  }
  if (/^[a-zA-Z]:\\+$/.test(trimmed)) {
    return `${trimmed[0].toUpperCase()}:\\`;
  }
  return trimmed;
}

export function extractExeBasename(rawPath: string): string {
  const trimmed = rawPath.trim().replace(/\//g, "\\");
  if (!trimmed) return "";
  const idx = trimmed.lastIndexOf("\\");
  return idx >= 0 ? trimmed.slice(idx + 1) : trimmed;
}

export function findMatchedPathExclusion(
  target: string,
  exclusionPaths: readonly string[],
): string | undefined {
  const key = normalizeWindowsPathForCompare(target);
  if (!key) return undefined;
  return exclusionPaths.find((p) => normalizeWindowsPathForCompare(p) === key);
}

export function findMatchedProcessExclusion(
  processNameOrPath: string,
  fullPath: string | undefined,
  exclusionProcesses: readonly string[],
): string | undefined {
  const baseKey = extractExeBasename(processNameOrPath).toLowerCase();
  const fullKey = fullPath ? normalizeWindowsPathForCompare(fullPath) : "";
  return exclusionProcesses.find((entry) => {
    const entryNorm = normalizeWindowsPathForCompare(entry);
    const entryBase = extractExeBasename(entry).toLowerCase();
    return (
      (baseKey !== "" && entryBase === baseKey) ||
      (fullKey !== "" && entryNorm === fullKey)
    );
  });
}

export function isMountExcluded(
  mountPoint: string,
  status: DefenderStatus | null | undefined,
): boolean {
  if (!status || !status.available) return false;
  return Boolean(findMatchedPathExclusion(mountPoint, status.exclusionPaths));
}

function isPhysicalDevicePath(p: string): boolean {
  const trimmed = p.trim();
  return /^\\\\[.?]\\/i.test(trimmed);
}

export function buildDefenderCandidates(
  mounts: readonly MountInfo[],
  volumes: readonly VolumeSummary[],
  engines: readonly EngineInfo[],
  status: DefenderStatus | null | undefined,
): DefenderCandidate[] {
  const exclusionPaths = status?.exclusionPaths ?? [];
  const exclusionProcesses = status?.exclusionProcesses ?? [];
  const candidates: DefenderCandidate[] = [];
  const seenPathKeys = new Set<string>();
  const seenProcKeys = new Set<string>();

  for (const m of mounts) {
    if (!m.mountPoint?.trim() || m.mountPoint.trim().startsWith("\\\\")) continue;
    const target = formatMountExclusionTarget(m.mountPoint);
    const key = normalizeWindowsPathForCompare(target);
    if (!key || seenPathKeys.has(key)) continue;
    seenPathKeys.add(key);
    const matched = findMatchedPathExclusion(target, exclusionPaths);
    candidates.push({
      id: `mount:${key}`,
      category: "mount",
      kind: "path",
      target,
      matchedEntry: matched,
      label: `挂载盘符 ${target}`,
      detail: `${m.volName || m.volumeId} · ${m.engine} (${m.readOnly ? "RO" : "RW"})`,
      excluded: Boolean(matched),
    });
  }

  for (const vol of volumes) {
    if (vol.kind === "physical") continue;
    for (const dev of vol.devices ?? []) {
      if (!dev?.trim() || isPhysicalDevicePath(dev)) continue;
      const key = normalizeWindowsPathForCompare(dev);
      if (!key || seenPathKeys.has(key)) continue;
      seenPathKeys.add(key);
      const matched = findMatchedPathExclusion(dev, exclusionPaths);
      candidates.push({
        id: `volume:${key}`,
        category: "volume",
        kind: "path",
        target: dev.trim(),
        matchedEntry: matched,
        label: extractExeBasename(dev) || dev.trim(),
        detail: `${vol.label || vol.name || vol.id} · ${dev.trim()}`,
        excluded: Boolean(matched),
      });
    }
  }

  for (const eng of engines) {
    if (!eng.available) continue;
    const exeName =
      extractExeBasename(eng.path) || `btrfs-win-${eng.name}.exe`;
    const key = exeName.toLowerCase();
    if (!key || seenProcKeys.has(key)) continue;
    seenProcKeys.add(key);
    const matched = findMatchedProcessExclusion(
      exeName,
      eng.path,
      exclusionProcesses,
    );
    candidates.push({
      id: `engine:${key}`,
      category: "engine",
      kind: "process",
      target: exeName,
      matchedEntry: matched,
      label: exeName,
      detail: eng.path || `${eng.name} 引擎进程`,
      excluded: Boolean(matched),
    });
  }

  return candidates;
}

export function formatDefenderErrorMessage(err: unknown): string {
  if (err instanceof ApiError) {
    switch (err.code) {
      case "CONFIRMATION_REQUIRED":
        return `需要显式风险确认后才可执行：${err.message}`;
      case "UNSAFE_TARGET":
        return `目标路径不安全，已被安全策略拦截（例如系统盘根目录）：${err.message}`;
      case "ELEVATION_REQUIRED":
        return `需要以管理员权限启动控制面才可修改 Defender 排除项：${err.message}`;
      default:
        return err.message;
    }
  }
  return err instanceof Error ? err.message : String(err);
}
