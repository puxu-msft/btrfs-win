using System.Text;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

public readonly record struct BtrfsFileInfo(
    ulong SubvolId,
    ulong Ino,
    string Name,
    ulong Size,
    ulong NBytes,
    uint NLink,
    uint Uid,
    uint Gid,
    uint Mode,
    ulong Flags,
    byte FileType,
    DateTime ATime,
    DateTime MTime,
    DateTime CTime,
    DateTime OTime)
{
    public bool IsDir => (Mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeDir;
    public bool IsRegular => (Mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeReg;
    public bool IsSymlink => (Mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeSymlink;
}

public readonly record struct BtrfsDirEntry(
    string Name,
    ulong Ino,
    ulong SubvolId,
    byte FileType,
    bool IsSubvol,
    ulong DirIndex);

public readonly record struct SubvolInfo(
    ulong Id,
    ulong ParentId,
    ulong DirId,
    string Name,
    string Path,
    ulong Generation,
    bool ReadOnly,
    byte[] Uuid,
    byte[] ParentUuid,
    ulong RootBytenr,
    byte RootLevel);

public readonly record struct StatFsInfo(
    ulong TotalBytes,
    ulong UsedBytes,
    ulong FreeBytes,
    uint SectorSize,
    uint NodeSize,
    string Label,
    byte[] Fsid,
    ushort CsumType,
    ulong Generation);

public sealed class VerifyReport
{
    public int TreeBlocksChecked { get; set; }
    public int RootsChecked { get; set; }
    public int FilesChecked { get; set; }
    public int DataSectorsChecked { get; set; }
}

public sealed partial class BtrfsFileSystem : IDisposable
{
    internal readonly ReaderWriterLockSlim Lock = new();
    internal readonly IBlockDevice Dev;
    internal readonly bool ReadOnly;

    internal Superblock Sb;
    internal ChunkMap ChunksMap;
    internal byte[] ChunkTreeUuid = new byte[16];

    internal RootItem ExtentRoot = new();
    internal RootItem DevRoot = new();
    internal RootItem CsumRoot = new();
    internal RootItem FreeSpaceRoot = new();
    internal bool HasFreeSpace;
    internal RootItem BlockGroupRoot = new();
    internal bool HasBlockGroup;

    internal Dictionary<ulong, RootItem> Subvols = [];
    internal Dictionary<SubvolLinkKey, ulong> SubvolLinks = [];
    internal ulong DefaultSubvol;
    internal Dictionary<ulong, TreeNode> NodeCache = [];

    internal readonly record struct SubvolLinkKey(ulong ParentSubvol, ulong DirId, string Name);

    internal readonly record struct ResolvedInode(
        ulong SubvolId,
        ulong Ino,
        string Name,
        InodeItem Item,
        bool IsEmptySubvolStub);

    private BtrfsFileSystem(IBlockDevice dev, Superblock sb)
    {
        Dev = dev;
        ReadOnly = dev.ReadOnly;
        Sb = sb;
        ChunksMap = new ChunkMap(sb.DevItem.DevId);
    }

    public static BtrfsFileSystem Open(IBlockDevice dev)
    {
        var sb = ReadBestSuperblock(dev);
        if (sb.NumDevices != 1)
            throw new BtrfsException(
                BtrfsErrorKind.Unsupported,
                $"btrfs: multi-device filesystem (num_devices={sb.NumDevices}) is not supported in v1");

        const ulong unsupportedIncompat =
            BtrfsConstants.IncompatRaid56 |
            BtrfsConstants.IncompatRaid1C34 |
            BtrfsConstants.IncompatZoned |
            BtrfsConstants.IncompatExtentTreeV2 |
            BtrfsConstants.IncompatRaidStripeTree;
        if ((sb.IncompatFlags & unsupportedIncompat) != 0)
            throw new BtrfsException(
                BtrfsErrorKind.Unsupported,
                $"btrfs: unsupported incompat_flags 0x{sb.IncompatFlags & unsupportedIncompat:x}");

        var fs = new BtrfsFileSystem(dev, sb);
        fs.ChunksMap.LoadSysChunkArray(sb.SysChunkArray.AsSpan(0, (int)sb.SysChunkArraySize));
        fs.LoadChunkTree();
        fs.LoadRootTree();
        return fs;
    }

    private static Superblock ReadBestSuperblock(IBlockDevice dev)
    {
        Superblock? best = null;
        Exception? lastErr = null;
        var buf = new byte[BtrfsConstants.SuperblockSize];
        foreach (long off in BtrfsConstants.SuperblockOffsets)
        {
            if (off + BtrfsConstants.SuperblockSize > dev.Size)
                continue;
            try
            {
                dev.ReadAt(buf, off);
                var sb = Superblock.Parse(buf, (ulong)off);
                if (best is null || sb.Generation > best.Generation)
                    best = sb;
            }
            catch (Exception ex)
            {
                lastErr = ex;
            }
        }
        if (best is null)
            throw lastErr is not null
                ? new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: no valid superblock found: {lastErr.Message}", lastErr)
                : new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: device too small ({dev.Size} bytes) for superblock");
        return best;
    }

    internal void LoadChunkTree()
    {
        var rootNode = ReadNode(Sb.ChunkRoot);
        ChunkTreeUuid = (byte[])rootNode.Header.ChunkTreeUuid.Clone();
        var minKey = new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, 0);
        var maxKey = new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, ulong.MaxValue);
        ScanRange(Sb.ChunkRoot, minKey, maxKey, item =>
        {
            var chunk = ChunkItem.Parse(item.Key.Offset, item.Data, out _);
            ChunksMap.Add(chunk);
            return true;
        });
    }

    internal void LoadRootTree()
    {
        var minKey = new DiskKey(0, 0, 0);
        var maxKey = new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue);

        Subvols = [];
        SubvolLinks = [];
        HasFreeSpace = false;
        HasBlockGroup = false;

        ScanRange(Sb.Root, minKey, maxKey, item =>
        {
            if (item.Key.Type == BtrfsConstants.RootBackrefKey)
            {
                var rr = RootRef.Parse(item.Data);
                SubvolLinks[new SubvolLinkKey(item.Key.Offset, rr.DirId, rr.Name)] = item.Key.ObjectId;
                return true;
            }
            if (item.Key.Type != BtrfsConstants.RootItemKey)
                return true;

            var ri = RootItem.Parse(item.Data);
            switch (item.Key.ObjectId)
            {
                case BtrfsConstants.ExtentTreeObjectId:
                    ExtentRoot = ri;
                    break;
                case BtrfsConstants.DevTreeObjectId:
                    DevRoot = ri;
                    break;
                case BtrfsConstants.CsumTreeObjectId:
                    CsumRoot = ri;
                    break;
                case BtrfsConstants.FreeSpaceTreeObjectId:
                    FreeSpaceRoot = ri;
                    HasFreeSpace = true;
                    break;
                case BtrfsConstants.BlockGroupTreeObjectId:
                    BlockGroupRoot = ri;
                    HasBlockGroup = true;
                    break;
                default:
                    if (item.Key.ObjectId == BtrfsConstants.FsTreeObjectId ||
                        (item.Key.ObjectId >= BtrfsConstants.FirstFreeObjectId && item.Key.ObjectId <= BtrfsConstants.LastFreeObjectId))
                    {
                        Subvols[item.Key.ObjectId] = ri;
                    }
                    break;
            }
            return true;
        });

        DefaultSubvol = BtrfsConstants.FsTreeObjectId;
        ulong defHash = Checksums.NameHash("default"u8);
        var defKey = new DiskKey(Sb.RootDirObjectId, BtrfsConstants.DirItemKey, defHash);
        if (Search(Sb.Root, defKey, out var defItem))
        {
            foreach (var di in DirItem.ParseAll(defItem.Data))
            {
                if (di.Name == "default" && di.Location.Type == BtrfsConstants.RootItemKey)
                {
                    DefaultSubvol = di.Location.ObjectId;
                    break;
                }
            }
        }
        if (!Subvols.ContainsKey(DefaultSubvol))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: default subvolume {DefaultSubvol} not found in root tree");
    }

    public Superblock Superblock
    {
        get
        {
            Lock.EnterReadLock();
            try { return Sb.Clone(); }
            finally { Lock.ExitReadLock(); }
        }
    }

    public ChunkItem[] Chunks
    {
        get
        {
            Lock.EnterReadLock();
            try { return ChunksMap.Chunks; }
            finally { Lock.ExitReadLock(); }
        }
    }

    public ulong DefaultSubvolId
    {
        get
        {
            Lock.EnterReadLock();
            try { return DefaultSubvol; }
            finally { Lock.ExitReadLock(); }
        }
    }

    public void Dispose()
    {
        Lock.EnterWriteLock();
        try { NodeCache.Clear(); }
        finally { Lock.ExitWriteLock(); }
        Lock.Dispose();
    }

    // --- B-tree Read Operations ---

    internal TreeNode ReadNode(ulong logical)
    {
        if (NodeCache.TryGetValue(logical, out var cached))
            return cached;

        var buf = new byte[Sb.NodeSize];
        byte[] metaUuid = Sb.EffectiveMetadataUuid;
        TreeNode? parsed = null;
        ChunksMap.ReadLogical(Dev, logical, buf, span =>
        {
            parsed = TreeNode.Parse(span, Sb.CsumType, metaUuid, logical);
        });
        NodeCache[logical] = parsed!;
        return parsed!;
    }

    internal bool Search(ulong rootBytenr, DiskKey target, out LeafItem result)
    {
        ulong cur = rootBytenr;
        while (true)
        {
            var node = ReadNode(cur);
            if (node.Header.Level == 0)
            {
                int idx = LowerBoundItems(node.Items, target);
                if (idx < node.Items.Count && node.Items[idx].Key == target)
                {
                    result = node.Items[idx];
                    return true;
                }
                result = default!;
                return false;
            }
            if (node.KeyPtrs.Count == 0)
            {
                result = default!;
                return false;
            }
            int childIdx = UpperBoundKeyPtrs(node.KeyPtrs, target) - 1;
            if (childIdx < 0)
            {
                result = default!;
                return false;
            }
            cur = node.KeyPtrs[childIdx].BlockPtr;
        }
    }

    internal bool SearchLower(ulong rootBytenr, DiskKey target, out LeafItem result)
    {
        return SearchLowerNode(rootBytenr, target, out result);
    }

    private bool SearchLowerNode(ulong bytenr, DiskKey target, out LeafItem result)
    {
        var node = ReadNode(bytenr);
        if (node.Header.Level == 0)
        {
            int idx = UpperBoundItems(node.Items, target) - 1;
            if (idx < 0)
            {
                result = default!;
                return false;
            }
            result = node.Items[idx];
            return true;
        }
        if (node.KeyPtrs.Count == 0)
        {
            result = default!;
            return false;
        }
        int childIdx = UpperBoundKeyPtrs(node.KeyPtrs, target) - 1;
        if (childIdx < 0)
        {
            result = default!;
            return false;
        }
        for (int i = childIdx; i >= 0; i--)
        {
            if (SearchLowerNode(node.KeyPtrs[i].BlockPtr, target, out result))
                return true;
        }
        result = default!;
        return false;
    }

    /// <summary>
    /// Visits all leaf items in [minKey, maxKey]. Callback returns false to stop early.
    /// </summary>
    internal void ScanRange(ulong rootBytenr, DiskKey minKey, DiskKey maxKey, Func<LeafItem, bool> visitor)
    {
        ScanRangeNode(rootBytenr, minKey, maxKey, visitor);
    }

    private bool ScanRangeNode(ulong bytenr, DiskKey minKey, DiskKey maxKey, Func<LeafItem, bool> visitor)
    {
        var node = ReadNode(bytenr);
        if (node.Header.Level == 0)
        {
            int start = LowerBoundItems(node.Items, minKey);
            for (int i = start; i < node.Items.Count; i++)
            {
                var item = node.Items[i];
                if (item.Key.CompareTo(maxKey) > 0)
                    return false;
                if (!visitor(item))
                    return false;
            }
            return true;
        }
        if (node.KeyPtrs.Count == 0)
            return true;

        int startChild = UpperBoundKeyPtrs(node.KeyPtrs, minKey) - 1;
        if (startChild < 0) startChild = 0;

        for (int i = startChild; i < node.KeyPtrs.Count; i++)
        {
            if (node.KeyPtrs[i].Key.CompareTo(maxKey) > 0)
                return false;
            if (!ScanRangeNode(node.KeyPtrs[i].BlockPtr, minKey, maxKey, visitor))
                return false;
        }
        return true;
    }

    internal void WalkTreeBlocks(ulong bytenr, HashSet<ulong> visited, Action<TreeNode>? visitor)
    {
        if (!visited.Add(bytenr))
            return;
        var node = ReadNode(bytenr);
        visitor?.Invoke(node);
        if (node.Header.Level > 0)
        {
            foreach (var kp in node.KeyPtrs)
                WalkTreeBlocks(kp.BlockPtr, visited, visitor);
        }
    }

    internal static int LowerBoundItems(List<LeafItem> items, DiskKey target)
    {
        int lo = 0, hi = items.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (items[mid].Key.CompareTo(target) < 0) lo = mid + 1;
            else hi = mid;
        }
        return lo;
    }

    internal static int UpperBoundItems(List<LeafItem> items, DiskKey target)
    {
        int lo = 0, hi = items.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (items[mid].Key.CompareTo(target) <= 0) lo = mid + 1;
            else hi = mid;
        }
        return lo;
    }

    internal static int UpperBoundKeyPtrs(List<KeyPtr> ptrs, DiskKey target)
    {
        int lo = 0, hi = ptrs.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (ptrs[mid].Key.CompareTo(target) <= 0) lo = mid + 1;
            else hi = mid;
        }
        return lo;
    }

    // --- Path & Metadata Queries ---

    internal static string[] SplitPath(string p)
    {
        string norm = p.Replace('\\', '/');
        var stack = new List<string>();
        foreach (string rawSeg in norm.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            if (rawSeg == ".") continue;
            if (rawSeg == "..")
            {
                if (stack.Count > 0) stack.RemoveAt(stack.Count - 1);
                continue;
            }
            stack.Add(rawSeg);
        }
        return stack.ToArray();
    }

    private bool LookupInDir(ulong subvolId, ulong dirIno, string name, out DirItem result)
    {
        if (!Subvols.TryGetValue(subvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");
        ulong hash = Checksums.NameHash(Encoding.UTF8.GetBytes(name));
        var key = new DiskKey(dirIno, BtrfsConstants.DirItemKey, hash);
        if (!Search(ri.Bytenr, key, out var item))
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

    private InodeItem GetInode(ulong subvolId, ulong ino)
    {
        if (ino == BtrfsConstants.EmptySubvolDirObjectId)
            return new InodeItem { Mode = BtrfsConstants.ModeDir | 0x16D, NLink = 2 }; // 0555

        if (!Subvols.TryGetValue(subvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");
        var key = new DiskKey(ino, BtrfsConstants.InodeItemKey, 0);
        if (!Search(ri.Bytenr, key, out var item))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: inode {ino} in subvol {subvolId} not found");
        return InodeItem.Parse(item.Data);
    }

    private ResolvedInode ResolvePath(ulong startSubvol, string p)
    {
        var parts = SplitPath(p);
        ulong curSubvol = startSubvol;
        if (!Subvols.TryGetValue(curSubvol, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {curSubvol} not found");

        ulong curIno = ri.RootDirId;
        string curName = "/";
        bool curStub = false;

        foreach (string comp in parts)
        {
            if (curStub)
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {p}");
            var inode = GetInode(curSubvol, curIno);
            if (!inode.IsDir)
                throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: not a directory: {comp}");
            if (!LookupInDir(curSubvol, curIno, comp, out var di))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {p}");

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

        var finalInode = GetInode(curSubvol, curIno);
        return new ResolvedInode(curSubvol, curIno, curName, finalInode, curStub);
    }

    private static byte ModeToFileType(uint mode) => (mode & BtrfsConstants.ModeTypeMask) switch
    {
        BtrfsConstants.ModeReg => BtrfsConstants.FtRegFile,
        BtrfsConstants.ModeDir => BtrfsConstants.FtDir,
        BtrfsConstants.ModeSymlink => BtrfsConstants.FtSymlink,
        BtrfsConstants.ModeFifo => BtrfsConstants.FtFifo,
        BtrfsConstants.ModeChrDev => BtrfsConstants.FtChrDev,
        BtrfsConstants.ModeBlkDev => BtrfsConstants.FtBlkDev,
        BtrfsConstants.ModeSock => BtrfsConstants.FtSock,
        _ => BtrfsConstants.FtUnknown,
    };

    private static BtrfsFileInfo FileInfoFromResolved(ResolvedInode r) => new(
        r.SubvolId,
        r.Ino,
        r.Name,
        r.Item.Size,
        r.Item.NBytes,
        r.Item.NLink,
        r.Item.Uid,
        r.Item.Gid,
        r.Item.Mode,
        r.Item.Flags,
        ModeToFileType(r.Item.Mode),
        r.Item.ATime.ToDateTimeUtc(),
        r.Item.MTime.ToDateTimeUtc(),
        r.Item.CTime.ToDateTimeUtc(),
        r.Item.OTime.ToDateTimeUtc());

    public BtrfsFileInfo Stat(string path) => StatInSubvol(DefaultSubvolId, path);

    public BtrfsFileInfo StatInSubvol(ulong subvolId, string path)
    {
        Lock.EnterReadLock();
        try
        {
            return FileInfoFromResolved(ResolvePath(subvolId, path));
        }
        finally
        {
            Lock.ExitReadLock();
        }
    }

    public List<BtrfsDirEntry> ReadDir(string path) => ReadDirInSubvol(DefaultSubvolId, path);

    public List<BtrfsDirEntry> ReadDirInSubvol(ulong subvolId, string path)
    {
        Lock.EnterReadLock();
        try
        {
            var r = ResolvePath(subvolId, path);
            if (!r.Item.IsDir)
                throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: not a directory: {path}");
            if (r.IsEmptySubvolStub)
                return [];
            return ReadDirByIno(r.SubvolId, r.Ino);
        }
        finally
        {
            Lock.ExitReadLock();
        }
    }

    private List<BtrfsDirEntry> ReadDirByIno(ulong subvolId, ulong dirIno)
    {
        var ri = Subvols[subvolId];
        var minKey = new DiskKey(dirIno, BtrfsConstants.DirIndexKey, 0);
        var maxKey = new DiskKey(dirIno, BtrfsConstants.DirIndexKey, ulong.MaxValue);
        var entries = new List<BtrfsDirEntry>();

        ScanRange(ri.Bytenr, minKey, maxKey, item =>
        {
            foreach (var di in DirItem.ParseAll(item.Data))
            {
                bool isSubvol = false;
                ulong entrySubvol = subvolId;
                ulong entryIno;
                if (di.Location.Type == BtrfsConstants.RootItemKey)
                {
                    if (SubvolLinks.TryGetValue(new SubvolLinkKey(subvolId, dirIno, di.Name), out ulong linkId) &&
                        linkId == di.Location.ObjectId)
                    {
                        isSubvol = true;
                        entrySubvol = di.Location.ObjectId;
                        entryIno = Subvols.TryGetValue(di.Location.ObjectId, out var child) ? child.RootDirId : 0;
                    }
                    else
                    {
                        entryIno = BtrfsConstants.EmptySubvolDirObjectId;
                    }
                }
                else
                {
                    entryIno = di.Location.ObjectId;
                }
                entries.Add(new BtrfsDirEntry(di.Name, entryIno, entrySubvol, di.Type, isSubvol, item.Key.Offset));
            }
            return true;
        });
        return entries;
    }

    public string ReadLink(string path) => ReadLinkInSubvol(DefaultSubvolId, path);

    public string ReadLinkInSubvol(ulong subvolId, string path)
    {
        Lock.EnterReadLock();
        try
        {
            var r = ResolvePath(subvolId, path);
            if (!r.Item.IsSymlink)
                throw new BtrfsException(BtrfsErrorKind.NotSymlink, $"btrfs: not a symlink: {path}");
            if (r.Item.Size == 0)
                return string.Empty;
            var buf = new byte[checked((int)r.Item.Size)];
            int n = ReadInodeData(r.SubvolId, r.Ino, r.Item, buf, 0, out _);
            return Encoding.UTF8.GetString(buf, 0, n);
        }
        finally
        {
            Lock.ExitReadLock();
        }
    }

    public byte[] ReadFile(string path) => ReadFileInSubvol(DefaultSubvolId, path);

    public byte[] ReadFileInSubvol(ulong subvolId, string path)
    {
        Lock.EnterReadLock();
        try
        {
            var r = ResolvePath(subvolId, path);
            if (r.Item.IsDir)
                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {path}");
            if (r.Item.Size == 0)
                return [];
            var buf = new byte[checked((int)r.Item.Size)];
            int n = ReadInodeData(r.SubvolId, r.Ino, r.Item, buf, 0, out _);
            if (n == buf.Length) return buf;
            return buf.AsSpan(0, n).ToArray();
        }
        finally
        {
            Lock.ExitReadLock();
        }
    }

    public int ReadAt(string path, Span<byte> dst, long offset, out bool eof) =>
        ReadAtInSubvol(DefaultSubvolId, path, dst, offset, out eof);

    public int ReadAtInSubvol(ulong subvolId, string path, Span<byte> dst, long offset, out bool eof)
    {
        if (offset < 0)
            throw new ArgumentOutOfRangeException(nameof(offset), $"btrfs: negative read offset {offset}");
        Lock.EnterReadLock();
        try
        {
            var r = ResolvePath(subvolId, path);
            if (r.Item.IsDir)
                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {path}");
            return ReadInodeData(r.SubvolId, r.Ino, r.Item, dst, (ulong)offset, out eof);
        }
        finally
        {
            Lock.ExitReadLock();
        }
    }

    private int ReadInodeData(ulong subvolId, ulong ino, InodeItem inode, Span<byte> dst, ulong off, out bool eof)
    {
        eof = false;
        if (dst.Length == 0)
            return 0;
        if (off >= inode.Size)
        {
            eof = true;
            return 0;
        }
        ulong toRead = (ulong)dst.Length;
        if (off + toRead > inode.Size)
        {
            toRead = inode.Size - off;
            eof = true;
        }
        Span<byte> output = dst[..(int)toRead];
        output.Clear();

        var ri = Subvols[subvolId];
        ulong endOff = off + toRead;
        bool verifyDataCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;

        var extents = new List<FileExtent>();
        if (SearchLower(ri.Bytenr, new DiskKey(ino, BtrfsConstants.ExtentDataKey, off), out var prev) &&
            prev.Key.ObjectId == ino && prev.Key.Type == BtrfsConstants.ExtentDataKey)
        {
            var fe = FileExtent.Parse(prev.Key.Offset, prev.Data);
            if (fe.FileOffset + fe.NumBytes > off)
                extents.Add(fe);
        }

        ulong scanStart = extents.Count == 0 ? off : off + 1;
        if (endOff > scanStart)
        {
            var minKey = new DiskKey(ino, BtrfsConstants.ExtentDataKey, scanStart);
            var maxKey = new DiskKey(ino, BtrfsConstants.ExtentDataKey, endOff - 1);
            ScanRange(ri.Bytenr, minKey, maxKey, item =>
            {
                extents.Add(FileExtent.Parse(item.Key.Offset, item.Data));
                return true;
            });
        }

        ulong sectorSize = Sb.SectorSize;
        foreach (var fe in extents)
        {
            ulong extStart = fe.FileOffset;
            ulong extEnd = fe.FileOffset + fe.NumBytes;
            if (extEnd <= off || extStart >= endOff)
                continue;
            ulong ovStart = Math.Max(extStart, off);
            ulong ovEnd = Math.Min(extEnd, endOff);
            Span<byte> dstSlice = output.Slice((int)(ovStart - off), (int)(ovEnd - ovStart));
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
                        int copyLen = Math.Min(dstSlice.Length, plain.Length - (int)inExtOff);
                        plain.AsSpan((int)inExtOff, copyLen).CopyTo(dstSlice);
                    }
                    break;
                }
                case BtrfsConstants.FileExtentReg:
                {
                    if (fe.DiskBytenr == 0)
                        break;
                    if (fe.Compression != BtrfsConstants.CompressNone)
                    {
                        var compBuf = new byte[checked((int)fe.DiskNumBytes)];
                        ReadExtentVerified(fe.DiskBytenr, compBuf, verifyDataCsum);
                        byte[] plain = Compression.DecompressExtent(fe.Compression, compBuf, checked((int)fe.RamBytes), (int)sectorSize);
                        ulong sliceStart = fe.Offset + inExtOff;
                        ulong sliceEnd = Math.Min(sliceStart + inExtLen, (ulong)plain.Length);
                        if (sliceStart < sliceEnd)
                        {
                            plain.AsSpan((int)sliceStart, (int)(sliceEnd - sliceStart)).CopyTo(dstSlice);
                        }
                    }
                    else
                    {
                        ulong logicalStart = fe.DiskBytenr + fe.Offset + inExtOff;
                        ulong logicalEnd = logicalStart + inExtLen;
                        ulong alignedStart = (logicalStart / sectorSize) * sectorSize;
                        ulong alignedEnd = ((logicalEnd + sectorSize - 1) / sectorSize) * sectorSize;
                        var buf = new byte[checked((int)(alignedEnd - alignedStart))];
                        ReadExtentVerified(alignedStart, buf, verifyDataCsum);
                        int lead = (int)(logicalStart - alignedStart);
                        buf.AsSpan(lead, (int)inExtLen).CopyTo(dstSlice);
                    }
                    break;
                }
            }
        }
        return (int)toRead;
    }

    internal void ReadExtentVerified(ulong logical, Span<byte> buf, bool verifyCsum)
    {
        ulong sectorSize = Sb.SectorSize;
        if (!verifyCsum || CsumRoot.Bytenr == 0)
        {
            ChunksMap.ReadLogical(Dev, logical, buf);
            return;
        }
        byte[] expectedCsums = LookupDataCsums(logical, (ulong)buf.Length);
        int csumSz = Checksums.CsumSize(Sb.CsumType);
        ushort csumType = Sb.CsumType;

        ChunksMap.ReadLogical(Dev, logical, buf, candidate =>
        {
            for (ulong off = 0; off < (ulong)candidate.Length; off += sectorSize)
            {
                int secIdx = (int)(off / sectorSize);
                var exp = expectedCsums.AsSpan(secIdx * csumSz, csumSz);
                ulong end = Math.Min(off + sectorSize, (ulong)candidate.Length);
                Checksums.VerifyCsum(csumType, candidate.Slice((int)off, (int)(end - off)), exp, $"data sector 0x{logical + off:x}");
            }
        });
    }

    private byte[] LookupDataCsums(ulong logical, ulong length)
    {
        ulong sectorSize = Sb.SectorSize;
        int csumSz = Checksums.CsumSize(Sb.CsumType);
        int numSectors = checked((int)((length + sectorSize - 1) / sectorSize));
        var output = new byte[numSectors * csumSz];
        var filled = new bool[numSectors];
        ulong endAddr = logical + (ulong)numSectors * sectorSize;

        void FillFromItem(LeafItem item)
        {
            if (item.Key.ObjectId != BtrfsConstants.ExtentCsumObjectId || item.Key.Type != BtrfsConstants.ExtentCsumKey)
                return;
            ulong itemStart = item.Key.Offset;
            ulong itemSectors = (ulong)(item.Data.Length / csumSz);
            ulong itemEnd = itemStart + itemSectors * sectorSize;
            if (itemEnd <= logical || itemStart >= endAddr)
                return;
            ulong ovStart = Math.Max(itemStart, logical);
            ulong ovEnd = Math.Min(itemEnd, endAddr);
            for (ulong addr = ovStart; addr < ovEnd; addr += sectorSize)
            {
                int srcIdx = (int)((addr - itemStart) / sectorSize);
                int dstIdx = (int)((addr - logical) / sectorSize);
                Buffer.BlockCopy(item.Data, srcIdx * csumSz, output, dstIdx * csumSz, csumSz);
                filled[dstIdx] = true;
            }
        }

        if (SearchLower(CsumRoot.Bytenr, new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, logical), out var prev))
            FillFromItem(prev);

        if (endAddr > logical + 1)
        {
            var minKey = new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, logical + 1);
            var maxKey = new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, endAddr - 1);
            ScanRange(CsumRoot.Bytenr, minKey, maxKey, item =>
            {
                FillFromItem(item);
                return true;
            });
        }

        for (int i = 0; i < numSectors; i++)
        {
            if (!filled[i])
                throw new BtrfsException(
                    BtrfsErrorKind.CorruptData,
                    $"btrfs: missing data checksum in CSUM_TREE for logical 0x{logical + (ulong)i * sectorSize:x}");
        }
        return output;
    }

    public List<BlockGroupItem> BlockGroups()
    {
        Lock.EnterReadLock();
        try { return LoadBlockGroupsLocked(); }
        finally { Lock.ExitReadLock(); }
    }

    internal List<BlockGroupItem> LoadBlockGroupsLocked()
    {
        ulong treeRoot = ((Sb.CompatRoFlags & BtrfsConstants.CompatRoBlockGroupTree) != 0 && HasBlockGroup)
            ? BlockGroupRoot.Bytenr
            : ExtentRoot.Bytenr;
        var minKey = new DiskKey(0, 0, 0);
        var maxKey = new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue);
        var bgs = new List<BlockGroupItem>();

        ScanRange(treeRoot, minKey, maxKey, item =>
        {
            if (item.Key.Type == BtrfsConstants.BlockGroupItemKey)
                bgs.Add(BlockGroupItem.Parse(item.Key, item.Data));
            return true;
        });
        return bgs;
    }

    public StatFsInfo StatFS()
    {
        Lock.EnterReadLock();
        try
        {
            ulong total = Sb.TotalBytes;
            ulong used = Sb.BytesUsed;
            ulong free = total > used ? total - used : 0;
            return new StatFsInfo(
                total, used, free, Sb.SectorSize, Sb.NodeSize,
                Sb.LabelString, (byte[])Sb.Fsid.Clone(), Sb.CsumType, Sb.Generation);
        }
        finally
        {
            Lock.ExitReadLock();
        }
    }

    public List<SubvolInfo> ListSubvolumes()
    {
        Lock.EnterReadLock();
        try
        {
            var backrefs = new Dictionary<ulong, (ulong ParentId, ulong DirId, string Name)>();
            var minKey = new DiskKey(BtrfsConstants.FirstFreeObjectId, 0, 0);
            var maxKey = new DiskKey(BtrfsConstants.LastFreeObjectId, byte.MaxValue, ulong.MaxValue);
            ScanRange(Sb.Root, minKey, maxKey, item =>
            {
                if (item.Key.Type == BtrfsConstants.RootBackrefKey)
                {
                    var rr = RootRef.Parse(item.Data);
                    backrefs[item.Key.ObjectId] = (item.Key.Offset, rr.DirId, rr.Name);
                }
                return true;
            });

            string ResolvePathRec(ulong id, int depth)
            {
                if (id == BtrfsConstants.FsTreeObjectId || depth > 64 || !backrefs.TryGetValue(id, out var br))
                    return string.Empty;
                string parentSvPath = ResolvePathRec(br.ParentId, depth + 1);
                string dirPath = ResolveDirPathInSubvol(br.ParentId, br.DirId);
                var segs = new List<string>(3);
                if (!string.IsNullOrEmpty(parentSvPath)) segs.Add(parentSvPath);
                if (!string.IsNullOrEmpty(dirPath)) segs.Add(dirPath);
                segs.Add(br.Name);
                return string.Join('/', segs);
            }

            var ids = Subvols.Keys.Where(id => id != BtrfsConstants.FsTreeObjectId).Order().ToList();
            var result = new List<SubvolInfo>(ids.Count);
            foreach (ulong id in ids)
            {
                var ri = Subvols[id];
                backrefs.TryGetValue(id, out var br);
                result.Add(new SubvolInfo(
                    id,
                    br.ParentId,
                    br.DirId,
                    br.Name ?? string.Empty,
                    ResolvePathRec(id, 0),
                    ri.Generation,
                    (ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0,
                    (byte[])ri.Uuid.Clone(),
                    (byte[])ri.ParentUuid.Clone(),
                    ri.Bytenr,
                    ri.Level));
            }
            return result;
        }
        finally
        {
            Lock.ExitReadLock();
        }
    }

    private string ResolveDirPathInSubvol(ulong subvolId, ulong dirIno)
    {
        if (!Subvols.TryGetValue(subvolId, out var ri) || dirIno == ri.RootDirId)
            return string.Empty;

        var segs = new List<string>();
        ulong cur = dirIno;
        for (int depth = 0; depth < 64 && cur != ri.RootDirId; depth++)
        {
            ulong parent = 0;
            string name = string.Empty;
            var minKey = new DiskKey(cur, BtrfsConstants.InodeRefKey, 0);
            var maxKey = new DiskKey(cur, BtrfsConstants.InodeRefKey, ulong.MaxValue);
            ScanRange(ri.Bytenr, minKey, maxKey, item =>
            {
                var refs = InodeRef.ParseAll(item.Data);
                if (refs.Count > 0)
                {
                    parent = item.Key.Offset;
                    name = refs[0].Name;
                    return false;
                }
                return true;
            });
            if (string.IsNullOrEmpty(name) || parent == cur)
                break;
            segs.Add(name);
            cur = parent;
        }
        segs.Reverse();
        return string.Join('/', segs);
    }

    public VerifyReport Verify()
    {
        Lock.EnterReadLock();
        try
        {
            var report = new VerifyReport();
            var visited = new HashSet<ulong>();

            void CheckRoot(ulong bytenr)
            {
                if (bytenr == 0) return;
                report.RootsChecked++;
                WalkTreeBlocks(bytenr, visited, _ => report.TreeBlocksChecked++);
            }

            CheckRoot(Sb.Root);
            CheckRoot(Sb.ChunkRoot);
            CheckRoot(ExtentRoot.Bytenr);
            CheckRoot(DevRoot.Bytenr);
            CheckRoot(CsumRoot.Bytenr);
            if (HasFreeSpace) CheckRoot(FreeSpaceRoot.Bytenr);
            if (HasBlockGroup) CheckRoot(BlockGroupRoot.Bytenr);

            ulong sectorSize = Sb.SectorSize;
            foreach (var (_, ri) in Subvols)
            {
                CheckRoot(ri.Bytenr);
                var inodeFlags = new Dictionary<ulong, ulong>();
                var minKey = new DiskKey(0, 0, 0);
                var maxKey = new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue);
                ScanRange(ri.Bytenr, minKey, maxKey, item =>
                {
                    if (item.Key.Type == BtrfsConstants.InodeItemKey)
                    {
                        var inode = InodeItem.Parse(item.Data);
                        inodeFlags[item.Key.ObjectId] = inode.Flags;
                        if (inode.IsRegular)
                            report.FilesChecked++;
                    }
                    else if (item.Key.Type == BtrfsConstants.ExtentDataKey)
                    {
                        var fe = FileExtent.Parse(item.Key.Offset, item.Data);
                        if (fe.Type != BtrfsConstants.FileExtentReg || fe.DiskBytenr == 0)
                            return true;
                        bool verifyCsum = !inodeFlags.TryGetValue(item.Key.ObjectId, out ulong fl) ||
                                          (fl & BtrfsConstants.InodeNoDataSum) == 0;
                        if (fe.Compression != BtrfsConstants.CompressNone)
                        {
                            var buf = new byte[checked((int)fe.DiskNumBytes)];
                            ReadExtentVerified(fe.DiskBytenr, buf, verifyCsum);
                            _ = Compression.DecompressExtent(fe.Compression, buf, checked((int)fe.RamBytes), (int)sectorSize);
                            report.DataSectorsChecked += checked((int)((fe.DiskNumBytes + sectorSize - 1) / sectorSize));
                        }
                        else
                        {
                            ulong logical = fe.DiskBytenr + fe.Offset;
                            var buf = new byte[checked((int)fe.NumBytes)];
                            ReadExtentVerified(logical, buf, verifyCsum);
                            report.DataSectorsChecked += checked((int)((fe.NumBytes + sectorSize - 1) / sectorSize));
                        }
                    }
                    return true;
                });
            }
            return report;
        }
        finally
        {
            Lock.ExitReadLock();
        }
    }
}
