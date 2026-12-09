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
        bool createDstIfMissing = true) =>
        CloneRangeAcrossSubvols(startSubvol, srcPath, startSubvol, dstPath, srcOffset, dstOffset, length, createDstIfMissing);

    public void CloneRangeAcrossSubvols(
        ulong srcStartSubvol,
        string srcPath,
        ulong dstStartSubvol,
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
            var src = ResolvePathTx(tx, srcStartSubvol, srcPath);
            if (src.Item.IsDir)
                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: cannot clone directory: {srcPath}");
            if (src.IsEmptySubvolStub)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: invalid clone source: {srcPath}");

            ulong dstSubvol;
            ulong dstIno;
            var (dstParent, dstName) = ResolveParentTx(tx, dstStartSubvol, dstPath);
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

        ulong maxSrcAvail = srcInode.Size - srcOffset;
        ulong effectiveLen = length == 0 ? maxSrcAvail : length;
        if (effectiveLen > maxSrcAvail)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: clone range exceeds source size {srcInode.Size}");
        if (effectiveLen > ulong.MaxValue - dstOffset)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs: clone destination offset + length overflows uint64");
        if (effectiveLen == 0)
            return;

        bool reachesEof = effectiveLen == maxSrcAvail;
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

        // reflink-tail safety: if cloning an unaligned EOF tail into the middle of an existing destination file
        // (dstInode.Size > dstOffset + effectiveLen), never overwrite destination bytes past dstOffset + effectiveLen!
        // Zero-copy share all whole aligned sectors, and copy the partial tail sector via RMW WriteInodeDataTx.
        ulong partialTailBytes = effectiveLen % sectorSize;
        bool preserveDstTail = partialTailBytes != 0 && dstInode.Size > dstOffset + effectiveLen;
        byte[]? tailPayload = null;
        ulong shareLenAligned;
        if (preserveDstTail)
        {
            shareLenAligned = effectiveLen - partialTailBytes;
            tailPayload = new byte[checked((int)partialTailBytes)];
            ReadInodeRangeIntoTx(tx, srcTree, srcIno, srcInode, srcOffset + shareLenAligned, tailPayload);
        }
        else
        {
            shareLenAligned = SpaceAllocator.AlignUp(effectiveLen, sectorSize);
        }

        if (shareLenAligned > 0)
        {
            ulong srcEndAligned = srcOffset + shareLenAligned;
            ulong dstEndAligned = dstOffset + shareLenAligned;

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
                    continue;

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
        }

        // Write any unaligned tail bytes via read-modify-write so destination trailing bytes stay intact!
        if (tailPayload is not null)
            WriteInodeDataTx(tx, dstSubvol, dstTree, dstIno, tailPayload, dstOffset + shareLenAligned, now);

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

    internal bool TryGetXattrByIno(ulong subvolId, ulong ino, string name, out byte[] value, bool isEmptySubvolStub = false)
    {
        value = [];
        if (isEmptySubvolStub || ino == BtrfsConstants.EmptySubvolDirObjectId || string.IsNullOrEmpty(name))
            return false;
        var snap = CurrentSnapshot();
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            return false;

        ulong hash = Checksums.NameHash(Encoding.UTF8.GetBytes(name));
        var key = new DiskKey(ino, BtrfsConstants.XattrItemKey, hash);
        if (!SearchSnap(snap, ri.Bytenr, key, out var item))
            return false;
        foreach (var di in DirItem.ParseAll(item.Span))
        {
            if (di.Name == name)
            {
                value = di.Data;
                return true;
            }
        }
        return false;
    }

    /// <summary>
    /// Atomically updates the Btrfs superblock <c>Label</c> across all superblock mirrors on all member devices
    /// without bumping <c>sb.Generation</c> (preserving <c>sb.Generation == ROOT_TREE.header.generation</c>, matching Linux <c>btrfs filesystem label</c>).
    /// </summary>
    public void SetVolumeLabel(string newLabel)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");

        string label = newLabel ?? string.Empty;
        byte[] lblBytes = Encoding.UTF8.GetBytes(label);
        if (lblBytes.Length >= 256)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs: volume label exceeds 255 UTF-8 bytes");

        ThrowIfStickyWriteError();
        lock (_commitLock)
        {
            // Drain any concurrent staged metadata or dirty writeback before updating superblock label under _metaLock
            // so a racing RunMetadataTx cannot overwrite the updated label on the next commit.
            while (true)
            {
                ThrowIfStickyWriteError();
                bool needDrain;
                lock (_metaLock)
                {
                    ThrowIfStickyWriteError();
                    needDrain = _stagedTx is not null || Volatile.Read(ref _hasDirtyData) != 0;
                    if (!needDrain)
                    {
                        var snap = _committedSnap;
                        var newSb = snap.Sb.Clone();
                        Array.Clear(newSb.Label);
                        Buffer.BlockCopy(lblBytes, 0, newSb.Label, 0, lblBytes.Length);

                        foreach (var member in Devices.Members)
                        {
                            var devSb = newSb.Clone();
                            if (snap.DevItems.TryGetValue(member.DevId, out var di))
                                devSb.DevItem = di.Clone();
                            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
                            {
                                if (sbOff + BtrfsConstants.SuperblockSize > member.Device.Size)
                                    continue;
                                byte[] rawSb = devSb.Marshal((ulong)sbOff);
                                member.Device.WriteAt(rawSb, sbOff);
                            }
                        }
                        Devices.SyncAll();

                        newSb.Bytenr = BtrfsConstants.SuperblockOffset0;
                        var nextSnap = new FsSnapshot
                        {
                            Sb = newSb,
                            ChunksMap = snap.ChunksMap,
                            ChunkTreeUuid = snap.ChunkTreeUuid,
                            ExtentRoot = snap.ExtentRoot,
                            DevRoot = snap.DevRoot,
                            CsumRoot = snap.CsumRoot,
                            FreeSpaceRoot = snap.FreeSpaceRoot,
                            HasFreeSpace = snap.HasFreeSpace,
                            BlockGroupRoot = snap.BlockGroupRoot,
                            HasBlockGroup = snap.HasBlockGroup,
                            UuidRoot = snap.UuidRoot,
                            HasUuidTree = snap.HasUuidTree,
                            QuotaRoot = snap.QuotaRoot,
                            HasQuotaTree = snap.HasQuotaTree,
                            HasSimpleQuota = snap.HasSimpleQuota,
                            RaidStripeRoot = snap.RaidStripeRoot,
                            HasRaidStripeTree = snap.HasRaidStripeTree,
                            ExtraRoots = snap.ExtraRoots,
                            DevItems = snap.DevItems,
                            Subvols = snap.Subvols,
                            SubvolLinks = snap.SubvolLinks,
                            DefaultSubvol = snap.DefaultSubvol,
                        };
                        _committedSnap = nextSnap;
                        _baseForNextTx = nextSnap;
                        Volatile.Write(ref _snapshot, nextSnap);
                        ulong minReaderGen = MinActiveReaderGeneration();
                        AdvanceSyncedSuperblockGenLocked(nextSnap.Sb.Generation, minReaderGen);
                        Volatile.Write(ref _needsDiskSync, 0);
                        _persistentAllocator?.ReleasePinnedForReaders(minReaderGen, maxFreedAtGen: Volatile.Read(ref _syncedSbGen));
                        FlushEligibleDiscardsLocked(minReaderGen);
                        return;
                    }
                }
                CommitStagedAndDirtyAlreadyLocked(syncToDisk: true);
            }
        }
    }

    /// <summary>
    /// Resolves a subvolume specification (numeric ID such as <c>256</c>, or path such as <c>@work</c> / <c>/sub1</c>)
    /// into its canonical mount root prefix and read-only status.
    /// </summary>
    public (ulong SubvolId, string MountPrefix, bool IsReadOnly) ResolveSubvolumeMountPrefix(string? subvolSpec)
    {
        if (string.IsNullOrWhiteSpace(subvolSpec))
            return (BtrfsConstants.FsTreeObjectId, "/", false);

        string spec = subvolSpec.Trim();
        if (spec == "/" || spec == "5")
            return (BtrfsConstants.FsTreeObjectId, "/", false);

        static string CanonicalMountPath(string p)
        {
            string trimmed = p.Replace('\\', '/').Trim('/');
            return trimmed.Length == 0 ? "/" : "/" + trimmed;
        }

        var subvols = ListSubvolumes();
        if (ulong.TryParse(spec, out ulong svId))
        {
            foreach (var byId in subvols)
            {
                if (byId.Id == svId)
                    return (byId.Id, CanonicalMountPath(byId.Path), byId.ReadOnly);
            }
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume ID {svId} not found");
        }

        string norm = CanonicalMountPath(spec);

        foreach (var sv in subvols)
        {
            string svNorm = CanonicalMountPath(sv.Path);
            if (string.Equals(svNorm, norm, StringComparison.Ordinal))
                return (sv.Id, svNorm, sv.ReadOnly);
        }
        foreach (var sv in subvols)
        {
            string svNorm = CanonicalMountPath(sv.Path);
            if (string.Equals(svNorm, norm, StringComparison.OrdinalIgnoreCase))
                return (sv.Id, svNorm, sv.ReadOnly);
        }

        throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume '{subvolSpec}' not found");
    }

    internal List<(string Name, byte[] Value)> ListXattrsWithValuesByIno(ulong subvolId, ulong ino, bool isEmptySubvolStub = false)
    {
        if (isEmptySubvolStub || ino == BtrfsConstants.EmptySubvolDirObjectId)
            return [];
        var snap = CurrentSnapshot();
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            return [];

        var list = new List<(string Name, byte[] Value)>();
        ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(ino, BtrfsConstants.XattrItemKey, 0),
            new DiskKey(ino, BtrfsConstants.XattrItemKey, ulong.MaxValue),
            item =>
            {
                foreach (var di in DirItem.ParseAll(item.Span))
                    list.Add((di.Name, di.Data));
                return true;
            });
        list.Sort((a, b) => string.CompareOrdinal(a.Name, b.Name));
        return list;
    }

    /// <summary>
    /// Zero-allocation fast-path summary of an inode's Windows DOS attributes (<c>user.DOSATTRIB</c>) and
    /// NTFS-compatible packed EA size (<c>sum(5 + nameLen + valueLen)</c> for <c>user.*</c> excluding <c>user.DOSATTRIB</c>).
    /// Allocates 0 bytes on ordinary files without xattrs.
    /// </summary>
    internal void ReadInodeXattrSummaryByIno(
        ulong subvolId,
        ulong ino,
        bool isEmptySubvolStub,
        out uint? dosAttrib,
        out uint eaSize)
    {
        dosAttrib = null;
        eaSize = 0;
        if (isEmptySubvolStub || ino == BtrfsConstants.EmptySubvolDirObjectId)
            return;

        var snap = CurrentSnapshot();
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            return;

        uint? foundDos = null;
        uint totalEa = 0;

        ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(ino, BtrfsConstants.XattrItemKey, 0),
            new DiskKey(ino, BtrfsConstants.XattrItemKey, ulong.MaxValue),
            item =>
            {
                ReadOnlySpan<byte> b = item.Span;
                int pos = 0;
                while (pos + BtrfsConstants.DirItemHdrSize <= b.Length)
                {
                    int dataLen = System.Buffers.Binary.BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(pos + 25, 2));
                    int nameLen = System.Buffers.Binary.BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(pos + 27, 2));
                    int nameStart = pos + BtrfsConstants.DirItemHdrSize;
                    int dataStart = nameStart + nameLen;
                    int nextPos = dataStart + dataLen;
                    if (nextPos > b.Length)
                        break;

                    ReadOnlySpan<byte> nameBytes = b.Slice(nameStart, nameLen);
                    ReadOnlySpan<byte> valBytes = b.Slice(dataStart, dataLen);

                    if (nameBytes.Length > 5 && nameBytes[..5].SequenceEqual("user."u8))
                    {
                        ReadOnlySpan<byte> suffix = nameBytes[5..];
                        if (AsciiEqualsIgnoreCase(suffix, "DOSATTRIB"u8))
                        {
                            if (WinFsp.WinFspAbi.TryParseDosAttrib(valBytes, out uint parsed))
                                foundDos = parsed;
                        }
                        else if (suffix.Length >= 4 && AsciiEqualsIgnoreCase(suffix[..4], "ads."u8))
                        {
                            // Hide user.ads.* alternate data streams from regular NT EA size calculation.
                        }
                        else if (suffix.Length <= 255 && valBytes.Length <= 65535)
                        {
                            totalEa += (uint)(5 + suffix.Length + valBytes.Length);
                        }
                    }

                    pos = nextPos;
                }
                return true;
            });

        dosAttrib = foundDos;
        eaSize = totalEa;
    }

    private static bool AsciiEqualsIgnoreCase(ReadOnlySpan<byte> a, ReadOnlySpan<byte> b)
    {
        if (a.Length != b.Length) return false;
        for (int i = 0; i < a.Length; i++)
        {
            byte ca = a[i];
            byte cb = b[i];
            if (ca == cb) continue;
            if (ca is >= (byte)'A' and <= (byte)'Z') ca |= 0x20;
            if (cb is >= (byte)'A' and <= (byte)'Z') cb |= 0x20;
            if (ca != cb) return false;
        }
        return true;
    }

    internal void ApplyXattrChangesByIno(ulong subvolId, ulong ino, IReadOnlyList<(string Name, byte[]? Value)> changes)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        if (changes.Count == 0)
            return;
        if (ino == BtrfsConstants.EmptySubvolDirObjectId)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify xattr on empty subvolume stub");

        RunMetadataTx(tx =>
        {
            var fsTree = tx.Tree(subvolId);
            ApplyXattrChangesTx(tx, fsTree, ino, changes);
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            var inode = GetInodeTx(fsTree, ino);
            inode.CTime = now;
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    internal void SetBasicAttributesAndDosAttribByIno(
        ulong subvolId,
        ulong ino,
        DateTime? atime,
        DateTime? mtime,
        DateTime? ctime,
        uint? newPerm,
        byte[]? setDosAttribBytes)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        if (ino == BtrfsConstants.EmptySubvolDirObjectId)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");

        RunMetadataTx(tx =>
        {
            var fsTree = tx.Tree(subvolId);
            if (setDosAttribBytes is not null)
                ApplyXattrChangesTx(tx, fsTree, ino, [("user.DOSATTRIB", setDosAttribBytes)]);

            var inode = GetInodeTx(fsTree, ino);
            if (atime.HasValue) inode.ATime = Timespec.FromDateTime(atime.Value);
            if (mtime.HasValue) inode.MTime = Timespec.FromDateTime(mtime.Value);
            inode.CTime = ctime.HasValue ? Timespec.FromDateTime(ctime.Value) : Timespec.FromDateTime(DateTime.UtcNow);
            if (newPerm.HasValue)
                inode.Mode = (inode.Mode & BtrfsConstants.ModeTypeMask) | (newPerm.Value & 0x0FFFu);
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
        InvalidateDirtyCachedBaseFi(subvolId, ino);
    }

    /// <summary>
    /// Pre-validates that each xattr entry fits within a single Btrfs leaf payload before beginning mutations.
    /// </summary>
    internal bool ValidateXattrChangesCapacity(IReadOnlyList<(string Name, byte[]? Value)> changes)
    {
        int maxItemBytes = (int)CurrentSnapshot().Sb.NodeSize - BtrfsConstants.HeaderSize - BtrfsConstants.ItemSize;
        foreach (var (name, val) in changes)
        {
            if (val is null) continue;
            int rawLen = BtrfsConstants.DirItemHdrSize + Encoding.UTF8.GetByteCount(name) + val.Length;
            if (rawLen > maxItemBytes)
                return false;
        }
        return true;
    }

    /// <summary>
    /// Atomically creates a file, directory, or symlink together with its initial xattrs (EA, user.DOSATTRIB,
    /// security.NTACL) in a SINGLE transaction so any xattr/ACL/space failure leaves ZERO partial entry behind
    /// (winfsp-compound-mutations &amp; WFS-05).
    /// </summary>
    internal BtrfsFileInfo CreateEntryWithXattrsAtomicInSubvol(
        ulong subvolId,
        string path,
        uint mode,
        bool isDir,
        string? symlinkTarget,
        IReadOnlyList<(string Name, byte[]? Value)>? xattrChanges) =>
        CreateEntryWithXattrsAtomicInSubvol(subvolId, path, mode, isDir, symlinkTarget, xattrChanges, out _);

    internal BtrfsFileInfo CreateEntryWithXattrsAtomicInSubvol(
        ulong subvolId,
        string path,
        uint mode,
        bool isDir,
        string? symlinkTarget,
        IReadOnlyList<(string Name, byte[]? Value)>? xattrChanges,
        out DirMutationStamp parentMutation)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");

        byte[]? symlinkBytes = null;
        if (symlinkTarget is not null)
        {
            symlinkBytes = Encoding.UTF8.GetBytes(symlinkTarget);
            if ((ulong)symlinkBytes.Length >= CurrentSnapshot().Sb.SectorSize)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: symlink target too long ({symlinkBytes.Length} bytes)");
        }

        BtrfsFileInfo created = default;
        DirMutationStamp localMut = default;
        RunMetadataTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, subvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            if (TryLookupInDirTx(fsTree, parent.Ino, name, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {path}");

            ulong prevParentSeq = GetInodeTx(fsTree, parent.Ino).Sequence;
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            ulong ino;
            InodeItem inode;
            if (symlinkBytes is not null)
            {
                (ino, inode) = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, BtrfsConstants.ModeSymlink | 0x1FF, BtrfsConstants.FtSymlink, now);
                var fe = new FileExtent
                {
                    FileOffset = 0,
                    Generation = tx.Gen,
                    RamBytes = (ulong)symlinkBytes.Length,
                    Compression = BtrfsConstants.CompressNone,
                    Type = BtrfsConstants.FileExtentInline,
                    InlineData = symlinkBytes,
                };
                fsTree.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), fe.Marshal());
                inode.Size = (ulong)symlinkBytes.Length;
                inode.NBytes = (ulong)symlinkBytes.Length;
                fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
            }
            else if (isDir)
            {
                uint effMode = mode == 0 ? DefaultDirMode : (BtrfsConstants.ModeDir | (mode & 0x0FFF));
                (ino, inode) = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, effMode, BtrfsConstants.FtDir, now);
            }
            else
            {
                uint effMode = mode == 0 ? DefaultFileMode : (BtrfsConstants.ModeReg | (mode & 0x0FFF));
                (ino, inode) = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, effMode, BtrfsConstants.FtRegFile, now);
            }

            if (xattrChanges is { Count: > 0 })
                ApplyXattrChangesTx(tx, fsTree, ino, xattrChanges);

            localMut = new DirMutationStamp(parent.SubvolId, parent.Ino, prevParentSeq, DirStamp.FromInode(GetInodeTx(fsTree, parent.Ino)));
            created = FileInfoFromInode(parent.SubvolId, ino, name, inode);
        });
        parentMutation = localMut;
        return created;
    }

    /// <summary>
    /// Atomically replaces EAs/DOSATTRIB/permissions and truncates a regular file to 0 in a SINGLE transaction
    /// so an EA overflow or disk-full error NEVER truncates the existing file contents (winfsp-compound-mutations).
    /// </summary>
    internal BtrfsFileInfo OverwriteFileWithXattrsAtomicByIno(
        ulong subvolId,
        ulong ino,
        string name,
        uint? newPerm,
        IReadOnlyList<(string Name, byte[]? Value)>? xattrChanges)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        if (ino == BtrfsConstants.EmptySubvolDirObjectId)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot overwrite empty subvolume stub");

        Flush();
        BtrfsFileInfo result = default;
        RunTx(tx =>
        {
            var fsTree = tx.Tree(subvolId);
            var inode = GetInodeTx(fsTree, ino);
            if (inode.IsDir)
                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: inode {ino} is a directory");
            if ((inode.Flags & BtrfsConstants.InodeRoVerity) != 0)
                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: inode {ino} is protected by fs-verity (read-only)");

            // Apply and validate ALL xattr changes FIRST before discarding or truncating file data!
            if (xattrChanges is { Count: > 0 })
                ApplyXattrChangesTx(tx, fsTree, ino, xattrChanges);

            var now = Timespec.FromDateTime(DateTime.UtcNow);
            TruncateInodeTx(tx, subvolId, fsTree, ino, 0, now);

            inode = GetInodeTx(fsTree, ino);
            if (newPerm.HasValue)
            {
                inode.Mode = (inode.Mode & BtrfsConstants.ModeTypeMask) | (newPerm.Value & 0x0FFFu);
                inode.CTime = now;
                inode.TransId = tx.Gen;
                inode.Sequence++;
                fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
            }
            result = FileInfoFromInode(subvolId, ino, name, inode);
        }, forceSync: Options.SyncMode);

        DiscardDirtyFileIfPresent(subvolId, ino);
        return result;
    }

    /// <summary>
    /// Atomically replaces an empty file, empty directory, or existing symlink with a POSIX symlink in a SINGLE
    /// transaction (refusing non-empty files and non-empty directories per MS-FSA / WFS-03 / winfsp-compound-mutations).
    /// </summary>
    internal BtrfsFileInfo ReplaceEntryWithSymlinkAtomic(
        string path,
        string posixTarget,
        IReadOnlyList<(string Name, byte[]? Value)>? preservedXattrs) =>
        ReplaceEntryWithSymlinkAtomic(path, posixTarget, preservedXattrs, out _);

    internal BtrfsFileInfo ReplaceEntryWithSymlinkAtomic(
        string path,
        string posixTarget,
        IReadOnlyList<(string Name, byte[]? Value)>? preservedXattrs,
        out DirMutationStamp parentMutation)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        byte[] targetBytes = Encoding.UTF8.GetBytes(posixTarget);
        if ((ulong)targetBytes.Length >= CurrentSnapshot().Sb.SectorSize)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: symlink target too long ({targetBytes.Length} bytes)");

        Flush();
        BtrfsFileInfo newFi = default;
        DirMutationStamp localMut = default;
        RunTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, DefaultSubvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            if (!TryLookupInDirTx(fsTree, parent.Ino, name, out var di))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {path}");
            if (di.Location.Type == BtrfsConstants.RootItemKey)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: cannot convert subvolume to symlink");

            ulong oldIno = di.Location.ObjectId;
            var oldInode = GetInodeTx(fsTree, oldIno);
            if (oldInode.IsRegular && oldInode.Size > 0)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: cannot set symlink reparse point on non-empty file '{path}' (size={oldInode.Size})");

            ulong prevParentSeq = GetInodeTx(fsTree, parent.Ino).Sequence;
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            UnlinkInDirTx(tx, parent.SubvolId, fsTree, parent.Ino, name, now);

            var (ino, inode) = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, BtrfsConstants.ModeSymlink | 0x1FF, BtrfsConstants.FtSymlink, now);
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
            inode.Size = (ulong)targetBytes.Length;
            inode.NBytes = (ulong)targetBytes.Length;
            fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());

            if (preservedXattrs is { Count: > 0 })
                ApplyXattrChangesTx(tx, fsTree, ino, preservedXattrs);

            localMut = new DirMutationStamp(parent.SubvolId, parent.Ino, prevParentSeq, DirStamp.FromInode(GetInodeTx(fsTree, parent.Ino)));
            newFi = FileInfoFromInode(parent.SubvolId, ino, name, inode);
        }, forceSync: Options.SyncMode);
        parentMutation = localMut;
        return newFi;
    }

    /// <summary>
    /// Atomically replaces a symlink with an empty regular file or empty directory in a SINGLE transaction.
    /// </summary>
    internal BtrfsFileInfo ReplaceSymlinkWithEmptyEntryAtomic(string path, bool asDir) =>
        ReplaceSymlinkWithEmptyEntryAtomic(path, asDir, out _);

    internal BtrfsFileInfo ReplaceSymlinkWithEmptyEntryAtomic(string path, bool asDir, out DirMutationStamp parentMutation)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        Flush();
        BtrfsFileInfo newFi = default;
        DirMutationStamp localMut = default;
        RunTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, DefaultSubvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            if (!TryLookupInDirTx(fsTree, parent.Ino, name, out var di))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {path}");
            var oldInode = GetInodeTx(fsTree, di.Location.ObjectId);
            if (!oldInode.IsSymlink)
                throw new BtrfsException(BtrfsErrorKind.NotSymlink, $"btrfs: not a symlink: {path}");

            ulong prevParentSeq = GetInodeTx(fsTree, parent.Ino).Sequence;
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            UnlinkInDirTx(tx, parent.SubvolId, fsTree, parent.Ino, name, now);
            uint mode = asDir ? DefaultDirMode : DefaultFileMode;
            byte ftype = asDir ? BtrfsConstants.FtDir : BtrfsConstants.FtRegFile;
            var (ino, inode) = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, mode, ftype, now);
            localMut = new DirMutationStamp(parent.SubvolId, parent.Ino, prevParentSeq, DirStamp.FromInode(GetInodeTx(fsTree, parent.Ino)));
            newFi = FileInfoFromInode(parent.SubvolId, ino, name, inode);
        }, forceSync: Options.SyncMode);
        parentMutation = localMut;
        return newFi;
    }

    /// <summary>
    /// Unlinks a directory entry; if it is the last link and <paramref name="keepOrphanIfLastLink"/> is true
    /// (open handles still reference the inode under POSIX unlink semantics), sets NLink=0 and records a standard
    /// Btrfs ORPHAN_ITEM(48) while preserving the inode/extents/dirty data until <see cref="ReapOrphanInodeByIno"/>
    /// is invoked on final Close (winfsp-unlink-lifetime).
    /// </summary>
    internal void UnlinkEntryKeepingOrphanIfLastLink(
        string path,
        bool keepOrphanIfLastLink,
        out ulong unlinkedSubvol,
        out ulong unlinkedIno,
        out bool becameOrphan) =>
        UnlinkEntryKeepingOrphanIfLastLink(path, keepOrphanIfLastLink, out unlinkedSubvol, out unlinkedIno, out becameOrphan, out _, out _);

    internal void UnlinkEntryKeepingOrphanIfLastLink(
        string path,
        bool keepOrphanIfLastLink,
        out ulong unlinkedSubvol,
        out ulong unlinkedIno,
        out bool becameOrphan,
        out DirMutationStamp parentMutation,
        out string unlinkedName)
    {
        ulong outSv = 0, outIno = 0;
        bool outOrphan = false;
        DirMutationStamp localMut = default;
        string localName = string.Empty;

        RunMetadataTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, DefaultSubvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            if (!TryLookupInDirTx(fsTree, parent.Ino, name, out var di))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {path}");
            if (di.Location.Type == BtrfsConstants.RootItemKey)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs: cannot remove subvolume via Remove");

            ulong childIno = di.Location.ObjectId;
            var childInode = GetInodeTx(fsTree, childIno);
            if (childInode.IsDir)
            {
                bool hasChild = false;
                fsTree.ScanRange(
                    new DiskKey(childIno, BtrfsConstants.DirIndexKey, 0),
                    new DiskKey(childIno, BtrfsConstants.DirIndexKey, ulong.MaxValue),
                    _ => { hasChild = true; return false; });
                if (hasChild)
                    throw new BtrfsException(BtrfsErrorKind.NotEmpty, $"btrfs: directory not empty: {name}");
            }

            ulong prevParentSeq = GetInodeTx(fsTree, parent.Ino).Sequence;
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            outSv = parent.SubvolId;
            outIno = childIno;
            localName = name;

            if (childInode.NLink > 1 || !keepOrphanIfLastLink)
            {
                UnlinkInDirTx(tx, parent.SubvolId, fsTree, parent.Ino, name, now);
                outOrphan = false;
                localMut = new DirMutationStamp(parent.SubvolId, parent.Ino, prevParentSeq, DirStamp.FromInode(GetInodeTx(fsTree, parent.Ino)));
                return;
            }

            // Last link removed while other handles remain open: detach directory entry ONLY,
            // set NLink = 0, add Btrfs ORPHAN_ITEM(48), and keep inode/extents/dirty data alive until final Close!
            DetachDirEntryTx(tx, fsTree, parent.Ino, name, now);
            childInode.NLink = 0;
            childInode.CTime = now;
            childInode.TransId = tx.Gen;
            childInode.Sequence++;
            fsTree.Put(new DiskKey(childIno, BtrfsConstants.InodeItemKey, 0), childInode.Marshal());
            fsTree.Put(new DiskKey(BtrfsConstants.OrphanObjectId, BtrfsConstants.OrphanItemKey, childIno), []);
            outOrphan = true;
            localMut = new DirMutationStamp(parent.SubvolId, parent.Ino, prevParentSeq, DirStamp.FromInode(GetInodeTx(fsTree, parent.Ino)));
        });

        unlinkedSubvol = outSv;
        unlinkedIno = outIno;
        becameOrphan = outOrphan;
        parentMutation = localMut;
        unlinkedName = localName;
    }

    /// <summary>
    /// Finalizes deletion of an orphaned inode (NLink == 0) once its last open handle closes.
    /// </summary>
    internal void ReapOrphanInodeByIno(ulong subvolId, ulong ino)
    {
        if (ReadOnly || ino == BtrfsConstants.EmptySubvolDirObjectId)
            return;

        DiscardDirtyFileIfPresent(subvolId, ino);
        RunMetadataTx(tx =>
        {
            var fsTree = tx.Tree(subvolId);
            fsTree.Delete(new DiskKey(BtrfsConstants.OrphanObjectId, BtrfsConstants.OrphanItemKey, ino));

            if (!fsTree.TryGet(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), out var inoItem))
                return;
            var inode = InodeItem.Parse(inoItem.Span);
            if (inode.NLink > 0)
                return; // Safety guard: never reap an inode that still has directory links.

            var toDelete = new List<DiskKey>();
            fsTree.ScanRange(
                new DiskKey(ino, 0, 0),
                new DiskKey(ino, byte.MaxValue, ulong.MaxValue),
                item =>
                {
                    toDelete.Add(item.Key);
                    if (item.Key.Type == BtrfsConstants.ExtentDataKey)
                    {
                        var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                        if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                            tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolId, ino, fe.FileOffset - fe.Offset);
                    }
                    return true;
                });
            foreach (var k in toDelete)
                fsTree.Delete(k);
        });
    }

    private static void ApplyXattrChangesTx(
        BtrfsTransaction tx,
        CowTree fsTree,
        ulong ino,
        IReadOnlyList<(string Name, byte[]? Value)> changes)
    {
        int maxItemBytes = (int)tx.BaseSnap.Sb.NodeSize - BtrfsConstants.HeaderSize - BtrfsConstants.ItemSize;
        foreach (var (name, val) in changes)
        {
            if (string.IsNullOrEmpty(name))
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs: xattr name cannot be empty");

            byte[] nameBytes = Encoding.UTF8.GetBytes(name);
            ulong hash = Checksums.NameHash(nameBytes);
            var key = new DiskKey(ino, BtrfsConstants.XattrItemKey, hash);
            List<DirItem> dis = fsTree.TryGet(key, out var existing) ? DirItem.ParseAll(existing.Span) : [];

            if (val is null)
            {
                bool removed = false;
                var rem = new List<DirItem>(dis.Count);
                foreach (var d in dis)
                {
                    if (d.Name == name && !removed) removed = true;
                    else rem.Add(d);
                }
                if (removed)
                {
                    if (rem.Count == 0) fsTree.Delete(key);
                    else fsTree.Put(key, DirItem.MarshalAll(rem));
                }
            }
            else
            {
                var newEntry = new DirItem
                {
                    Location = default,
                    TransId = tx.Gen,
                    Type = BtrfsConstants.FtXattr,
                    Name = name,
                    Data = val,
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
                if (raw.Length > maxItemBytes)
                    throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: xattr payload ({raw.Length} bytes) exceeds leaf limit ({maxItemBytes})");
                fsTree.Put(key, raw);
            }
        }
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

    public void ApplyChattrSpec(string path, string spec) =>
        ApplyChattrSpecInSubvol(DefaultSubvolId, path, spec);

    public void ApplyChattrSpecInSubvol(ulong startSubvol, string path, string spec)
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

        ChattrInSubvol(startSubvol, path, setMask, clearMask);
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

    // --- Dirty Log Tree (sb.LogRoot != 0) Safe Validation, Replay & Cleanup ---

    /// <summary>
    /// Validates that <c>sb.LogRoot</c> and all referenced subvolume log trees are readable and checksum-valid.
    /// Returns false with <paramref name="error"/> if the log tree is corrupt or unreplayable so Open() can
    /// degrade safely to read-only mode instead of corrupting or blindly discarding crash metadata.
    /// </summary>
    internal bool TryValidateDirtyLogTree(FsSnapshot snap, out string? error)
    {
        ulong logRootBytenr = snap.Sb.LogRoot;
        if (logRootBytenr == 0)
        {
            error = null;
            return true;
        }
        try
        {
            var subvolLogs = new List<(ulong SubvolId, RootItem LogRi)>();
            ScanRangeSnap(
                snap,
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

            foreach (var (_, logRi) in subvolLogs)
            {
                if (logRi.Bytenr == 0)
                    continue;
                ScanRangeSnap(
                    snap,
                    logRi.Bytenr,
                    new DiskKey(0, 0, 0),
                    new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                    _ => true);
            }

            error = null;
            return true;
        }
        catch (Exception ex)
        {
            error = ex.Message;
            return false;
        }
    }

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

            // Step 1: Collect subvolume log roots from log_root tree (fail on unreadable/corrupt log root).
            var subvolLogs = new List<(ulong SubvolId, RootItem LogRi)>();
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

            // Step 2: Replay valid per-subvolume log trees into committed FS trees.
            foreach (var (subvolId, logRi) in subvolLogs)
            {
                if (!tx.BaseSnap.Subvols.TryGetValue(subvolId, out var svRi) ||
                    (svRi.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
                {
                    continue;
                }

                var logItems = new List<LeafItem>();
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

                // LOG-REPLAY-TRUNCATED: fail-closed if any logged item type requires full Linux dir-log/delete semantics
                // rather than silently dropping items and clearing sb.LogRoot!
                foreach (var it in logItems)
                {
                    switch (it.Key.Type)
                    {
                        case BtrfsConstants.InodeItemKey:
                        case BtrfsConstants.InodeRefKey:
                        case BtrfsConstants.InodeExtRefKey:
                        case BtrfsConstants.DirItemKey:
                        case BtrfsConstants.DirIndexKey:
                        case BtrfsConstants.XattrItemKey:
                        case BtrfsConstants.ExtentDataKey:
                            break;
                        default:
                            throw new BtrfsException(
                                BtrfsErrorKind.Unsupported,
                                $"btrfs: log_root contains unsupported log item type {it.Key.Type} (obj={it.Key.ObjectId}); preserving log_root intact");
                    }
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
