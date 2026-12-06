export function formatBytes(bytes: number | undefined | null, decimals = 1): string {
  if (bytes === undefined || bytes === null || Number.isNaN(bytes) || bytes < 0) {
    return "0 B";
  }
  if (bytes === 0) return "0 B";
  const k = 1024;
  const units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];
  const i = Math.min(Math.floor(Math.log(bytes) / Math.log(k)), units.length - 1);
  const val = bytes / Math.pow(k, i);
  const fixed = i === 0 ? val.toFixed(0) : val.toFixed(val >= 100 ? 0 : decimals);
  return `${fixed} ${units[i]}`;
}

export function formatDuration(ms: number | undefined | null): string {
  if (ms === undefined || ms === null || Number.isNaN(ms) || ms < 0) return "-";
  if (ms < 1000) return `${Math.round(ms)} ms`;
  const sec = ms / 1000;
  if (sec < 60) return `${sec.toFixed(sec < 10 ? 2 : 1)} s`;
  const min = Math.floor(sec / 60);
  const remSec = Math.round(sec % 60);
  if (min < 60) return `${min}m ${remSec}s`;
  const hrs = Math.floor(min / 60);
  return `${hrs}h ${min % 60}m`;
}

export function formatUptime(startedAt: string | undefined): string {
  if (!startedAt) return "-";
  const ts = Date.parse(startedAt);
  if (Number.isNaN(ts)) return startedAt;
  const diff = Math.max(0, Date.now() - ts);
  return formatDuration(diff);
}

export function formatTimestamp(value: string | undefined): string {
  if (!value) return "-";
  const d = new Date(value);
  if (Number.isNaN(d.getTime())) return value;
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}

export function formatHex(val: number | string | undefined | null): string {
  if (val === undefined || val === null) return "0x0";
  if (typeof val === "string") {
    return val.startsWith("0x") || val.startsWith("0X") ? val : val;
  }
  return `0x${val.toString(16)}`;
}

export function percent(used: number, total: number): number {
  if (!total || total <= 0) return 0;
  return Math.min(100, Math.max(0, (used / total) * 100));
}

export function joinPosixPath(base: string, child: string): string {
  const cleanChild = child.replace(/^\/+/, "");
  if (!base || base === "/") return `/${cleanChild}`;
  return `${base.replace(/\/+$/, "")}/${cleanChild}`;
}

export function parentPosixPath(path: string): string {
  const norm = path.replace(/\/+$/, "");
  if (!norm || norm === "/") return "/";
  const idx = norm.lastIndexOf("/");
  if (idx <= 0) return "/";
  return norm.slice(0, idx);
}

export function engineDisplayName(engine: string | undefined): string {
  switch (engine) {
    case "go":
      return "Go";
    case "csharp":
      return "C# .NET 11";
    case "zig":
      return "Zig";
    default:
      return engine || "默认";
  }
}

export function volumeKindLabel(kind: string): string {
  switch (kind) {
    case "image":
      return "Raw .img";
    case "vhdx":
      return "VHDX";
    case "physical":
      return "物理磁盘";
    case "raid":
      return "多盘 RAID";
    default:
      return kind;
  }
}

export function parseSizeInputToBytes(amount: number, unit: "MiB" | "GiB" | "TiB"): number {
  if (!Number.isFinite(amount) || amount <= 0) return 0;
  const mult =
    unit === "TiB" ? 1024 ** 4 : unit === "GiB" ? 1024 ** 3 : 1024 ** 2;
  return Math.round(amount * mult);
}

/**
 * Normalize user input into WinFsp's canonical single-leading-backslash UNC prefix
 * (e.g. "myvol" -> "\\btrfs\\myvol", "\\\\btrfs\\myvol" -> "\\btrfs\\myvol").
 */
export function normalizeUncPrefix(raw: string): string {
  const cleaned = raw.trim().replace(/\//g, "\\").replace(/\\+$/, "");
  if (!cleaned) return "";
  const stripped = cleaned.replace(/^\\+/, "");
  if (!stripped) return "";
  if (stripped.includes("\\")) {
    return `\\${stripped}`;
  }
  return `\\btrfs\\${stripped}`;
}

/** Convert canonical UNC prefix ("\\btrfs\\myvol") into Windows Explorer display path ("\\\\btrfs\\myvol"). */
export function formatUncDisplayPath(uncPrefix: string | undefined): string {
  if (!uncPrefix) return "";
  const norm = normalizeUncPrefix(uncPrefix);
  return norm ? `\\${norm}` : "";
}

export function isUncMount(m: { mountPoint?: string; uncPrefix?: string }): boolean {
  if (m.uncPrefix && m.uncPrefix.trim() !== "") return true;
  return Boolean(m.mountPoint && m.mountPoint.trim().startsWith("\\\\"));
}

/** Human-readable mount target: returns "\\\\btrfs\\share" for UNC mounts or drive letter/path. */
export function formatMountTarget(m: { mountPoint?: string; uncPrefix?: string }): string {
  const mp = (m.mountPoint ?? "").trim();
  if (mp) {
    return mp;
  }
  if (m.uncPrefix) {
    return formatUncDisplayPath(m.uncPrefix);
  }
  return "-";
}

export function defaultUncShareSlug(labelOrName: string | undefined): string {
  const slug = (labelOrName || "share")
    .trim()
    .replace(/[^a-zA-Z0-9_-]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .toLowerCase();
  return slug || "share";
}

export function partitionSchemeBadge(scheme: "none" | "raw" | "mbr" | "gpt"): {
  label: string;
  tone: "neutral" | "accent" | "ok";
  emptyHint: string;
} {
  switch (scheme) {
    case "gpt":
      return {
        label: "GPT 分区表",
        tone: "accent",
        emptyHint: "检测到 GPT 分区表，但当前没有分区项。",
      };
    case "mbr":
      return {
        label: "MBR 分区表",
        tone: "accent",
        emptyHint: "检测到 MBR 分区表，但当前没有分区项。",
      };
    case "raw":
      return {
        label: "裸盘 Btrfs (RAW)",
        tone: "ok",
        emptyHint: "整盘直接格式化为裸盘 Btrfs（无分区表，可直接整盘登记或挂载，无需指定分区号）。",
      };
    default:
      return {
        label: "未识别分区 / 文件系统 (none)",
        tone: "neutral",
        emptyHint: "未检测到 MBR/GPT 分区表，也未识别到裸盘 Btrfs Superblock 签名。",
      };
  }
}

export function isEffectiveReadOnly(m: {
  readOnly?: boolean;
  readOnlyForced?: boolean;
}): boolean {
  return Boolean(m.readOnly || m.readOnlyForced);
}
