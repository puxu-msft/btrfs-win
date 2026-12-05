using System.Buffers.Binary;
using System.Text;

namespace BtrfsWin.Core.Btrfs;

public sealed partial class BtrfsFileSystem
{
    public SubvolInfo CreateSubvolume(string path)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Flush();

        ulong createdId = 0;
        RunTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, DefaultSubvolId, path);
            var parentTree = tx.Tree(parent.SubvolId);
            if (TryLookupInDirTx(parentTree, parent.Ino, name, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {path}");

            var now = Timespec.FromDateTime(DateTime.UtcNow);
            ulong newSubvolId = AllocSubvolIdTx(tx);
            byte[] newUuid = Guid.NewGuid().ToByteArray();
            ulong nodeSize = tx.BaseSnap.Sb.NodeSize;

            // Create fresh empty subvolume root leaf (inode 256 + ".." INODE_REF).
            ulong newRootBytenr = tx.AllocTreeBlock(newSubvolId);
            var rootInode = new InodeItem
            {
                Generation = tx.Gen,
                TransId = tx.Gen,
                Size = 0,
                NBytes = 0,
                NLink = 1,
                Mode = DefaultDirMode,
                Sequence = 1,
                ATime = now,
                CTime = now,
                MTime = now,
                OTime = now,
            };
            var rootNode = new TreeNode
            {
                Header = new TreeHeader
                {
                    Fsid = (byte[])tx.BaseSnap.Sb.EffectiveMetadataUuid.Clone(),
                    Bytenr = newRootBytenr,
                    Flags = BtrfsConstants.HeaderFlagWritten | BtrfsConstants.HeaderBackrefRev1,
                    ChunkTreeUuid = (byte[])tx.BaseSnap.ChunkTreeUuid.Clone(),
                    Generation = tx.Gen,
                    Owner = newSubvolId,
                    Level = 0,
                },
                Items =
                [
                    new LeafItem(new DiskKey(BtrfsConstants.FirstFreeObjectId, BtrfsConstants.InodeItemKey, 0), rootInode.Marshal()),
                    new LeafItem(
                        new DiskKey(BtrfsConstants.FirstFreeObjectId, BtrfsConstants.InodeRefKey, BtrfsConstants.FirstFreeObjectId),
                        InodeRef.MarshalAll([new InodeRef(0, "..")])),
                ],
            };
            tx.DirtyNodes[newRootBytenr] = rootNode;
            tx.QueueTreeAlloc(newRootBytenr, newSubvolId, 0, rootNode.FirstKey());

            // Attach subvolume mount entry into parent directory.
            ulong dirIdx = AttachSubvolDirEntryTx(tx, parentTree, parent.Ino, name, newSubvolId, now);

            // Insert ROOT_ITEM, ROOT_REF, ROOT_BACKREF into ROOT_TREE.
            var newRi = new RootItem
            {
                Inode = new InodeItem
                {
                    Generation = 1,
                    TransId = 0,
                    Size = 3,
                    NBytes = nodeSize,
                    NLink = 1,
                    Mode = DefaultDirMode,
                    Flags = 0,
                },
                Generation = tx.Gen,
                RootDirId = BtrfsConstants.FirstFreeObjectId,
                Bytenr = newRootBytenr,
                ByteLimit = 0,
                BytesUsed = nodeSize,
                LastSnapshot = 0,
                Flags = 0,
                Refs = 1,
                Level = 0,
                IsV2 = true,
                GenerationV2 = tx.Gen,
                Uuid = newUuid,
                CTransId = tx.Gen,
                OTransId = tx.Gen,
                CTime = now,
                OTime = now,
            };

            var rootTree = tx.Tree(BtrfsConstants.RootTreeObjectId);
            rootTree.Put(new DiskKey(newSubvolId, BtrfsConstants.RootItemKey, 0), newRi.Marshal());
            byte[] rrRaw = new RootRef(parent.Ino, dirIdx, name).Marshal();
            rootTree.Put(new DiskKey(parent.SubvolId, BtrfsConstants.RootRefKey, newSubvolId), rrRaw);
            rootTree.Put(new DiskKey(newSubvolId, BtrfsConstants.RootBackrefKey, parent.SubvolId), rrRaw);

            if (tx.BaseSnap.HasUuidTree)
                AddUuidTreeEntryTx(tx, newUuid, newSubvolId);

            if (tx.HasActiveSimpleQuota)
                EnsureQgroupEntriesTx(tx, newSubvolId);

            tx.RecordSubvolAddedOrUpdated(newSubvolId, newRi);
            tx.RecordSubvolLinkAdded(new SubvolLinkKey(parent.SubvolId, parent.Ino, name), newSubvolId);
            createdId = newSubvolId;
        }, forceSync: Options.SyncMode);

        return ListSubvolumes().First(s => s.Id == createdId);
    }

    public SubvolInfo CreateSnapshot(string srcPath, string dstPath, bool readOnly = false)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Flush();

        ulong snapId = 0;
        RunTx(tx =>
        {
            var src = ResolvePathTx(tx, DefaultSubvolId, srcPath);
            if (src.IsEmptySubvolStub ||
                !tx.BaseSnap.Subvols.TryGetValue(src.SubvolId, out var srcRiSnap) ||
                src.Ino != srcRiSnap.RootDirId)
            {
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: snapshot source is not a subvolume root: {srcPath}");
            }

            var (dstParent, dstName) = ResolveParentTx(tx, DefaultSubvolId, dstPath);
            if (!tx.BaseSnap.Subvols.TryGetValue(dstParent.SubvolId, out var dstParentRi))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: destination parent subvolume {dstParent.SubvolId} not found");
            if ((dstParentRi.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: destination subvolume {dstParent.SubvolId} is read-only");

            var checkParentTree = ReadOnlyOrActiveTree(tx, dstParent.SubvolId);
            if (TryLookupInDirTx(checkParentTree, dstParent.Ino, dstName, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {dstPath}");

            var now = Timespec.FromDateTime(DateTime.UtcNow);
            ulong newSubvolId = AllocSubvolIdTx(tx);
            byte[] newUuid = Guid.NewGuid().ToByteArray();

            // 1. Read source root block BEFORE touching dstParent (critical when snapshotting / into /snap!).
            var srcRootNode = ReadNodeSnap(tx.BaseSnap, srcRiSnap.Bytenr);
            ulong snapRootBytenr = tx.AllocTreeBlock(newSubvolId);
            var snapRoot = srcRootNode.Clone();
            snapRoot.Header.Bytenr = snapRootBytenr;
            snapRoot.Header.Generation = tx.Gen;
            snapRoot.Header.Owner = newSubvolId;
            snapRoot.Header.Flags = BtrfsConstants.HeaderFlagWritten | BtrfsConstants.HeaderBackrefRev1;
            snapRoot.Header.Fsid = (byte[])tx.BaseSnap.Sb.EffectiveMetadataUuid.Clone();
            snapRoot.Header.ChunkTreeUuid = (byte[])tx.BaseSnap.ChunkTreeUuid.Clone();

            tx.DirtyNodes[snapRootBytenr] = snapRoot;
            tx.QueueTreeAlloc(snapRootBytenr, newSubvolId, snapRoot.Header.Level, snapRoot.FirstKey());

            // 2. O(1) COW sharing: increment direct children refs (or leaf data extent refs when Level == 0).
            if (snapRoot.Header.Level == 0)
            {
                foreach (var it in snapRoot.Items)
                {
                    if (it.Key.Type != BtrfsConstants.ExtentDataKey) continue;
                    var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                    if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                        tx.QueueDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, newSubvolId, it.Key.ObjectId, unchecked(fe.FileOffset - fe.Offset));
                }
            }
            else
            {
                byte childLvl = (byte)(snapRoot.Header.Level - 1);
                foreach (var kp in snapRoot.KeyPtrs)
                    tx.QueueTreeRefAdd(kp.BlockPtr, newSubvolId, childLvl);
            }

            // 3. Update source ROOT_ITEM.LastSnapshot = tx.Gen BEFORE modifying dstParent (so self-parent COW sees sharing!).
            var rootTree = tx.Tree(BtrfsConstants.RootTreeObjectId);
            DiskKey srcRootKey = FindRootItemKeyTx(rootTree, src.SubvolId, out var srcRi);
            srcRi.LastSnapshot = tx.Gen;
            rootTree.Put(srcRootKey, srcRi.Marshal());
            tx.RecordSubvolAddedOrUpdated(src.SubvolId, srcRi);

            // 4. Insert snapshot ROOT_ITEM at key (newSubvolId, ROOT_ITEM, tx.Gen).
            var snapRi = new RootItem
            {
                Inode = new InodeItem
                {
                    Generation = srcRi.Inode.Generation,
                    TransId = srcRi.Inode.TransId,
                    Size = srcRi.Inode.Size,
                    NBytes = srcRi.Inode.NBytes,
                    BlockGroup = srcRi.Inode.BlockGroup,
                    NLink = srcRi.Inode.NLink,
                    Uid = srcRi.Inode.Uid,
                    Gid = srcRi.Inode.Gid,
                    Mode = srcRi.Inode.Mode,
                    RDev = srcRi.Inode.RDev,
                    Flags = srcRi.Inode.Flags,
                    Sequence = srcRi.Inode.Sequence,
                    ATime = srcRi.Inode.ATime,
                    CTime = srcRi.Inode.CTime,
                    MTime = srcRi.Inode.MTime,
                    OTime = srcRi.Inode.OTime,
                },
                Generation = tx.Gen,
                RootDirId = srcRi.RootDirId,
                Bytenr = snapRootBytenr,
                ByteLimit = srcRi.ByteLimit,
                BytesUsed = srcRi.BytesUsed,
                LastSnapshot = tx.Gen,
                Flags = readOnly ? BtrfsConstants.RootSubvolReadOnly : 0,
                Refs = 1,
                Level = snapRoot.Header.Level,
                IsV2 = true,
                GenerationV2 = tx.Gen,
                Uuid = newUuid,
                ParentUuid = srcRi.IsV2 ? (byte[])srcRi.Uuid.Clone() : new byte[16],
                CTransId = srcRi.IsV2 ? srcRi.CTransId : tx.Gen,
                OTransId = tx.Gen,
                CTime = srcRi.IsV2 ? srcRi.CTime : now,
                OTime = now,
            };
            rootTree.Put(new DiskKey(newSubvolId, BtrfsConstants.RootItemKey, tx.Gen), snapRi.Marshal());

            // 5. Attach directory entry in dstParent (if dstParent == src, tx.Tree gets updated LastSnapshot = tx.Gen!).
            var dstParentTree = tx.Tree(dstParent.SubvolId);
            if (dstParent.SubvolId == src.SubvolId)
                dstParentTree.RootLastSnapshot = tx.Gen;

            ulong dirIdx = AttachSubvolDirEntryTx(tx, dstParentTree, dstParent.Ino, dstName, newSubvolId, now);
            byte[] rrRaw = new RootRef(dstParent.Ino, dirIdx, dstName).Marshal();
            rootTree.Put(new DiskKey(dstParent.SubvolId, BtrfsConstants.RootRefKey, newSubvolId), rrRaw);
            rootTree.Put(new DiskKey(newSubvolId, BtrfsConstants.RootBackrefKey, dstParent.SubvolId), rrRaw);

            if (tx.BaseSnap.HasUuidTree)
                AddUuidTreeEntryTx(tx, newUuid, newSubvolId);

            if (tx.HasActiveSimpleQuota)
                EnsureQgroupEntriesTx(tx, newSubvolId);

            tx.RecordSubvolAddedOrUpdated(newSubvolId, snapRi);
            tx.RecordSubvolLinkAdded(new SubvolLinkKey(dstParent.SubvolId, dstParent.Ino, dstName), newSubvolId);
            snapId = newSubvolId;
        }, forceSync: Options.SyncMode);

        return ListSubvolumes().First(s => s.Id == snapId);
    }

    public void DeleteSubvolume(string path)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Flush();

        RunTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, DefaultSubvolId, path);
            var parentTree = tx.Tree(parent.SubvolId);
            if (!TryLookupInDirTx(parentTree, parent.Ino, name, out var di))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {path}");
            if (di.Location.Type != BtrfsConstants.RootItemKey)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: not a subvolume: {path}");

            ulong targetId = di.Location.ObjectId;
            if (targetId == BtrfsConstants.FsTreeObjectId || targetId == tx.BaseSnap.DefaultSubvol)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: cannot delete root/default subvolume {targetId}");
            if (!tx.BaseSnap.Subvols.ContainsKey(targetId))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {targetId} not found");

            var rootTree = tx.Tree(BtrfsConstants.RootTreeObjectId);

            // Refuse deleting a subvolume that still contains nested child subvolumes.
            bool hasChildSubvol = false;
            rootTree.ScanRange(
                new DiskKey(targetId, BtrfsConstants.RootRefKey, 0),
                new DiskKey(targetId, BtrfsConstants.RootRefKey, ulong.MaxValue),
                _ => { hasChildSubvol = true; return false; });
            if (hasChildSubvol)
                throw new BtrfsException(BtrfsErrorKind.NotEmpty, $"btrfs: cannot delete subvolume {path}: contains nested subvolumes");

            var now = Timespec.FromDateTime(DateTime.UtcNow);

            // Capture dirIdx from ROOT_REF before deleting it.
            ulong dirIdx = 0;
            bool hasDirIdx = false;
            var rrKey = new DiskKey(parent.SubvolId, BtrfsConstants.RootRefKey, targetId);
            if (rootTree.TryGet(rrKey, out var rrItem))
            {
                dirIdx = RootRef.Parse(rrItem.Span).Sequence;
                hasDirIdx = true;
            }

            // Detach subvolume entry from parent directory.
            DetachSubvolDirEntryTx(tx, parentTree, parent.Ino, name, dirIdx, hasDirIdx, now);

            // Remove ROOT_REF, ROOT_BACKREF, ROOT_ITEM from ROOT_TREE.
            rootTree.Delete(rrKey);
            rootTree.Delete(new DiskKey(targetId, BtrfsConstants.RootBackrefKey, parent.SubvolId));

            DiskKey targetRootKey = FindRootItemKeyTx(rootTree, targetId, out var targetRi);
            rootTree.Delete(targetRootKey);

            if (tx.BaseSnap.HasUuidTree && targetRi.IsV2)
                RemoveUuidTreeEntryTx(tx, targetRi.Uuid, targetId);

            tx.RecordSubvolRemoved(targetId);
            tx.RecordSubvolLinkRemoved(new SubvolLinkKey(parent.SubvolId, parent.Ino, name));

            // Recursively drop the subvolume's tree blocks & data extents, respecting COW sharing!
            DropSubtreeNodeTx(tx, targetRi.Bytenr, targetId, parentBytenr: 0, parentHasFullBackref: false);
        }, forceSync: Options.SyncMode);
    }

    public void SetSubvolumeReadOnly(string path, bool readOnly)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Flush();

        RunTx(tx =>
        {
            var r = ResolvePathTx(tx, DefaultSubvolId, path);
            if (r.IsEmptySubvolStub ||
                !tx.BaseSnap.Subvols.TryGetValue(r.SubvolId, out var snapRi) ||
                r.Ino != snapRi.RootDirId)
            {
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: not a subvolume root: {path}");
            }

            var rootTree = tx.Tree(BtrfsConstants.RootTreeObjectId);
            DiskKey rootKey = FindRootItemKeyTx(rootTree, r.SubvolId, out var ri);
            if (readOnly)
                ri.Flags |= BtrfsConstants.RootSubvolReadOnly;
            else
                ri.Flags &= ~BtrfsConstants.RootSubvolReadOnly;
            if (ri.IsV2)
            {
                ri.CTransId = tx.Gen;
                ri.CTime = Timespec.FromDateTime(DateTime.UtcNow);
            }

            rootTree.Put(rootKey, ri.Marshal());
            tx.RecordSubvolAddedOrUpdated(r.SubvolId, ri);
        }, forceSync: Options.SyncMode);
    }

    public (ulong Id, string Path) GetDefaultSubvolume()
    {
        var snap = CurrentSnapshot();
        ulong id = snap.DefaultSubvol;
        if (id == BtrfsConstants.FsTreeObjectId)
            return (id, "(FS_TREE)");
        var match = ListSubvolumes().FirstOrDefault(s => s.Id == id);
        return (id, string.IsNullOrEmpty(match.Path) ? $"subvol-{id}" : match.Path);
    }

    public ulong SetDefaultSubvolume(string idOrPath)
    {
        if (string.IsNullOrWhiteSpace(idOrPath))
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs: default subvolume target cannot be empty");

        string trimmed = idOrPath.Trim();
        if (ulong.TryParse(trimmed, System.Globalization.NumberStyles.Integer, System.Globalization.CultureInfo.InvariantCulture, out ulong numericId))
        {
            SetDefaultSubvolume(numericId);
            return numericId;
        }

        // Resolve subvolume path relative to FS_TREE root (5), then fallback to current default subvol.
        var snap = CurrentSnapshot();
        ulong targetId;
        if (trimmed is "/" or "(FS_TREE)")
        {
            targetId = BtrfsConstants.FsTreeObjectId;
        }
        else
        {
            try
            {
                var r = ResolvePathSnap(snap, BtrfsConstants.FsTreeObjectId, trimmed);
                if (r.IsEmptySubvolStub || !snap.Subvols.TryGetValue(r.SubvolId, out var svRi) || r.Ino != svRi.RootDirId)
                    throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: not a subvolume root: {idOrPath}");
                targetId = r.SubvolId;
            }
            catch (BtrfsException) when (snap.DefaultSubvol != BtrfsConstants.FsTreeObjectId)
            {
                var r = ResolvePathSnap(snap, snap.DefaultSubvol, trimmed);
                if (r.IsEmptySubvolStub || !snap.Subvols.TryGetValue(r.SubvolId, out var svRi) || r.Ino != svRi.RootDirId)
                    throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: not a subvolume root: {idOrPath}");
                targetId = r.SubvolId;
            }
        }

        SetDefaultSubvolume(targetId);
        return targetId;
    }

    public void SetDefaultSubvolume(ulong subvolId)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Flush();

        RunTx(tx =>
        {
            if (!tx.BaseSnap.Subvols.ContainsKey(subvolId))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");

            var rootTree = tx.Tree(BtrfsConstants.RootTreeObjectId);
            ulong dirObjId = tx.BaseSnap.Sb.RootDirObjectId;
            ulong defHash = Checksums.NameHash("default"u8);
            var key = new DiskKey(dirObjId, BtrfsConstants.DirItemKey, defHash);

            List<DirItem> dis = rootTree.TryGet(key, out var existing) ? DirItem.ParseAll(existing.Span) : [];
            var defEntry = new DirItem
            {
                Location = new DiskKey(subvolId, BtrfsConstants.RootItemKey, ulong.MaxValue),
                TransId = 0,
                Type = BtrfsConstants.FtDir,
                Name = "default",
            };

            bool replaced = false;
            for (int i = 0; i < dis.Count; i++)
            {
                if (dis[i].Name == "default")
                {
                    dis[i] = defEntry;
                    replaced = true;
                    break;
                }
            }
            if (!replaced)
                dis.Add(defEntry);

            rootTree.Put(key, DirItem.MarshalAll(dis));
            if (subvolId != BtrfsConstants.FsTreeObjectId)
                tx.ExtraIncompatFlags |= BtrfsConstants.IncompatDefaultSubvol;
            tx.UpdatedDefaultSubvol = subvolId;
        }, forceSync: Options.SyncMode);
    }

    internal static void EnsureQgroupEntriesTx(BtrfsTransaction tx, ulong subvolId)
    {
        var qt = tx.Tree(BtrfsConstants.QuotaTreeObjectId);
        var infoKey = new DiskKey(0, BtrfsConstants.QgroupInfoKey, subvolId);
        if (!qt.TryGet(infoKey, out _))
        {
            qt.Put(infoKey, new QgroupInfoItem { Generation = tx.Gen }.Marshal());
        }
        var limKey = new DiskKey(0, BtrfsConstants.QgroupLimitKey, subvolId);
        if (!qt.TryGet(limKey, out _))
        {
            qt.Put(limKey, new QgroupLimitItem().Marshal());
        }
    }

    // --- Subvolume / Snapshot Internal Helpers ---

    private static ulong AllocSubvolIdTx(BtrfsTransaction tx)
    {
        var rootTree = tx.Tree(BtrfsConstants.RootTreeObjectId);
        if (!rootTree.TrySearchLower(
                new DiskKey(BtrfsConstants.LastFreeObjectId, byte.MaxValue, ulong.MaxValue),
                out var prev) ||
            prev.Key.ObjectId < BtrfsConstants.FirstFreeObjectId)
        {
            return BtrfsConstants.FirstFreeObjectId;
        }
        ulong next = prev.Key.ObjectId + 1;
        if (next > BtrfsConstants.LastFreeObjectId)
            throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: subvolume ID space exhausted");
        return next;
    }

    private static DiskKey FindRootItemKeyTx(CowTree rootTree, ulong subvolId, out RootItem ri)
    {
        DiskKey foundKey = default;
        RootItem? foundRi = null;
        rootTree.ScanRange(
            new DiskKey(subvolId, BtrfsConstants.RootItemKey, 0),
            new DiskKey(subvolId, BtrfsConstants.RootItemKey, ulong.MaxValue),
            item =>
            {
                foundKey = item.Key;
                foundRi = RootItem.Parse(item.Span);
                return true;
            });
        if (foundRi is null)
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: ROOT_ITEM for subvolume {subvolId} not found");
        ri = foundRi;
        return foundKey;
    }

    private static ulong AttachSubvolDirEntryTx(
        BtrfsTransaction tx,
        CowTree parentTree,
        ulong parentIno,
        string name,
        ulong childSubvolId,
        Timespec now)
    {
        ulong dirIdx = NextDirIndexTx(parentTree, parentIno);
        byte[] nameBytes = Encoding.UTF8.GetBytes(name);
        var di = new DirItem
        {
            Location = new DiskKey(childSubvolId, BtrfsConstants.RootItemKey, 0),
            TransId = tx.Gen,
            Type = BtrfsConstants.FtDir,
            Name = name,
        };

        var diKey = new DiskKey(parentIno, BtrfsConstants.DirItemKey, Checksums.NameHash(nameBytes));
        List<DirItem> dis = parentTree.TryGet(diKey, out var existing) ? DirItem.ParseAll(existing.Span) : [];
        foreach (var e in dis)
        {
            if (e.Name == name)
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {name}");
        }
        dis.Add(di);
        parentTree.Put(diKey, DirItem.MarshalAll(dis));
        parentTree.Put(new DiskKey(parentIno, BtrfsConstants.DirIndexKey, dirIdx), DirItem.MarshalAll([di]));

        var parentInode = GetInodeTx(parentTree, parentIno);
        parentInode.Size += (ulong)(2 * nameBytes.Length);
        parentInode.TransId = tx.Gen;
        parentInode.Sequence++;
        parentInode.MTime = now;
        parentInode.CTime = now;
        parentTree.Put(new DiskKey(parentIno, BtrfsConstants.InodeItemKey, 0), parentInode.Marshal());
        return dirIdx;
    }

    private static void DetachSubvolDirEntryTx(
        BtrfsTransaction tx,
        CowTree parentTree,
        ulong parentIno,
        string name,
        ulong dirIdx,
        bool hasDirIdx,
        Timespec now)
    {
        byte[] nameBytes = Encoding.UTF8.GetBytes(name);
        var diKey = new DiskKey(parentIno, BtrfsConstants.DirItemKey, Checksums.NameHash(nameBytes));
        if (!parentTree.TryGet(diKey, out var item))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {name}");

        var dis = DirItem.ParseAll(item.Span);
        bool removed = false;
        var remaining = new List<DirItem>(dis.Count);
        foreach (var d in dis)
        {
            if (d.Name == name && !removed) removed = true;
            else remaining.Add(d);
        }
        if (!removed)
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {name}");

        if (remaining.Count == 0) parentTree.Delete(diKey);
        else parentTree.Put(diKey, DirItem.MarshalAll(remaining));

        if (!hasDirIdx)
        {
            parentTree.ScanRange(
                new DiskKey(parentIno, BtrfsConstants.DirIndexKey, 0),
                new DiskKey(parentIno, BtrfsConstants.DirIndexKey, ulong.MaxValue),
                it =>
                {
                    foreach (var d in DirItem.ParseAll(it.Span))
                    {
                        if (d.Name == name)
                        {
                            dirIdx = it.Key.Offset;
                            hasDirIdx = true;
                            return false;
                        }
                    }
                    return true;
                });
        }
        if (hasDirIdx)
            parentTree.Delete(new DiskKey(parentIno, BtrfsConstants.DirIndexKey, dirIdx));

        var parentInode = GetInodeTx(parentTree, parentIno);
        ulong delta = (ulong)(2 * nameBytes.Length);
        parentInode.Size = parentInode.Size >= delta ? parentInode.Size - delta : 0;
        parentInode.TransId = tx.Gen;
        parentInode.Sequence++;
        parentInode.MTime = now;
        parentInode.CTime = now;
        parentTree.Put(new DiskKey(parentIno, BtrfsConstants.InodeItemKey, 0), parentInode.Marshal());
    }

    private void DropSubtreeNodeTx(
        BtrfsTransaction tx,
        ulong bytenr,
        ulong owner,
        ulong parentBytenr,
        bool parentHasFullBackref)
    {
        var node = tx.DirtyNodes.TryGetValue(bytenr, out var dirty) ? dirty : ReadNodeSnap(tx.BaseSnap, bytenr);
        var (refs, isFullBackref, origGen) = tx.InspectTreeExtent(bytenr);

        if (refs > 1)
        {
            // Another snapshot still references this block. If we are its original owner (Header.Owner == owner)
            // and this block isn't FULL_BACKREF yet, convert it (and any owner-tagged descendants) to FULL_BACKREF
            // so ZERO references to the deleted subvolume remain anywhere in EXTENT_TREE!
            if (!parentHasFullBackref && !isFullBackref && node.Header.Owner == owner)
                ConvertSubtreeToFullBackrefTx(tx, bytenr, owner);

            if (parentHasFullBackref)
                tx.QueueSharedBlockRefFree(bytenr, parentBytenr, node.Header.Level, origGen);
            else
                tx.QueueTreeFree(bytenr, owner, node.Header.Level, origGen);
            return;
        }

        if (parentHasFullBackref)
            tx.QueueSharedBlockRefFree(bytenr, parentBytenr, node.Header.Level, origGen);
        else
            tx.QueueTreeFree(bytenr, owner, node.Header.Level, origGen);

        if (node.Header.Level == 0)
        {
            foreach (var it in node.Items)
            {
                if (it.Key.Type != BtrfsConstants.ExtentDataKey) continue;
                var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                {
                    if (isFullBackref)
                        tx.QueueSharedDataRefFree(fe.DiskBytenr, fe.DiskNumBytes, bytenr);
                    else
                        tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, node.Header.Owner, it.Key.ObjectId, unchecked(fe.FileOffset - fe.Offset));
                }
            }
        }
        else
        {
            foreach (var kp in node.KeyPtrs)
                DropSubtreeNodeTx(tx, kp.BlockPtr, node.Header.Owner, bytenr, isFullBackref);
        }
    }

    private void ConvertSubtreeToFullBackrefTx(BtrfsTransaction tx, ulong bytenr, ulong oldOwner)
    {
        var node = tx.DirtyNodes.TryGetValue(bytenr, out var dirty) ? dirty : ReadNodeSnap(tx.BaseSnap, bytenr);
        if (node.Header.Owner != oldOwner)
            return;

        var (_, isFullBackref, _) = tx.InspectTreeExtent(bytenr);
        if (isFullBackref)
            return;

        if (node.Header.Level == 0)
        {
            foreach (var it in node.Items)
            {
                if (it.Key.Type != BtrfsConstants.ExtentDataKey) continue;
                var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                {
                    tx.QueueSharedDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, bytenr);
                    tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, oldOwner, it.Key.ObjectId, unchecked(fe.FileOffset - fe.Offset));
                }
            }
        }
        else
        {
            byte childLvl = (byte)(node.Header.Level - 1);
            foreach (var kp in node.KeyPtrs)
            {
                tx.QueueSharedBlockRefAdd(kp.BlockPtr, bytenr, childLvl);
                tx.QueueTreeFree(kp.BlockPtr, oldOwner, childLvl, kp.Generation);
                ConvertSubtreeToFullBackrefTx(tx, kp.BlockPtr, oldOwner);
            }
        }

        tx.QueueTreeMarkFullBackref(bytenr);
    }

    private static DiskKey MakeUuidTreeKey(ReadOnlySpan<byte> uuid)
    {
        ulong lo = BinaryPrimitives.ReadUInt64LittleEndian(uuid[0..8]);
        ulong hi = BinaryPrimitives.ReadUInt64LittleEndian(uuid[8..16]);
        return new DiskKey(lo, BtrfsConstants.UuidKeySubvol, hi);
    }

    private static void AddUuidTreeEntryTx(BtrfsTransaction tx, ReadOnlySpan<byte> uuid, ulong subvolId)
    {
        if (uuid.Length < 16 || uuid.SequenceEqual(stackalloc byte[16]))
            return;
        var uuidTree = tx.Tree(BtrfsConstants.UuidTreeObjectId);
        var key = MakeUuidTreeKey(uuid);
        var ids = new List<ulong>(1);
        if (uuidTree.TryGet(key, out var existing))
        {
            var span = existing.Span;
            for (int i = 0; i + 8 <= span.Length; i += 8)
                ids.Add(BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(i, 8)));
        }
        if (!ids.Contains(subvolId))
            ids.Add(subvolId);

        var buf = new byte[ids.Count * 8];
        for (int i = 0; i < ids.Count; i++)
            BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(i * 8, 8), ids[i]);
        uuidTree.Put(key, buf);
        tx.UuidTreeDirty = true;
    }

    private static void RemoveUuidTreeEntryTx(BtrfsTransaction tx, ReadOnlySpan<byte> uuid, ulong subvolId)
    {
        if (uuid.Length < 16 || uuid.SequenceEqual(stackalloc byte[16]))
            return;
        var uuidTree = tx.Tree(BtrfsConstants.UuidTreeObjectId);
        var key = MakeUuidTreeKey(uuid);
        if (!uuidTree.TryGet(key, out var existing))
            return;

        var ids = new List<ulong>();
        var span = existing.Span;
        for (int i = 0; i + 8 <= span.Length; i += 8)
        {
            ulong id = BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(i, 8));
            if (id != subvolId)
                ids.Add(id);
        }
        if (ids.Count == 0)
        {
            uuidTree.Delete(key);
        }
        else
        {
            var buf = new byte[ids.Count * 8];
            for (int i = 0; i < ids.Count; i++)
                BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(i * 8, 8), ids[i]);
            uuidTree.Put(key, buf);
        }
        tx.UuidTreeDirty = true;
    }
}
