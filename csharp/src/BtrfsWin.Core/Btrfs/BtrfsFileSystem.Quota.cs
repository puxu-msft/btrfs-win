namespace BtrfsWin.Core.Btrfs;

public readonly record struct QgroupSummary(
    ulong QgroupId,
    ulong SubvolId,
    string Path,
    ulong Referenced,
    ulong Exclusive,
    ulong MaxReferenced,
    ulong MaxExclusive,
    ulong LimitFlags);

public sealed partial class BtrfsFileSystem
{
    public bool IsQuotaEnabled => CurrentSnapshot().HasQuotaTree;
    public bool IsSimpleQuotaEnabled => CurrentSnapshot().HasSimpleQuota;

    public (QgroupStatusItem? Status, List<QgroupSummary> Groups) ShowQuotas()
    {
        var snap = CurrentSnapshot();
        if (!snap.HasQuotaTree || snap.QuotaRoot.Bytenr == 0)
            return (null, []);

        QgroupStatusItem? status = null;
        var infos = new Dictionary<ulong, QgroupInfoItem>();
        var limits = new Dictionary<ulong, QgroupLimitItem>();

        ScanRangeSnap(
            snap,
            snap.QuotaRoot.Bytenr,
            new DiskKey(0, 0, 0),
            new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
            item =>
            {
                switch (item.Key.Type)
                {
                    case BtrfsConstants.QgroupStatusKey:
                        status = QgroupStatusItem.Parse(item.Span);
                        break;
                    case BtrfsConstants.QgroupInfoKey:
                        infos[item.Key.Offset] = QgroupInfoItem.Parse(item.Span);
                        break;
                    case BtrfsConstants.QgroupLimitKey:
                        limits[item.Key.Offset] = QgroupLimitItem.Parse(item.Span);
                        break;
                }
                return true;
            });

        var svPaths = new Dictionary<ulong, string> { [BtrfsConstants.FsTreeObjectId] = "<toplevel>" };
        foreach (var sv in ListSubvolumes())
            svPaths[sv.Id] = sv.Path;

        var ids = infos.Keys.Union(limits.Keys).Order().ToList();
        var list = new List<QgroupSummary>(ids.Count);
        foreach (ulong qid in ids)
        {
            ulong svId = qid & 0x0000FFFFFFFFFFFFUL;
            infos.TryGetValue(qid, out var info);
            limits.TryGetValue(qid, out var lim);
            svPaths.TryGetValue(svId, out string? p);
            list.Add(new QgroupSummary(
                qid,
                svId,
                p ?? $"0/{svId}",
                info?.Referenced ?? 0,
                info?.Exclusive ?? 0,
                lim?.MaxReferenced ?? 0,
                lim?.MaxExclusive ?? 0,
                lim?.Flags ?? 0));
        }
        return (status, list);
    }

    /// <summary>
    /// Enables Linux 6.7+ simple quotas (squota) by creating QUOTA_TREE(8), writing QGROUP_STATUS(SIMPLE_MODE|ON),
    /// initializing QGROUP_INFO/QGROUP_LIMIT entries for all subvolumes, and setting IncompatSimpleQuota on the superblock.
    /// </summary>
    public void EnableQuota(bool simple = true)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot enable quota on read-only filesystem");
        if (!simple)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: only simple quotas (-simple / squota) are supported");

        Flush();
        if (CurrentSnapshot().HasSimpleQuota)
            return;

        RunTx(tx =>
        {
            if (tx.BaseSnap.HasSimpleQuota)
                return;

            ulong nodeSize = tx.BaseSnap.Sb.NodeSize;
            var now = Timespec.FromDateTime(DateTime.UtcNow);

            if (!tx.BaseSnap.HasQuotaTree)
            {
                ulong qRootBytenr = tx.AllocTreeBlock(BtrfsConstants.QuotaTreeObjectId);
                var qNode = new TreeNode
                {
                    Header = new TreeHeader
                    {
                        Fsid = (byte[])tx.BaseSnap.Sb.EffectiveMetadataUuid.Clone(),
                        Bytenr = qRootBytenr,
                        Flags = BtrfsConstants.HeaderFlagWritten | BtrfsConstants.HeaderBackrefRev1,
                        ChunkTreeUuid = (byte[])tx.BaseSnap.ChunkTreeUuid.Clone(),
                        Generation = tx.Gen,
                        Owner = BtrfsConstants.QuotaTreeObjectId,
                        Level = 0,
                    },
                };

                var status = new QgroupStatusItem
                {
                    Version = BtrfsConstants.QgroupStatusVersion,
                    Generation = tx.Gen,
                    Flags = BtrfsConstants.QgroupStatusFlagOn | BtrfsConstants.QgroupStatusFlagSimpleMode,
                    Rescan = 0,
                    EnableGen = tx.Gen,
                };
                qNode.Items.Add(new LeafItem(new DiskKey(0, BtrfsConstants.QgroupStatusKey, 0), status.Marshal()));

                var subvolIds = tx.BaseSnap.Subvols.Keys.Order().ToList();
                foreach (ulong svId in subvolIds)
                    qNode.Items.Add(new LeafItem(new DiskKey(0, BtrfsConstants.QgroupInfoKey, svId), new QgroupInfoItem { Generation = tx.Gen }.Marshal()));
                foreach (ulong svId in subvolIds)
                    qNode.Items.Add(new LeafItem(new DiskKey(0, BtrfsConstants.QgroupLimitKey, svId), new QgroupLimitItem().Marshal()));

                tx.DirtyNodes[qRootBytenr] = qNode;
                tx.QueueTreeAlloc(qRootBytenr, BtrfsConstants.QuotaTreeObjectId, 0, qNode.FirstKey());

                var qRi = new RootItem
                {
                    Inode = new InodeItem { Generation = 1, Size = 3, NBytes = nodeSize, NLink = 1, Mode = DefaultDirMode },
                    Generation = tx.Gen,
                    RootDirId = 0,
                    Bytenr = qRootBytenr,
                    BytesUsed = nodeSize,
                    Refs = 1,
                    Level = 0,
                    IsV2 = true,
                    GenerationV2 = tx.Gen,
                    CTransId = tx.Gen,
                    OTransId = tx.Gen,
                    CTime = now,
                    OTime = now,
                };

                var rootTree = tx.Tree(BtrfsConstants.RootTreeObjectId);
                rootTree.Put(new DiskKey(BtrfsConstants.QuotaTreeObjectId, BtrfsConstants.RootItemKey, 0), qRi.Marshal());
                tx.RegisterNewQuotaTree(qRi);
            }
            else
            {
                var qt = tx.Tree(BtrfsConstants.QuotaTreeObjectId);
                var status = new QgroupStatusItem
                {
                    Version = BtrfsConstants.QgroupStatusVersion,
                    Generation = tx.Gen,
                    Flags = BtrfsConstants.QgroupStatusFlagOn | BtrfsConstants.QgroupStatusFlagSimpleMode,
                    Rescan = 0,
                    EnableGen = tx.Gen,
                };
                qt.Put(new DiskKey(0, BtrfsConstants.QgroupStatusKey, 0), status.Marshal());
                foreach (ulong svId in tx.BaseSnap.Subvols.Keys.Order())
                    EnsureQgroupEntriesTx(tx, svId);
            }

            tx.ExtraIncompatFlags |= BtrfsConstants.IncompatSimpleQuota;
        }, forceSync: Options.SyncMode);
    }

    /// <summary>
    /// Sets maximum referenced (and optional exclusive) quota byte limits for a subvolume qgroup (0/&lt;subvolId&gt;).
    /// Passing 0 clears that limit.
    /// </summary>
    public void SetQuotaLimit(string subvolPathOrId, ulong maxReferencedBytes, ulong? maxExclusiveBytes = null)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot set quota limit on read-only filesystem");
        Flush();

        if (!CurrentSnapshot().HasQuotaTree)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: quotas are not enabled (run 'quota enable -simple' first)");

        ulong subvolId = ResolveSubvolIdForQuota(subvolPathOrId);

        RunTx(tx =>
        {
            var qt = tx.Tree(BtrfsConstants.QuotaTreeObjectId);
            EnsureQgroupEntriesTx(tx, subvolId);

            var limKey = new DiskKey(0, BtrfsConstants.QgroupLimitKey, subvolId);
            var lim = qt.TryGet(limKey, out var existing) ? QgroupLimitItem.Parse(existing.Span) : new QgroupLimitItem();

            if (maxReferencedBytes > 0)
            {
                lim.Flags |= BtrfsConstants.QgroupLimitMaxRfer;
                lim.MaxReferenced = maxReferencedBytes;
            }
            else
            {
                lim.Flags &= ~BtrfsConstants.QgroupLimitMaxRfer;
                lim.MaxReferenced = 0;
            }

            if (maxExclusiveBytes.HasValue)
            {
                if (maxExclusiveBytes.Value > 0)
                {
                    lim.Flags |= BtrfsConstants.QgroupLimitMaxExcl;
                    lim.MaxExclusive = maxExclusiveBytes.Value;
                }
                else
                {
                    lim.Flags &= ~BtrfsConstants.QgroupLimitMaxExcl;
                    lim.MaxExclusive = 0;
                }
            }

            qt.Put(limKey, lim.Marshal());
            var stKey = new DiskKey(0, BtrfsConstants.QgroupStatusKey, 0);
            if (qt.TryGet(stKey, out var stItem))
            {
                var st = QgroupStatusItem.Parse(stItem.Span);
                st.Generation = tx.Gen;
                qt.Put(stKey, st.Marshal());
            }
        }, forceSync: Options.SyncMode);
    }

    private ulong ResolveSubvolIdForQuota(string subvolPathOrId)
    {
        string trimmed = subvolPathOrId.Trim();
        if (trimmed.StartsWith("0/", StringComparison.Ordinal))
            trimmed = trimmed[2..];
        if (ulong.TryParse(trimmed, System.Globalization.NumberStyles.Integer, System.Globalization.CultureInfo.InvariantCulture, out ulong numId))
        {
            if (!CurrentSnapshot().Subvols.ContainsKey(numId))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {numId} not found");
            return numId;
        }
        if (trimmed is "/" or "<toplevel>")
            return BtrfsConstants.FsTreeObjectId;

        var snap = CurrentSnapshot();
        var r = ResolvePathSnap(snap, BtrfsConstants.FsTreeObjectId, trimmed);
        if (r.IsEmptySubvolStub || !snap.Subvols.TryGetValue(r.SubvolId, out var svRi) || r.Ino != svRi.RootDirId)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: not a subvolume root: {subvolPathOrId}");
        return r.SubvolId;
    }
}
