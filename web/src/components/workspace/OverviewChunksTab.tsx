import { Cpu, Database, HardDrive, Layers, Shield } from "lucide-react";
import type { VolumeInspect } from "../../api/types";
import { formatBytes, formatHex, percent } from "../../lib/format";
import { Badge, CapacityBar, SectionCard } from "../ui/Primitives";

function classifyKind(raw: string): "DATA" | "METADATA" | "SYSTEM" | "MIXED" {
  const up = (raw || "").toUpperCase();
  if (up.includes("DATA") && up.includes("META")) return "MIXED";
  if (up.includes("SYSTEM")) return "SYSTEM";
  if (up.includes("META")) return "METADATA";
  return "DATA";
}

export function OverviewChunksTab({ inspect }: { inspect: VolumeInspect }) {
  const { superblock, devices, chunks, blockGroups } = inspect;

  const grouped = {
    DATA: { length: 0, used: 0, count: 0, profiles: new Set<string>() },
    METADATA: { length: 0, used: 0, count: 0, profiles: new Set<string>() },
    SYSTEM: { length: 0, used: 0, count: 0, profiles: new Set<string>() },
    MIXED: { length: 0, used: 0, count: 0, profiles: new Set<string>() },
  };

  for (const bg of blockGroups) {
    const k = classifyKind(bg.kind);
    grouped[k].length += bg.length || 0;
    grouped[k].used += bg.used || 0;
    grouped[k].count += 1;
    if (bg.profile) grouped[k].profiles.add(bg.profile.toUpperCase());
  }

  const totalBgAllocated =
    grouped.DATA.length + grouped.METADATA.length + grouped.SYSTEM.length + grouped.MIXED.length;

  return (
    <div className="space-y-5 animate-panel-reveal">
      {/* Block Group Allocation Summary + Segmented Visual Bar */}
      <SectionCard
        title="Block Group 空间分配（DATA / METADATA / SYSTEM）"
        subtitle={`共 ${blockGroups.length} 个 Block Group · 已分配 ${formatBytes(totalBgAllocated)}`}
        icon={<Layers className="w-4 h-4" />}
      >
        <div className="space-y-4">
          {totalBgAllocated > 0 && (
            <div className="space-y-1.5">
              <div className="h-3.5 w-full rounded-full overflow-hidden flex bg-[var(--bg-well)] border border-[var(--border-subtle)]">
                {(
                  [
                    ["DATA", "var(--accent-primary)"],
                    ["MIXED", "#06b6d4"],
                    ["METADATA", "var(--engine-csharp)"],
                    ["SYSTEM", "var(--status-ok)"],
                  ] as const
                ).map(([k, color]) => {
                  const widthPct = (grouped[k].length / totalBgAllocated) * 100;
                  if (widthPct <= 0) return null;
                  return (
                    <div
                      key={k}
                      style={{ width: `${widthPct}%`, backgroundColor: color }}
                      title={`${k}: 已分配 ${formatBytes(grouped[k].length)}，已用 ${formatBytes(grouped[k].used)}`}
                      className="h-full transition-all duration-300"
                    />
                  );
                })}
              </div>
              <div className="flex flex-wrap items-center gap-4 text-[11px] font-mono-tech text-[var(--text-muted)]">
                <span className="inline-flex items-center gap-1.5">
                  <span className="w-2 h-2 rounded-full bg-[var(--accent-primary)]" />
                  DATA
                </span>
                <span className="inline-flex items-center gap-1.5">
                  <span className="w-2 h-2 rounded-full bg-[var(--engine-csharp)]" />
                  METADATA
                </span>
                <span className="inline-flex items-center gap-1.5">
                  <span className="w-2 h-2 rounded-full bg-[var(--status-ok)]" />
                  SYSTEM
                </span>
                {grouped.MIXED.count > 0 && (
                  <span className="inline-flex items-center gap-1.5">
                    <span className="w-2 h-2 rounded-full bg-cyan-500" />
                    MIXED
                  </span>
                )}
              </div>
            </div>
          )}

          <div className="grid grid-cols-1 md:grid-cols-3 gap-3">
            {(
              [
                ["DATA", "data", "数据块组 (DATA)"],
                ["METADATA", "meta", "元数据块组 (METADATA)"],
                ["SYSTEM", "system", "系统块组 (SYSTEM)"],
              ] as const
            ).map(([key, accent, title]) => {
              const g = grouped[key];
              return (
                <div key={key} className="rounded-lg surface-elevated p-3.5 space-y-2">
                  <div className="flex items-center justify-between gap-2">
                    <span className="text-xs font-semibold text-[var(--text-primary)]">{title}</span>
                    <div className="flex flex-wrap gap-1">
                      {Array.from(g.profiles).map((p) => (
                        <Badge key={p} tone="neutral" className="font-mono-tech">
                          {p}
                        </Badge>
                      ))}
                    </div>
                  </div>
                  <div className="flex items-baseline justify-between text-xs font-mono-tech">
                    <span className="text-[var(--text-primary)] font-semibold">
                      {formatBytes(g.used)}
                    </span>
                    <span className="text-[var(--text-muted)]">
                      / {formatBytes(g.length)} ({g.count} BG)
                    </span>
                  </div>
                  <CapacityBar used={g.used} total={g.length} accent={accent} />
                </div>
              );
            })}
          </div>
        </div>
      </SectionCard>

      {/* Member Devices + Superblock Info */}
      <div className="grid grid-cols-1 xl:grid-cols-12 gap-5">
        <SectionCard
          title={`成员设备拓扑 (${devices.length})`}
          subtitle="各物理/虚拟成员盘的 Device ID、UUID 与已用空间"
          icon={<HardDrive className="w-4 h-4" />}
          className="xl:col-span-7"
        >
          {devices.length === 0 ? (
            <div className="py-6 text-center text-xs text-[var(--text-muted)]">无成员设备详情</div>
          ) : (
            <div className="space-y-3">
              {devices.map((dev) => {
                const pct = percent(dev.bytesUsed, dev.totalBytes);
                return (
                  <div key={dev.devId} className="rounded-lg surface-elevated p-3.5 space-y-2">
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <div className="flex items-center gap-2 min-w-0">
                        <Badge tone="accent" className="font-mono-tech">
                          Dev #{dev.devId}
                        </Badge>
                        <span className="text-xs font-mono-tech text-[var(--text-primary)] truncate">
                          {dev.path || "(未映射路径)"}
                        </span>
                      </div>
                      <span className="text-xs font-mono-tech text-[var(--text-secondary)]">
                        {formatBytes(dev.bytesUsed)} / {formatBytes(dev.totalBytes)} ({pct.toFixed(1)}%)
                      </span>
                    </div>
                    <CapacityBar used={dev.bytesUsed} total={dev.totalBytes} />
                    <div className="text-[11px] font-mono-tech text-[var(--text-muted)]">
                      Device UUID: {dev.uuid || "-"}
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </SectionCard>

        <SectionCard
          title="Superblock 元数据与特性标志"
          subtitle="直接从磁盘主超级块解析"
          icon={<Shield className="w-4 h-4" />}
          className="xl:col-span-5"
        >
          <div className="space-y-3 text-xs">
            <dl className="grid grid-cols-2 gap-x-4 gap-y-2 p-3 rounded-lg surface-well font-mono-tech">
              <div>
                <dt className="text-[10px] text-[var(--text-muted)]">卷标 Label</dt>
                <dd className="text-[var(--text-primary)] font-semibold mt-0.5 truncate">
                  {superblock.label || "(无)"}
                </dd>
              </div>
              <div>
                <dt className="text-[10px] text-[var(--text-muted)]">Generation</dt>
                <dd className="text-[var(--text-primary)] font-semibold mt-0.5">
                  #{superblock.generation}
                </dd>
              </div>
              <div className="col-span-2">
                <dt className="text-[10px] text-[var(--text-muted)]">FSID</dt>
                <dd className="text-[var(--text-primary)] mt-0.5 break-all">
                  {superblock.fsid || "-"}
                </dd>
              </div>
              <div>
                <dt className="text-[10px] text-[var(--text-muted)]">Checksum</dt>
                <dd className="text-[var(--accent-primary)] font-semibold uppercase mt-0.5">
                  {superblock.csumType}
                </dd>
              </div>
              <div>
                <dt className="text-[10px] text-[var(--text-muted)]">成员盘数</dt>
                <dd className="text-[var(--text-primary)] mt-0.5">{superblock.numDevices}</dd>
              </div>
              <div>
                <dt className="text-[10px] text-[var(--text-muted)]">Sector / Node Size</dt>
                <dd className="text-[var(--text-primary)] mt-0.5">
                  {superblock.sectorSize} B / {superblock.nodeSize} B
                </dd>
              </div>
              <div>
                <dt className="text-[10px] text-[var(--text-muted)]">Incompat / CompatRO</dt>
                <dd className="text-[var(--text-primary)] mt-0.5">
                  {formatHex(superblock.incompatFlags)} / {formatHex(superblock.compatRoFlags)}
                </dd>
              </div>
            </dl>

            <div>
              <div className="text-[11px] text-[var(--text-muted)] mb-1.5 flex items-center gap-1.5">
                <Cpu className="w-3.5 h-3.5" />
                已启用磁盘特性 ({superblock.features.length})
              </div>
              <div className="flex flex-wrap gap-1.5">
                {superblock.features.length > 0 ? (
                  superblock.features.map((f) => (
                    <Badge key={f} tone="accent" className="font-mono-tech">
                      {f}
                    </Badge>
                  ))
                ) : (
                  <span className="text-[var(--text-muted)]">未报告额外标志</span>
                )}
              </div>
            </div>
          </div>
        </SectionCard>
      </div>

      {/* Chunks & Stripes Table */}
      <SectionCard
        title={`Chunk 与 RAID Stripe 映射表 (${chunks.length})`}
        subtitle="逻辑地址空间到成员盘物理偏移的精确映射"
        icon={<Database className="w-4 h-4" />}
        bodyClassName="p-0"
      >
        {chunks.length === 0 ? (
          <div className="p-6 text-center text-xs text-[var(--text-muted)]">
            未返回 Chunk 映射条目
          </div>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse text-xs">
              <thead>
                <tr className="border-b border-[var(--border-subtle)] bg-[var(--bg-well)] text-[11px] text-[var(--text-muted)]">
                  <th className="py-2.5 px-4 font-medium">逻辑起始地址</th>
                  <th className="py-2.5 px-4 font-medium">长度</th>
                  <th className="py-2.5 px-4 font-medium">类型</th>
                  <th className="py-2.5 px-4 font-medium">RAID Profile</th>
                  <th className="py-2.5 px-4 font-medium">物理 Stripes (DevID @ Offset)</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-[var(--border-subtle)] font-mono-tech">
                {chunks.map((c, idx) => (
                  <tr key={`${c.logical}-${idx}`} className="hover:bg-[var(--bg-hover)]/50">
                    <td className="py-2.5 px-4 text-[var(--text-primary)]">
                      {formatHex(c.logical)}
                    </td>
                    <td className="py-2.5 px-4 text-[var(--text-secondary)]">
                      {formatBytes(c.length)}
                    </td>
                    <td className="py-2.5 px-4">
                      <Badge
                        tone={
                          classifyKind(c.type) === "METADATA"
                            ? "accent"
                            : classifyKind(c.type) === "SYSTEM"
                              ? "ok"
                              : "neutral"
                        }
                      >
                        {c.type}
                      </Badge>
                    </td>
                    <td className="py-2.5 px-4 uppercase text-[var(--text-primary)]">
                      {c.profile}
                    </td>
                    <td className="py-2.5 px-4">
                      <div className="flex flex-wrap gap-1.5">
                        {c.stripes.map((s, si) => (
                          <span
                            key={si}
                            className="px-1.5 py-0.5 rounded bg-[var(--bg-well)] border border-[var(--border-subtle)] text-[11px] text-[var(--text-secondary)]"
                          >
                            Dev #{s.devId} @ {formatHex(s.offset)}
                          </span>
                        ))}
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </SectionCard>
    </div>
  );
}
