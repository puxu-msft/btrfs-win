using System.Text;

namespace BtrfsWin.Core.Btrfs;

public sealed partial class BtrfsFileSystem
{
    private const uint DefaultFileMode = BtrfsConstants.ModeReg | 0x1A4; // 0644
    private const uint DefaultDirMode = BtrfsConstants.ModeDir | 0x1ED;  // 0755
    private const ulong MaxDataExtent = 1024 * 1024;                     // 1 MiB

    private ulong MaxInlineSize => Math.Min((ulong)Sb.SectorSize - 1, 2048UL);

    private void RunTx(Action<BtrfsTransaction> body)
    {
        Lock.EnterWriteLock();
        try
        {
            var tx = new BtrfsTransaction(this);
            try
            {
                body(tx);
                tx.Commit();
            }
            catch
            {
                if (tx.ChunkTreeDirty)
                {
                    ChunksMap = new ChunkMap(Sb.DevItem.DevId);
                    ChunksMap.LoadSysChunkArray(Sb.SysChunkArray.AsSpan(0, (int)Sb.SysChunkArraySize));
                    LoadChunkTree();
                }
                throw;
            }
        }
        finally
        {
            Lock.ExitWriteLock();
        }
    }

    public void CreateFile(string path, uint mode = 0) => CreateFileInSubvol(DefaultSubvolId, path, mode);

    public void CreateFileInSubvol(ulong subvolId, string path, uint mode = 0)
    {
        uint effectiveMode = mode == 0 ? DefaultFileMode : (BtrfsConstants.ModeReg | (mode & 0x0FFF));
        RunTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, subvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            if (TryLookupInDirTx(fsTree, parent.Ino, name, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {path}");
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            CreateInodeInDirTx(tx, fsTree, parent.Ino, name, effectiveMode, BtrfsConstants.FtRegFile, now);
        });
    }

    public void WriteFile(string path, ReadOnlySpan<byte> data, uint mode = 0) =>
        WriteFileInSubvol(DefaultSubvolId, path, data, mode);

    public void WriteFileInSubvol(ulong subvolId, string path, ReadOnlySpan<byte> data, uint mode = 0)
    {
        byte[] copy = data.ToArray();
        uint effectiveMode = mode == 0 ? DefaultFileMode : (BtrfsConstants.ModeReg | (mode & 0x0FFF));
        RunTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, subvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            ulong ino;
            if (TryLookupInDirTx(fsTree, parent.Ino, name, out var di))
            {
                if (di.Location.Type == BtrfsConstants.RootItemKey || di.Type == BtrfsConstants.FtDir)
                    throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {path}");
                ino = di.Location.ObjectId;
                TruncateInodeTx(tx, parent.SubvolId, fsTree, ino, 0, now);
            }
            else
            {
                ino = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, effectiveMode, BtrfsConstants.FtRegFile, now);
            }
            if (copy.Length > 0)
                WriteInodeDataTx(tx, parent.SubvolId, fsTree, ino, copy, 0, now);
        });
    }

    public int WriteAt(string path, ReadOnlySpan<byte> data, long offset) =>
        WriteAtInSubvol(DefaultSubvolId, path, data, offset);

    public int WriteAtInSubvol(ulong subvolId, string path, ReadOnlySpan<byte> data, long offset)
    {
        if (offset < 0)
            throw new ArgumentOutOfRangeException(nameof(offset), $"btrfs: negative write offset {offset}");
        if (data.Length == 0)
            return 0;

        byte[] copy = data.ToArray();
        RunTx(tx =>
        {
            var r = ResolvePathTx(tx, subvolId, path);
            if (r.Item.IsDir)
                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {path}");
            var fsTree = tx.Tree(r.SubvolId);
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            WriteInodeDataTx(tx, r.SubvolId, fsTree, r.Ino, copy, (ulong)offset, now);
        });
        return copy.Length;
    }

    public void Truncate(string path, ulong size) => TruncateInSubvol(DefaultSubvolId, path, size);

    public void TruncateInSubvol(ulong subvolId, string path, ulong size)
    {
        RunTx(tx =>
        {
            var r = ResolvePathTx(tx, subvolId, path);
            if (r.Item.IsDir)
                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {path}");
            var fsTree = tx.Tree(r.SubvolId);
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            TruncateInodeTx(tx, r.SubvolId, fsTree, r.Ino, size, now);
        });
    }

    public void Mkdir(string path, uint mode = 0) => MkdirInSubvol(DefaultSubvolId, path, mode);

    public void MkdirInSubvol(ulong subvolId, string path, uint mode = 0)
    {
        uint effectiveMode = mode == 0 ? DefaultDirMode : (BtrfsConstants.ModeDir | (mode & 0x0FFF));
        RunTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, subvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            if (TryLookupInDirTx(fsTree, parent.Ino, name, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {path}");
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            CreateInodeInDirTx(tx, fsTree, parent.Ino, name, effectiveMode, BtrfsConstants.FtDir, now);
        });
    }

    public void Symlink(string target, string linkPath) => SymlinkInSubvol(DefaultSubvolId, target, linkPath);

    public void SymlinkInSubvol(ulong subvolId, string target, string linkPath)
    {
        byte[] targetBytes = Encoding.UTF8.GetBytes(target);
        if ((ulong)targetBytes.Length >= Sb.SectorSize)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: symlink target too long ({targetBytes.Length} bytes)");

        RunTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, subvolId, linkPath);
            var fsTree = tx.Tree(parent.SubvolId);
            if (TryLookupInDirTx(fsTree, parent.Ino, name, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {linkPath}");
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            ulong ino = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, BtrfsConstants.ModeSymlink | 0x1FF, BtrfsConstants.FtSymlink, now);

            var fe = new FileExtent
            {
                FileOffset = 0,
                Generation = tx.Gen,
                RamBytes = (ulong)targetBytes.Length,
                Compression = BtrfsConstants.CompressNone,
                Type = BtrfsConstants.FileExtentInline,
                InlineData = targetBytes,
            };
            fsTree.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), fe.Marshal());

            var inode = GetInodeTx(fsTree, ino);
            inode.Size = (ulong)targetBytes.Length;
            inode.NBytes = (ulong)targetBytes.Length;
            fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    public void Remove(string path) => RemoveInSubvol(DefaultSubvolId, path);

    public void RemoveInSubvol(ulong subvolId, string path)
    {
        RunTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, subvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            UnlinkInDirTx(tx, parent.SubvolId, fsTree, parent.Ino, name, now);
        });
    }

    public void Rename(string oldPath, string newPath) => RenameInSubvol(DefaultSubvolId, oldPath, newPath);

    public void RenameInSubvol(ulong subvolId, string oldPath, string newPath)
    {
        RunTx(tx =>
        {
            var (oldParent, oldName) = ResolveParentTx(tx, subvolId, oldPath);
            var (newParent, newName) = ResolveParentTx(tx, subvolId, newPath);
            if (oldParent.SubvolId != newParent.SubvolId)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: cross-subvolume rename is unsupported");
            if (oldParent.Ino == newParent.Ino && oldName == newName)
                return;

            ulong subvol = oldParent.SubvolId;
            var fsTree = tx.Tree(subvol);

            if (!TryLookupInDirTx(fsTree, oldParent.Ino, oldName, out var srcDi))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {oldPath}");
            if (srcDi.Location.Type == BtrfsConstants.RootItemKey)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: renaming subvolumes is unsupported");

            ulong srcIno = srcDi.Location.ObjectId;
            var srcInode = GetInodeTx(fsTree, srcIno);

            // Prevent moving a directory into its own descendant.
            if (srcInode.IsDir)
            {
                ulong cur = newParent.Ino;
                ulong rootDirId = Subvols[subvol].RootDirId;
                for (int depth = 0; depth < 256; depth++)
                {
                    if (cur == srcIno)
                        throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: cannot move directory {oldPath} into its own descendant {newPath}");
                    if (cur == rootDirId) break;
                    if (!TryParentOfDirTx(fsTree, cur, out ulong pIno) || pIno == cur) break;
                    cur = pIno;
                }
            }

            var now = Timespec.FromDateTime(DateTime.UtcNow);

            if (TryLookupInDirTx(fsTree, newParent.Ino, newName, out var dstDi))
            {
                if (dstDi.Location.Type == BtrfsConstants.RootItemKey)
                    throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: overwriting subvolume is unsupported");
                ulong dstIno = dstDi.Location.ObjectId;
                if (dstIno == srcIno)
                    return; // hardlinks to same inode: POSIX no-op
                var dstInode = GetInodeTx(fsTree, dstIno);
                if (srcInode.IsDir && !dstInode.IsDir)
                    throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: not a directory: {newPath}");
                if (!srcInode.IsDir && dstInode.IsDir)
                    throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {newPath}");
                UnlinkInDirTx(tx, subvol, fsTree, newParent.Ino, newName, now);
            }

            DetachDirEntryTx(tx, fsTree, oldParent.Ino, oldName, now);
            AttachDirEntryTx(tx, fsTree, newParent.Ino, newName, srcIno, srcDi.Type, now);

            srcInode = GetInodeTx(fsTree, srcIno);
            srcInode.CTime = now;
            srcInode.TransId = tx.Gen;
            srcInode.Sequence++;
            fsTree.Put(new DiskKey(srcIno, BtrfsConstants.InodeItemKey, 0), srcInode.Marshal());
        });
    }

    public void SetTimes(string path, DateTime? atime, DateTime? mtime, DateTime? ctime) =>
        SetTimesInSubvol(DefaultSubvolId, path, atime, mtime, ctime);

    public void SetTimesInSubvol(ulong subvolId, string path, DateTime? atime, DateTime? mtime, DateTime? ctime)
    {
        RunTx(tx =>
        {
            var r = ResolvePathTx(tx, subvolId, path);
            if (r.IsEmptySubvolStub)
                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");
            var fsTree = tx.Tree(r.SubvolId);
            var inode = r.Item;
            if (atime.HasValue) inode.ATime = Timespec.FromDateTime(atime.Value);
            if (mtime.HasValue) inode.MTime = Timespec.FromDateTime(mtime.Value);
            inode.CTime = ctime.HasValue ? Timespec.FromDateTime(ctime.Value) : Timespec.FromDateTime(DateTime.UtcNow);
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    public void Chmod(string path, uint perm) => ChmodInSubvol(DefaultSubvolId, path, perm);

    public void ChmodInSubvol(ulong subvolId, string path, uint perm)
    {
        RunTx(tx =>
        {
            var r = ResolvePathTx(tx, subvolId, path);
            if (r.IsEmptySubvolStub)
                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");
            var fsTree = tx.Tree(r.SubvolId);
            var inode = r.Item;
            inode.Mode = (inode.Mode & BtrfsConstants.ModeTypeMask) | (perm & 0x0FFF);
            inode.CTime = Timespec.FromDateTime(DateTime.UtcNow);
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    // --- Internal tx helpers ---

    private (ResolvedInode Parent, string Name) ResolveParentTx(BtrfsTransaction tx, ulong startSubvol, string path)
    {
        var parts = SplitPath(path);
        if (parts.Length == 0)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: cannot target root directory {path}");
        string name = parts[^1];
        string parentPath = parts.Length > 1 ? "/" + string.Join('/', parts[..^1]) : "/";
        var parent = ResolvePathTx(tx, startSubvol, parentPath);
        if (!parent.Item.IsDir)
            throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: not a directory: {parentPath}");
        if (parent.IsEmptySubvolStub)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: empty subvolume placeholder");
        return (parent, name);
    }

    private ResolvedInode ResolvePathTx(BtrfsTransaction tx, ulong startSubvol, string path)
    {
        var parts = SplitPath(path);
        ulong curSubvol = startSubvol;
        if (!Subvols.TryGetValue(curSubvol, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {curSubvol} not found");

        ulong curIno = ri.RootDirId;
        string curName = "/";
        bool curStub = false;

        foreach (string comp in parts)
        {
            if (curStub)
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {path}");
            var fsTree = ReadOnlyOrActiveTree(tx, curSubvol);
            var inode = GetInodeTx(fsTree, curIno);
            if (!inode.IsDir)
                throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: not a directory: {comp}");
            if (!TryLookupInDirTx(fsTree, curIno, comp, out var di))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {path}");

            if (di.Location.Type == BtrfsConstants.RootItemKey)
            {
                if (SubvolLinks.TryGetValue(new SubvolLinkKey(curSubvol, curIno, comp), out ulong linkId) &&
                    linkId == di.Location.ObjectId)
                {
                    if (!Subvols.TryGetValue(di.Location.ObjectId, out var childSv))
                        throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {di.Location.ObjectId} not found");
                    curSubvol = di.Location.ObjectId;
                    curIno = childSv.RootDirId;
                    curStub = false;
                }
                else
                {
                    curIno = BtrfsConstants.EmptySubvolDirObjectId;
                    curStub = true;
                }
            }
            else if (di.Location.ObjectId == BtrfsConstants.EmptySubvolDirObjectId)
            {
                curIno = BtrfsConstants.EmptySubvolDirObjectId;
                curStub = true;
            }
            else
            {
                curIno = di.Location.ObjectId;
                curStub = false;
            }
            curName = comp;
        }

        if (curStub)
        {
            return new ResolvedInode(curSubvol, BtrfsConstants.EmptySubvolDirObjectId, curName,
                new InodeItem { Mode = BtrfsConstants.ModeDir | 0x16D, NLink = 2 }, true);
        }
        var finalTree = ReadOnlyOrActiveTree(tx, curSubvol);
        return new ResolvedInode(curSubvol, curIno, curName, GetInodeTx(finalTree, curIno), false);
    }

    private CowTree ReadOnlyOrActiveTree(BtrfsTransaction tx, ulong subvolId)
    {
        if (tx.Trees.TryGetValue(subvolId, out var ct))
            return ct;
        if (!Subvols.TryGetValue(subvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");
        return new CowTree(tx, subvolId, ri.Bytenr, ri.Level, ri.BytesUsed);
    }

    private static InodeItem GetInodeTx(CowTree ct, ulong ino)
    {
        if (!ct.TryGet(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), out var item))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: inode {ino} not found");
        return InodeItem.Parse(item.Data);
    }

    private static bool TryLookupInDirTx(CowTree ct, ulong dirIno, string name, out DirItem result)
    {
        ulong hash = Checksums.NameHash(Encoding.UTF8.GetBytes(name));
        if (!ct.TryGet(new DiskKey(dirIno, BtrfsConstants.DirItemKey, hash), out var item))
        {
            result = default!;
            return false;
        }
        foreach (var di in DirItem.ParseAll(item.Data))
        {
            if (di.Name == name)
            {
                result = di;
                return true;
            }
        }
        result = default!;
        return false;
    }

    private static bool TryParentOfDirTx(CowTree ct, ulong dirIno, out ulong parentIno)
    {
        ulong found = 0;
        bool ok = false;
        ct.ScanRange(
            new DiskKey(dirIno, BtrfsConstants.InodeRefKey, 0),
            new DiskKey(dirIno, BtrfsConstants.InodeRefKey, ulong.MaxValue),
            item =>
            {
                found = item.Key.Offset;
                ok = true;
                return false;
            });
        parentIno = found;
        return ok;
    }

    private static ulong AllocInodeNumberTx(CowTree ct)
    {
        if (!ct.TrySearchLower(new DiskKey(BtrfsConstants.LastFreeObjectId, byte.MaxValue, ulong.MaxValue), out var prev) ||
            prev.Key.ObjectId < BtrfsConstants.FirstFreeObjectId)
        {
            return BtrfsConstants.FirstFreeObjectId;
        }
        ulong next = prev.Key.ObjectId + 1;
        if (next > BtrfsConstants.LastFreeObjectId)
            throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs: inode space exhausted");
        return next;
    }

    private static ulong NextDirIndexTx(CowTree ct, ulong dirIno)
    {
        if (ct.TrySearchLower(new DiskKey(dirIno, BtrfsConstants.DirIndexKey, ulong.MaxValue), out var prev) &&
            prev.Key.ObjectId == dirIno && prev.Key.Type == BtrfsConstants.DirIndexKey && prev.Key.Offset >= 2)
        {
            return prev.Key.Offset + 1;
        }
        return 2;
    }

    private static ulong CreateInodeInDirTx(BtrfsTransaction tx, CowTree ct, ulong parentIno, string name, uint mode, byte ftype, Timespec now)
    {
        ulong ino = AllocInodeNumberTx(ct);
        var newInode = new InodeItem
        {
            Generation = tx.Gen,
            TransId = tx.Gen,
            Size = 0,
            NBytes = 0,
            NLink = 1,
            Mode = mode,
            Sequence = 1,
            ATime = now,
            CTime = now,
            MTime = now,
            OTime = now,
        };
        ct.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), newInode.Marshal());
        AttachDirEntryTx(tx, ct, parentIno, name, ino, ftype, now);
        return ino;
    }

    private static void AttachDirEntryTx(BtrfsTransaction tx, CowTree ct, ulong parentIno, string name, ulong childIno, byte ftype, Timespec now)
    {
        ulong dirIdx = NextDirIndexTx(ct, parentIno);
        byte[] nameBytes = Encoding.UTF8.GetBytes(name);
        var di = new DirItem
        {
            Location = new DiskKey(childIno, BtrfsConstants.InodeItemKey, 0),
            TransId = tx.Gen,
            Type = ftype,
            Name = name,
        };

        // 1. DIR_ITEM
        var diKey = new DiskKey(parentIno, BtrfsConstants.DirItemKey, Checksums.NameHash(nameBytes));
        List<DirItem> existingDis = ct.TryGet(diKey, out var item) ? DirItem.ParseAll(item.Data) : [];
        foreach (var e in existingDis)
        {
            if (e.Name == name)
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {name}");
        }
        existingDis.Add(di);
        ct.Put(diKey, DirItem.MarshalAll(existingDis));

        // 2. DIR_INDEX
        ct.Put(new DiskKey(parentIno, BtrfsConstants.DirIndexKey, dirIdx), DirItem.MarshalAll([di]));

        // 3. INODE_REF
        var refKey = new DiskKey(childIno, BtrfsConstants.InodeRefKey, parentIno);
        List<InodeRef> refs = ct.TryGet(refKey, out var refItem) ? InodeRef.ParseAll(refItem.Data) : [];
        refs.Add(new InodeRef(dirIdx, name));
        ct.Put(refKey, InodeRef.MarshalAll(refs));

        // 4. Parent inode size += 2 * utf8_len(name)
        var parentInode = GetInodeTx(ct, parentIno);
        parentInode.Size += (ulong)(2 * nameBytes.Length);
        parentInode.TransId = tx.Gen;
        parentInode.Sequence++;
        parentInode.MTime = now;
        parentInode.CTime = now;
        ct.Put(new DiskKey(parentIno, BtrfsConstants.InodeItemKey, 0), parentInode.Marshal());
    }

    private static (ulong ChildIno, byte FileType) DetachDirEntryTx(BtrfsTransaction tx, CowTree ct, ulong parentIno, string name, Timespec now)
    {
        byte[] nameBytes = Encoding.UTF8.GetBytes(name);
        var diKey = new DiskKey(parentIno, BtrfsConstants.DirItemKey, Checksums.NameHash(nameBytes));
        if (!ct.TryGet(diKey, out var item))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {name}");

        var dis = DirItem.ParseAll(item.Data);
        DirItem? target = null;
        var remaining = new List<DirItem>(dis.Count);
        foreach (var di in dis)
        {
            if (di.Name == name && target is null) target = di;
            else remaining.Add(di);
        }
        if (target is null)
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {name}");
        if (target.Location.Type == BtrfsConstants.RootItemKey)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: removing subvolume entry is unsupported");

        ulong childIno = target.Location.ObjectId;

        if (remaining.Count == 0) ct.Delete(diKey);
        else ct.Put(diKey, DirItem.MarshalAll(remaining));

        ulong dirIdx = 0;
        bool foundIdx = false;
        var refKey = new DiskKey(childIno, BtrfsConstants.InodeRefKey, parentIno);
        if (ct.TryGet(refKey, out var refItem))
        {
            var refs = InodeRef.ParseAll(refItem.Data);
            var remRefs = new List<InodeRef>(refs.Count);
            foreach (var r in refs)
            {
                if (r.Name == name && !foundIdx)
                {
                    dirIdx = r.Index;
                    foundIdx = true;
                }
                else
                {
                    remRefs.Add(r);
                }
            }
            if (foundIdx)
            {
                if (remRefs.Count == 0) ct.Delete(refKey);
                else ct.Put(refKey, InodeRef.MarshalAll(remRefs));
            }
        }

        if (!foundIdx)
        {
            ct.ScanRange(
                new DiskKey(parentIno, BtrfsConstants.DirIndexKey, 0),
                new DiskKey(parentIno, BtrfsConstants.DirIndexKey, ulong.MaxValue),
                it =>
                {
                    foreach (var d in DirItem.ParseAll(it.Data))
                    {
                        if (d.Name == name)
                        {
                            dirIdx = it.Key.Offset;
                            foundIdx = true;
                            return false;
                        }
                    }
                    return true;
                });
        }

        if (foundIdx)
            ct.Delete(new DiskKey(parentIno, BtrfsConstants.DirIndexKey, dirIdx));

        var parentInode = GetInodeTx(ct, parentIno);
        ulong delta = (ulong)(2 * nameBytes.Length);
        parentInode.Size = parentInode.Size >= delta ? parentInode.Size - delta : 0;
        parentInode.TransId = tx.Gen;
        parentInode.Sequence++;
        parentInode.MTime = now;
        parentInode.CTime = now;
        ct.Put(new DiskKey(parentIno, BtrfsConstants.InodeItemKey, 0), parentInode.Marshal());
        return (childIno, target.Type);
    }

    private static void UnlinkInDirTx(BtrfsTransaction tx, ulong subvolId, CowTree ct, ulong parentIno, string name, Timespec now)
    {
        if (!TryLookupInDirTx(ct, parentIno, name, out var di))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {name}");
        if (di.Location.Type == BtrfsConstants.RootItemKey)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: cannot remove subvolume via Remove");

        ulong childIno = di.Location.ObjectId;
        var childInode = GetInodeTx(ct, childIno);
        if (childInode.IsDir)
        {
            bool hasChild = false;
            ct.ScanRange(
                new DiskKey(childIno, BtrfsConstants.DirIndexKey, 0),
                new DiskKey(childIno, BtrfsConstants.DirIndexKey, ulong.MaxValue),
                _ => { hasChild = true; return false; });
            if (hasChild)
                throw new BtrfsException(BtrfsErrorKind.NotEmpty, $"btrfs: directory not empty: {name}");
        }

        DetachDirEntryTx(tx, ct, parentIno, name, now);

        if (childInode.NLink > 1)
        {
            childInode.NLink--;
            childInode.CTime = now;
            childInode.TransId = tx.Gen;
            childInode.Sequence++;
            ct.Put(new DiskKey(childIno, BtrfsConstants.InodeItemKey, 0), childInode.Marshal());
            return;
        }

        var toDelete = new List<DiskKey>();
        ct.ScanRange(
            new DiskKey(childIno, 0, 0),
            new DiskKey(childIno, byte.MaxValue, ulong.MaxValue),
            item =>
            {
                toDelete.Add(item.Key);
                if (item.Key.Type == BtrfsConstants.ExtentDataKey)
                {
                    var fe = FileExtent.Parse(item.Key.Offset, item.Data);
                    if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                        tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolId, childIno, fe.FileOffset - fe.Offset);
                }
                return true;
            });
        foreach (var k in toDelete)
            ct.Delete(k);
    }

    private byte[] ReadInodeRangeTx(BtrfsTransaction tx, CowTree ct, ulong ino, InodeItem inode, ulong off, ulong length)
    {
        var output = new byte[checked((int)length)];
        if (length == 0 || off >= inode.Size)
            return output;

        ulong endOff = Math.Min(off + length, inode.Size);
        ulong sectorSize = Sb.SectorSize;
        bool verifyCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;

        var extents = new List<FileExtent>();
        if (ct.TrySearchLower(new DiskKey(ino, BtrfsConstants.ExtentDataKey, off), out var prev) &&
            prev.Key.ObjectId == ino && prev.Key.Type == BtrfsConstants.ExtentDataKey)
        {
            var fe = FileExtent.Parse(prev.Key.Offset, prev.Data);
            if (fe.FileOffset + fe.NumBytes > off)
                extents.Add(fe);
        }

        ulong scanStart = extents.Count == 0 ? off : off + 1;
        if (endOff > scanStart)
        {
            ct.ScanRange(
                new DiskKey(ino, BtrfsConstants.ExtentDataKey, scanStart),
                new DiskKey(ino, BtrfsConstants.ExtentDataKey, endOff - 1),
                item =>
                {
                    extents.Add(FileExtent.Parse(item.Key.Offset, item.Data));
                    return true;
                });
        }

        void ReadExtentBuf(ulong logical, Span<byte> buf)
        {
            foreach (var dw in tx.PendingDataIo)
            {
                if (logical >= dw.Logical && logical + (ulong)buf.Length <= dw.Logical + (ulong)dw.Data.Length)
                {
                    dw.Data.AsSpan((int)(logical - dw.Logical), buf.Length).CopyTo(buf);
                    return;
                }
            }
            ReadExtentVerified(logical, buf, verifyCsum);
        }

        foreach (var fe in extents)
        {
            ulong extStart = fe.FileOffset;
            ulong extEnd = fe.FileOffset + fe.NumBytes;
            if (extEnd <= off || extStart >= endOff) continue;
            ulong ovStart = Math.Max(extStart, off);
            ulong ovEnd = Math.Min(extEnd, endOff);
            Span<byte> dstSlice = output.AsSpan((int)(ovStart - off), (int)(ovEnd - ovStart));
            ulong inExtOff = ovStart - extStart;
            ulong inExtLen = ovEnd - ovStart;

            switch (fe.Type)
            {
                case BtrfsConstants.FileExtentPrealloc:
                    break;
                case BtrfsConstants.FileExtentInline:
                {
                    byte[] plain = fe.Compression != BtrfsConstants.CompressNone
                        ? Compression.DecompressExtent(fe.Compression, fe.InlineData, checked((int)fe.RamBytes), (int)sectorSize)
                        : fe.InlineData;
                    if ((int)inExtOff < plain.Length)
                    {
                        int n = Math.Min(dstSlice.Length, plain.Length - (int)inExtOff);
                        plain.AsSpan((int)inExtOff, n).CopyTo(dstSlice);
                    }
                    break;
                }
                case BtrfsConstants.FileExtentReg:
                {
                    if (fe.DiskBytenr == 0) break;
                    if (fe.Compression != BtrfsConstants.CompressNone)
                    {
                        var compBuf = new byte[checked((int)fe.DiskNumBytes)];
                        ReadExtentBuf(fe.DiskBytenr, compBuf);
                        byte[] plain = Compression.DecompressExtent(fe.Compression, compBuf, checked((int)fe.RamBytes), (int)sectorSize);
                        ulong sStart = fe.Offset + inExtOff;
                        ulong sEnd = Math.Min(sStart + inExtLen, (ulong)plain.Length);
                        if (sStart < sEnd)
                            plain.AsSpan((int)sStart, (int)(sEnd - sStart)).CopyTo(dstSlice);
                    }
                    else
                    {
                        ulong logicalStart = fe.DiskBytenr + fe.Offset + inExtOff;
                        ulong logicalEnd = logicalStart + inExtLen;
                        ulong aStart = (logicalStart / sectorSize) * sectorSize;
                        ulong aEnd = SpaceAllocator.AlignUp(logicalEnd, sectorSize);
                        var buf = new byte[checked((int)(aEnd - aStart))];
                        ReadExtentBuf(aStart, buf);
                        buf.AsSpan((int)(logicalStart - aStart), (int)inExtLen).CopyTo(dstSlice);
                    }
                    break;
                }
            }
        }
        return output;
    }

    private static List<FileExtent> ListInodeExtentsTx(CowTree ct, ulong ino)
    {
        var list = new List<FileExtent>();
        ct.ScanRange(
            new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0),
            new DiskKey(ino, BtrfsConstants.ExtentDataKey, ulong.MaxValue),
            item =>
            {
                list.Add(FileExtent.Parse(item.Key.Offset, item.Data));
                return true;
            });
        return list;
    }

    private void PromoteInlineToRegularTx(BtrfsTransaction tx, ulong subvolId, CowTree ct, ulong ino, InodeItem inode)
    {
        if (!ct.TryGet(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), out var item))
            return;
        var fe = FileExtent.Parse(0, item.Data);
        if (fe.Type != BtrfsConstants.FileExtentInline)
            return;

        ulong sectorSize = Sb.SectorSize;
        byte[] plain = fe.Compression != BtrfsConstants.CompressNone
            ? Compression.DecompressExtent(fe.Compression, fe.InlineData, checked((int)fe.RamBytes), (int)sectorSize)
            : fe.InlineData;

        var block = new byte[sectorSize];
        Buffer.BlockCopy(plain, 0, block, 0, Math.Min(plain.Length, block.Length));
        bool withCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;
        ulong addr = tx.AllocDataExtent(block, subvolId, ino, 0, withCsum);

        var regFe = new FileExtent
        {
            FileOffset = 0,
            Generation = tx.Gen,
            RamBytes = sectorSize,
            Compression = BtrfsConstants.CompressNone,
            Type = BtrfsConstants.FileExtentReg,
            DiskBytenr = addr,
            DiskNumBytes = sectorSize,
            Offset = 0,
            NumBytes = sectorSize,
        };
        ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), regFe.Marshal());
    }

    private void WriteInodeDataTx(BtrfsTransaction tx, ulong subvolId, CowTree ct, ulong ino, byte[] data, ulong off, Timespec now)
    {
        var inode = GetInodeTx(ct, ino);
        ulong newSize = Math.Max(inode.Size, off + (ulong)data.Length);
        ulong maxInline = MaxInlineSize;
        ulong sectorSize = Sb.SectorSize;

        var exts = ListInodeExtentsTx(ct, ino);
        bool canInline = newSize <= maxInline &&
            (exts.Count == 0 || (exts.Count == 1 && exts[0].Type == BtrfsConstants.FileExtentInline && exts[0].FileOffset == 0));

        if (canInline)
        {
            var buf = new byte[checked((int)newSize)];
            if (exts.Count == 1)
            {
                byte[] plain = exts[0].Compression != BtrfsConstants.CompressNone
                    ? Compression.DecompressExtent(exts[0].Compression, exts[0].InlineData, checked((int)exts[0].RamBytes), (int)sectorSize)
                    : exts[0].InlineData;
                Buffer.BlockCopy(plain, 0, buf, 0, Math.Min(plain.Length, buf.Length));
            }
            Buffer.BlockCopy(data, 0, buf, checked((int)off), data.Length);
            var inlineFe = new FileExtent
            {
                FileOffset = 0,
                Generation = tx.Gen,
                RamBytes = newSize,
                Compression = BtrfsConstants.CompressNone,
                Type = BtrfsConstants.FileExtentInline,
                InlineData = buf,
            };
            ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), inlineFe.Marshal());
            inode.Size = newSize;
            inode.NBytes = newSize;
            inode.TransId = tx.Gen;
            inode.Sequence++;
            inode.MTime = now;
            inode.CTime = now;
            ct.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
            return;
        }

        if (exts.Count == 1 && exts[0].Type == BtrfsConstants.FileExtentInline)
        {
            PromoteInlineToRegularTx(tx, subvolId, ct, ino, inode);
            exts = ListInodeExtentsTx(ct, ino);
        }

        ulong winStart = (off / sectorSize) * sectorSize;
        ulong winEnd = SpaceAllocator.AlignUp(off + (ulong)data.Length, sectorSize);
        ulong winLen = winEnd - winStart;

        var winBuf = new byte[checked((int)winLen)];
        if (winStart < off || off + (ulong)data.Length < winEnd)
        {
            if (winStart < off)
            {
                byte[] head = ReadInodeRangeTx(tx, ct, ino, inode, winStart, sectorSize);
                Buffer.BlockCopy(head, 0, winBuf, 0, (int)sectorSize);
            }
            if (off + (ulong)data.Length < winEnd)
            {
                ulong tailStart = winEnd - sectorSize;
                byte[] tail = ReadInodeRangeTx(tx, ct, ino, inode, tailStart, sectorSize);
                Buffer.BlockCopy(tail, 0, winBuf, checked((int)(tailStart - winStart)), (int)sectorSize);
            }
        }
        Buffer.BlockCopy(data, 0, winBuf, checked((int)(off - winStart)), data.Length);

        // Split / trim / drop existing extents overlapping [winStart, winEnd).
        foreach (var fe in exts)
        {
            ulong extStart = fe.FileOffset;
            ulong extEnd = fe.FileOffset + fe.NumBytes;
            if (extEnd <= winStart || extStart >= winEnd)
                continue;
            bool isReal = (fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0;

            if (extStart >= winStart && extEnd <= winEnd)
            {
                ct.Delete(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart));
                if (isReal)
                    tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolId, ino, extStart - fe.Offset);
            }
            else if (extStart < winStart && extEnd <= winEnd)
            {
                var trimmed = fe.Clone();
                trimmed.Generation = tx.Gen;
                trimmed.NumBytes = winStart - extStart;
                if (!isReal) trimmed.RamBytes = trimmed.NumBytes;
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart), trimmed.Marshal());
            }
            else if (extStart >= winStart && extEnd > winEnd)
            {
                ct.Delete(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart));
                ulong delta = winEnd - extStart;
                var trimmed = fe.Clone();
                trimmed.FileOffset = winEnd;
                trimmed.Generation = tx.Gen;
                trimmed.NumBytes = extEnd - winEnd;
                if (isReal) trimmed.Offset += delta;
                else trimmed.RamBytes = trimmed.NumBytes;
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, winEnd), trimmed.Marshal());
            }
            else
            {
                // Split into left [extStart, winStart) and right [winEnd, extEnd).
                var leftFe = fe.Clone();
                leftFe.Generation = tx.Gen;
                leftFe.NumBytes = winStart - extStart;
                if (!isReal) leftFe.RamBytes = leftFe.NumBytes;
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart), leftFe.Marshal());

                var rightFe = fe.Clone();
                rightFe.FileOffset = winEnd;
                rightFe.Generation = tx.Gen;
                rightFe.NumBytes = extEnd - winEnd;
                if (isReal)
                {
                    rightFe.Offset += winEnd - extStart;
                    tx.QueueDataRefAdd(fe.DiskBytenr, fe.DiskNumBytes, subvolId, ino, extStart - fe.Offset);
                }
                else
                {
                    rightFe.RamBytes = rightFe.NumBytes;
                }
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, winEnd), rightFe.Marshal());
            }
        }

        bool withCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;
        for (ulong pos = 0; pos < winLen; pos += MaxDataExtent)
        {
            ulong chunkLen = Math.Min(MaxDataExtent, winLen - pos);
            ulong fileOff = winStart + pos;
            ulong addr = tx.AllocDataExtent(winBuf.AsSpan((int)pos, (int)chunkLen), subvolId, ino, fileOff, withCsum);
            var fe = new FileExtent
            {
                FileOffset = fileOff,
                Generation = tx.Gen,
                RamBytes = chunkLen,
                Compression = BtrfsConstants.CompressNone,
                Type = BtrfsConstants.FileExtentReg,
                DiskBytenr = addr,
                DiskNumBytes = chunkLen,
                Offset = 0,
                NumBytes = chunkLen,
            };
            ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, fileOff), fe.Marshal());
        }

        inode.Size = newSize;
        EnsureExplicitHolesIfNeededTx(tx, ct, ino, inode.Size);
        inode.NBytes = ComputeInodeNBytesTx(ct, ino);
        inode.TransId = tx.Gen;
        inode.Sequence++;
        inode.MTime = now;
        inode.CTime = now;
        ct.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
    }

    private void TruncateInodeTx(BtrfsTransaction tx, ulong subvolId, CowTree ct, ulong ino, ulong newSize, Timespec now)
    {
        var inode = GetInodeTx(ct, ino);
        ulong oldSize = inode.Size;
        if (newSize == oldSize)
            return;

        ulong sectorSize = Sb.SectorSize;
        var exts = ListInodeExtentsTx(ct, ino);

        if (newSize == 0)
        {
            foreach (var fe in exts)
            {
                ct.Delete(new DiskKey(ino, BtrfsConstants.ExtentDataKey, fe.FileOffset));
                if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                    tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolId, ino, fe.FileOffset - fe.Offset);
            }
            inode.Size = 0;
            inode.NBytes = 0;
            inode.TransId = tx.Gen;
            inode.Sequence++;
            inode.MTime = now;
            inode.CTime = now;
            ct.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
            return;
        }

        if (exts.Count == 1 && exts[0].Type == BtrfsConstants.FileExtentInline)
        {
            if (newSize <= MaxInlineSize)
            {
                byte[] plain = exts[0].Compression != BtrfsConstants.CompressNone
                    ? Compression.DecompressExtent(exts[0].Compression, exts[0].InlineData, checked((int)exts[0].RamBytes), (int)sectorSize)
                    : exts[0].InlineData;
                var buf = new byte[checked((int)newSize)];
                Buffer.BlockCopy(plain, 0, buf, 0, Math.Min(plain.Length, buf.Length));
                var fe = new FileExtent
                {
                    FileOffset = 0,
                    Generation = tx.Gen,
                    RamBytes = newSize,
                    Compression = BtrfsConstants.CompressNone,
                    Type = BtrfsConstants.FileExtentInline,
                    InlineData = buf,
                };
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), fe.Marshal());
                inode.Size = newSize;
                inode.NBytes = newSize;
                inode.TransId = tx.Gen;
                inode.Sequence++;
                inode.MTime = now;
                inode.CTime = now;
                ct.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
                return;
            }
            PromoteInlineToRegularTx(tx, subvolId, ct, ino, inode);
            exts = ListInodeExtentsTx(ct, ino);
        }

        if (newSize < oldSize)
        {
            ulong keepEnd = SpaceAllocator.AlignUp(newSize, sectorSize);
            if (newSize % sectorSize != 0)
            {
                var zeros = new byte[checked((int)(keepEnd - newSize))];
                WriteInodeDataTx(tx, subvolId, ct, ino, zeros, newSize, now);
                exts = ListInodeExtentsTx(ct, ino);
                inode = GetInodeTx(ct, ino);
            }

            foreach (var fe in exts)
            {
                ulong extStart = fe.FileOffset;
                ulong extEnd = fe.FileOffset + fe.NumBytes;
                bool isReal = (fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0;
                if (extStart >= keepEnd)
                {
                    ct.Delete(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart));
                    if (isReal)
                        tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolId, ino, extStart - fe.Offset);
                }
                else if (extEnd > keepEnd)
                {
                    var trimmed = fe.Clone();
                    trimmed.Generation = tx.Gen;
                    trimmed.NumBytes = keepEnd - extStart;
                    if (!isReal) trimmed.RamBytes = trimmed.NumBytes;
                    ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart), trimmed.Marshal());
                }
            }
        }

        inode.Size = newSize;
        EnsureExplicitHolesIfNeededTx(tx, ct, ino, inode.Size);
        inode.NBytes = ComputeInodeNBytesTx(ct, ino);
        inode.TransId = tx.Gen;
        inode.Sequence++;
        inode.MTime = now;
        inode.CTime = now;
        ct.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
    }

    private void EnsureExplicitHolesIfNeededTx(BtrfsTransaction tx, CowTree ct, ulong ino, ulong fileSize)
    {
        if ((Sb.IncompatFlags & BtrfsConstants.IncompatNoHoles) != 0 || fileSize == 0)
            return;

        ulong sectorSize = Sb.SectorSize;
        ulong targetEnd = SpaceAllocator.AlignUp(fileSize, sectorSize);
        var exts = ListInodeExtentsTx(ct, ino);
        if (exts.Count == 1 && exts[0].Type == BtrfsConstants.FileExtentInline)
            return;

        ulong cur = 0;
        foreach (var fe in exts)
        {
            if (fe.FileOffset > cur)
            {
                ulong gap = fe.FileOffset - cur;
                var hole = new FileExtent
                {
                    FileOffset = cur,
                    Generation = tx.Gen,
                    RamBytes = gap,
                    Compression = BtrfsConstants.CompressNone,
                    Type = BtrfsConstants.FileExtentReg,
                    DiskBytenr = 0,
                    NumBytes = gap,
                };
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, cur), hole.Marshal());
            }
            ulong end = fe.FileOffset + fe.NumBytes;
            if (end > cur) cur = end;
        }
        if (cur < targetEnd)
        {
            ulong gap = targetEnd - cur;
            var hole = new FileExtent
            {
                FileOffset = cur,
                Generation = tx.Gen,
                RamBytes = gap,
                Compression = BtrfsConstants.CompressNone,
                Type = BtrfsConstants.FileExtentReg,
                DiskBytenr = 0,
                NumBytes = gap,
            };
            ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, cur), hole.Marshal());
        }
    }

    private static ulong ComputeInodeNBytesTx(CowTree ct, ulong ino)
    {
        ulong total = 0;
        foreach (var fe in ListInodeExtentsTx(ct, ino))
        {
            switch (fe.Type)
            {
                case BtrfsConstants.FileExtentInline:
                    total += fe.RamBytes;
                    break;
                case BtrfsConstants.FileExtentReg:
                    if (fe.DiskBytenr != 0) total += fe.NumBytes;
                    break;
                case BtrfsConstants.FileExtentPrealloc:
                    total += fe.NumBytes;
                    break;
            }
        }
        return total;
    }
}
