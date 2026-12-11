using System.Buffers.Binary;
using System.Text;

namespace BtrfsWin.Core.Btrfs;

public sealed partial class BtrfsFileSystem
{
    internal static bool IsCaseSensitiveXattrValue(ReadOnlySpan<byte> value) =>
        value.Length == 1 && value[0] == (byte)'1';

    internal bool IsDirCaseSensitiveSnap(FsSnapshot snap, ulong subvolId, ulong dirIno)
    {
        if (dirIno == BtrfsConstants.EmptySubvolDirObjectId)
            return false;
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            return false;

        byte[] keyBytes = Encoding.ASCII.GetBytes(AdsLayoutHelpers.XattrWinBtrfsCaseSensitive);
        var xattrKey = new DiskKey(dirIno, BtrfsConstants.XattrItemKey, Checksums.NameHash(keyBytes));
        if (!SearchSnap(snap, ri.Bytenr, xattrKey, out var item))
            return false;

        foreach (var di in DirItem.ParseAll(item.Span))
        {
            if (di.Name == AdsLayoutHelpers.XattrWinBtrfsCaseSensitive)
                return IsCaseSensitiveXattrValue(di.Data);
        }
        return false;
    }

    public bool GetDirCaseSensitiveByIno(ulong subvolId, ulong ino, bool isEmptySubvolStub = false)
    {
        if (isEmptySubvolStub || ino == BtrfsConstants.EmptySubvolDirObjectId)
            return false;
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        if (!TryGetInodeSpanSnap(snap, subvolId, ino, out var dirSpan))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: inode {ino} not found");
        uint mode = BinaryPrimitives.ReadUInt32LittleEndian(dirSpan[0x34..0x38]);
        if ((mode & BtrfsConstants.ModeTypeMask) != BtrfsConstants.ModeDir)
            throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: inode {ino} is not a directory");
        return IsDirCaseSensitiveSnap(snap, subvolId, ino);
    }

    public bool GetDirCaseSensitive(string path) => GetDirCaseSensitiveInSubvol(DefaultSubvolId, path);

    public bool GetDirCaseSensitiveInSubvol(ulong subvolId, string path)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        if (!TryResolvePathSnap(snap, subvolId, path, out ulong rSv, out ulong rIno, out _, out bool rStub, out var rSpan, out var errKind))
            throw new BtrfsException(errKind, $"btrfs: path error: {path}");
        if (rStub || rIno == BtrfsConstants.EmptySubvolDirObjectId)
            return false;
        uint mode = BinaryPrimitives.ReadUInt32LittleEndian(rSpan[0x34..0x38]);
        if ((mode & BtrfsConstants.ModeTypeMask) != BtrfsConstants.ModeDir)
            throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: {path} is not a directory");
        return IsDirCaseSensitiveSnap(snap, rSv, rIno);
    }

    internal static bool TryFindCaseCollision(IReadOnlyList<string> names, out string first, out string second)
    {
        var seen = new Dictionary<string, string>(names.Count, StringComparer.OrdinalIgnoreCase);
        for (int i = 0; i < names.Count; i++)
        {
            string nm = names[i];
            if (seen.TryGetValue(nm, out string? prev) && !string.Equals(prev, nm, StringComparison.Ordinal))
            {
                first = prev;
                second = nm;
                return true;
            }
            seen[nm] = nm;
        }
        first = string.Empty;
        second = string.Empty;
        return false;
    }

    private static List<string> ReadDirNamesTx(CowTree fsTree, ulong dirIno)
    {
        var names = new List<string>();
        fsTree.ScanRange(
            new DiskKey(dirIno, BtrfsConstants.DirIndexKey, 0),
            new DiskKey(dirIno, BtrfsConstants.DirIndexKey, ulong.MaxValue),
            item =>
            {
                foreach (var di in DirItem.ParseAll(item.Span))
                    names.Add(di.Name);
                return true;
            });
        return names;
    }

    private static void SetDirCaseSensitiveTx(BtrfsTransaction tx, ulong subvolId, ulong ino, bool enable)
    {
        var fsTree = tx.Tree(subvolId);
        var inode = GetInodeTx(fsTree, ino);
        if (!inode.IsDir)
            throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: inode {ino} is not a directory");

        byte[] keyBytes = Encoding.ASCII.GetBytes(AdsLayoutHelpers.XattrWinBtrfsCaseSensitive);
        var xattrKey = new DiskKey(ino, BtrfsConstants.XattrItemKey, Checksums.NameHash(keyBytes));
        bool hasXattr = false;
        bool currentlyEnabled = false;
        if (fsTree.TryGet(xattrKey, out var existingItem))
        {
            foreach (var di in DirItem.ParseAll(existingItem.Span))
            {
                if (di.Name == AdsLayoutHelpers.XattrWinBtrfsCaseSensitive)
                {
                    hasXattr = true;
                    currentlyEnabled = IsCaseSensitiveXattrValue(di.Data);
                    break;
                }
            }
        }

        if (enable)
        {
            if (currentlyEnabled)
                return;
            var names = ReadDirNamesTx(fsTree, ino);
            if (names.Count > 0)
                throw new BtrfsException(BtrfsErrorKind.NotEmpty, $"btrfs: cannot enable case sensitivity on non-empty directory ({names.Count} entries)");
            ApplyXattrChangesTx(tx, fsTree, ino, [(AdsLayoutHelpers.XattrWinBtrfsCaseSensitive, [(byte)'1'])]);
            return;
        }

        var currentNames = ReadDirNamesTx(fsTree, ino);
        if (TryFindCaseCollision(currentNames, out string a, out string b))
            throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: cannot disable case sensitivity on directory with case-colliding entries ('{a}' vs '{b}')");

        if (!hasXattr)
            return;
        ApplyXattrChangesTx(tx, fsTree, ino, [(AdsLayoutHelpers.XattrWinBtrfsCaseSensitive, null)]);
    }

    public void SetDirCaseSensitiveByIno(ulong subvolId, ulong ino, bool enable, bool isEmptySubvolStub = false)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        if (isEmptySubvolStub || ino == BtrfsConstants.EmptySubvolDirObjectId)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");

        RunMetadataTx(tx => SetDirCaseSensitiveTx(tx, subvolId, ino, enable));
    }

    public void SetDirCaseSensitive(string path, bool enable) =>
        SetDirCaseSensitiveInSubvol(DefaultSubvolId, path, enable);

    public void SetDirCaseSensitiveInSubvol(ulong subvolId, string path, bool enable)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");

        RunMetadataTx(tx =>
        {
            var r = ResolvePathTx(tx, subvolId, path);
            if (!r.Item.IsDir)
                throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: {path} is not a directory");
            if (r.IsEmptySubvolStub || r.Ino == BtrfsConstants.EmptySubvolDirObjectId)
                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");
            SetDirCaseSensitiveTx(tx, r.SubvolId, r.Ino, enable);
        });
    }

    public void ChownByIno(ulong subvolId, ulong ino, uint? uid, uint? gid, bool isEmptySubvolStub = false)
    {
        if (!uid.HasValue && !gid.HasValue)
            return;
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        if (isEmptySubvolStub || ino == BtrfsConstants.EmptySubvolDirObjectId)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");

        RunMetadataTx(tx =>
        {
            var fsTree = tx.Tree(subvolId);
            var inode = GetInodeTx(fsTree, ino);
            bool changed = false;
            if (uid.HasValue && inode.Uid != uid.Value)
            {
                inode.Uid = uid.Value;
                changed = true;
            }
            if (gid.HasValue && inode.Gid != gid.Value)
            {
                inode.Gid = gid.Value;
                changed = true;
            }
            if (!changed)
                return;
            inode.CTime = Timespec.FromDateTime(DateTime.UtcNow);
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }
}
