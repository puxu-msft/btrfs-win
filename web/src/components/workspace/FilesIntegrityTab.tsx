import { useEffect, useState } from "react";
import {
  ChevronRight,
  Copy,
  Download,
  Eye,
  File as FileIcon,
  FilePlus2,
  Folder,
  FolderPlus,
  GitBranch,
  Link2,
  Plus,
  RefreshCw,
  ShieldCheck,
  Sparkles,
  Tag,
  Trash2,
  Upload,
} from "lucide-react";
import type {
  ChattrFlag,
  EngineName,
  FileEntry,
  SubvolTarget,
  SubvolumeInfo,
  XattrEntry,
} from "../../api/types";
import { api } from "../../api/client";
import { COMPRESSION_OPTIONS } from "../../lib/raid";
import {
  formatBytes,
  formatTimestamp,
  joinPosixPath,
  parentPosixPath,
} from "../../lib/format";
import {
  Badge,
  Button,
  FieldLabel,
  Modal,
  SectionCard,
  inputBaseCls,
} from "../ui/Primitives";
import { ConfirmDialog } from "../ui/ConfirmDialog";

export function FilesIntegrityTab({
  volumeId,
  volumeLabel,
  defaultSubvolId,
  engine,
  subvols,
  runAction,
}: {
  volumeId: string;
  volumeLabel?: string;
  defaultSubvolId?: number;
  engine: EngineName;
  subvols: SubvolumeInfo[];
  runAction: (
    actionLabel: string,
    fn: () => Promise<string | void>,
  ) => Promise<boolean>;
}) {
  const [selectedSubvolId, setSelectedSubvolId] = useState<string>("");
  const [cwd, setCwd] = useState<string>("/");
  const [entries, setEntries] = useState<FileEntry[]>([]);
  const [loading, setLoading] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);

  // Selected file inspector drawer
  const [selected, setSelected] = useState<FileEntry | null>(null);
  const [xattrs, setXattrs] = useState<XattrEntry[]>([]);
  const [xattrLoading, setXattrLoading] = useState(false);
  const [newXattrName, setNewXattrName] = useState("user.");
  const [newXattrVal, setNewXattrVal] = useState("");
  const [verityDigest, setVerityDigest] = useState<string | null>(null);
  const [verityBusy, setVerityBusy] = useState(false);

  // Modals
  const [mkdirOpen, setMkdirOpen] = useState(false);
  const [mkdirName, setMkdirName] = useState("");

  const [uploadOpen, setUploadOpen] = useState(false);
  const [uploadFile, setUploadFile] = useState<File | null>(null);
  const [uploadPath, setUploadPath] = useState("");
  const [uploadCompress, setUploadCompress] = useState("zstd");
  const [uploadNocow, setUploadNocow] = useState(false);
  const [overwriteConfirm, setOverwriteConfirm] = useState<{
    dstPath: string;
    file: File;
  } | null>(null);

  const [reflinkOpen, setReflinkOpen] = useState(false);
  const [reflinkSrc, setReflinkSrc] = useState("");
  const [reflinkDst, setReflinkDst] = useState("");
  const [reflinkSrcOff, setReflinkSrcOff] = useState("");
  const [reflinkDstOff, setReflinkDstOff] = useState("");
  const [reflinkLen, setReflinkLen] = useState("");

  const [previewState, setPreviewState] = useState<{
    entry: FileEntry;
    text: string;
    contentType: string;
    size: number;
  } | null>(null);

  const [deleteTarget, setDeleteTarget] = useState<FileEntry | null>(null);
  const [verityConfirmTarget, setVerityConfirmTarget] = useState<FileEntry | null>(null);
  const [busy, setBusy] = useState(false);

  const selectedSubvol = selectedSubvolId
    ? subvols.find((s) => String(s.id) === selectedSubvolId) ?? null
    : null;
  const activeSubvolTarget: SubvolTarget | undefined = selectedSubvol
    ? { subvolId: selectedSubvol.id, subvol: String(selectedSubvol.id) }
    : selectedSubvolId && /^\d+$/.test(selectedSubvolId)
      ? { subvolId: Number(selectedSubvolId), subvol: selectedSubvolId }
      : undefined;

  const volumeDisplay = volumeLabel || volumeId;
  const targetSubvolLabel = selectedSubvol
    ? `#${selectedSubvol.id} (${selectedSubvol.path || "/"})`
    : activeSubvolTarget?.subvolId
      ? `#${activeSubvolTarget.subvolId}`
      : `默认子卷 (#${defaultSubvolId || 5})`;
  const isNonDefaultSubvol = Boolean(
    activeSubvolTarget?.subvolId &&
      activeSubvolTarget.subvolId !== (defaultSubvolId || 5),
  );

  function subvolTargetFor(rawId: string): SubvolTarget | undefined {
    if (!rawId) return undefined;
    const found = subvols.find((s) => String(s.id) === rawId);
    if (found) return { subvolId: found.id, subvol: String(found.id) };
    if (/^\d+$/.test(rawId)) return { subvolId: Number(rawId), subvol: rawId };
    return { subvol: rawId };
  }

  async function loadDir(targetPath = cwd, targetSubvolRaw = selectedSubvolId) {
    setLoading(true);
    setLoadError(null);
    const svTarget = subvolTargetFor(targetSubvolRaw);
    try {
      const res = await api.listFiles(volumeId, {
        path: targetPath,
        subvol: svTarget?.subvol,
        subvolId: svTarget?.subvolId,
        engine,
      });
      setCwd(res.path || targetPath);
      const sorted = [...res.entries].sort((a, b) => {
        const rank = (e: FileEntry) =>
          e.type === "subvol" ? 0 : e.type === "dir" ? 1 : 2;
        if (rank(a) !== rank(b)) return rank(a) - rank(b);
        return a.name.localeCompare(b.name);
      });
      setEntries(sorted);
      setSelected((prev) =>
        prev ? (sorted.find((e) => e.path === prev.path) ?? null) : null,
      );
    } catch (err) {
      setLoadError(err instanceof Error ? err.message : String(err));
    } finally {
      setLoading(false);
    }
  }

  useEffect(() => {
    setSelected(null);
    setXattrs([]);
    setVerityDigest(null);
    void loadDir("/", selectedSubvolId);
  }, [volumeId, selectedSubvolId, engine]);

  async function inspectEntry(entry: FileEntry) {
    setSelected(entry);
    setVerityDigest(null);
    setXattrLoading(true);
    try {
      const list = await api.getXattrs(volumeId, entry.path, engine, activeSubvolTarget);
      setXattrs(list);
    } catch {
      setXattrs([]);
    } finally {
      setXattrLoading(false);
    }
    if (entry.verity) {
      try {
        const m = await api.measureVerity(volumeId, entry.path, engine, activeSubvolTarget);
        setVerityDigest(m.digest);
      } catch {
        // leave null until user clicks measure
      }
    }
  }

  async function handleOpenPreview(entry: FileEntry) {
    try {
      const res = await api.getFileContentText(
        volumeId,
        entry.path,
        activeSubvolTarget?.subvol,
        engine,
        activeSubvolTarget?.subvolId,
      );
      setPreviewState({ entry, ...res });
    } catch (err) {
      await runAction(`预览文件 ${entry.name}`, async () => {
        throw err;
      });
    }
  }

  async function handleMkdir() {
    if (!mkdirName.trim()) return;
    setBusy(true);
    try {
      const fullPath = mkdirName.startsWith("/")
        ? mkdirName.trim()
        : joinPosixPath(cwd, mkdirName.trim());
      const ok = await runAction(`新建目录 ${fullPath}`, async () => {
        await api.mkdir(volumeId, {
          path: fullPath,
          subvol: activeSubvolTarget?.subvol,
          subvolId: activeSubvolTarget?.subvolId,
          engine,
        });
        return `已在 ${targetSubvolLabel} 创建目录 ${fullPath}`;
      });
      if (ok) {
        setMkdirOpen(false);
        setMkdirName("");
        await loadDir(cwd);
      }
    } finally {
      setBusy(false);
    }
  }

  async function executeUpload(dstPath: string, file: File) {
    setBusy(true);
    try {
      const ok = await runAction(`上传文件 ${dstPath}`, async () => {
        await api.uploadFile(
          volumeId,
          {
            path: dstPath,
            compress: uploadNocow ? "none" : uploadCompress,
            nocow: uploadNocow,
            subvol: activeSubvolTarget?.subvol,
            subvolId: activeSubvolTarget?.subvolId,
            engine,
          },
          file,
          file.name,
        );
        return `已上传至 ${targetSubvolLabel} ${dstPath} (${formatBytes(file.size)})`;
      });
      if (ok) {
        setUploadOpen(false);
        setOverwriteConfirm(null);
        setUploadFile(null);
        setUploadPath("");
        await loadDir(cwd);
      }
    } finally {
      setBusy(false);
    }
  }

  function handleUploadRequest() {
    if (!uploadFile) return;
    const dstPath = (uploadPath.trim() || joinPosixPath(cwd, uploadFile.name)).trim();
    const existsInCurrentDir = entries.some((e) => e.path === dstPath);
    if (existsInCurrentDir) {
      setOverwriteConfirm({ dstPath, file: uploadFile });
      return;
    }
    void executeUpload(dstPath, uploadFile);
  }

  async function handleReflink() {
    if (!reflinkSrc.trim() || !reflinkDst.trim()) return;
    setBusy(true);
    try {
      const ok = await runAction(`Reflink 零拷贝克隆 → ${reflinkDst.trim()}`, async () => {
        await api.reflinkFile(volumeId, {
          srcPath: reflinkSrc.trim(),
          dstPath: reflinkDst.trim(),
          srcOff: reflinkSrcOff.trim() ? Number(reflinkSrcOff) : undefined,
          dstOff: reflinkDstOff.trim() ? Number(reflinkDstOff) : undefined,
          length: reflinkLen.trim() ? Number(reflinkLen) : undefined,
          subvol: activeSubvolTarget?.subvol,
          subvolId: activeSubvolTarget?.subvolId,
          engine,
        });
        return `已完成零拷贝 Reflink (${targetSubvolLabel})：${reflinkSrc.trim()} → ${reflinkDst.trim()}`;
      });
      if (ok) {
        setReflinkOpen(false);
        await loadDir(cwd);
      }
    } finally {
      setBusy(false);
    }
  }

  async function handleSetXattr() {
    if (!selected || !newXattrName.trim()) return;
    const ok = await runAction(`设置 xattr ${newXattrName.trim()}`, async () => {
      await api.setXattr(volumeId, {
        path: selected.path,
        name: newXattrName.trim(),
        value: newXattrVal,
        subvol: activeSubvolTarget?.subvol,
        subvolId: activeSubvolTarget?.subvolId,
        engine,
      });
      return `已写入 xattr ${newXattrName.trim()}`;
    });
    if (ok) {
      setNewXattrName("user.");
      setNewXattrVal("");
      await inspectEntry(selected);
    }
  }

  async function handleDeleteXattr(attrName: string) {
    if (!selected) return;
    const ok = await runAction(`删除 xattr ${attrName}`, async () => {
      await api.deleteXattr(volumeId, selected.path, attrName, engine, activeSubvolTarget);
      return `已删除 xattr ${attrName}`;
    });
    if (ok) await inspectEntry(selected);
  }

  async function handleChattr(flag: ChattrFlag) {
    if (!selected) return;
    const ok = await runAction(`修改文件属性 chattr ${flag}`, async () => {
      await api.setChattr(volumeId, {
        path: selected.path,
        flag,
        subvol: activeSubvolTarget?.subvol,
        subvolId: activeSubvolTarget?.subvolId,
        engine,
      });
      return `已对 ${selected.name} 应用 ${flag}`;
    });
    if (ok) await loadDir(cwd);
  }

  async function handleEnableVerity(target: FileEntry) {
    setVerityBusy(true);
    try {
      const ok = await runAction(`开启 fs-verity (${target.name})`, async () => {
        const res = await api.enableVerity(volumeId, {
          path: target.path,
          subvol: activeSubvolTarget?.subvol,
          subvolId: activeSubvolTarget?.subvolId,
          engine,
        });
        setVerityDigest(res.digest);
        return `已启用 fs-verity：${res.digest}`;
      });
      if (ok) await loadDir(cwd);
    } finally {
      setVerityBusy(false);
    }
  }

  async function handleMeasureVerity() {
    if (!selected) return;
    setVerityBusy(true);
    try {
      await runAction(`校验 fs-verity (${selected.name})`, async () => {
        const res = await api.measureVerity(
          volumeId,
          selected.path,
          engine,
          activeSubvolTarget,
        );
        setVerityDigest(res.digest);
        return `fs-verity 校验通过：${res.digest}`;
      });
    } finally {
      setVerityBusy(false);
    }
  }

  const crumbs = cwd.split("/").filter(Boolean);
  const hasNocow = Boolean(selected?.flags?.includes("C") || selected?.flags?.toLowerCase().includes("nocow"));
  const hasNocompress = Boolean(
    selected?.flags?.includes("m") || selected?.flags?.toLowerCase().includes("nocompress"),
  );

  return (
    <div className="grid grid-cols-1 xl:grid-cols-12 gap-5 items-start animate-panel-reveal">
      {/* Main File Browser (8 cols) */}
      <SectionCard
        title="文件浏览器"
        subtitle="直接读写 Btrfs 卷内文件，支持透明压缩上传、Reflink 零拷贝克隆与属性检视"
        icon={<Folder className="w-4 h-4" />}
        className={selected ? "xl:col-span-8" : "xl:col-span-12"}
        actions={
          <div className="flex flex-wrap items-center gap-1.5">
            <select
              aria-label="选择目标子卷"
              className="rounded-md border border-[var(--border-subtle)] bg-[var(--bg-well)] px-2 py-1 text-xs font-mono-tech text-[var(--text-primary)]"
              value={selectedSubvolId}
              onChange={(e) => setSelectedSubvolId(e.target.value)}
              title="切换浏览与操作的目标子卷"
            >
              <option value="">默认子卷 (#{defaultSubvolId || 5})</option>
              {subvols.map((s) => (
                <option key={s.id} value={String(s.id)}>
                  #{s.id} {s.path}
                </option>
              ))}
            </select>
            <Button
              variant="secondary"
              size="xs"
              icon={<FolderPlus className="w-3.5 h-3.5" />}
              onClick={() => setMkdirOpen(true)}
            >
              新建目录
            </Button>
            <Button
              variant="primary"
              size="xs"
              icon={<Upload className="w-3.5 h-3.5" />}
              onClick={() => {
                setUploadFile(null);
                setUploadPath("");
                setUploadOpen(true);
              }}
            >
              上传文件
            </Button>
            <Button
              variant="ghost"
              size="xs"
              loading={loading}
              onClick={() => void loadDir(cwd)}
              aria-label="刷新目录"
            >
              {!loading && <RefreshCw className="w-3.5 h-3.5" />}
            </Button>
          </div>
        }
        bodyClassName="p-0"
      >
        {/* Breadcrumb bar */}
        <div className="px-4 py-2 border-b border-[var(--border-subtle)] bg-[var(--bg-well)]/60 flex items-center gap-1 text-xs font-mono-tech overflow-x-auto">
          {isNonDefaultSubvol && (
            <Badge tone="accent" className="mr-1.5 shrink-0">
              <GitBranch className="w-3 h-3" />
              目标子卷 {targetSubvolLabel}
            </Badge>
          )}
          <button
            type="button"
            onClick={() => void loadDir("/")}
            className="px-1.5 py-0.5 rounded hover:bg-[var(--bg-hover)] text-[var(--accent-primary)] font-semibold cursor-pointer"
          >
            /
          </button>
          {crumbs.map((seg, i) => {
            const full = "/" + crumbs.slice(0, i + 1).join("/");
            return (
              <span key={full} className="inline-flex items-center gap-1">
                <ChevronRight className="w-3 h-3 text-[var(--text-muted)]" />
                <button
                  type="button"
                  onClick={() => void loadDir(full)}
                  className="px-1.5 py-0.5 rounded hover:bg-[var(--bg-hover)] text-[var(--text-primary)] cursor-pointer"
                >
                  {seg}
                </button>
              </span>
            );
          })}
          {cwd !== "/" && (
            <button
              type="button"
              onClick={() => void loadDir(parentPosixPath(cwd))}
              className="ml-auto text-[11px] text-[var(--text-muted)] hover:text-[var(--text-primary)] cursor-pointer shrink-0"
            >
              返回上级
            </button>
          )}
        </div>

        {loadError && (
          <div className="m-4 p-3 rounded-md bg-[var(--status-danger-soft)] border border-[var(--status-danger)]/35 text-xs text-[var(--status-danger)]">
            读取目录失败：{loadError}
          </div>
        )}

        <div className="overflow-x-auto">
          <table className="w-full text-left border-collapse text-xs">
            <thead>
              <tr className="border-b border-[var(--border-subtle)] bg-[var(--bg-well)] text-[11px] text-[var(--text-muted)]">
                <th className="py-2 px-4 font-medium">名称</th>
                <th className="py-2 px-3 font-medium">大小</th>
                <th className="py-2 px-3 font-medium">属性 / 完整性</th>
                <th className="py-2 px-3 font-medium hidden md:table-cell">修改时间</th>
                <th className="py-2 px-4 font-medium text-right">操作</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-[var(--border-subtle)]">
              {entries.length === 0 ? (
                <tr>
                  <td colSpan={5} className="py-10 text-center text-[var(--text-muted)]">
                    {loading ? "加载目录中…" : "当前目录为空"}
                  </td>
                </tr>
              ) : (
                entries.map((entry) => {
                  const isDirLike = entry.type === "dir" || entry.type === "subvol" || entry.isSubvol;
                  const isSel = selected?.path === entry.path;
                  return (
                    <tr
                      key={entry.path}
                      onClick={() => void inspectEntry(entry)}
                      className={`cursor-pointer transition-colors ${
                        isSel ? "bg-[var(--accent-soft)]" : "hover:bg-[var(--bg-hover)]/45"
                      }`}
                    >
                      <td className="py-2.5 px-4">
                        <div className="flex items-center gap-2 min-w-0">
                          {entry.type === "subvol" || entry.isSubvol ? (
                            <GitBranch className="w-4 h-4 text-[var(--engine-csharp)] shrink-0" />
                          ) : entry.type === "dir" ? (
                            <Folder className="w-4 h-4 text-[var(--accent-primary)] shrink-0" />
                          ) : entry.type === "symlink" ? (
                            <Link2 className="w-4 h-4 text-[var(--status-warn)] shrink-0" />
                          ) : (
                            <FileIcon className="w-4 h-4 text-[var(--text-muted)] shrink-0" />
                          )}
                          {isDirLike ? (
                            <button
                              type="button"
                              onClick={(e) => {
                                e.stopPropagation();
                                void loadDir(entry.path);
                              }}
                              className="font-mono-tech font-medium text-[var(--text-primary)] hover:text-[var(--accent-primary)] hover:underline truncate cursor-pointer"
                            >
                              {entry.name}
                            </button>
                          ) : (
                            <span className="font-mono-tech text-[var(--text-primary)] truncate">
                              {entry.name}
                            </span>
                          )}
                        </div>
                      </td>
                      <td className="py-2.5 px-3 font-mono-tech text-[var(--text-secondary)] whitespace-nowrap">
                        {isDirLike ? "-" : formatBytes(entry.size)}
                      </td>
                      <td className="py-2.5 px-3">
                        <div className="flex flex-wrap items-center gap-1">
                          {entry.isSubvol && <Badge tone="accent">Subvol</Badge>}
                          {entry.verity && (
                            <Badge tone="ok" className="font-mono-tech">
                              <ShieldCheck className="w-3 h-3" />
                              fs-verity
                            </Badge>
                          )}
                          {entry.flags && (
                            <Badge tone="neutral" className="font-mono-tech">
                              {entry.flags}
                            </Badge>
                          )}
                        </div>
                      </td>
                      <td className="py-2.5 px-3 font-mono-tech text-[11px] text-[var(--text-muted)] hidden md:table-cell whitespace-nowrap">
                        {formatTimestamp(entry.mtime)}
                      </td>
                      <td
                        className="py-2.5 px-4"
                        onClick={(e) => e.stopPropagation()}
                      >
                        <div className="flex items-center justify-end gap-1">
                          {entry.type === "file" && (
                            <>
                              <Button
                                variant="ghost"
                                size="xs"
                                title="预览文本内容"
                                onClick={() => void handleOpenPreview(entry)}
                              >
                                <Eye className="w-3.5 h-3.5" />
                              </Button>
                              <a
                                href={api.getFileContentUrl(
                                  volumeId,
                                  entry.path,
                                  activeSubvolTarget?.subvol,
                                  engine,
                                  activeSubvolTarget?.subvolId,
                                )}
                                download={entry.name}
                                className="inline-flex items-center justify-center p-1 rounded text-[var(--text-secondary)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
                                title="下载文件"
                              >
                                <Download className="w-3.5 h-3.5" />
                              </a>
                              <Button
                                variant="ghost"
                                size="xs"
                                title="Reflink 零拷贝克隆"
                                onClick={() => {
                                  setReflinkSrc(entry.path);
                                  setReflinkDst(`${entry.path}.clone`);
                                  setReflinkSrcOff("");
                                  setReflinkDstOff("");
                                  setReflinkLen("");
                                  setReflinkOpen(true);
                                }}
                              >
                                <Sparkles className="w-3.5 h-3.5 text-[var(--accent-primary)]" />
                              </Button>
                            </>
                          )}
                          <Button
                            variant="ghost"
                            size="xs"
                            title="删除"
                            onClick={() => setDeleteTarget(entry)}
                          >
                            <Trash2 className="w-3.5 h-3.5 text-[var(--status-danger)]" />
                          </Button>
                        </div>
                      </td>
                    </tr>
                  );
                })
              )}
            </tbody>
          </table>
        </div>
      </SectionCard>

      {/* Right Attribute & Integrity Inspector Drawer (4 cols) */}
      {selected && (
        <SectionCard
          title="属性与完整性抽屉"
          subtitle={selected.path}
          icon={<Tag className="w-4 h-4" />}
          className="xl:col-span-4 xl:sticky xl:top-4"
          actions={
            <Button variant="ghost" size="xs" onClick={() => setSelected(null)}>
              收起
            </Button>
          }
        >
          <div className="space-y-4 text-xs">
            {/* Metadata summary */}
            <div className="grid grid-cols-2 gap-2 p-2.5 rounded-lg surface-well font-mono-tech">
              <div>
                <div className="text-[10px] text-[var(--text-muted)]">Inode</div>
                <div className="text-[var(--text-primary)]">{selected.ino}</div>
              </div>
              <div>
                <div className="text-[10px] text-[var(--text-muted)]">Mode / Nlink</div>
                <div className="text-[var(--text-primary)]">
                  {selected.mode} / {selected.nlink}
                </div>
              </div>
              <div>
                <div className="text-[10px] text-[var(--text-muted)]">大小</div>
                <div className="text-[var(--text-primary)]">{formatBytes(selected.size)}</div>
              </div>
              <div>
                <div className="text-[10px] text-[var(--text-muted)]">Flags</div>
                <div className="text-[var(--text-primary)]">{selected.flags || "默认"}</div>
              </div>
            </div>

            {/* chattr controls */}
            <div className="space-y-2">
              <div className="font-semibold text-[var(--text-primary)]">
                Btrfs Inode 属性 (`chattr`)
              </div>
              <div className="grid grid-cols-2 gap-1.5">
                <Button
                  variant={hasNocow ? "warning" : "secondary"}
                  size="xs"
                  onClick={() => void handleChattr(hasNocow ? "-C" : "+C")}
                >
                  {hasNocow ? "关闭 NOCOW (-C)" : "开启 NOCOW (+C)"}
                </Button>
                <Button
                  variant={hasNocompress ? "warning" : "secondary"}
                  size="xs"
                  onClick={() => void handleChattr(hasNocompress ? "-m" : "+m")}
                >
                  {hasNocompress ? "允许压缩 (-m)" : "禁用压缩 (+m)"}
                </Button>
              </div>
            </div>

            {/* fs-verity section */}
            {selected.type === "file" && (
              <div className="space-y-2 pt-3 border-t border-[var(--border-subtle)]">
                <div className="flex items-center justify-between">
                  <span className="font-semibold text-[var(--text-primary)] inline-flex items-center gap-1.5">
                    <ShieldCheck className="w-3.5 h-3.5 text-[var(--status-ok)]" />
                    fs-verity 只读完整性保护
                  </span>
                  <Badge tone={selected.verity || verityDigest ? "ok" : "neutral"}>
                    {selected.verity || verityDigest ? "已启用" : "未启用"}
                  </Badge>
                </div>

                <div className="flex gap-1.5">
                  {!selected.verity && (
                    <Button
                      variant="primary"
                      size="xs"
                      loading={verityBusy}
                      onClick={() => setVerityConfirmTarget(selected)}
                    >
                      一键开启 fs-verity
                    </Button>
                  )}
                  <Button
                    variant="secondary"
                    size="xs"
                    loading={verityBusy}
                    onClick={() => void handleMeasureVerity()}
                  >
                    校验并度量摘要
                  </Button>
                </div>

                {verityDigest && (
                  <div className="p-2.5 rounded-md bg-[var(--status-ok-soft)] border border-[var(--status-ok)]/30 space-y-1">
                    <div className="flex items-center justify-between text-[10px] text-[var(--status-ok)] font-semibold">
                      <span>Merkle Tree 根摘要</span>
                      <button
                        type="button"
                        onClick={() => void navigator.clipboard?.writeText(verityDigest)}
                        className="inline-flex items-center gap-1 hover:underline cursor-pointer"
                      >
                        <Copy className="w-3 h-3" />
                        复制
                      </button>
                    </div>
                    <div className="font-mono-tech text-[11px] text-[var(--text-primary)] break-all">
                      {verityDigest}
                    </div>
                  </div>
                )}
              </div>
            )}

            {/* xattr key/value editor */}
            <div className="space-y-2 pt-3 border-t border-[var(--border-subtle)]">
              <div className="font-semibold text-[var(--text-primary)]">
                扩展属性 (`xattr`) {xattrLoading ? "…" : `(${xattrs.length})`}
              </div>

              {xattrs.length > 0 ? (
                <div className="space-y-1.5 max-h-44 overflow-y-auto">
                  {xattrs.map((xa) => (
                    <div
                      key={xa.name}
                      className="p-2 rounded surface-well flex items-start justify-between gap-2 font-mono-tech"
                    >
                      <div className="min-w-0">
                        <div className="text-[11px] font-semibold text-[var(--accent-primary)] break-all">
                          {xa.name}
                        </div>
                        <div className="text-[11px] text-[var(--text-secondary)] break-all mt-0.5">
                          {xa.value}
                        </div>
                      </div>
                      <button
                        type="button"
                        onClick={() => void handleDeleteXattr(xa.name)}
                        className="text-[var(--status-danger)] hover:opacity-80 shrink-0 cursor-pointer"
                        aria-label={`删除 xattr ${xa.name}`}
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                      </button>
                    </div>
                  ))}
                </div>
              ) : (
                <div className="text-[11px] text-[var(--text-muted)]">暂无扩展属性</div>
              )}

              <div className="space-y-1.5 pt-1">
                <input
                  type="text"
                  className={`${inputBaseCls} font-mono-tech text-xs`}
                  placeholder="属性键名，如 user.author"
                  value={newXattrName}
                  onChange={(e) => setNewXattrName(e.target.value)}
                />
                <div className="flex gap-1.5">
                  <input
                    type="text"
                    className={`${inputBaseCls} font-mono-tech text-xs`}
                    placeholder="属性值"
                    value={newXattrVal}
                    onChange={(e) => setNewXattrVal(e.target.value)}
                  />
                  <Button
                    variant="secondary"
                    size="xs"
                    icon={<Plus className="w-3 h-3" />}
                    disabled={!newXattrName.trim()}
                    onClick={() => void handleSetXattr()}
                  >
                    写入
                  </Button>
                </div>
              </div>
            </div>
          </div>
        </SectionCard>
      )}

      {/* Mkdir Modal */}
      <Modal
        open={mkdirOpen}
        onClose={() => setMkdirOpen(false)}
        title="新建目录"
        subtitle={`卷 ${volumeDisplay} · ${targetSubvolLabel} · 当前位置 ${cwd}`}
        footer={
          <>
            <Button variant="secondary" size="sm" onClick={() => setMkdirOpen(false)}>
              取消
            </Button>
            <Button
              variant="primary"
              size="sm"
              loading={busy}
              disabled={!mkdirName.trim()}
              onClick={() => void handleMkdir()}
            >
              创建目录
            </Button>
          </>
        }
      >
        <FieldLabel label="目录名称或绝对路径">
          <input
            type="text"
            className={`${inputBaseCls} font-mono-tech`}
            placeholder="例如 build-cache"
            value={mkdirName}
            onChange={(e) => setMkdirName(e.target.value)}
            autoFocus
          />
        </FieldLabel>
      </Modal>

      {/* Upload File Modal */}
      <Modal
        open={uploadOpen}
        onClose={() => setUploadOpen(false)}
        title="上传文件到 Btrfs 卷"
        subtitle={`目标：卷 ${volumeDisplay} · ${targetSubvolLabel}`}
        footer={
          <>
            <Button variant="secondary" size="sm" onClick={() => setUploadOpen(false)}>
              取消
            </Button>
            <Button
              variant="primary"
              size="sm"
              loading={busy}
              disabled={!uploadFile}
              icon={<FilePlus2 className="w-3.5 h-3.5" />}
              onClick={handleUploadRequest}
            >
              开始上传
            </Button>
          </>
        }
      >
        <div className="space-y-3.5">
          <div className="rounded-md surface-well px-3 py-2 text-xs font-mono-tech text-[var(--text-secondary)]">
            目标上下文：卷 <span className="text-[var(--text-primary)] font-semibold">{volumeDisplay}</span> · 子卷{" "}
            <span className="text-[var(--accent-primary)] font-semibold">{targetSubvolLabel}</span>
          </div>
          <FieldLabel label="选择本地文件">
            <input
              type="file"
              className={`${inputBaseCls} text-xs`}
              onChange={(e) => {
                const f = e.target.files?.[0] ?? null;
                setUploadFile(f);
                if (f) setUploadPath(joinPosixPath(cwd, f.name));
              }}
            />
          </FieldLabel>
          <FieldLabel label="卷内目标路径">
            <input
              type="text"
              className={`${inputBaseCls} font-mono-tech`}
              value={uploadPath}
              onChange={(e) => setUploadPath(e.target.value)}
              placeholder={joinPosixPath(cwd, "example.bin")}
            />
          </FieldLabel>
          <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
            <FieldLabel label="写入压缩算法">
              <select
                className={inputBaseCls}
                value={uploadCompress}
                disabled={uploadNocow}
                onChange={(e) => setUploadCompress(e.target.value)}
              >
                {COMPRESSION_OPTIONS.map((c) => (
                  <option key={c.id} value={c.id}>
                    {c.label}
                  </option>
                ))}
              </select>
            </FieldLabel>
            <div className="flex items-end pb-1.5">
              <label className="inline-flex items-center gap-2 text-xs text-[var(--text-primary)] cursor-pointer">
                <input
                  type="checkbox"
                  checked={uploadNocow}
                  onChange={(e) => setUploadNocow(e.target.checked)}
                  className="accent-sky-500"
                />
                <span>标记 `+C` NOCOW（禁用写时复制与压缩）</span>
              </label>
            </div>
          </div>
        </div>
      </Modal>

      {/* Reflink Zero-Copy Clone Modal */}
      <Modal
        open={reflinkOpen}
        onClose={() => setReflinkOpen(false)}
        title="Reflink 零拷贝克隆"
        subtitle={`卷 ${volumeDisplay} · ${targetSubvolLabel} · 共享底层 Extent 数据块`}
        footer={
          <>
            <Button variant="secondary" size="sm" onClick={() => setReflinkOpen(false)}>
              取消
            </Button>
            <Button
              variant="primary"
              size="sm"
              loading={busy}
              disabled={!reflinkSrc.trim() || !reflinkDst.trim()}
              icon={<Sparkles className="w-3.5 h-3.5" />}
              onClick={() => void handleReflink()}
            >
              执行 Reflink 克隆
            </Button>
          </>
        }
      >
        <div className="space-y-3.5">
          <FieldLabel label="源文件路径">
            <input
              type="text"
              className={`${inputBaseCls} font-mono-tech`}
              value={reflinkSrc}
              onChange={(e) => setReflinkSrc(e.target.value)}
            />
          </FieldLabel>
          <FieldLabel label="目标克隆路径">
            <input
              type="text"
              className={`${inputBaseCls} font-mono-tech`}
              value={reflinkDst}
              onChange={(e) => setReflinkDst(e.target.value)}
              autoFocus
            />
          </FieldLabel>
          <div className="grid grid-cols-3 gap-2.5">
            <FieldLabel label="源偏移 (可选)">
              <input
                type="number"
                min={0}
                className={`${inputBaseCls} font-mono-tech`}
                placeholder="0"
                value={reflinkSrcOff}
                onChange={(e) => setReflinkSrcOff(e.target.value)}
              />
            </FieldLabel>
            <FieldLabel label="目标偏移 (可选)">
              <input
                type="number"
                min={0}
                className={`${inputBaseCls} font-mono-tech`}
                placeholder="0"
                value={reflinkDstOff}
                onChange={(e) => setReflinkDstOff(e.target.value)}
              />
            </FieldLabel>
            <FieldLabel label="区间长度 (可选)">
              <input
                type="number"
                min={0}
                className={`${inputBaseCls} font-mono-tech`}
                placeholder="整文件"
                value={reflinkLen}
                onChange={(e) => setReflinkLen(e.target.value)}
              />
            </FieldLabel>
          </div>
        </div>
      </Modal>

      {/* Text Preview Modal */}
      <Modal
        open={Boolean(previewState)}
        onClose={() => setPreviewState(null)}
        title={`文件预览 — ${previewState?.entry.name ?? ""}`}
        subtitle={
          previewState
            ? `${previewState.entry.path} · ${formatBytes(previewState.size)} · ${previewState.contentType}`
            : undefined
        }
        widthClass="max-w-3xl"
        footer={
          <Button variant="primary" size="sm" onClick={() => setPreviewState(null)}>
            关闭
          </Button>
        }
      >
        <pre className="rounded-lg bg-[var(--bg-canvas)] border border-[var(--border-subtle)] p-3.5 text-xs font-mono-tech text-[var(--text-secondary)] max-h-[60vh] overflow-auto whitespace-pre-wrap break-all m-0">
          {previewState?.text || "(空文件)"}
        </pre>
      </Modal>

      {/* Overwrite Upload Confirmation */}
      <ConfirmDialog
        open={Boolean(overwriteConfirm)}
        onClose={() => setOverwriteConfirm(null)}
        onConfirm={async () => {
          if (!overwriteConfirm) return;
          await executeUpload(overwriteConfirm.dstPath, overwriteConfirm.file);
        }}
        title="确认覆盖上传文件"
        description="目标子卷的该路径已存在同名文件，继续上传将直接覆盖其原有内容。"
        details={
          overwriteConfirm
            ? [
                `卷：${volumeDisplay}`,
                `子卷：${targetSubvolLabel}`,
                `路径：${overwriteConfirm.dstPath}`,
                `新文件：${overwriteConfirm.file.name} (${formatBytes(overwriteConfirm.file.size)})`,
              ]
            : undefined
        }
        confirmLabel="确认覆盖上传"
        danger
      />

      {/* Enable fs-verity Confirmation */}
      <ConfirmDialog
        open={Boolean(verityConfirmTarget)}
        onClose={() => setVerityConfirmTarget(null)}
        onConfirm={async () => {
          if (!verityConfirmTarget) return;
          await handleEnableVerity(verityConfirmTarget);
        }}
        title={`确认开启 fs-verity：${verityConfirmTarget?.name ?? ""}`}
        description="启用 fs-verity 后将计算 Merkle Tree 校验摘要并把该文件永久冻结为只读，无法再次修改或取消 fs-verity 标志。"
        details={
          verityConfirmTarget
            ? [
                `卷：${volumeDisplay}`,
                `子卷：${targetSubvolLabel}`,
                `路径：${verityConfirmTarget.path}`,
              ]
            : undefined
        }
        confirmLabel="确认永久开启 fs-verity"
        danger={false}
      />

      {/* Delete File Confirmation */}
      <ConfirmDialog
        open={Boolean(deleteTarget)}
        onClose={() => setDeleteTarget(null)}
        onConfirm={async () => {
          if (!deleteTarget) return;
          const ok = await runAction(`删除 ${deleteTarget.path}`, async () => {
            await api.deleteFile(volumeId, deleteTarget.path, engine, activeSubvolTarget);
            return `已从 ${targetSubvolLabel} 删除 ${deleteTarget.path}`;
          });
          if (ok) {
            if (selected?.path === deleteTarget.path) setSelected(null);
            await loadDir(cwd);
          }
        }}
        title={`确认删除：${deleteTarget?.name ?? ""}`}
        description="将从下方指定的卷与子卷中永久移除该文件或目录，操作不可撤销。"
        details={
          deleteTarget
            ? [
                `卷：${volumeDisplay}`,
                `子卷：${targetSubvolLabel}`,
                `路径：${deleteTarget.path}`,
              ]
            : undefined
        }
        confirmLabel="确认删除"
        danger
      />
    </div>
  );
}
