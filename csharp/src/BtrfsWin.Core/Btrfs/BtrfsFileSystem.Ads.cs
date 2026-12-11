using System.Buffers.Binary;
using System.Text;

namespace BtrfsWin.Core.Btrfs;

public enum AdsLayout
{
    Default = 0,
    WinBtrfs = 1,
}

public enum AdsConflictPolicy
{
    Error = 0,
    Skip = 1,
    Overwrite = 2,
}

public static class AdsLayoutHelpers
{
    public const string XattrUserPrefix = "user.";
    public const string AdsDefaultPrefix = "user.ads.";
    public const string XattrDosAttrib = "user.DOSATTRIB";
    public const string XattrWinBtrfsEa = "user.EA";
    public const string XattrWinBtrfsReparse = "user.reparse";
    public const string XattrWinBtrfsCaseSensitive = "user.casesensitive";
    public const int MaxXattrNameBytes = 255;

    public static AdsLayout ParseLayout(string? value)
    {
        string norm = (value ?? string.Empty).Trim().ToLowerInvariant();
        return norm switch
        {
            "" or "default" => AdsLayout.Default,
            "winbtrfs" => AdsLayout.WinBtrfs,
            _ => throw new ArgumentException($"btrfs: invalid ads-layout '{value}' (expected default or winbtrfs)"),
        };
    }

    public static AdsLayout ParseLayoutOrDefault(string? value)
    {
        string norm = (value ?? string.Empty).Trim().ToLowerInvariant();
        return norm == "winbtrfs" ? AdsLayout.WinBtrfs : AdsLayout.Default;
    }

    public static string Format(AdsLayout layout) =>
        layout == AdsLayout.WinBtrfs ? "winbtrfs" : "default";

    public static AdsConflictPolicy ParseConflictPolicy(string? value)
    {
        string norm = (value ?? string.Empty).Trim().ToLowerInvariant();
        return norm switch
        {
            "" or "error" => AdsConflictPolicy.Error,
            "skip" => AdsConflictPolicy.Skip,
            "overwrite" => AdsConflictPolicy.Overwrite,
            _ => throw new ArgumentException($"btrfs: invalid conflict policy '{value}' (expected error, skip, or overwrite)"),
        };
    }

    public static string FormatConflictPolicy(AdsConflictPolicy policy) => policy switch
    {
        AdsConflictPolicy.Skip => "skip",
        AdsConflictPolicy.Overwrite => "overwrite",
        _ => "error",
    };

    public static bool IsWinBtrfsDriverReservedSuffix(string suffix) =>
        suffix.Equals("DOSATTRIB", StringComparison.OrdinalIgnoreCase) ||
        suffix.Equals("EA", StringComparison.OrdinalIgnoreCase) ||
        suffix.Equals("reparse", StringComparison.OrdinalIgnoreCase) ||
        suffix.Equals("casesensitive", StringComparison.OrdinalIgnoreCase);

    public static bool TryStripDefaultAdsSuffix(string suffix, out string streamName)
    {
        if (suffix.Length > 4 && suffix.StartsWith("ads.", StringComparison.OrdinalIgnoreCase))
        {
            streamName = suffix[4..];
            return true;
        }
        streamName = string.Empty;
        return false;
    }

    public static bool IsWinBtrfsReservedStreamName(string streamName)
    {
        if (IsWinBtrfsDriverReservedSuffix(streamName))
            return true;
        return streamName.Length >= 4 && streamName.StartsWith("ads.", StringComparison.OrdinalIgnoreCase);
    }

    public static string XattrKey(AdsLayout layout, string streamName) =>
        layout == AdsLayout.WinBtrfs ? XattrUserPrefix + streamName : AdsDefaultPrefix + streamName;

    public static bool IsValidStreamName(string streamName, AdsLayout layout)
    {
        if (string.IsNullOrEmpty(streamName))
            return false;
        for (int i = 0; i < streamName.Length; i++)
        {
            char c = streamName[i];
            if (c == '\0' || c == '\\' || c == '/' || c == ':')
                return false;
        }
        string fullKey = XattrKey(layout, streamName);
        if (Encoding.UTF8.GetByteCount(fullKey) > MaxXattrNameBytes)
            return false;
        if (layout == AdsLayout.WinBtrfs && IsWinBtrfsReservedStreamName(streamName))
            return false;
        return true;
    }

    public static bool TryExtractStreamName(string fullXattrName, AdsLayout layout, out string streamName)
    {
        streamName = string.Empty;
        if (!fullXattrName.StartsWith(XattrUserPrefix, StringComparison.Ordinal) ||
            fullXattrName.Length <= XattrUserPrefix.Length)
            return false;

        string suffix = fullXattrName[XattrUserPrefix.Length..];
        if (layout == AdsLayout.WinBtrfs)
        {
            if (IsWinBtrfsReservedStreamName(suffix))
                return false;
            streamName = suffix;
            return true;
        }

        if (!TryStripDefaultAdsSuffix(suffix, out string defName) || defName.Length == 0)
            return false;
        streamName = defName;
        return true;
    }

    public static bool TryComputePackedEaSizeFromBlob(ReadOnlySpan<byte> blob, out uint totalSize)
    {
        totalSize = 0;
        if (blob.IsEmpty)
            return true;
        int off = 0;
        while (off < blob.Length)
        {
            if (off + 8 > blob.Length)
                return false;
            uint nextOff = BinaryPrimitives.ReadUInt32LittleEndian(blob.Slice(off, 4));
            byte nameLen = blob[off + 5];
            ushort valLen = BinaryPrimitives.ReadUInt16LittleEndian(blob.Slice(off + 6, 2));
            if (nameLen == 0)
                return false;
            int minLen = 8 + nameLen + 1 + valLen;
            if (off + minLen > blob.Length || blob[off + 8 + nameLen] != 0)
                return false;
            totalSize += (uint)(5 + nameLen + valLen);
            if (nextOff == 0)
                return true;
            if (nextOff < (uint)minLen || (ulong)off + nextOff > (ulong)blob.Length)
                return false;
            off += (int)nextOff;
        }
        return true;
    }
}

public sealed class AdsSubvolSummary
{
    public ulong SubvolId { get; init; }
    public string Path { get; init; } = string.Empty;
    public bool ReadOnly { get; init; }
    public int InodesWithAds { get; set; }
    public int DefaultStreams { get; set; }
    public int WinBtrfsStreams { get; set; }
    public int ReservedUserXattrs { get; set; }
    public int MixedInodes { get; set; }
    public int Conflicts { get; set; }
}

public sealed class AdsConflictDetail
{
    public ulong SubvolId { get; init; }
    public string SubvolPath { get; init; } = string.Empty;
    public ulong Ino { get; init; }
    public string SourceKey { get; init; } = string.Empty;
    public string TargetKey { get; init; } = string.Empty;
    public string StreamName { get; init; } = string.Empty;
    public string Reason { get; init; } = string.Empty;
}

public sealed class AdsInspectReport
{
    public int SubvolumesScanned { get; set; }
    public int WritableSubvolumes { get; set; }
    public int ReadOnlySubvolumes { get; set; }
    public int InodesWithAds { get; set; }
    public int DefaultStreams { get; set; }
    public int WinBtrfsStreams { get; set; }
    public int ReservedUserXattrs { get; set; }
    public int MixedInodes { get; set; }
    public int Conflicts { get; set; }
    public string DetectedLayout { get; set; } = "none";
    public List<AdsSubvolSummary> Subvols { get; } = [];
    public List<AdsConflictDetail> ConflictDetails { get; } = [];
}

public sealed class AdsMigrateOptions
{
    public AdsLayout TargetLayout { get; init; } = AdsLayout.Default;
    public bool DryRun { get; init; }
    public AdsConflictPolicy Conflict { get; init; } = AdsConflictPolicy.Error;
}

public sealed class AdsMigrateSubvolReport
{
    public ulong SubvolId { get; init; }
    public string Path { get; init; } = string.Empty;
    public bool ReadOnly { get; init; }
    public bool SkippedReadOnly { get; set; }
    public int UntouchedStreams { get; set; }
    public int Migrated { get; set; }
    public int Deduplicated { get; set; }
    public int Overwritten { get; set; }
    public int SkippedConflicts { get; set; }
    public int ReservedPreserved { get; set; }
}

public sealed class AdsMigrateReport
{
    public AdsLayout TargetLayout { get; init; }
    public bool DryRun { get; init; }
    public AdsConflictPolicy ConflictPolicy { get; init; }
    public int SubvolumesScanned { get; set; }
    public int WritableSubvolumes { get; set; }
    public int ReadOnlySubvolsSkipped { get; set; }
    public int InodesModified { get; set; }
    public int Migrated { get; set; }
    public int Deduplicated { get; set; }
    public int Overwritten { get; set; }
    public int SkippedConflicts { get; set; }
    public int ReservedPreserved { get; set; }
    public bool Committed { get; set; }
    public List<AdsMigrateSubvolReport> Subvols { get; } = [];
    public List<AdsConflictDetail> ConflictDetails { get; } = [];
}

public sealed partial class BtrfsFileSystem
{
    private readonly record struct SubvolScanTarget(ulong Id, string Path, bool ReadOnly, RootItem RootItem);

    private List<SubvolScanTarget> CollectAllSubvolTargets(FsSnapshot snap)
    {
        var pathById = new Dictionary<ulong, string>
        {
            [BtrfsConstants.FsTreeObjectId] = "/",
        };
        foreach (var sv in ListSubvolumes())
        {
            if (!string.IsNullOrEmpty(sv.Path))
                pathById[sv.Id] = "/" + sv.Path.TrimStart('/');
        }

        var ids = snap.Subvols.Keys.ToList();
        ids.Sort();

        var result = new List<SubvolScanTarget>(ids.Count);
        foreach (ulong id in ids)
        {
            var ri = snap.Subvols[id];
            string p = pathById.TryGetValue(id, out string? resolved)
                ? resolved
                : (id == BtrfsConstants.FsTreeObjectId ? "/" : $"subvol:{id}");
            result.Add(new SubvolScanTarget(id, p, (ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0, ri));
        }
        return result;
    }

    private List<(ulong Ino, List<(string Name, byte[] Value)> Pairs)> ScanSubvolXattrsSnap(FsSnapshot snap, ulong subvolId)
    {
        var result = new List<(ulong Ino, List<(string Name, byte[] Value)> Pairs)>();
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            return result;

        ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(0, 0, 0),
            new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
            item =>
            {
                if (item.Key.Type != BtrfsConstants.XattrItemKey)
                    return true;
                var dis = DirItem.ParseAll(item.Span);
                if (dis.Count == 0)
                    return true;
                ulong ino = item.Key.ObjectId;
                if (result.Count == 0 || result[^1].Ino != ino)
                    result.Add((ino, new List<(string, byte[])>()));
                var list = result[^1].Pairs;
                foreach (var di in dis)
                    list.Add((di.Name, di.Data));
                return true;
            });

        foreach (var (_, pairs) in result)
            pairs.Sort((a, b) => string.CompareOrdinal(a.Name, b.Name));
        return result;
    }

    public AdsInspectReport InspectAdsLayout()
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        var targets = CollectAllSubvolTargets(snap);

        var rep = new AdsInspectReport
        {
            SubvolumesScanned = targets.Count,
        };

        foreach (var sv in targets)
        {
            if (sv.ReadOnly) rep.ReadOnlySubvolumes++;
            else rep.WritableSubvolumes++;

            var svSum = new AdsSubvolSummary
            {
                SubvolId = sv.Id,
                Path = sv.Path,
                ReadOnly = sv.ReadOnly,
            };

            var inodes = ScanSubvolXattrsSnap(snap, sv.Id);
            foreach (var (ino, pairs) in inodes)
            {
                var defEntries = new List<(string FullKey, string StreamName, byte[] Value)>();
                var wbEntries = new List<(string FullKey, string StreamName, byte[] Value)>();
                var wbByLower = new Dictionary<string, List<(string FullKey, string StreamName, byte[] Value)>>(StringComparer.OrdinalIgnoreCase);

                foreach (var (name, val) in pairs)
                {
                    if (!name.StartsWith(AdsLayoutHelpers.XattrUserPrefix, StringComparison.Ordinal))
                        continue;
                    string suffix = name[AdsLayoutHelpers.XattrUserPrefix.Length..];
                    if (suffix.Length == 0 || AdsLayoutHelpers.IsWinBtrfsDriverReservedSuffix(suffix))
                    {
                        svSum.ReservedUserXattrs++;
                        continue;
                    }
                    if (AdsLayoutHelpers.TryStripDefaultAdsSuffix(suffix, out string sName))
                    {
                        if (sName.Length == 0)
                        {
                            svSum.ReservedUserXattrs++;
                            continue;
                        }
                        svSum.DefaultStreams++;
                        defEntries.Add((name, sName, val));
                    }
                    else
                    {
                        svSum.WinBtrfsStreams++;
                        var entry = (name, suffix, val);
                        wbEntries.Add(entry);
                        if (!wbByLower.TryGetValue(suffix, out var bucket))
                        {
                            bucket = [];
                            wbByLower[suffix] = bucket;
                        }
                        bucket.Add(entry);
                    }
                }

                if (defEntries.Count > 0 || wbEntries.Count > 0)
                    svSum.InodesWithAds++;
                if (defEntries.Count > 0 && wbEntries.Count > 0)
                    svSum.MixedInodes++;

                foreach (var de in defEntries)
                {
                    if (AdsLayoutHelpers.IsWinBtrfsReservedStreamName(de.StreamName))
                    {
                        svSum.Conflicts++;
                        rep.ConflictDetails.Add(new AdsConflictDetail
                        {
                            SubvolId = sv.Id,
                            SubvolPath = sv.Path,
                            Ino = ino,
                            SourceKey = de.FullKey,
                            TargetKey = AdsLayoutHelpers.XattrUserPrefix + de.StreamName,
                            StreamName = de.StreamName,
                            Reason = "default stream name collides with WinBtrfs reserved key",
                        });
                        continue;
                    }
                    if (wbByLower.TryGetValue(de.StreamName, out var matches))
                    {
                        foreach (var m in matches)
                        {
                            bool identical = de.Value.AsSpan().SequenceEqual(m.Value);
                            svSum.Conflicts++;
                            rep.ConflictDetails.Add(new AdsConflictDetail
                            {
                                SubvolId = sv.Id,
                                SubvolPath = sv.Path,
                                Ino = ino,
                                SourceKey = de.FullKey,
                                TargetKey = m.FullKey,
                                StreamName = de.StreamName,
                                Reason = identical
                                    ? "exists in both default and winbtrfs layouts (identical content; idempotently deduplicatable)"
                                    : "exists in both default and winbtrfs layouts (different content)",
                            });
                        }
                    }
                }

                foreach (var we in wbEntries)
                {
                    string target = AdsLayoutHelpers.AdsDefaultPrefix + we.StreamName;
                    if (Encoding.UTF8.GetByteCount(target) > AdsLayoutHelpers.MaxXattrNameBytes)
                    {
                        svSum.Conflicts++;
                        rep.ConflictDetails.Add(new AdsConflictDetail
                        {
                            SubvolId = sv.Id,
                            SubvolPath = sv.Path,
                            Ino = ino,
                            SourceKey = we.FullKey,
                            TargetKey = target,
                            StreamName = we.StreamName,
                            Reason = $"default-layout key exceeds {AdsLayoutHelpers.MaxXattrNameBytes} bytes",
                        });
                    }
                }
            }

            rep.InodesWithAds += svSum.InodesWithAds;
            rep.DefaultStreams += svSum.DefaultStreams;
            rep.WinBtrfsStreams += svSum.WinBtrfsStreams;
            rep.ReservedUserXattrs += svSum.ReservedUserXattrs;
            rep.MixedInodes += svSum.MixedInodes;
            rep.Conflicts += svSum.Conflicts;
            rep.Subvols.Add(svSum);
        }

        rep.DetectedLayout = (rep.DefaultStreams, rep.WinBtrfsStreams) switch
        {
            (0, 0) => "none",
            (> 0, > 0) => "mixed",
            (> 0, 0) => "default",
            _ => "winbtrfs",
        };
        return rep;
    }

    private sealed class PlannedAdsOp
    {
        public ulong SubvolId { get; init; }
        public ulong Ino { get; init; }
        public string? SetKey { get; init; }
        public byte[]? SetVal { get; init; }
        public List<string> RemoveKeys { get; } = [];
    }

    public AdsMigrateReport MigrateAdsLayout(AdsMigrateOptions opts)
    {
        if (!opts.DryRun && ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");

        var rep = new AdsMigrateReport
        {
            TargetLayout = opts.TargetLayout,
            DryRun = opts.DryRun,
            ConflictPolicy = opts.Conflict,
        };

        int maxPayload = checked((int)Superblock.NodeSize) - BtrfsConstants.HeaderSize - BtrfsConstants.ItemSize - 32;
        var planned = new List<PlannedAdsOp>();
        var modifiedInodes = new HashSet<(ulong SubvolId, ulong Ino)>();

        // Pre-flight full-volume scan & conflict planning before touching disk.
        using (var lease = AcquireSnapshotLease())
        {
            var snap = lease.Snapshot;
            var targets = CollectAllSubvolTargets(snap);
            rep.SubvolumesScanned = targets.Count;

            foreach (var sv in targets)
            {
                var svRep = new AdsMigrateSubvolReport
                {
                    SubvolId = sv.Id,
                    Path = sv.Path,
                    ReadOnly = sv.ReadOnly,
                };
                var inodes = ScanSubvolXattrsSnap(snap, sv.Id);

                if (sv.ReadOnly)
                {
                    rep.ReadOnlySubvolsSkipped++;
                    svRep.SkippedReadOnly = true;
                    foreach (var (_, pairs) in inodes)
                    {
                        foreach (var (name, _) in pairs)
                        {
                            if (!name.StartsWith(AdsLayoutHelpers.XattrUserPrefix, StringComparison.Ordinal))
                                continue;
                            string suffix = name[AdsLayoutHelpers.XattrUserPrefix.Length..];
                            if (suffix.Length == 0 || AdsLayoutHelpers.IsWinBtrfsDriverReservedSuffix(suffix))
                            {
                                svRep.ReservedPreserved++;
                                continue;
                            }
                            if (opts.TargetLayout == AdsLayout.WinBtrfs)
                            {
                                if (AdsLayoutHelpers.TryStripDefaultAdsSuffix(suffix, out string sn) && sn.Length > 0)
                                    svRep.UntouchedStreams++;
                            }
                            else
                            {
                                if (!AdsLayoutHelpers.TryStripDefaultAdsSuffix(suffix, out _))
                                    svRep.UntouchedStreams++;
                            }
                        }
                    }
                    rep.ReservedPreserved += svRep.ReservedPreserved;
                    rep.Subvols.Add(svRep);
                    continue;
                }

                rep.WritableSubvolumes++;
                foreach (var (ino, pairs) in inodes)
                {
                    var sources = new List<(string Key, string StreamName, byte[] Val)>();
                    var existingExact = new Dictionary<string, byte[]>(StringComparer.Ordinal);
                    var existingLower = new Dictionary<string, List<(string Key, string StreamName, byte[] Val)>>(StringComparer.OrdinalIgnoreCase);

                    foreach (var (name, val) in pairs)
                    {
                        if (!name.StartsWith(AdsLayoutHelpers.XattrUserPrefix, StringComparison.Ordinal))
                            continue;
                        string suffix = name[AdsLayoutHelpers.XattrUserPrefix.Length..];
                        if (suffix.Length == 0 || AdsLayoutHelpers.IsWinBtrfsDriverReservedSuffix(suffix))
                        {
                            svRep.ReservedPreserved++;
                            continue;
                        }
                        bool isDef = AdsLayoutHelpers.TryStripDefaultAdsSuffix(suffix, out string defName);
                        if (opts.TargetLayout == AdsLayout.WinBtrfs)
                        {
                            if (isDef)
                            {
                                if (defName.Length == 0) { svRep.ReservedPreserved++; continue; }
                                sources.Add((name, defName, val));
                            }
                            else
                            {
                                existingExact[name] = val;
                                if (!existingLower.TryGetValue(suffix, out var list))
                                {
                                    list = [];
                                    existingLower[suffix] = list;
                                }
                                list.Add((name, suffix, val));
                            }
                        }
                        else
                        {
                            if (!isDef)
                            {
                                sources.Add((name, suffix, val));
                            }
                            else if (defName.Length > 0)
                            {
                                existingExact[name] = val;
                                if (!existingLower.TryGetValue(defName, out var list))
                                {
                                    list = [];
                                    existingLower[defName] = list;
                                }
                                list.Add((name, defName, val));
                            }
                            else
                            {
                                svRep.ReservedPreserved++;
                            }
                        }
                    }

                    var plannedLower = new Dictionary<string, (string Key, string StreamName, byte[] Val)>(StringComparer.OrdinalIgnoreCase);

                    foreach (var src in sources)
                    {
                        string targetKey = AdsLayoutHelpers.XattrKey(opts.TargetLayout, src.StreamName);

                        // Guard 1: Never overwrite WinBtrfs reserved keys even under -conflict overwrite.
                        if (opts.TargetLayout == AdsLayout.WinBtrfs && AdsLayoutHelpers.IsWinBtrfsReservedStreamName(src.StreamName))
                        {
                            var detail = new AdsConflictDetail
                            {
                                SubvolId = sv.Id,
                                SubvolPath = sv.Path,
                                Ino = ino,
                                SourceKey = src.Key,
                                TargetKey = targetKey,
                                StreamName = src.StreamName,
                                Reason = "cannot migrate into WinBtrfs reserved xattr key",
                            };
                            rep.ConflictDetails.Add(detail);
                            if (opts.Conflict == AdsConflictPolicy.Skip)
                            {
                                svRep.SkippedConflicts++;
                                continue;
                            }
                            throw new BtrfsException(BtrfsErrorKind.InvalidPath,
                                $"ads migrate conflict in subvol {sv.Id} ({sv.Path}) ino={ino}: {src.Key} -> {targetKey} ({detail.Reason})");
                        }

                        // Guard 2: XATTR_NAME_MAX <= 255 bytes and single-leaf capacity.
                        int targetKeyBytes = Encoding.UTF8.GetByteCount(targetKey);
                        if (targetKeyBytes > AdsLayoutHelpers.MaxXattrNameBytes || 30 + targetKeyBytes + src.Val.Length > maxPayload)
                        {
                            var detail = new AdsConflictDetail
                            {
                                SubvolId = sv.Id,
                                SubvolPath = sv.Path,
                                Ino = ino,
                                SourceKey = src.Key,
                                TargetKey = targetKey,
                                StreamName = src.StreamName,
                                Reason = "target xattr name or payload exceeds Btrfs limits",
                            };
                            rep.ConflictDetails.Add(detail);
                            if (opts.Conflict == AdsConflictPolicy.Skip)
                            {
                                svRep.SkippedConflicts++;
                                continue;
                            }
                            throw new BtrfsException(BtrfsErrorKind.NoSpace,
                                $"ads migrate limit exceeded in subvol {sv.Id} ({sv.Path}) ino={ino}: {src.Key} -> {targetKey} ({detail.Reason})");
                        }

                        // Guard 3: Case-insensitive collision between multiple source streams on the same inode.
                        if (plannedLower.TryGetValue(src.StreamName, out var prev))
                        {
                            if (prev.Val.AsSpan().SequenceEqual(src.Val))
                            {
                                var op = new PlannedAdsOp { SubvolId = sv.Id, Ino = ino };
                                op.RemoveKeys.Add(src.Key);
                                planned.Add(op);
                                modifiedInodes.Add((sv.Id, ino));
                                svRep.Deduplicated++;
                                continue;
                            }
                            var detail = new AdsConflictDetail
                            {
                                SubvolId = sv.Id,
                                SubvolPath = sv.Path,
                                Ino = ino,
                                SourceKey = src.Key,
                                TargetKey = targetKey,
                                StreamName = src.StreamName,
                                Reason = $"case-insensitive collision with source key {prev.Key} (different content)",
                            };
                            rep.ConflictDetails.Add(detail);
                            if (opts.Conflict == AdsConflictPolicy.Error)
                                throw new BtrfsException(BtrfsErrorKind.AlreadyExists,
                                    $"ads migrate conflict in subvol {sv.Id} ({sv.Path}) ino={ino}: {src.Key} vs {prev.Key} ({detail.Reason})");
                            if (opts.Conflict == AdsConflictPolicy.Skip)
                            {
                                svRep.SkippedConflicts++;
                                continue;
                            }
                            var ovOp = new PlannedAdsOp
                            {
                                SubvolId = sv.Id,
                                Ino = ino,
                                SetKey = targetKey,
                                SetVal = src.Val.ToArray(),
                            };
                            if (!string.Equals(prev.Key, targetKey, StringComparison.Ordinal))
                                ovOp.RemoveKeys.Add(prev.Key);
                            ovOp.RemoveKeys.Add(src.Key);
                            planned.Add(ovOp);
                            plannedLower[src.StreamName] = (targetKey, src.StreamName, src.Val);
                            modifiedInodes.Add((sv.Id, ino));
                            svRep.Overwritten++;
                            continue;
                        }

                        bool hasExact = existingExact.TryGetValue(targetKey, out byte[]? exactVal);
                        existingLower.TryGetValue(src.StreamName, out var ciMatches);

                        if (hasExact && (ciMatches is null || ciMatches.Count <= 1))
                        {
                            if (exactVal!.AsSpan().SequenceEqual(src.Val))
                            {
                                var op = new PlannedAdsOp { SubvolId = sv.Id, Ino = ino };
                                op.RemoveKeys.Add(src.Key);
                                planned.Add(op);
                                plannedLower[src.StreamName] = (targetKey, src.StreamName, src.Val);
                                modifiedInodes.Add((sv.Id, ino));
                                svRep.Deduplicated++;
                                continue;
                            }
                            var detail = new AdsConflictDetail
                            {
                                SubvolId = sv.Id,
                                SubvolPath = sv.Path,
                                Ino = ino,
                                SourceKey = src.Key,
                                TargetKey = targetKey,
                                StreamName = src.StreamName,
                                Reason = "target xattr already exists with different content",
                            };
                            rep.ConflictDetails.Add(detail);
                            if (opts.Conflict == AdsConflictPolicy.Error)
                                throw new BtrfsException(BtrfsErrorKind.AlreadyExists,
                                    $"ads migrate conflict in subvol {sv.Id} ({sv.Path}) ino={ino}: {src.Key} -> {targetKey} ({detail.Reason})");
                            if (opts.Conflict == AdsConflictPolicy.Skip)
                            {
                                svRep.SkippedConflicts++;
                                continue;
                            }
                            var ovOp = new PlannedAdsOp
                            {
                                SubvolId = sv.Id,
                                Ino = ino,
                                SetKey = targetKey,
                                SetVal = src.Val.ToArray(),
                            };
                            ovOp.RemoveKeys.Add(src.Key);
                            planned.Add(ovOp);
                            plannedLower[src.StreamName] = (targetKey, src.StreamName, src.Val);
                            modifiedInodes.Add((sv.Id, ino));
                            svRep.Overwritten++;
                            continue;
                        }
                        else if (ciMatches is { Count: > 0 })
                        {
                            bool allIdentical = ciMatches.Count == 1 && ciMatches[0].Val.AsSpan().SequenceEqual(src.Val);
                            if (allIdentical)
                            {
                                var op = new PlannedAdsOp { SubvolId = sv.Id, Ino = ino };
                                op.RemoveKeys.Add(src.Key);
                                planned.Add(op);
                                plannedLower[src.StreamName] = ciMatches[0];
                                modifiedInodes.Add((sv.Id, ino));
                                svRep.Deduplicated++;
                                continue;
                            }
                            var detail = new AdsConflictDetail
                            {
                                SubvolId = sv.Id,
                                SubvolPath = sv.Path,
                                Ino = ino,
                                SourceKey = src.Key,
                                TargetKey = ciMatches[0].Key,
                                StreamName = src.StreamName,
                                Reason = "case-insensitive target xattr already exists with different content",
                            };
                            rep.ConflictDetails.Add(detail);
                            if (opts.Conflict == AdsConflictPolicy.Error)
                                throw new BtrfsException(BtrfsErrorKind.AlreadyExists,
                                    $"ads migrate conflict in subvol {sv.Id} ({sv.Path}) ino={ino}: {src.Key} -> {ciMatches[0].Key} ({detail.Reason})");
                            if (opts.Conflict == AdsConflictPolicy.Skip)
                            {
                                svRep.SkippedConflicts++;
                                continue;
                            }
                            var ovOp = new PlannedAdsOp
                            {
                                SubvolId = sv.Id,
                                Ino = ino,
                                SetKey = targetKey,
                                SetVal = src.Val.ToArray(),
                            };
                            foreach (var cm in ciMatches)
                            {
                                if (!string.Equals(cm.Key, targetKey, StringComparison.Ordinal))
                                    ovOp.RemoveKeys.Add(cm.Key);
                            }
                            ovOp.RemoveKeys.Add(src.Key);
                            planned.Add(ovOp);
                            plannedLower[src.StreamName] = (targetKey, src.StreamName, src.Val);
                            modifiedInodes.Add((sv.Id, ino));
                            svRep.Overwritten++;
                            continue;
                        }

                        var cleanOp = new PlannedAdsOp
                        {
                            SubvolId = sv.Id,
                            Ino = ino,
                            SetKey = targetKey,
                            SetVal = src.Val.ToArray(),
                        };
                        cleanOp.RemoveKeys.Add(src.Key);
                        planned.Add(cleanOp);
                        plannedLower[src.StreamName] = (targetKey, src.StreamName, src.Val);
                        modifiedInodes.Add((sv.Id, ino));
                        svRep.Migrated++;
                    }
                }

                rep.Migrated += svRep.Migrated;
                rep.Deduplicated += svRep.Deduplicated;
                rep.Overwritten += svRep.Overwritten;
                rep.SkippedConflicts += svRep.SkippedConflicts;
                rep.ReservedPreserved += svRep.ReservedPreserved;
                rep.Subvols.Add(svRep);
            }
        }

        rep.InodesModified = modifiedInodes.Count;
        if (opts.DryRun || planned.Count == 0)
            return rep;

        // Execute all planned xattr migrations atomically in a single COW transaction + durable Flush!
        RunMetadataTx(tx =>
        {
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            foreach (var op in planned)
            {
                var fsTree = tx.Tree(op.SubvolId);
                var changes = new List<(string Name, byte[]? Value)>(op.RemoveKeys.Count + 1);
                if (op.SetKey is not null)
                    changes.Add((op.SetKey, op.SetVal ?? []));
                foreach (string rk in op.RemoveKeys)
                    changes.Add((rk, null));
                ApplyXattrChangesTx(tx, fsTree, op.Ino, changes);
            }

            var sortedInodes = modifiedInodes.ToList();
            sortedInodes.Sort((a, b) =>
            {
                int c = a.SubvolId.CompareTo(b.SubvolId);
                return c != 0 ? c : a.Ino.CompareTo(b.Ino);
            });
            foreach (var (svId, ino) in sortedInodes)
            {
                var fsTree = tx.Tree(svId);
                var inode = GetInodeTx(fsTree, ino);
                inode.CTime = now;
                inode.TransId = tx.Gen;
                inode.Sequence++;
                fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
            }
        });

        Flush();
        rep.Committed = true;
        return rep;
    }
}
