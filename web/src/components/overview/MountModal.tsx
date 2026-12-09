import { useEffect, useState } from "react";
import {
  ChevronDown,
  ChevronRight,
  GitBranch,
  HardDrive,
  HardDriveUpload,
  Network,
  ScanSearch,
  SlidersHorizontal,
} from "lucide-react";
import type {
  EngineInfo,
  EngineName,
  MountRequest,
  ProbeVolumeResponse,
  SubvolumeInfo,
  VolumeSummary,
} from "../../api/types";
import { api } from "../../api/client";
import { COMPRESSION_OPTIONS } from "../../lib/raid";
import {
  defaultUncShareSlug,
  engineDisplayName,
  formatBytes,
  formatHex,
  formatUncDisplayPath,
  normalizeUncPrefix,
  partitionSchemeBadge,
} from "../../lib/format";
import { Badge, Button, FieldLabel, Modal, inputBaseCls } from "../ui/Primitives";

export function MountModal({
  open,
  volume,
  freeDriveLetters,
  engines,
  defaultEngine,
  subvols: providedSubvols,
  onClose,
  onSubmit,
}: {
  open: boolean;
  volume: VolumeSummary | null;
  freeDriveLetters: string[];
  engines: EngineInfo[];
  defaultEngine: EngineName;
  subvols?: SubvolumeInfo[];
  onClose: () => void;
  onSubmit: (req: MountRequest) => Promise<void>;
}) {
  const [mountMode, setMountMode] = useState<"drive" | "unc">("drive");
  const [mountPoint, setMountPoint] = useState("Z:");
  const [uncInput, setUncInput] = useState("");
  const [engine, setEngine] = useState<EngineName>(defaultEngine);
  const [readOnly, setReadOnly] = useState(false);
  const [sync, setSync] = useState(false);
  const [compress, setCompress] = useState("zstd");
  const [discard, setDiscard] = useState(true);
  const [volName, setVolName] = useState("");
  const [subvol, setSubvol] = useState("");
  const [subvols, setSubvols] = useState<SubvolumeInfo[]>([]);
  const [subvolsLoading, setSubvolsLoading] = useState(false);
  const [partInput, setPartInput] = useState("");
  const [probeResult, setProbeResult] = useState<ProbeVolumeResponse | null>(null);
  const [probeLoading, setProbeLoading] = useState(false);
  const [probeError, setProbeError] = useState<string | null>(null);

  // Advanced options: ADS streams enabled by default; other flags strictly false by default
  const [advancedOpen, setAdvancedOpen] = useState(false);
  const [hideDotFiles, setHideDotFiles] = useState(false);
  const [caseSensitive, setCaseSensitive] = useState(false);
  const [enableStreams, setEnableStreams] = useState(true);
  const [enableAcl, setEnableAcl] = useState(false);

  const [busy, setBusy] = useState(false);

  useEffect(() => {
    if (open && volume) {
      const preferredLetter = freeDriveLetters.includes("Z:")
        ? "Z:"
        : freeDriveLetters[0] || "Z:";
      setMountMode("drive");
      setMountPoint(preferredLetter);
      setUncInput(`\\btrfs\\${defaultUncShareSlug(volume.label || volume.name || volume.id)}`);
      const avail = engines.find((e) => e.name === defaultEngine && e.available)
        ? defaultEngine
        : (engines.find((e) => e.available)?.name ?? defaultEngine);
      setEngine(avail);
      setReadOnly(false);
      setSync(false);
      setCompress("zstd");
      setDiscard(true);
      setVolName(volume.label || volume.name || "");
      setSubvol("");
      setPartInput("");
      setProbeResult(null);
      setProbeError(null);
      setAdvancedOpen(false);
      setHideDotFiles(false);
      setCaseSensitive(false);
      setEnableStreams(true);
      setEnableAcl(false);
      setBusy(false);
    }
  }, [open, volume, freeDriveLetters, engines, defaultEngine]);

  useEffect(() => {
    if (!open || !volume) return;
    if (providedSubvols) {
      setSubvols(providedSubvols);
      setSubvolsLoading(false);
      return;
    }
    let cancelled = false;
    setSubvolsLoading(true);
    api
      .getSubvols(volume.id, engine)
      .then((res) => {
        if (!cancelled) setSubvols(res.subvols ?? []);
      })
      .catch(() => {
        if (!cancelled) setSubvols([]);
      })
      .finally(() => {
        if (!cancelled) setSubvolsLoading(false);
      });
    return () => {
      cancelled = true;
    };
  }, [open, volume, engine, providedSubvols]);

  if (!volume) return null;

  const normalizedUnc = normalizeUncPrefix(uncInput);
  const uncDisplayPath = formatUncDisplayPath(normalizedUnc);
  const parsedPart = partInput.trim() ? Number(partInput.trim()) : undefined;
  const partValid =
    parsedPart === undefined || (Number.isInteger(parsedPart) && parsedPart >= 1);
  const targetReady =
    mountMode === "drive" ? mountPoint.trim().length > 0 : normalizedUnc.length > 0;
  const enabledAdvancedCount = [
    hideDotFiles,
    caseSensitive,
    enableStreams,
    enableAcl,
  ].filter(Boolean).length;

  const primaryDevice = (volume.devices ?? [])[0] || "";

  async function handleProbePartitions() {
    if (!primaryDevice || probeLoading) return;
    setProbeLoading(true);
    setProbeError(null);
    try {
      const res = await api.probeVolume(primaryDevice);
      setProbeResult(res);
      const firstBtrfs = res.partitions.find((p) => p.isBtrfs);
      if (firstBtrfs && firstBtrfs.index >= 1 && !partInput.trim()) {
        setPartInput(String(firstBtrfs.index));
      } else if (res.scheme === "raw") {
        setPartInput("");
      }
    } catch (err) {
      setProbeError(err instanceof Error ? err.message : String(err));
    } finally {
      setProbeLoading(false);
    }
  }

  async function handleMount() {
    if (!volume || !targetReady || !partValid || busy) return;
    setBusy(true);
    try {
      const payload: MountRequest = {
        volumeId: volume.id,
        mountPoint: mountMode === "drive" ? mountPoint.trim() : "",
        uncPrefix: mountMode === "unc" ? normalizedUnc : undefined,
        subvol: subvol.trim() || undefined,
        part: parsedPart,
        hideDotFiles,
        caseSensitive,
        enableStreams,
        enableAcl,
        engine,
        readOnly,
        sync,
        compress,
        discard,
        volName: volName.trim() || undefined,
      };
      await onSubmit(payload);
      onClose();
    } finally {
      setBusy(false);
    }
  }

  const mountButtonLabel =
    mountMode === "unc"
      ? `立即挂载 (${uncDisplayPath || "UNC"})`
      : `立即挂载 (${mountPoint || "盘符"})`;

  return (
    <Modal
      open={open}
      onClose={busy ? () => {} : onClose}
      title="挂载 Btrfs 卷"
      subtitle={`${volume.label || volume.name} (${volume.devices.length} 块设备)`}
      widthClass="max-w-xl"
      footer={
        <>
          <Button variant="secondary" size="sm" onClick={onClose} disabled={busy}>
            取消
          </Button>
          <Button
            variant="primary"
            size="sm"
            loading={busy}
            disabled={!targetReady || !partValid}
            icon={<HardDriveUpload className="w-3.5 h-3.5" />}
            onClick={handleMount}
          >
            {mountButtonLabel}
          </Button>
        </>
      }
    >
      <div className="space-y-4">
        {/* Mount mode switcher: Drive letter vs UNC share */}
        <div className="space-y-2">
          <div className="grid grid-cols-2 gap-1.5 p-1 rounded-lg surface-well">
            <button
              type="button"
              onClick={() => setMountMode("drive")}
              className={`py-1.5 px-2.5 rounded-md text-xs font-medium inline-flex items-center justify-center gap-1.5 cursor-pointer transition-colors ${
                mountMode === "drive"
                  ? "bg-[var(--bg-surface)] text-[var(--text-primary)] shadow-xs border border-[var(--border-subtle)]"
                  : "text-[var(--text-muted)] hover:text-[var(--text-primary)]"
              }`}
            >
              <HardDrive className="w-3.5 h-3.5" />
              <span>Windows 盘符 (Z:)</span>
            </button>
            <button
              type="button"
              onClick={() => setMountMode("unc")}
              className={`py-1.5 px-2.5 rounded-md text-xs font-medium inline-flex items-center justify-center gap-1.5 cursor-pointer transition-colors ${
                mountMode === "unc"
                  ? "bg-[var(--bg-surface)] text-[var(--text-primary)] shadow-xs border border-[var(--border-subtle)]"
                  : "text-[var(--text-muted)] hover:text-[var(--text-primary)]"
              }`}
            >
              <Network className="w-3.5 h-3.5" />
              <span>UNC 网络共享 (\\btrfs\...)</span>
            </button>
          </div>

          {(mountMode === "unc" || volume.kind === "physical") && (
            <div className="rounded-md border border-[var(--accent-primary)]/30 bg-[var(--accent-soft)] px-3 py-2 text-[11px] leading-relaxed text-[var(--text-secondary)]">
              提示：挂载实体物理盘时推荐采用 <span className="font-mono-tech text-[var(--text-primary)]">UNC 网络共享 (\\btrfs\&lt;name&gt;)</span>，可绕过 Windows UAC 管理员与普通会话之间的盘符隔离。
            </div>
          )}
        </div>

        <div className="grid grid-cols-1 sm:grid-cols-2 gap-3.5">
          {mountMode === "drive" ? (
            <FieldLabel label="目标盘符 / 挂载目录" hint="支持盘符 Z: 或空目录">
              <div className="flex gap-2">
                <select
                  aria-label="选择空闲盘符"
                  className={`${inputBaseCls} font-mono-tech w-24 shrink-0`}
                  value={freeDriveLetters.includes(mountPoint) ? mountPoint : "__custom__"}
                  onChange={(e) => {
                    if (e.target.value !== "__custom__") setMountPoint(e.target.value);
                  }}
                >
                  {freeDriveLetters.map((letter) => (
                    <option key={letter} value={letter}>
                      {letter}
                    </option>
                  ))}
                  <option value="__custom__">自定义</option>
                </select>
                <input
                  type="text"
                  aria-label="挂载点路径"
                  className={`${inputBaseCls} font-mono-tech`}
                  value={mountPoint}
                  onChange={(e) => setMountPoint(e.target.value)}
                  placeholder="Z: 或 C:\mnt\btrfs"
                />
              </div>
            </FieldLabel>
          ) : (
            <FieldLabel
              label="UNC 共享前缀 (uncPrefix)"
              hint={uncDisplayPath ? `访问路径：${uncDisplayPath}` : "示例：\\btrfs\\myvol"}
            >
              <input
                type="text"
                aria-label="UNC 共享前缀"
                className={`${inputBaseCls} font-mono-tech`}
                value={uncInput}
                onChange={(e) => setUncInput(e.target.value)}
                placeholder="\btrfs\myvol"
              />
            </FieldLabel>
          )}

          <FieldLabel label="执行引擎" hint="自由切换三套实现">
            <select
              aria-label="挂载执行引擎"
              className={`${inputBaseCls} font-mono-tech`}
              value={engine}
              onChange={(e) => setEngine(e.target.value as EngineName)}
            >
              {(["go", "csharp", "zig"] as EngineName[]).map((name) => {
                const info = engines.find((e) => e.name === name);
                const avail = info ? info.available : true;
                return (
                  <option key={name} value={name} disabled={!avail}>
                    {engineDisplayName(name)} {!avail ? "(不可用)" : ""}
                  </option>
                );
              })}
            </select>
          </FieldLabel>
        </div>

        {/* Subvol & Partition selectors */}
        <div className="grid grid-cols-1 sm:grid-cols-2 gap-3.5">
          <FieldLabel
            label="挂载子卷（可选，-subvol）"
            hint={subvolsLoading ? "加载子卷列表中…" : "留空则挂载默认子卷"}
          >
            <div className="flex gap-2">
              {subvols.length > 0 && (
                <select
                  aria-label="选择挂载子卷"
                  className={`${inputBaseCls} font-mono-tech w-36 shrink-0`}
                  value={subvols.some((s) => s.path === subvol) ? subvol : ""}
                  onChange={(e) => setSubvol(e.target.value)}
                >
                  <option value="">默认子卷</option>
                  {subvols.map((s) => (
                    <option key={s.id} value={s.path}>
                      #{s.id} {s.path}
                    </option>
                  ))}
                </select>
              )}
              <input
                type="text"
                aria-label="指定挂载子卷"
                className={`${inputBaseCls} font-mono-tech`}
                value={subvol}
                onChange={(e) => setSubvol(e.target.value)}
                placeholder="默认子卷，如 @ 或 256"
              />
            </div>
          </FieldLabel>

          <FieldLabel label="指定分区号（可选，-part）" hint="1-based MBR/GPT 分区">
            <div className="flex gap-2">
              <input
                type="number"
                min={1}
                step={1}
                aria-label="目标分区号"
                className={`${inputBaseCls} font-mono-tech`}
                value={partInput}
                onChange={(e) => setPartInput(e.target.value)}
                placeholder="自动探测"
              />
              {primaryDevice && (
                <Button
                  variant="secondary"
                  size="sm"
                  loading={probeLoading}
                  icon={<ScanSearch className="w-3.5 h-3.5" />}
                  onClick={() => void handleProbePartitions()}
                  title={`探测 ${primaryDevice} 的 MBR/GPT 分区`}
                >
                  探测
                </Button>
              )}
            </div>
          </FieldLabel>
        </div>

        {probeError && (
          <div className="rounded-md bg-[var(--status-danger-soft)] border border-[var(--status-danger)]/35 px-3 py-2 text-xs text-[var(--status-danger)]">
            分区探测失败：{probeError}
          </div>
        )}

        {probeResult && (() => {
          const schemeInfo = partitionSchemeBadge(probeResult.scheme);
          return (
            <div className="rounded-lg surface-well p-3 space-y-2 text-xs">
              <div className="flex items-center justify-between gap-2">
                <span className="font-medium text-[var(--text-secondary)]">
                  分区探测结果（{primaryDevice}）
                </span>
                <Badge tone={schemeInfo.tone} className="font-mono-tech">
                  {schemeInfo.label}
                </Badge>
              </div>
              {probeResult.partitions.length === 0 ? (
                <div className="text-[11px] text-[var(--text-muted)]">
                  {schemeInfo.emptyHint}
                </div>
              ) : (
                <div className="space-y-1">
                  {probeResult.partitions.map((p) => {
                    const isRawWholeDisk = probeResult.scheme === "raw" && p.index === 0;
                    const selected = isRawWholeDisk
                      ? partInput.trim() === ""
                      : partInput.trim() === String(p.index);
                    return (
                      <button
                        key={p.index}
                        type="button"
                        onClick={() => setPartInput(isRawWholeDisk ? "" : String(p.index))}
                        className={`w-full text-left px-2.5 py-1.5 rounded border flex items-center justify-between gap-2 font-mono-tech text-[11px] cursor-pointer transition-colors ${
                          selected
                            ? "bg-[var(--accent-soft)] border-[var(--accent-primary)] text-[var(--text-primary)]"
                            : "bg-[var(--bg-surface)] border-[var(--border-subtle)] text-[var(--text-secondary)] hover:bg-[var(--bg-hover)]"
                        }`}
                      >
                        <span className="flex items-center gap-1.5 min-w-0 truncate">
                          <span className="font-semibold text-[var(--text-primary)]">
                            {isRawWholeDisk ? "整盘 (RAW)" : `#${p.index}`}
                          </span>
                          {p.isBtrfs && <Badge tone="ok">Btrfs</Badge>}
                          {p.label && <span className="truncate">{p.label}</span>}
                          {!p.label && p.name && <span className="truncate">{p.name}</span>}
                        </span>
                        <span className="text-[var(--text-muted)] shrink-0">
                          @{formatHex(p.startOffset)} · {formatBytes(p.length)}
                        </span>
                      </button>
                    );
                  })}
                </div>
              )}
            </div>
          );
        })()}

        <div className="grid grid-cols-1 sm:grid-cols-2 gap-3.5">
          <FieldLabel label="透明写入压缩">
            <select
              className={inputBaseCls}
              value={compress}
              onChange={(e) => setCompress(e.target.value)}
              disabled={readOnly}
            >
              {COMPRESSION_OPTIONS.map((opt) => (
                <option key={opt.id} value={opt.id}>
                  {opt.label}
                </option>
              ))}
            </select>
          </FieldLabel>

          <FieldLabel label="Windows 资源管理器卷名" hint="可选">
            <input
              type="text"
              className={inputBaseCls}
              value={volName}
              onChange={(e) => setVolName(e.target.value)}
              placeholder="BtrfsDevDrive"
            />
          </FieldLabel>
        </div>

        <div className="grid grid-cols-1 sm:grid-cols-3 gap-2.5 pt-1">
          <label className="flex items-center gap-2 p-2.5 rounded-md surface-well cursor-pointer text-xs">
            <input
              type="checkbox"
              checked={readOnly}
              onChange={(e) => setReadOnly(e.target.checked)}
              className="accent-sky-500"
            />
            <div>
              <div className="font-medium text-[var(--text-primary)]">只读挂载 (RO)</div>
              <div className="text-[10px] text-[var(--text-muted)]">保护原始镜像</div>
            </div>
          </label>
          <label className="flex items-center gap-2 p-2.5 rounded-md surface-well cursor-pointer text-xs">
            <input
              type="checkbox"
              checked={sync}
              onChange={(e) => setSync(e.target.checked)}
              disabled={readOnly}
              className="accent-sky-500"
            />
            <div>
              <div className="font-medium text-[var(--text-primary)]">同步落盘 (Sync)</div>
              <div className="text-[10px] text-[var(--text-muted)]">每次写入刷事务</div>
            </div>
          </label>
          <label className="flex items-center gap-2 p-2.5 rounded-md surface-well cursor-pointer text-xs">
            <input
              type="checkbox"
              checked={discard}
              onChange={(e) => setDiscard(e.target.checked)}
              disabled={readOnly}
              className="accent-sky-500"
            />
            <div>
              <div className="font-medium text-[var(--text-primary)]">异步 Discard</div>
              <div className="text-[10px] text-[var(--text-muted)]">自动回收稀疏块</div>
            </div>
          </label>
        </div>

        {/* Collapsible Advanced Options (ADS streams enabled by default; others opt-in) */}
        <div className="rounded-lg border border-[var(--border-subtle)] bg-[var(--bg-well)]/60 overflow-hidden">
          <button
            type="button"
            onClick={() => setAdvancedOpen((v) => !v)}
            aria-expanded={advancedOpen}
            className="w-full px-3 py-2 flex items-center justify-between gap-2 text-xs font-medium text-[var(--text-secondary)] hover:text-[var(--text-primary)] hover:bg-[var(--bg-hover)]/50 transition-colors cursor-pointer"
          >
            <span className="inline-flex items-center gap-2">
              <SlidersHorizontal className="w-3.5 h-3.5 text-[var(--accent-primary)]" />
              <span>高级挂载选项</span>
            </span>
            <span className="inline-flex items-center gap-1.5 text-[11px] font-mono-tech text-[var(--text-muted)]">
              <span>{enabledAdvancedCount > 0 ? `已开启 ${enabledAdvancedCount} 项` : "全部关闭"}</span>
              {advancedOpen ? (
                <ChevronDown className="w-3.5 h-3.5" />
              ) : (
                <ChevronRight className="w-3.5 h-3.5" />
              )}
            </span>
          </button>

          {advancedOpen && (
            <div className="px-3 pb-3 pt-2 border-t border-[var(--border-subtle)] grid grid-cols-1 sm:grid-cols-2 gap-2.5">
              <label className="flex items-start gap-2 p-2.5 rounded-md bg-[var(--bg-surface)] border border-[var(--border-subtle)] cursor-pointer text-xs">
                <input
                  type="checkbox"
                  checked={hideDotFiles}
                  onChange={(e) => setHideDotFiles(e.target.checked)}
                  className="mt-0.5 accent-sky-500"
                />
                <div>
                  <div className="font-medium text-[var(--text-primary)]">
                    隐藏点文件 <code className="font-mono-tech text-[10px] text-[var(--text-muted)]">-hide-dot-files</code>
                  </div>
                  <div className="text-[10px] text-[var(--text-muted)] mt-0.5">
                    自动为 `.git` / `.env` 等点文件添加 Windows 隐藏属性
                  </div>
                </div>
              </label>

              <label className="flex items-start gap-2 p-2.5 rounded-md bg-[var(--bg-surface)] border border-[var(--border-subtle)] cursor-pointer text-xs">
                <input
                  type="checkbox"
                  checked={caseSensitive}
                  onChange={(e) => setCaseSensitive(e.target.checked)}
                  className="mt-0.5 accent-sky-500"
                />
                <div>
                  <div className="font-medium text-[var(--text-primary)]">
                    大小写敏感 <code className="font-mono-tech text-[10px] text-[var(--text-muted)]">-case-sensitive</code>
                  </div>
                  <div className="text-[10px] text-[var(--text-muted)] mt-0.5">
                    严格区分文件名大小写（部分旧版 Win32 软件可能不兼容）
                  </div>
                </div>
              </label>

              <label className="flex items-start gap-2 p-2.5 rounded-md bg-[var(--bg-surface)] border border-[var(--border-subtle)] cursor-pointer text-xs">
                <input
                  type="checkbox"
                  checked={enableStreams}
                  onChange={(e) => setEnableStreams(e.target.checked)}
                  className="mt-0.5 accent-sky-500"
                />
                <div>
                  <div className="font-medium text-[var(--text-primary)]">
                    NTFS 备用数据流 ADS <code className="font-mono-tech text-[10px] text-[var(--text-muted)]">默认启用 / -no-streams</code>
                  </div>
                  <div className="text-[10px] text-[var(--text-muted)] mt-0.5">
                    将 `file:stream` 映射至扩展属性（如 Zone.Identifier、SmartScreen），取消勾选将以 `-no-streams` 关闭
                  </div>
                </div>
              </label>

              <label className="flex items-start gap-2 p-2.5 rounded-md bg-[var(--bg-surface)] border border-[var(--status-warn)]/35 cursor-pointer text-xs">
                <input
                  type="checkbox"
                  checked={enableAcl}
                  onChange={(e) => setEnableAcl(e.target.checked)}
                  className="mt-0.5 accent-amber-500"
                />
                <div>
                  <div className="font-medium text-[var(--text-primary)]">
                    持久安全描述符 ACL <code className="font-mono-tech text-[10px] text-[var(--text-muted)]">-acl</code>
                  </div>
                  <div className="text-[10px] text-[var(--status-warn)] mt-0.5 leading-snug">
                    默认关闭：启用后 Windows DACL 将持久化写入卷元数据，可能限制跨用户或提权会话访问，请确认需要后再开启。
                  </div>
                </div>
              </label>
            </div>
          )}
        </div>

        {subvol.trim() && (
          <div className="flex items-center gap-1.5 text-[11px] font-mono-tech text-[var(--accent-primary)]">
            <GitBranch className="w-3.5 h-3.5 shrink-0" />
            <span>将仅挂载子卷：{subvol.trim()}</span>
          </div>
        )}

        <p className="text-[11px] leading-relaxed text-[var(--text-muted)] rounded-md surface-well px-3 py-2 m-0">
          安全策略提示：挂载过程绝不默认修改 Windows Defender 设置；如需降低高频小文件实时扫描开销，可在总览页「性能与安全策略」面板中按需手动配置并随时撤销。
        </p>
      </div>
    </Modal>
  );
}
