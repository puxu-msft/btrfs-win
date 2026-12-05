using System.Buffers;
using System.Text;

namespace BtrfsWin.Core.Btrfs;

public sealed partial class BtrfsFileSystem
{
    // --- Reflink (Zero-Copy Extent Cloning) ---

    public void CloneFile(string srcPath, string dstPath) =>
        CloneRangeInSubvol(DefaultSubvolId, srcPath, dstPath, 0, 0, 0, createDstIfMissing: true);

    public void CloneRange(string srcPath, string dstPath, ulong srcOffset, ulong dstOffset, ulong length) =>
        CloneRangeInSubvol(DefaultSubvolId, srcPath, dstPath, srcOffset, dstOffset, length, createDstIfMissing: true);

    public void CloneRangeInSubvol(
        ulong startSubvol,
        string srcPath,
        string dstPath,
        ulong srcOffset,
        ulong dstOffset,
        ulong length,
        bool createDstIfMissing = true)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Flush();

        RunTx(tx =>
        {
            var src = ResolvePathTx(tx, startSubvol, srcPath);
            if (src.Item.IsDir)
                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: cannot clone directory: {srcPath}");
            if (src.IsEmptySubvolStub)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: invalid clone source: {srcPath}");

            ulong dstSubvol;
            ulong dstIno;
            var (dstParent, dstName) = ResolveParentTx(tx, startSubvol, dstPath);
            var dstTree = tx.Tree(dstParent.SubvolId);
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            if (TryLookupInDirTx(dstTree, dstParent.Ino, dstName, out var existingDi))
            {
                if (existingDi.Location.Type == BtrfsConstants.RootItemKey || existingDi.Type == BtrfsConstants.FtDir)
                    throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: clone destination is a directory: {dstPath}");
                dstSubvol = dstParent.SubvolId;
                dstIno = existingDi.Location.ObjectId;
                DiscardDirtyFileIfPresent(dstSubvol, dstIno);
                // Whole-file clone replaces destination contents cleanly.
                if (srcOffset == 0 && dstOffset == 0 && length == 0 && (dstSubvol != src.SubvolId || dstIno != src.Ino))
                    TruncateInodeTx(tx, dstSubvol, dstTree, dstIno, 0, now);
            }
            else
            {
                if (!createDstIfMissing)
                    throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: clone destination not found: {dstPath}");
                uint mode = BtrfsConstants.ModeReg | (src.Item.Mode & 0x0FFF);
                (dstIno, _) = CreateInodeInDirTx(tx, dstTree, dstParent.Ino, dstName, mode, BtrfsConstants.FtRegFile, now);
                dstSubvol = dstParent.SubvolId;
            }

            CloneRangeByInoTx(tx, src.SubvolId, src.Ino, dstSubvol, dstIno, srcOffset, dstOffset, length, now);
        }, forceSync: Options.SyncMode);
    }

    public void CloneRangeByIno(
        ulong srcSubvol,
        ulong srcIno,
        ulong dstSubvol,
        ulong dstIno,
        ulong srcOffset,
        ulong dstOffset,
        ulong length)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Flush();

        RunTx(tx =>
        {
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            CloneRangeByInoTx(tx, srcSubvol, srcIno, dstSubvol, dstIno, srcOffset, dstOffset, length, now);
        }, forceSync: Options.SyncMode);
    }

    private void CloneRangeByInoTx(
        BtrfsTransaction tx,
        ulong srcSubvol,
        ulong srcIno,
        ulong dstSubvol,
        ulong dstIno,
        ulong srcOffset,
        ulong dstOffset,
        ulong length,
        Timespec now)
    {
        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
        if (srcOffset % sectorSize != 0 || dstOffset % sectorSize != 0)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: clone offsets must be aligned to {sectorSize} bytes");

        var srcTree = ReadOnlyOrActiveTree(tx, srcSubvol);
        var srcInode = GetInodeTx(srcTree, srcIno);
        if (srcInode.IsDir)
            throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: cannot clone from directory inode {srcIno}");

        var dstTree = tx.Tree(dstSubvol);
        var dstInode = GetInodeTx(dstTree, dstIno);
        if (dstInode.IsDir)
            throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: cannot clone into directory inode {dstIno}");
        if ((dstInode.Flags & BtrfsConstants.InodeRoVerity) != 0)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: destination inode {dstIno} is protected by fs-verity (read-only)");

        // Reject cloning between checksummed and NODATASUM inodes (Linux btrfs_remap_file_range_prep invariant).
        bool srcNoSum = (srcInode.Flags & BtrfsConstants.InodeNoDataSum) != 0;
        bool dstNoSum = (dstInode.Flags & BtrfsConstants.InodeNoDataSum) != 0;
        if (srcNoSum != dstNoSum)
        {
            if (dstInode.Size == 0 && srcNoSum)
            {
                dstInode.Flags |= BtrfsConstants.InodeNoDataSum | (srcInode.Flags & BtrfsConstants.InodeNoDataCow);
                dstTree.Put(new DiskKey(dstIno, BtrfsConstants.InodeItemKey, 0), dstInode.Marshal());
            }
            else
            {
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: cannot clone between checksummed and NODATASUM files");
            }
        }

        if (srcOffset > srcInode.Size)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: clone source offset {srcOffset} exceeds source size {srcInode.Size}");

        ulong effectiveLen = length == 0 ? (srcInode.Size - srcOffset) : length;
        if (srcOffset + effectiveLen > srcInode.Size)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: clone range [{srcOffset}, {srcOffset + effectiveLen}) exceeds source size {srcInode.Size}");
        if (effectiveLen == 0)
            return;

        bool reachesEof = srcOffset + effectiveLen == srcInode.Size;
        if (!reachesEof && effectiveLen % sectorSize != 0)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: non-EOF clone length {effectiveLen} must be aligned to {sectorSize} bytes");

        // Snapshot source extents BEFORE mutating destination (required for self-clone safety!).
        var srcExts = ListInodeExtentsTx(srcTree, srcIno);

        // Handle inline source extent.
        if (srcExts.Count == 1 && srcExts[0].Type == BtrfsConstants.FileExtentInline)
        {
            byte[] plain = srcExts[0].Compression != BtrfsConstants.CompressNone
                ? Compression.DecompressExtent(srcExts[0].Compression, srcExts[0].InlineData, checked((int)srcExts[0].RamBytes), (int)sectorSize)
                : srcExts[0].InlineData;
            int copyLen = checked((int)Math.Min(effectiveLen, (ulong)Math.Max(0, plain.Length - (int)srcOffset)));
            if (copyLen > 0)
            {
                WriteInodeDataTx(tx, dstSubvol, dstTree, dstIno, plain.AsSpan((int)srcOffset, copyLen), dstOffset, now);
            }
            else if (dstOffset + effectiveLen > dstInode.Size)
            {
                TruncateInodeTx(tx, dstSubvol, dstTree, dstIno, dstOffset + effectiveLen, now);
            }
            return;
        }

        // Promote destination inline extent if present.
        var dstExts = ListInodeExtentsTx(dstTree, dstIno);
        if (dstExts.Count == 1 && dstExts[0].Type == BtrfsConstants.FileExtentInline)
        {
            PromoteInlineToRegularTx(tx, dstSubvol, dstTree, dstIno, dstInode);
            dstExts = ListInodeExtentsTx(dstTree, dstIno);
        }

        ulong alignedLen = SpaceAllocator.AlignUp(effectiveLen, sectorSize);
        ulong srcEndAligned = srcOffset + alignedLen;
        ulong dstEndAligned = dstOffset + alignedLen;

        // Clear/trim existing destination extents overlapping [dstOffset, dstEndAligned).
        TrimOverlappingExtentsTx(tx, dstSubvol, dstTree, dstIno, dstExts, dstOffset, dstEndAligned);

        // Clone each overlapping source extent by sharing its physical (DiskBytenr, DiskNumBytes)!
        foreach (var fe in srcExts)
        {
            ulong extStart = fe.FileOffset;
            ulong extEnd = fe.FileOffset + fe.NumBytes;
            if (extEnd <= srcOffset || extStart >= srcEndAligned)
                continue;

            ulong ovStart = Math.Max(extStart, srcOffset);
            ulong ovEnd = Math.Min(extEnd, srcEndAligned);
            ulong delta = ovStart - extStart;
            ulong chunkLen = ovEnd - ovStart;
            ulong dOff = dstOffset + (ovStart - srcOffset);

            bool isReal = (fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0;
            if (!isReal)
            {
                // Hole (only emit explicit hole when NO_HOLES is disabled; EnsureExplicitHolesIfNeededTx handles it below).
                continue;
            }

            var cloned = new FileExtent
            {
                FileOffset = dOff,
                Generation = tx.Gen,
                RamBytes = fe.RamBytes,
                Compression = fe.Compression,
                Encryption = fe.Encryption,
                OtherEncoding = fe.OtherEncoding,
                Type = fe.Type,
                DiskBytenr = fe.DiskBytenr,
                DiskNumBytes = fe.DiskNumBytes,
                Offset = fe.Offset + delta,
                NumBytes = chunkLen,
            };

            // Increment EXTENT_DATA_REF for destination; origOffset = key.offset - fe.offset (mod 2^64).
            ulong origOffset = unchecked(dOff - cloned.Offset);
            tx.QueueDataRefAdd(cloned.DiskBytenr, cloned.DiskNumBytes, dstSubvol, dstIno, origOffset);
            dstTree.Put(new DiskKey(dstIno, BtrfsConstants.ExtentDataKey, dOff), cloned.Marshal());
        }

        // Update destination inode size, holes, nbytes, timestamps.
        dstInode = GetInodeTx(dstTree, dstIno);
        ulong newDstSize = Math.Max(dstInode.Size, dstOffset + effectiveLen);
        dstInode.Size = newDstSize;
        EnsureExplicitHolesIfNeededTx(tx, dstTree, dstIno, dstInode.Size);
        dstInode.NBytes = ComputeInodeNBytesTx(dstTree, dstIno);
        dstInode.TransId = tx.Gen;
        dstInode.Sequence++;
        dstInode.MTime = now;
        dstInode.CTime = now;
        dstTree.Put(new DiskKey(dstIno, BtrfsConstants.InodeItemKey, 0), dstInode.Marshal());
    }

    // --- Hard Links (INODE_REF + automatic INODE_EXTREF overflow) ---

    public void Link(string existingPath, string newLinkPath) => LinkInSubvol(DefaultSubvolId, existingPath, newLinkPath);

    public void LinkInSubvol(ulong startSubvol, string existingPath, string newLinkPath)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");

        RunMetadataTx(tx =>
        {
            var src = ResolvePathTx(tx, startSubvol, existingPath);
            if (src.Item.IsDir || src.IsEmptySubvolStub)
                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: cannot hard-link directory: {existingPath}");

            var (newParent, newName) = ResolveParentTx(tx, startSubvol, newLinkPath);
            if (src.SubvolId != newParent.SubvolId)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: cross-subvolume hard link is unsupported");

            var fsTree = tx.Tree(src.SubvolId);
            if (TryLookupInDirTx(fsTree, newParent.Ino, newName, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {newLinkPath}");

            var now = Timespec.FromDateTime(DateTime.UtcNow);
            byte ftype = ModeToFileType(src.Item.Mode);
            AttachDirEntryTx(tx, fsTree, newParent.Ino, newName, src.Ino, ftype, now);

            var inode = GetInodeTx(fsTree, src.Ino);
            inode.NLink++;
            inode.CTime = now;
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(src.Ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    // --- Extended Attributes (XATTR_ITEM, key type 24) ---

    public List<string> ListXattrs(string path) => ListXattrsInSubvol(DefaultSubvolId, path);

    public List<string> ListXattrsInSubvol(ulong startSubvol, string path)
    {
        var snap = CurrentSnapshot();
        var r = ResolvePathSnap(snap, startSubvol, path);
        if (r.IsEmptySubvolStub)
            return [];
        if (!snap.Subvols.TryGetValue(r.SubvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {r.SubvolId} not found");

        var names = new List<string>();
        ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(r.Ino, BtrfsConstants.XattrItemKey, 0),
            new DiskKey(r.Ino, BtrfsConstants.XattrItemKey, ulong.MaxValue),
            item =>
            {
                foreach (var di in DirItem.ParseAll(item.Span))
                    names.Add(di.Name);
                return true;
            });
        names.Sort(StringComparer.Ordinal);
        return names;
    }

    public byte[] GetXattr(string path, string name) => GetXattrInSubvol(DefaultSubvolId, path, name);

    public byte[] GetXattrInSubvol(ulong startSubvol, string path, string name)
    {
        if (string.IsNullOrEmpty(name))
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs: xattr name cannot be empty");
        var snap = CurrentSnapshot();
        var r = ResolvePathSnap(snap, startSubvol, path);
        if (r.IsEmptySubvolStub)
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: xattr '{name}' not found on {path}");
        if (!snap.Subvols.TryGetValue(r.SubvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {r.SubvolId} not found");

        byte[] nameBytes = Encoding.UTF8.GetBytes(name);
        ulong hash = Checksums.NameHash(nameBytes);
        if (!SearchSnap(snap, ri.Bytenr, new DiskKey(r.Ino, BtrfsConstants.XattrItemKey, hash), out var item))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: xattr '{name}' not found on {path}");

        foreach (var di in DirItem.ParseAll(item.Span))
        {
            if (di.Name == name)
                return di.Data;
        }
        throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: xattr '{name}' not found on {path}");
    }

    public void SetXattr(string path, string name, ReadOnlySpan<byte> value) =>
        SetXattrInSubvol(DefaultSubvolId, path, name, value);

    public void SetXattrInSubvol(ulong startSubvol, string path, string name, ReadOnlySpan<byte> value)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        if (string.IsNullOrEmpty(name))
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs: xattr name cannot be empty");

        byte[] nameBytes = Encoding.UTF8.GetBytes(name);
        byte[] valCopy = value.ToArray();
        ulong hash = Checksums.NameHash(nameBytes);

        RunMetadataTx(tx =>
        {
            var r = ResolvePathTx(tx, startSubvol, path);
            if (r.IsEmptySubvolStub)
                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot set xattr on empty subvolume stub");
            var fsTree = tx.Tree(r.SubvolId);
            var key = new DiskKey(r.Ino, BtrfsConstants.XattrItemKey, hash);
            List<DirItem> dis = fsTree.TryGet(key, out var existing) ? DirItem.ParseAll(existing.Span) : [];

            var newEntry = new DirItem
            {
                Location = default,
                TransId = tx.Gen,
                Type = BtrfsConstants.FtXattr,
                Name = name,
                Data = valCopy,
            };

            bool replaced = false;
            for (int i = 0; i < dis.Count; i++)
            {
                if (dis[i].Name == name)
                {
                    dis[i] = newEntry;
                    replaced = true;
                    break;
                }
            }
            if (!replaced)
                dis.Add(newEntry);

            byte[] raw = DirItem.MarshalAll(dis);
            int maxItemBytes = (int)tx.BaseSnap.Sb.NodeSize - BtrfsConstants.HeaderSize - BtrfsConstants.ItemSize;
            if (raw.Length > maxItemBytes)
                throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: xattr payload ({raw.Length} bytes) exceeds leaf limit ({maxItemBytes})");

            fsTree.Put(key, raw);

            var now = Timespec.FromDateTime(DateTime.UtcNow);
            var inode = GetInodeTx(fsTree, r.Ino);
            inode.CTime = now;
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    public void RemoveXattr(string path, string name) => RemoveXattrInSubvol(DefaultSubvolId, path, name);

    public void RemoveXattrInSubvol(ulong startSubvol, string path, string name)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        if (string.IsNullOrEmpty(name))
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs: xattr name cannot be empty");

        byte[] nameBytes = Encoding.UTF8.GetBytes(name);
        ulong hash = Checksums.NameHash(nameBytes);

        RunMetadataTx(tx =>
        {
            var r = ResolvePathTx(tx, startSubvol, path);
            if (r.IsEmptySubvolStub)
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: xattr '{name}' not found on {path}");
            var fsTree = tx.Tree(r.SubvolId);
            var key = new DiskKey(r.Ino, BtrfsConstants.XattrItemKey, hash);
            if (!fsTree.TryGet(key, out var existing))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: xattr '{name}' not found on {path}");

            var dis = DirItem.ParseAll(existing.Span);
            bool removed = false;
            var rem = new List<DirItem>(dis.Count);
            foreach (var d in dis)
            {
                if (d.Name == name && !removed) removed = true;
                else rem.Add(d);
            }
            if (!removed)
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: xattr '{name}' not found on {path}");

            if (rem.Count == 0) fsTree.Delete(key);
            else fsTree.Put(key, DirItem.MarshalAll(rem));

            var now = Timespec.FromDateTime(DateTime.UtcNow);
            var inode = GetInodeTx(fsTree, r.Ino);
            inode.CTime = now;
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    // --- Inode Flags (chattr +C / -C / +m / -m) ---

    public void ApplyChattrSpec(string path, string spec)
    {
        if (string.IsNullOrWhiteSpace(spec))
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs: empty chattr spec");

        ulong setMask = 0;
        ulong clearMask = 0;
        string s = spec.Trim();
        int i = 0;
        while (i < s.Length)
        {
            char op = s[i++];
            if (op is not ('+' or '-'))
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: invalid chattr spec '{spec}' (expected +C|-C|+m|-m)");
            if (i >= s.Length)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: incomplete chattr spec '{spec}'");
            while (i < s.Length && s[i] is not ('+' or '-'))
            {
                char flag = s[i++];
                ulong bits = flag switch
                {
                    'C' => BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum,
                    'm' => BtrfsConstants.InodeNoCompress,
                    _ => throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: unsupported chattr flag '{flag}' (supported: C, m)"),
                };
                if (op == '+')
                {
                    setMask |= bits;
                    clearMask &= ~bits;
                }
                else
                {
                    clearMask |= bits;
                    setMask &= ~bits;
                }
            }
        }

        Chattr(path, setMask, clearMask);
    }

    public void Chattr(string path, ulong setFlags, ulong clearFlags) =>
        ChattrInSubvol(DefaultSubvolId, path, setFlags, clearFlags);

    public void ChattrInSubvol(ulong startSubvol, string path, ulong setFlags, ulong clearFlags)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Flush();

        RunTx(tx =>
        {
            var r = ResolvePathTx(tx, startSubvol, path);
            if (r.IsEmptySubvolStub)
                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot chattr empty subvolume stub");

            var fsTree = tx.Tree(r.SubvolId);
            var inode = GetInodeTx(fsTree, r.Ino);
            ulong oldFlags = inode.Flags;
            ulong newFlags = (oldFlags | setFlags) & ~clearFlags;

            // Keep CSUM_TREE 100% consistent with INODE_NODATASUM even if toggled on a non-empty regular file!
            bool oldNoSum = (oldFlags & BtrfsConstants.InodeNoDataSum) != 0;
            bool newNoSum = (newFlags & BtrfsConstants.InodeNoDataSum) != 0;
            if (inode.IsRegular && oldNoSum != newNoSum)
            {
                var exts = ListInodeExtentsTx(fsTree, r.Ino);
                uint sectorSize = tx.BaseSnap.Sb.SectorSize;
                if (newNoSum)
                {
                    // Turning NODATASUM ON: promote inline if present; strip CSUM for exclusive extents, or COW-reallocate shared extents without csum.
                    if (exts.Count == 1 && exts[0].Type == BtrfsConstants.FileExtentInline)
                    {
                        inode.Flags = newFlags;
                        PromoteInlineToRegularTx(tx, r.SubvolId, fsTree, r.Ino, inode);
                        exts = ListInodeExtentsTx(fsTree, r.Ino);
                    }
                    else
                    {
                        foreach (var fe in exts)
                        {
                            if ((fe.Type is not (BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc)) || fe.DiskBytenr == 0)
                                continue;
                            bool exclusive = fe.Generation > fsTree.RootLastSnapshot &&
                                             tx.InspectDataExtentRefs(fe.DiskBytenr, fe.DiskNumBytes) == 1;
                            if (exclusive)
                            {
                                tx.CsumRemoves.Add(new ByteInterval(fe.DiskBytenr, fe.DiskBytenr + fe.DiskNumBytes));
                            }
                            else
                            {
                                // Extent is shared with snapshot/reflink (which still expects csums!): COW into a fresh non-csum extent.
                                int len = checked((int)fe.NumBytes);
                                byte[] buf = ArrayPool<byte>.Shared.Rent(len);
                                try
                                {
                                    ReadInodeRangeIntoTx(tx, fsTree, r.Ino, inode, fe.FileOffset, buf.AsSpan(0, len));
                                    ulong newAddr = tx.AllocDataExtent(buf.AsSpan(0, len), r.SubvolId, r.Ino, fe.FileOffset, withCsum: false);
                                    tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, r.SubvolId, r.Ino, unchecked(fe.FileOffset - fe.Offset));
                                    var repl = new FileExtent
                                    {
                                        FileOffset = fe.FileOffset,
                                        Generation = tx.Gen,
                                        RamBytes = fe.NumBytes,
                                        Compression = BtrfsConstants.CompressNone,
                                        Type = BtrfsConstants.FileExtentReg,
                                        DiskBytenr = newAddr,
                                        DiskNumBytes = fe.NumBytes,
                                        Offset = 0,
                                        NumBytes = fe.NumBytes,
                                    };
                                    fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.ExtentDataKey, fe.FileOffset), repl.Marshal());
                                }
                                finally
                                {
                                    ArrayPool<byte>.Shared.Return(buf);
                                }
                            }
                        }
                    }
                }
                else
                {
                    // Turning NODATASUM OFF: compute and add CSUM_TREE entries for existing regular extents.
                    var seenExtents = new HashSet<ulong>();
                    foreach (var fe in exts)
                    {
                        if ((fe.Type is not (BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc)) || fe.DiskBytenr == 0)
                            continue;
                        if (!seenExtents.Add(fe.DiskBytenr))
                            continue;
                        int len = checked((int)fe.DiskNumBytes);
                        byte[] buf = ArrayPool<byte>.Shared.Rent(len);
                        try
                        {
                            Span<byte> span = buf.AsSpan(0, len);
                            tx.ActiveChunks.ReadLogical(Devices, fe.DiskBytenr, span);
                            tx.QueueCsums(fe.DiskBytenr, span, (int)sectorSize);
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(buf);
                        }
                    }
                }
            }

            var now = Timespec.FromDateTime(DateTime.UtcNow);
            inode.Flags = newFlags;
            inode.CTime = now;
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        }, forceSync: Options.SyncMode);
    }

    // --- Dirty Log Tree (sb.LogRoot != 0) Safe Replay & Cleanup ---

    /// <summary>
    /// Detects a dirty Btrfs fsync log tree (<c>sb.LogRoot != 0</c>), safely replays any valid logged
    /// subvolume updates (inodes, directory entries, xattrs, data extents), and atomically clears
    /// <c>sb.LogRoot</c>/<c>sb.LogRootTransId</c>/<c>sb.LogRootLevel</c> so the filesystem is completely clean.
    /// </summary>
    public int RecoverDirtyLogTree()
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot recover dirty log tree on read-only filesystem");

        var initialSnap = CurrentSnapshot();
        if (initialSnap.Sb.LogRoot == 0)
            return 0;

        int replayedItems = 0;
        RunTx(tx =>
        {
            ulong logRootBytenr = tx.BaseSnap.Sb.LogRoot;
            if (logRootBytenr == 0)
                return;

            // Step 1: Collect subvolume log roots from log_root tree (fail-safe: if unreadable, still clear log_root cleanly).
            var subvolLogs = new List<(ulong SubvolId, RootItem LogRi)>();
            try
            {
                ScanRangeSnap(
                    tx.BaseSnap,
                    logRootBytenr,
                    new DiskKey(0, BtrfsConstants.RootItemKey, 0),
                    new DiskKey(ulong.MaxValue, BtrfsConstants.RootItemKey, ulong.MaxValue),
                    item =>
                    {
                        if (item.Key.Type == BtrfsConstants.RootItemKey &&
                            (item.Key.ObjectId == BtrfsConstants.FsTreeObjectId ||
                             (item.Key.ObjectId >= BtrfsConstants.FirstFreeObjectId && item.Key.ObjectId <= BtrfsConstants.LastFreeObjectId)))
                        {
                            subvolLogs.Add((item.Key.ObjectId, RootItem.Parse(item.Span)));
                        }
                        return true;
                    });
            }
            catch (BtrfsException)
            {
                // Corrupt or partially written uncommitted log root: clear pointer cleanly while preserving committed generation.
                subvolLogs.Clear();
            }

            // Step 2: Replay valid per-subvolume log trees into committed FS trees.
            foreach (var (subvolId, logRi) in subvolLogs)
            {
                if (!tx.BaseSnap.Subvols.TryGetValue(subvolId, out var svRi) ||
                    (svRi.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
                {
                    continue;
                }

                var logItems = new List<LeafItem>();
                try
                {
                    ScanRangeSnap(
                        tx.BaseSnap,
                        logRi.Bytenr,
                        new DiskKey(0, 0, 0),
                        new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                        it =>
                        {
                            logItems.Add(it);
                            return true;
                        });
                }
                catch (BtrfsException)
                {
                    continue;
                }

                if (logItems.Count == 0)
                    continue;

                var fsTree = tx.Tree(subvolId);
                var touchedInodes = new HashSet<ulong>();

                // Pass A: Replay INODE_ITEMs first.
                foreach (var it in logItems)
                {
                    if (it.Key.Type != BtrfsConstants.InodeItemKey) continue;
                    var loggedInode = InodeItem.Parse(it.Span);
                    loggedInode.TransId = tx.Gen;
                    fsTree.Put(it.Key, loggedInode.Marshal());
                    touchedInodes.Add(it.Key.ObjectId);
                    replayedItems++;
                }

                // Pass B: Replay INODE_REF, INODE_EXTREF, DIR_ITEM, DIR_INDEX, XATTR_ITEM.
                foreach (var it in logItems)
                {
                    switch (it.Key.Type)
                    {
                        case BtrfsConstants.InodeRefKey:
                        case BtrfsConstants.InodeExtRefKey:
                        case BtrfsConstants.DirItemKey:
                        case BtrfsConstants.DirIndexKey:
                        case BtrfsConstants.XattrItemKey:
                            fsTree.Put(it.Key, it.Span.ToArray());
                            replayedItems++;
                            break;
                    }
                }

                // Pass C: Replay EXTENT_DATA items (preserving data and maintaining valid EXTENT_TREE + CSUM_TREE).
                uint sectorSize = tx.BaseSnap.Sb.SectorSize;
                foreach (var it in logItems)
                {
                    if (it.Key.Type != BtrfsConstants.ExtentDataKey) continue;
                    ulong ino = it.Key.ObjectId;
                    var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                    touchedInodes.Add(ino);

                    if (fe.Type == BtrfsConstants.FileExtentInline)
                    {
                        fe.Generation = tx.Gen;
                        fsTree.Put(it.Key, fe.Marshal());
                        replayedItems++;
                        continue;
                    }

                    bool isReal = (fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0;
                    if (!isReal)
                    {
                        fe.Generation = tx.Gen;
                        fsTree.Put(it.Key, fe.Marshal());
                        replayedItems++;
                        continue;
                    }

                    // Skip if this exact extent is already attached at this offset in the committed FS tree.
                    if (fsTree.TryGet(it.Key, out var existingExtItem))
                    {
                        var curFe = FileExtent.Parse(it.Key.Offset, existingExtItem.Span);
                        if (curFe.Type == fe.Type && curFe.DiskBytenr == fe.DiskBytenr &&
                            curFe.DiskNumBytes == fe.DiskNumBytes && curFe.Offset == fe.Offset && curFe.NumBytes == fe.NumBytes)
                        {
                            continue;
                        }
                    }

                    // Verify logged data bytes are readable from the block device.
                    int diskLen = checked((int)fe.DiskNumBytes);
                    byte[] rawBuf = ArrayPool<byte>.Shared.Rent(diskLen);
                    try
                    {
                        Span<byte> rawSpan = rawBuf.AsSpan(0, diskLen);
                        tx.ActiveChunks.ReadLogical(Devices, fe.DiskBytenr, rawSpan);

                        // Trim overlapping old extents in fsTree.
                        var curExts = ListInodeExtentsTx(fsTree, ino);
                        TrimOverlappingExtentsTx(tx, subvolId, fsTree, ino, curExts, fe.FileOffset, fe.FileOffset + fe.NumBytes);

                        var inode = GetInodeTx(fsTree, ino);
                        bool withCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;
                        ulong newAddr;
                        if (tx.Alloc.TryReserveExactRange(fe.DiskBytenr, fe.DiskNumBytes))
                        {
                            // Exact physical extent is free: adopt it in-place with zero data movement!
                            newAddr = fe.DiskBytenr;
                            tx.QueueDataRefAdd(newAddr, fe.DiskNumBytes, subvolId, ino, unchecked(fe.FileOffset - fe.Offset));
                            if (withCsum)
                                tx.QueueCsums(newAddr, rawSpan, (int)sectorSize);
                        }
                        else
                        {
                            // Physical address already occupied: allocate fresh COW extent copying the logged payload.
                            newAddr = tx.AllocDataExtent(rawSpan, subvolId, ino, unchecked(fe.FileOffset - fe.Offset), withCsum);
                        }

                        var replayedFe = fe.Clone();
                        replayedFe.Generation = tx.Gen;
                        replayedFe.DiskBytenr = newAddr;
                        fsTree.Put(it.Key, replayedFe.Marshal());
                        replayedItems++;
                    }
                    catch (BtrfsException)
                    {
                        // Skip unreadable logged extent.
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(rawBuf);
                    }
                }

                // Pass D: Reconcile NBytes and explicit holes for all touched inodes.
                foreach (ulong ino in touchedInodes)
                {
                    if (!fsTree.TryGet(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), out _))
                        continue;
                    var inode = GetInodeTx(fsTree, ino);
                    if (inode.IsRegular)
                    {
                        EnsureExplicitHolesIfNeededTx(tx, fsTree, ino, inode.Size);
                        inode.NBytes = ComputeInodeNBytesTx(fsTree, ino);
                        inode.TransId = tx.Gen;
                        fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
                    }
                }
            }

            // Step 3: Clear sb.LogRoot / sb.LogRootTransId / sb.LogRootLevel in the committed superblock!
            tx.ClearLogRoot = true;
        }, forceSync: true);

        return replayedItems;
    }
}
