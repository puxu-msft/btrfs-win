using System.Buffers;
using System.Text;

namespace BtrfsWin.Core.Btrfs;

public sealed partial class BtrfsFileSystem
{
    private const uint DefaultFileMode = BtrfsConstants.ModeReg | 0x1A4; // 0644
    private const uint DefaultDirMode = BtrfsConstants.ModeDir | 0x1ED;  // 0755

    private ulong MaxInlineSizeFor(FsSnapshot snap) => Math.Min((ulong)snap.Sb.SectorSize - 1, 2048UL);

    private SpaceAllocator GetOrCreateAllocatorLocked(FsSnapshot snap)
    {
        return _persistentAllocator ??= SpaceAllocator.Create(this, snap);
    }

    private void RunTx(Action<BtrfsTransaction> body, bool? forceSync = null)
    {
        ThrowIfStickyWriteError();
        lock (_commitLock)
        {
            ThrowIfStickyWriteError();
            RunTxAlreadyLocked(body, forceSync ?? Options.SyncMode);
        }
    }

    /// <summary>
    /// Runs a pure FS-tree metadata mutation (CreateFile/Mkdir/Remove/Rename/Symlink/Link/Xattr/Chmod/SetTimes).
    /// In SyncMode commits immediately; in Writeback mode coalesces into a staged COW transaction with
    /// per-operation savepoints so a failing op never discards previously confirmed operations in the batch.
    /// </summary>
    private void RunMetadataTx(Action<BtrfsTransaction> body)
    {
        ThrowIfStickyWriteError();
        if (Options.SyncMode)
        {
            RunTx(body, forceSync: true);
            return;
        }
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");

        lock (_commitLock)
        {
            ThrowIfStickyWriteError();
            if (_stagedTx is null)
            {
                var alloc = GetOrCreateAllocatorLocked(_committedSnap);
                _stagedTx = new BtrfsTransaction(this, _committedSnap, alloc);
                _stagedClones = new Dictionary<ulong, TreeNode>(16);
                _stagedOps = 0;
            }

            // Capture complete per-operation savepoint so any mid-op failure rolls back ONLY this operation!
            var sp = _stagedTx.CreateSavepoint();
            _stagedTx.LastOpTouchedNodes.Clear();
            try
            {
                body(_stagedTx);
            }
            catch
            {
                _stagedTx.RestoreSavepoint(sp);
                throw;
            }

            // Refresh immutable clones ONLY for nodes touched in this op, and drop freed nodes.
            var clones = _stagedClones!;
            foreach (ulong b in _stagedTx.LastOpTouchedNodes)
            {
                if (_stagedTx.DirtyNodes.TryGetValue(b, out var live))
                    clones[b] = live.Clone();
            }
            if (clones.Count > _stagedTx.DirtyNodes.Count)
            {
                foreach (ulong k in clones.Keys.ToArray())
                {
                    if (!_stagedTx.DirtyNodes.ContainsKey(k))
                        clones.Remove(k);
                }
            }

            var stagedSubvols = new Dictionary<ulong, RootItem>(_committedSnap.Subvols);
            foreach (var (owner, ct) in _stagedTx.Trees)
            {
                if (!ct.Dirty || !stagedSubvols.TryGetValue(owner, out var baseRi))
                    continue;
                stagedSubvols[owner] = new RootItem
                {
                    Inode = baseRi.Inode,
                    Generation = _stagedTx.Gen,
                    RootDirId = baseRi.RootDirId,
                    Bytenr = ct.Root,
                    ByteLimit = baseRi.ByteLimit,
                    BytesUsed = ct.BytesUsed,
                    LastSnapshot = baseRi.LastSnapshot,
                    Flags = baseRi.Flags,
                    Refs = baseRi.Refs,
                    DropProgress = baseRi.DropProgress,
                    DropLevel = baseRi.DropLevel,
                    Level = ct.Level,
                    IsV2 = baseRi.IsV2,
                    GenerationV2 = _stagedTx.Gen,
                    Uuid = baseRi.Uuid,
                    ParentUuid = baseRi.ParentUuid,
                    ReceivedUuid = baseRi.ReceivedUuid,
                    CTransId = _stagedTx.Gen,
                    OTransId = baseRi.OTransId,
                    STransId = baseRi.STransId,
                    RTransId = baseRi.RTransId,
                    CTime = baseRi.CTime,
                    OTime = baseRi.OTime,
                    STime = baseRi.STime,
                    RTime = baseRi.RTime,
                    Reserved = baseRi.Reserved,
                };
            }

            var stagedSnap = new FsSnapshot
            {
                Sb = _committedSnap.Sb,
                ChunksMap = _stagedTx.ActiveChunks,
                ChunkTreeUuid = _committedSnap.ChunkTreeUuid,
                ExtentRoot = _committedSnap.ExtentRoot,
                DevRoot = _committedSnap.DevRoot,
                CsumRoot = _committedSnap.CsumRoot,
                FreeSpaceRoot = _committedSnap.FreeSpaceRoot,
                HasFreeSpace = _committedSnap.HasFreeSpace,
                BlockGroupRoot = _committedSnap.BlockGroupRoot,
                HasBlockGroup = _committedSnap.HasBlockGroup,
                UuidRoot = _committedSnap.UuidRoot,
                HasUuidTree = _committedSnap.HasUuidTree,
                QuotaRoot = _committedSnap.QuotaRoot,
                HasQuotaTree = _committedSnap.HasQuotaTree,
                HasSimpleQuota = _committedSnap.HasSimpleQuota,
                RaidStripeRoot = _committedSnap.RaidStripeRoot,
                HasRaidStripeTree = _committedSnap.HasRaidStripeTree,
                ExtraRoots = _committedSnap.ExtraRoots,
                DevItems = _committedSnap.DevItems,
                Subvols = stagedSubvols,
                SubvolLinks = _committedSnap.SubvolLinks,
                DefaultSubvol = _committedSnap.DefaultSubvol,
                StagedNodes = new Dictionary<ulong, TreeNode>(clones),
            };

            Volatile.Write(ref _snapshot, stagedSnap);
            Volatile.Write(ref _hasStagedTx, 1);
            _stagedOps++;

            // Bound memory for massive bulk creates by committing staged metadata periodically (always with full COW barriers).
            if (_stagedOps >= 512 || _stagedTx.DirtyNodes.Count >= 64 || _stagedTx.DelayedRefs.Count >= 256)
                CommitStagedAndDirtyAlreadyLocked(syncToDisk: true);
        }
    }

    private void CommitStagedAndDirtyAlreadyLocked(bool syncToDisk)
    {
        ThrowIfStickyWriteError();

        List<DirtyFileState>? batch = null;
        lock (_wbLock)
        {
            if (_dirtyFiles.Count > 0)
            {
                batch = new List<DirtyFileState>(_dirtyFiles.Values);
                _flushingFiles = new Dictionary<InodeKey, DirtyFileState>(_dirtyFiles);
                _dirtyFiles.Clear();
                _totalDirtyBytes = 0;
            }
        }

        if (batch is null && _stagedTx is null)
        {
            ulong minReaderGen = MinActiveReaderGeneration();
            _persistentAllocator?.ReleasePinnedForReaders(minReaderGen);
            FlushEligibleDiscardsLocked(minReaderGen);
            if (syncToDisk && Volatile.Read(ref _needsDiskSync) != 0)
            {
                Devices.SyncAll();
                Volatile.Write(ref _needsDiskSync, 0);
            }
            return;
        }

        bool committed = false;
        BtrfsTransaction? tx = null;
        TxSavepoint? preBatchSp = null;
        bool hadStaged = _stagedTx is not null;
        try
        {
            tx = _stagedTx ?? new BtrfsTransaction(this, _committedSnap, GetOrCreateAllocatorLocked(_committedSnap));
            if (hadStaged)
                preBatchSp = tx.CreateSavepoint();
            if (batch is not null)
                ApplyDirtyBatchTx(tx, batch);
            var nextSnap = tx.Commit(syncToDisk: true);

            _stagedTx = null;
            _stagedClones = null;
            _stagedOps = 0;
            Volatile.Write(ref _hasStagedTx, 0);
            _committedSnap = nextSnap;
            Volatile.Write(ref _snapshot, nextSnap);
            Volatile.Write(ref _needsDiskSync, 0);
            committed = true;
        }
        catch (Exception ex)
        {
            bool indeterminate = tx is not null && tx.SuperblockPublishStarted;
            if (indeterminate)
            {
                // WB-SB-PARTIAL: superblock publish already started; freeze RW to prevent allocating over high-gen blocks!
                Volatile.Write(ref _commitIndeterminate, 1);
                RecordStickyWriteError(ex);
                _stagedTx = null;
                _stagedClones = null;
                _stagedOps = 0;
                Volatile.Write(ref _hasStagedTx, 0);
                _persistentAllocator = null;
                ForceReadOnly($"commit indeterminate after superblock publish began: {ex.Message}");
            }
            else
            {
                // Pre-publish failure: preserve already-confirmed staged metadata AND dirty file buffers intact!
                RecordStickyWriteError(ex);
                if (hadStaged && tx is not null && preBatchSp is not null)
                {
                    tx.RestoreSavepoint(preBatchSp);
                }
                else
                {
                    _stagedTx = null;
                    _stagedClones = null;
                    _stagedOps = 0;
                    Volatile.Write(ref _hasStagedTx, 0);
                    Volatile.Write(ref _snapshot, _committedSnap);
                    _persistentAllocator = null;
                }
            }

            if (batch is not null)
            {
                lock (_wbLock)
                {
                    foreach (var df in batch)
                    {
                        if (!_dirtyFiles.ContainsKey(df.Key))
                        {
                            _dirtyFiles[df.Key] = df;
                            _totalDirtyBytes += df.DirtyBytes;
                        }
                        else
                        {
                            df.Dispose();
                        }
                    }
                    _flushingFiles = null;
                    if (_dirtyFiles.Count > 0)
                        Volatile.Write(ref _hasDirtyData, 1);
                }
            }
            throw;
        }
        finally
        {
            if (committed && batch is not null)
            {
                lock (_wbLock)
                {
                    _flushingFiles = null;
                    if (_dirtyFiles.Count == 0)
                        Volatile.Write(ref _hasDirtyData, 0);
                }
                foreach (var df in batch)
                    df.Dispose();
            }
        }
    }

    private void RunTxAlreadyLocked(Action<BtrfsTransaction> body, bool syncToDisk)
    {
        ThrowIfStickyWriteError();
        if (_stagedTx is not null)
            CommitStagedAndDirtyAlreadyLocked(syncToDisk: true);

        var baseSnap = _committedSnap;
        var alloc = GetOrCreateAllocatorLocked(baseSnap);
        var tx = new BtrfsTransaction(this, baseSnap, alloc);
        try
        {
            body(tx);
            var nextSnap = tx.Commit(syncToDisk: true);
            _committedSnap = nextSnap;
            Volatile.Write(ref _snapshot, nextSnap);
            Volatile.Write(ref _needsDiskSync, 0);
        }
        catch (Exception ex)
        {
            if (tx.SuperblockPublishStarted)
            {
                Volatile.Write(ref _commitIndeterminate, 1);
                RecordStickyWriteError(ex);
                _persistentAllocator = null;
                ForceReadOnly($"commit indeterminate after superblock publish began: {ex.Message}");
            }
            else
            {
                // Discard mutated allocator state on rollback so the next transaction rebuilds cleanly from disk.
                _persistentAllocator = null;
            }
            throw;
        }
    }

    /// <summary>
    /// Atomically commits all staged metadata operations and buffered writeback dirty files in one COW transaction
    /// and syncs the underlying device. Propagates any sticky async writeback failure loudly.
    /// </summary>
    public void Flush()
    {
        ThrowIfStickyWriteError();
        if (ReadOnly)
            return;

        lock (_commitLock)
        {
            ThrowIfStickyWriteError();
            CommitStagedAndDirtyAlreadyLocked(syncToDisk: true);
        }
    }

    private void DiscardDirtyFileIfPresent(ulong subvolId, ulong ino)
    {
        if (Volatile.Read(ref _hasDirtyData) == 0)
            return;
        var key = new InodeKey(subvolId, ino);
        DirtyFileState? removed = null;
        lock (_wbLock)
        {
            if (_dirtyFiles.Remove(key, out removed))
            {
                _totalDirtyBytes -= removed.DirtyBytes;
                if (_dirtyFiles.Count == 0 && _flushingFiles is null)
                    Volatile.Write(ref _hasDirtyData, 0);
            }
        }
        removed?.Dispose();
    }

    public void CreateFile(string path, uint mode = 0) => _ = CreateFileAndStatInSubvol(DefaultSubvolId, path, mode);

    public void CreateFileInSubvol(ulong subvolId, string path, uint mode = 0) => _ = CreateFileAndStatInSubvol(subvolId, path, mode);

    public BtrfsFileInfo CreateFileAndStat(string path, uint mode = 0) => CreateFileAndStatInSubvol(DefaultSubvolId, path, mode);

    public BtrfsFileInfo CreateFileAndStatInSubvol(ulong subvolId, string path, uint mode = 0)
    {
        uint effectiveMode = mode == 0 ? DefaultFileMode : (BtrfsConstants.ModeReg | (mode & 0x0FFF));
        BtrfsFileInfo created = default;
        RunMetadataTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, subvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            if (TryLookupInDirTx(fsTree, parent.Ino, name, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {path}");
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            var (ino, inode) = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, effectiveMode, BtrfsConstants.FtRegFile, now);
            created = FileInfoFromInode(parent.SubvolId, ino, name, inode);
        });
        return created;
    }

    public void WriteFile(string path, ReadOnlySpan<byte> data, uint mode = 0, byte? compression = null, bool noCow = false) =>
        WriteFileInSubvol(DefaultSubvolId, path, data, mode, compression, noCow);

    public void WriteFileInSubvol(ulong subvolId, string path, ReadOnlySpan<byte> data, uint mode = 0, byte? compression = null, bool noCow = false)
    {
        byte[] copy = data.ToArray();
        uint effectiveMode = mode == 0 ? DefaultFileMode : (BtrfsConstants.ModeReg | (mode & 0x0FFF));
        byte effectiveComp = noCow ? BtrfsConstants.CompressNone : (compression ?? Options.Compression);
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
                var existingInode = GetInodeTx(fsTree, ino);
                if ((existingInode.Flags & BtrfsConstants.InodeRoVerity) != 0)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: file is protected by fs-verity (read-only): {path}");
                DiscardDirtyFileIfPresent(parent.SubvolId, ino);
                TruncateInodeTx(tx, parent.SubvolId, fsTree, ino, 0, now);
                if (noCow)
                {
                    var curInode = GetInodeTx(fsTree, ino);
                    curInode.Flags |= BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum;
                    fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), curInode.Marshal());
                }
            }
            else
            {
                ulong extraFlags = noCow ? (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum) : 0;
                (ino, _) = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, effectiveMode, BtrfsConstants.FtRegFile, now, extraFlags);
            }
            if (copy.Length > 0)
                WriteInodeDataTx(tx, parent.SubvolId, fsTree, ino, copy, 0, now, effectiveComp);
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
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");

        var snap = CurrentSnapshot();
        var r = ResolvePathSnap(snap, subvolId, path);
        if (r.Item.IsDir)
            throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {path}");
        return WriteAtByIno(r.SubvolId, r.Ino, data, offset);
    }

    /// <summary>
    /// Fast inode-direct WriteAt: in Writeback mode (default) buffers directly from caller Span into pooled
    /// coalesced DirtyFileState segments (zero disk I/O until Flush/threshold/timer); in SyncMode commits immediately.
    /// </summary>
    public int WriteAtByIno(ulong subvolId, ulong ino, ReadOnlySpan<byte> data, long offset)
    {
        if (offset < 0)
            throw new ArgumentOutOfRangeException(nameof(offset), $"btrfs: negative write offset {offset}");
        if (data.Length == 0)
            return 0;
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");

        if (Options.SyncMode)
        {
            byte[] copy = data.ToArray();
            RunTx(tx =>
            {
                var fsTree = tx.Tree(subvolId);
                var inode = GetInodeTx(fsTree, ino);
                if (inode.IsDir)
                    throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: inode {ino} is a directory");
                if ((inode.Flags & BtrfsConstants.InodeRoVerity) != 0)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: inode {ino} is protected by fs-verity (read-only)");
                var now = Timespec.FromDateTime(DateTime.UtcNow);
                WriteInodeDataTx(tx, subvolId, fsTree, ino, copy, (ulong)offset, now);
            }, forceSync: true);
            return copy.Length;
        }

        // Writeback buffered path
        ThrowIfStickyWriteError();
        var key = new InodeKey(subvolId, ino);
        bool needFlush;
        while (true)
        {
            bool waitFlushing = false;
            lock (_wbLock)
            {
                // Avoid splitting writes to the exact same inode across _flushingFiles and _dirtyFiles.
                if (_flushingFiles is not null && _flushingFiles.ContainsKey(key))
                {
                    waitFlushing = true;
                }
                else
                {
                    var snap = Volatile.Read(ref _snapshot);
                    if (!_dirtyFiles.TryGetValue(key, out var state))
                    {
                        var committedInode = GetInodeSnap(snap, subvolId, ino);
                        if (committedInode.IsDir)
                            throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: inode {ino} is a directory");
                        if ((committedInode.Flags & BtrfsConstants.InodeRoVerity) != 0)
                            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: inode {ino} is protected by fs-verity (read-only)");
                        if (snap.Subvols.TryGetValue(subvolId, out var ri) && (ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
                            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: subvolume {subvolId} is read-only");
                        EnforceSimpleQuotaForBufferedWriteLocked(snap, subvolId, (ulong)offset + (ulong)data.Length, committedInode.Size);
                        state = new DirtyFileState(key, committedInode.Size);
                        _dirtyFiles[key] = state;
                    }
                    else
                    {
                        EnforceSimpleQuotaForBufferedWriteLocked(snap, subvolId, (ulong)offset + (ulong)data.Length, state.LogicalSize);
                    }

                    long delta = state.AddWrite((ulong)offset, data, DateTime.UtcNow);
                    _totalDirtyBytes += delta;
                    Volatile.Write(ref _hasDirtyData, 1);
                    needFlush = _totalDirtyBytes >= Options.DirtyFlushThresholdBytes;
                    break;
                }
            }
            if (waitFlushing)
            {
                // Wait for the in-flight commit of this inode to finish, then buffer cleanly.
                lock (_commitLock) { }
            }
        }

        if (needFlush)
            Flush();

        return data.Length;
    }

    private void EnforceSimpleQuotaForBufferedWriteLocked(FsSnapshot snap, ulong subvolId, ulong writeEnd, ulong currentLogicalSize)
    {
        if (!snap.HasSimpleQuota || snap.QuotaRoot.Bytenr == 0)
            return;

        if (!SearchSnap(snap, snap.QuotaRoot.Bytenr, new DiskKey(0, BtrfsConstants.QgroupLimitKey, subvolId), out var limItem))
            return;
        var lim = QgroupLimitItem.Parse(limItem.Span);
        bool checkRfer = (lim.Flags & BtrfsConstants.QgroupLimitMaxRfer) != 0 && lim.MaxReferenced > 0;
        bool checkExcl = (lim.Flags & BtrfsConstants.QgroupLimitMaxExcl) != 0 && lim.MaxExclusive > 0;
        if (!checkRfer && !checkExcl)
            return;

        ulong curRfer = 0, curExcl = 0;
        if (SearchSnap(snap, snap.QuotaRoot.Bytenr, new DiskKey(0, BtrfsConstants.QgroupInfoKey, subvolId), out var infoItem))
        {
            var info = QgroupInfoItem.Parse(infoItem.Span);
            curRfer = info.Referenced;
            curExcl = info.Exclusive;
        }

        ulong sectorSize = snap.Sb.SectorSize;
        ulong pendingBytes = 0;
        foreach (var (k, df) in _dirtyFiles)
        {
            if (k.SubvolId == subvolId)
                pendingBytes += SpaceAllocator.AlignUp((ulong)Math.Max(0L, df.DirtyBytes), sectorSize);
        }
        if (_flushingFiles is not null)
        {
            foreach (var (k, df) in _flushingFiles)
            {
                if (k.SubvolId == subvolId)
                    pendingBytes += SpaceAllocator.AlignUp((ulong)Math.Max(0L, df.DirtyBytes), sectorSize);
            }
        }

        ulong growth = writeEnd > currentLogicalSize ? SpaceAllocator.AlignUp(writeEnd - currentLogicalSize, sectorSize) : 0;
        ulong projectedRfer = curRfer + pendingBytes + growth;
        ulong projectedExcl = curExcl + pendingBytes + growth;

        if (checkRfer && projectedRfer > lim.MaxReferenced)
            throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: quota exceeded for qgroup 0/{subvolId} (projected referenced {projectedRfer} > max_rfer {lim.MaxReferenced})");
        if (checkExcl && projectedExcl > lim.MaxExclusive)
            throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs: quota exceeded for qgroup 0/{subvolId} (projected exclusive {projectedExcl} > max_excl {lim.MaxExclusive})");
    }

    public void Truncate(string path, ulong size) => TruncateInSubvol(DefaultSubvolId, path, size);

    public void TruncateInSubvol(ulong subvolId, string path, ulong size)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        var snap = CurrentSnapshot();
        var r = ResolvePathSnap(snap, subvolId, path);
        if (r.Item.IsDir)
            throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {path}");
        TruncateByIno(r.SubvolId, r.Ino, size);
    }

    public void TruncateByIno(ulong subvolId, ulong ino, ulong size)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");

        if (Options.SyncMode)
        {
            RunTx(tx =>
            {
                var fsTree = tx.Tree(subvolId);
                var inode = GetInodeTx(fsTree, ino);
                if (inode.IsDir)
                    throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: inode {ino} is a directory");
                if ((inode.Flags & BtrfsConstants.InodeRoVerity) != 0)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: inode {ino} is protected by fs-verity (read-only)");
                var now = Timespec.FromDateTime(DateTime.UtcNow);
                TruncateInodeTx(tx, subvolId, fsTree, ino, size, now);
            }, forceSync: true);
            return;
        }

        // Buffer truncate into Writeback state so Shrink + Regrow and Overwrite(0) are O(1) in-memory!
        ThrowIfStickyWriteError();
        var key = new InodeKey(subvolId, ino);
        while (true)
        {
            bool waitFlushing = false;
            lock (_wbLock)
            {
                if (_flushingFiles is not null && _flushingFiles.ContainsKey(key))
                {
                    waitFlushing = true;
                }
                else
                {
                    var snap = Volatile.Read(ref _snapshot);
                    var committedInode = GetInodeSnap(snap, subvolId, ino);
                    if (committedInode.IsDir)
                        throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: inode {ino} is a directory");
                    if ((committedInode.Flags & BtrfsConstants.InodeRoVerity) != 0)
                        throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: inode {ino} is protected by fs-verity (read-only)");
                    if (snap.Subvols.TryGetValue(subvolId, out var ri) && (ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
                        throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: subvolume {subvolId} is read-only");

                    if (!_dirtyFiles.TryGetValue(key, out var state))
                    {
                        if (committedInode.Size == size)
                            return;
                        state = new DirtyFileState(key, committedInode.Size);
                        _dirtyFiles[key] = state;
                    }
                    long delta = state.ApplyTruncate(size, committedInode.Size, DateTime.UtcNow);
                    _totalDirtyBytes += delta;
                    Volatile.Write(ref _hasDirtyData, 1);
                    return;
                }
            }
            if (waitFlushing)
            {
                lock (_commitLock) { }
            }
        }
    }

    public void Mkdir(string path, uint mode = 0) => _ = MkdirAndStatInSubvol(DefaultSubvolId, path, mode);

    public void MkdirInSubvol(ulong subvolId, string path, uint mode = 0) => _ = MkdirAndStatInSubvol(subvolId, path, mode);

    public BtrfsFileInfo MkdirAndStat(string path, uint mode = 0) => MkdirAndStatInSubvol(DefaultSubvolId, path, mode);

    public BtrfsFileInfo MkdirAndStatInSubvol(ulong subvolId, string path, uint mode = 0)
    {
        uint effectiveMode = mode == 0 ? DefaultDirMode : (BtrfsConstants.ModeDir | (mode & 0x0FFF));
        BtrfsFileInfo created = default;
        RunMetadataTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, subvolId, path);
            var fsTree = tx.Tree(parent.SubvolId);
            if (TryLookupInDirTx(fsTree, parent.Ino, name, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {path}");
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            var (ino, inode) = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, effectiveMode, BtrfsConstants.FtDir, now);
            created = FileInfoFromInode(parent.SubvolId, ino, name, inode);
        });
        return created;
    }

    public void Symlink(string target, string linkPath) => SymlinkInSubvol(DefaultSubvolId, target, linkPath);

    public void SymlinkInSubvol(ulong subvolId, string target, string linkPath)
    {
        byte[] targetBytes = Encoding.UTF8.GetBytes(target);
        if ((ulong)targetBytes.Length >= CurrentSnapshot().Sb.SectorSize)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: symlink target too long ({targetBytes.Length} bytes)");

        RunMetadataTx(tx =>
        {
            var (parent, name) = ResolveParentTx(tx, subvolId, linkPath);
            var fsTree = tx.Tree(parent.SubvolId);
            if (TryLookupInDirTx(fsTree, parent.Ino, name, out _))
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {linkPath}");
            var now = Timespec.FromDateTime(DateTime.UtcNow);
            var (ino, _) = CreateInodeInDirTx(tx, fsTree, parent.Ino, name, BtrfsConstants.ModeSymlink | 0x1FF, BtrfsConstants.FtSymlink, now);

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
        RunMetadataTx(tx =>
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
        RunMetadataTx(tx =>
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

            if (srcInode.IsDir)
            {
                // RENAME-ANCESTRY-CAP: walk deterministically to rootDirId with cycle detection (no arbitrary 256-depth cap).
                ulong cur = newParent.Ino;
                ulong rootDirId = tx.BaseSnap.Subvols[subvol].RootDirId;
                var visitedAncestors = new HashSet<ulong>();
                while (true)
                {
                    if (cur == srcIno)
                        throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: cannot move directory {oldPath} into its own descendant {newPath}");
                    if (cur == rootDirId)
                        break;
                    if (!visitedAncestors.Add(cur))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: directory ancestry cycle detected at inode {cur} during rename");
                    if (!TryParentOfDirTx(fsTree, cur, out ulong pIno) || pIno == cur)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: broken parent link at directory inode {cur} during rename");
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
                    return;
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
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        var snap = CurrentSnapshot();
        var r = ResolvePathSnap(snap, subvolId, path);
        if (r.IsEmptySubvolStub)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");
        SetTimesByIno(r.SubvolId, r.Ino, atime, mtime, ctime);
    }

    public void SetTimesByIno(ulong subvolId, ulong ino, DateTime? atime, DateTime? mtime, DateTime? ctime)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        if (ino == BtrfsConstants.EmptySubvolDirObjectId)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");

        // If this inode currently has buffered writeback data, record explicit timestamps on its DirtyFileState
        // so delayed writeback flush applies them instead of clobbering them with flush time!
        if (!Options.SyncMode && Volatile.Read(ref _hasDirtyData) != 0)
        {
            var key = new InodeKey(subvolId, ino);
            while (true)
            {
                bool waitFlushing = false;
                lock (_wbLock)
                {
                    if (_flushingFiles is not null && _flushingFiles.ContainsKey(key))
                    {
                        waitFlushing = true;
                    }
                    else if (_dirtyFiles.TryGetValue(key, out var state))
                    {
                        if (atime.HasValue) state.PendingATime = atime.Value;
                        if (mtime.HasValue)
                        {
                            state.PendingMTime = mtime.Value;
                            state.HasExplicitMTime = true;
                        }
                        state.PendingCTime = ctime ?? DateTime.UtcNow;
                        return;
                    }
                    else
                    {
                        break;
                    }
                }
                if (waitFlushing)
                {
                    lock (_commitLock) { }
                }
            }
        }

        RunMetadataTx(tx =>
        {
            var fsTree = tx.Tree(subvolId);
            var inode = GetInodeTx(fsTree, ino);
            if (atime.HasValue) inode.ATime = Timespec.FromDateTime(atime.Value);
            if (mtime.HasValue) inode.MTime = Timespec.FromDateTime(mtime.Value);
            inode.CTime = ctime.HasValue ? Timespec.FromDateTime(ctime.Value) : Timespec.FromDateTime(DateTime.UtcNow);
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    public void Chmod(string path, uint perm) => ChmodInSubvol(DefaultSubvolId, path, perm);

    public void ChmodInSubvol(ulong subvolId, string path, uint perm)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        var snap = CurrentSnapshot();
        var r = ResolvePathSnap(snap, subvolId, path);
        if (r.IsEmptySubvolStub)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");
        ChmodByIno(r.SubvolId, r.Ino, perm);
    }

    public void ChmodByIno(ulong subvolId, ulong ino, uint perm)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
        if (ino == BtrfsConstants.EmptySubvolDirObjectId)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot modify empty subvolume stub");

        RunMetadataTx(tx =>
        {
            var fsTree = tx.Tree(subvolId);
            var inode = GetInodeTx(fsTree, ino);
            inode.Mode = (inode.Mode & BtrfsConstants.ModeTypeMask) | (perm & 0x0FFF);
            inode.CTime = Timespec.FromDateTime(DateTime.UtcNow);
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    // --- Batch Writeback Commit Engine ---

    private void ApplyDirtyBatchTx(BtrfsTransaction tx, List<DirtyFileState> batch)
    {
        foreach (var df in batch)
            ApplyDirtyFileTx(tx, df);
    }

    private void ApplyDirtyFileTx(BtrfsTransaction tx, DirtyFileState df)
    {
        ulong subvolId = df.Key.SubvolId;
        ulong ino = df.Key.Ino;
        var fsTree = tx.Tree(subvolId);

        // Defensive check in case inode was deleted before flush ran.
        if (!fsTree.TryGet(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), out _))
            return;

        var now = Timespec.FromDateTime(df.PendingMTime ?? DateTime.UtcNow);

        // Step A: Apply shrink truncate if file was shrunk below previously committed size.
        if (df.TruncatedTo.HasValue)
            TruncateInodeTx(tx, subvolId, fsTree, ino, df.TruncatedTo.Value, now);

        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
        ulong maxInline = MaxInlineSizeFor(tx.BaseSnap);
        ulong maxExtBytes = Math.Max(sectorSize, Options.MaxDataExtentBytes);

        // Step B: Apply coalesced dirty segments (up to MaxDataExtentBytes = 8 MiB per extent).
        if (df.Segments.Count > 0)
        {
            var inode = GetInodeTx(fsTree, ino);
            var exts = ListInodeExtentsTx(fsTree, ino);

            // Fast inline path for small files with any dirty segments staying within maxInline.
            if ((inode.Flags & BtrfsConstants.InodeNoDataCow) == 0 &&
                df.LogicalSize <= maxInline &&
                (exts.Count == 0 || (exts.Count == 1 && exts[0].Type == BtrfsConstants.FileExtentInline && exts[0].FileOffset == 0)))
            {
                var buf = new byte[checked((int)df.LogicalSize)];
                if (exts.Count == 1)
                {
                    byte[] plain = exts[0].Compression != BtrfsConstants.CompressNone
                        ? Compression.DecompressExtent(exts[0].Compression, exts[0].InlineData, checked((int)exts[0].RamBytes), (int)sectorSize)
                        : exts[0].InlineData;
                    Buffer.BlockCopy(plain, 0, buf, 0, Math.Min(plain.Length, buf.Length));
                }
                foreach (var seg in df.Segments)
                    Buffer.BlockCopy(seg.Buffer, 0, buf, checked((int)seg.Offset), seg.Length);
                var inlineFe = new FileExtent
                {
                    FileOffset = 0,
                    Generation = tx.Gen,
                    RamBytes = df.LogicalSize,
                    Compression = BtrfsConstants.CompressNone,
                    Type = BtrfsConstants.FileExtentInline,
                    InlineData = buf,
                };
                fsTree.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), inlineFe.Marshal());
                inode.Size = df.LogicalSize;
                inode.NBytes = df.LogicalSize;
                ApplyDirtyTimestamps(inode, df, tx.Gen);
                fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
                return;
            }

            if (exts.Count == 1 && exts[0].Type == BtrfsConstants.FileExtentInline)
            {
                PromoteInlineToRegularTx(tx, subvolId, fsTree, ino, inode);
                exts = ListInodeExtentsTx(fsTree, ino);
            }

            bool withCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;
            int segIdx = 0;
            while (segIdx < df.Segments.Count)
            {
                int groupStart = segIdx;
                ulong winStart = (df.Segments[segIdx].Offset / sectorSize) * sectorSize;
                ulong winEnd = SpaceAllocator.AlignUp(df.Segments[segIdx].End, sectorSize);
                segIdx++;

                // Coalesce adjacent/same-sector segments into one sector-aligned write window up to maxExtBytes.
                while (segIdx < df.Segments.Count)
                {
                    ulong nextStart = (df.Segments[segIdx].Offset / sectorSize) * sectorSize;
                    ulong nextEnd = SpaceAllocator.AlignUp(df.Segments[segIdx].End, sectorSize);
                    if (nextStart <= winEnd && (nextEnd - winStart) <= maxExtBytes)
                    {
                        if (nextEnd > winEnd) winEnd = nextEnd;
                        segIdx++;
                    }
                    else
                    {
                        break;
                    }
                }

                ApplySegmentGroupTx(tx, subvolId, fsTree, ino, inode, exts, df.Segments, groupStart, segIdx, winStart, winEnd, withCsum);
                // Refresh extent list only if another disjoint group remains and exts had overlapping edits.
                if (segIdx < df.Segments.Count)
                    exts = ListInodeExtentsTx(fsTree, ino);
            }

            inode = GetInodeTx(fsTree, ino);
            inode.Size = df.LogicalSize;
            EnsureExplicitHolesIfNeededTx(tx, fsTree, ino, inode.Size);
            inode.NBytes = ComputeInodeNBytesTx(fsTree, ino);
            ApplyDirtyTimestamps(inode, df, tx.Gen);
            fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
            return;
        }

        // Step C: No segments to write, but size or timestamps changed (e.g., truncate grow/shrink or SetTimes).
        {
            var inode = GetInodeTx(fsTree, ino);
            if (inode.Size != df.LogicalSize)
                TruncateInodeTx(tx, subvolId, fsTree, ino, df.LogicalSize, now);
            inode = GetInodeTx(fsTree, ino);
            ApplyDirtyTimestamps(inode, df, tx.Gen);
            fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        }
    }

    private static void ApplyDirtyTimestamps(InodeItem inode, DirtyFileState df, ulong gen)
    {
        if (df.PendingATime.HasValue) inode.ATime = Timespec.FromDateTime(df.PendingATime.Value);
        if (df.PendingMTime.HasValue) inode.MTime = Timespec.FromDateTime(df.PendingMTime.Value);
        if (df.PendingCTime.HasValue) inode.CTime = Timespec.FromDateTime(df.PendingCTime.Value);
        inode.TransId = gen;
        inode.Sequence++;
    }

    private byte EffectiveCompressionFor(InodeItem inode, byte? overrideAlgo = null)
    {
        if ((inode.Flags & (BtrfsConstants.InodeNoCompress | BtrfsConstants.InodeNoDataCow)) != 0)
            return BtrfsConstants.CompressNone;
        return overrideAlgo ?? Options.Compression;
    }

    private void ApplySegmentGroupTx(
        BtrfsTransaction tx,
        ulong subvolId,
        CowTree ct,
        ulong ino,
        InodeItem inode,
        List<FileExtent> exts,
        List<DirtySegment> segments,
        int groupStart,
        int groupEnd,
        ulong winStart,
        ulong winEnd,
        bool withCsum)
    {
        ulong winLen = winEnd - winStart;
        ulong maxExt = Math.Max(tx.BaseSnap.Sb.SectorSize, Options.MaxDataExtentBytes);
        byte compAlgo = EffectiveCompressionFor(inode);
        bool isNoCow = (inode.Flags & (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum)) ==
                       (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum);

        // Zero-copy aligned fast path: single or contiguous sector-aligned 1 MiB segments covering [winStart, winEnd) with zero gaps!
        if (compAlgo == BtrfsConstants.CompressNone && !isNoCow &&
            AreContiguousAlignedSegments(segments, groupStart, groupEnd, winStart, winEnd, tx.BaseSnap.Sb.SectorSize))
        {
            TrimOverlappingExtentsTx(tx, subvolId, ct, ino, exts, winStart, winEnd);
            if (groupEnd - groupStart == 1)
            {
                var seg = segments[groupStart];
                EmitRegularExtentsTx(tx, subvolId, ct, ino, seg.Buffer.AsSpan(0, seg.Length), winStart, withCsum, maxExt, BtrfsConstants.CompressNone);
            }
            else
            {
                ulong addr = tx.AllocMultiSegmentDataExtent(segments, groupStart, groupEnd, winLen, subvolId, ino, winStart, withCsum);
                var fe = new FileExtent
                {
                    FileOffset = winStart,
                    Generation = tx.Gen,
                    RamBytes = winLen,
                    Compression = BtrfsConstants.CompressNone,
                    Type = BtrfsConstants.FileExtentReg,
                    DiskBytenr = addr,
                    DiskNumBytes = winLen,
                    Offset = 0,
                    NumBytes = winLen,
                };
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, winStart), fe.Marshal());
            }
            return;
        }

        // General unaligned / multi-segment coalesced path using ArrayPool<byte>.Shared.
        int winLenInt = checked((int)winLen);
        byte[] winBuf = ArrayPool<byte>.Shared.Rent(winLenInt);
        try
        {
            Span<byte> winSpan = winBuf.AsSpan(0, winLenInt);
            winSpan.Clear();

            // Fill only uncovered gaps within [winStart, winEnd) from committed extents.
            ulong cursor = winStart;
            for (int i = groupStart; i < groupEnd; i++)
            {
                var seg = segments[i];
                if (seg.Offset > cursor && cursor < inode.Size)
                {
                    ulong gapLen = seg.Offset - cursor;
                    ReadInodeRangeIntoTx(tx, ct, ino, inode, cursor, winSpan.Slice((int)(cursor - winStart), (int)gapLen));
                }
                if (seg.End > cursor)
                    cursor = seg.End;
            }
            if (cursor < winEnd && cursor < inode.Size)
            {
                ulong tailGap = winEnd - cursor;
                ReadInodeRangeIntoTx(tx, ct, ino, inode, cursor, winSpan.Slice((int)(cursor - winStart), (int)tailGap));
            }

            // Overlay all dirty segments in this group.
            for (int i = groupStart; i < groupEnd; i++)
            {
                var seg = segments[i];
                seg.Buffer.AsSpan(0, seg.Length).CopyTo(winSpan.Slice((int)(seg.Offset - winStart), seg.Length));
            }

            if (isNoCow && TryWriteNoCowInPlaceTx(tx, ct, ino, exts, winStart, winEnd, winSpan))
                return;

            TrimOverlappingExtentsTx(tx, subvolId, ct, ino, exts, winStart, winEnd);
            EmitRegularExtentsTx(tx, subvolId, ct, ino, winSpan, winStart, withCsum, maxExt, compAlgo);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(winBuf);
        }
    }

    /// <summary>
    /// Attempts true in-place NOCOW overwrite when every byte of [winStart, winEnd) is covered by existing
    /// uncompressed regular extents that are exclusively owned (EXTENT_TREE Refs == 1 AND not shared with a snapshot).
    /// Returns false (triggering automatic COW fallback) whenever any covered extent is shared, compressed, or missing.
    /// </summary>
    private bool TryWriteNoCowInPlaceTx(
        BtrfsTransaction tx,
        CowTree ct,
        ulong ino,
        List<FileExtent> exts,
        ulong winStart,
        ulong winEnd,
        ReadOnlySpan<byte> alignedData)
    {
        // Pass 1: Verify complete exclusive coverage over [winStart, winEnd).
        ulong cursor = winStart;
        var covered = new List<(FileExtent Fe, ulong OvStart, ulong OvEnd)>(4);
        foreach (var fe in exts)
        {
            ulong extStart = fe.FileOffset;
            ulong extEnd = fe.FileOffset + fe.NumBytes;
            if (extEnd <= cursor) continue;
            if (extStart > cursor) return false; // Gap/hole -> must allocate via COW.
            if (fe.Type != BtrfsConstants.FileExtentReg || fe.DiskBytenr == 0 || fe.Compression != BtrfsConstants.CompressNone)
                return false;

            // SNAP-NOCOW-ALIAS: prove the ENTIRE root-to-leaf ancestor path AND leaf AND data extent are strictly exclusive!
            if (fe.Generation <= ct.RootLastSnapshot)
                return false;
            if (!ct.IsLeafPathExclusive(new DiskKey(ino, BtrfsConstants.ExtentDataKey, fe.FileOffset)))
                return false;

            // Check EXTENT_TREE data refcount (must be strictly 1; reflink/snapshot sharing forces COW!).
            if (tx.InspectDataExtentRefs(fe.DiskBytenr, fe.DiskNumBytes) != 1)
                return false;

            ulong ovEnd = Math.Min(extEnd, winEnd);
            covered.Add((fe, cursor, ovEnd));
            cursor = ovEnd;
            if (cursor >= winEnd)
                break;
        }
        if (cursor < winEnd)
            return false;

        // Pass 2: Perform true in-place writes directly to existing physical extents!
        foreach (var (fe, ovStart, ovEnd) in covered)
        {
            ulong inExtOff = ovStart - fe.FileOffset;
            ulong physLogical = fe.DiskBytenr + fe.Offset + inExtOff;
            int dataOff = checked((int)(ovStart - winStart));
            int len = checked((int)(ovEnd - ovStart));
            tx.ActiveChunks.WriteLogical(Devices, physLogical, alignedData.Slice(dataOff, len));
        }
        return true;
    }

    private static bool AreContiguousAlignedSegments(List<DirtySegment> segments, int start, int end, ulong winStart, ulong winEnd, uint sectorSize)
    {
        ulong cursor = winStart;
        for (int i = start; i < end; i++)
        {
            var seg = segments[i];
            if (seg.Offset != cursor || (ulong)seg.Length % sectorSize != 0)
                return false;
            cursor = seg.End;
        }
        return cursor == winEnd;
    }

    private static void TrimOverlappingExtentsTx(
        BtrfsTransaction tx,
        ulong subvolId,
        CowTree ct,
        ulong ino,
        List<FileExtent> exts,
        ulong winStart,
        ulong winEnd)
    {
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
    }

    private static void EmitRegularExtentsTx(
        BtrfsTransaction tx,
        ulong subvolId,
        CowTree ct,
        ulong ino,
        ReadOnlySpan<byte> alignedData,
        ulong winStart,
        bool withCsum,
        ulong maxExt,
        byte compressionAlgo = BtrfsConstants.CompressNone)
    {
        ulong winLen = (ulong)alignedData.Length;
        ulong step = compressionAlgo != BtrfsConstants.CompressNone
            ? (ulong)Compression.MaxCompressedExtentBytes
            : maxExt;

        for (ulong pos = 0; pos < winLen; pos += step)
        {
            ulong chunkLen = Math.Min(step, winLen - pos);
            ulong fileOff = winStart + pos;
            ReadOnlySpan<byte> slice = alignedData.Slice((int)pos, (int)chunkLen);

            ulong addr;
            ulong diskNumBytes;
            byte actualAlgo;
            if (compressionAlgo != BtrfsConstants.CompressNone)
            {
                addr = tx.AllocCompressedDataExtent(slice, compressionAlgo, subvolId, ino, fileOff, withCsum, out diskNumBytes, out actualAlgo);
            }
            else
            {
                addr = tx.AllocDataExtent(slice, subvolId, ino, fileOff, withCsum);
                diskNumBytes = chunkLen;
                actualAlgo = BtrfsConstants.CompressNone;
            }

            var fe = new FileExtent
            {
                FileOffset = fileOff,
                Generation = tx.Gen,
                RamBytes = chunkLen,
                Compression = actualAlgo,
                Type = BtrfsConstants.FileExtentReg,
                DiskBytenr = addr,
                DiskNumBytes = diskNumBytes,
                Offset = 0,
                NumBytes = chunkLen,
            };
            ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, fileOff), fe.Marshal());
        }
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
        if (!tx.BaseSnap.Subvols.TryGetValue(curSubvol, out var ri))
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
                if (tx.BaseSnap.SubvolLinks.TryGetValue(new SubvolLinkKey(curSubvol, curIno, comp), out ulong linkId) &&
                    linkId == di.Location.ObjectId)
                {
                    if (!tx.BaseSnap.Subvols.TryGetValue(di.Location.ObjectId, out var childSv))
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

    private static CowTree ReadOnlyOrActiveTree(BtrfsTransaction tx, ulong subvolId)
    {
        if (tx.Trees.TryGetValue(subvolId, out var ct))
            return ct;
        if (!tx.BaseSnap.Subvols.TryGetValue(subvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");
        return new CowTree(tx, subvolId, ri.Bytenr, ri.Level, ri.BytesUsed);
    }

    private static InodeItem GetInodeTx(CowTree ct, ulong ino)
    {
        if (!ct.TryGet(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), out var item))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: inode {ino} not found");
        return InodeItem.Parse(item.Span);
    }

    private static bool TryLookupInDirTx(CowTree ct, ulong dirIno, string name, out DirItem result)
    {
        int maxBytes = Encoding.UTF8.GetMaxByteCount(name.Length);
        Span<byte> nameBuf = maxBytes <= 512 ? stackalloc byte[512] : new byte[maxBytes];
        int written = Encoding.UTF8.GetBytes(name, nameBuf);
        ulong hash = Checksums.NameHash(nameBuf[..written]);
        if (!ct.TryGet(new DiskKey(dirIno, BtrfsConstants.DirItemKey, hash), out var item))
        {
            result = default!;
            return false;
        }
        foreach (var di in DirItem.ParseAll(item.Span))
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

    private static (ulong Ino, InodeItem Item) CreateInodeInDirTx(
        BtrfsTransaction tx,
        CowTree ct,
        ulong parentIno,
        string name,
        uint mode,
        byte ftype,
        Timespec now,
        ulong extraFlags = 0)
    {
        const ulong inheritableMask = BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum | BtrfsConstants.InodeNoCompress;
        var parentInode = GetInodeTx(ct, parentIno);
        ulong inheritedFlags = (parentInode.Flags & inheritableMask) | extraFlags;

        ulong ino = AllocInodeNumberTx(ct);
        var newInode = new InodeItem
        {
            Generation = tx.Gen,
            TransId = tx.Gen,
            Size = 0,
            NBytes = 0,
            NLink = 1,
            Mode = mode,
            Flags = inheritedFlags,
            Sequence = 1,
            ATime = now,
            CTime = now,
            MTime = now,
            OTime = now,
        };
        ct.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), newInode.Marshal());
        AttachDirEntryTx(tx, ct, parentIno, name, ino, ftype, now);
        return (ino, newInode);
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
        List<DirItem> existingDis = ct.TryGet(diKey, out var item) ? DirItem.ParseAll(item.Span) : [];
        foreach (var e in existingDis)
        {
            if (e.Name == name)
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: already exists: {name}");
        }
        existingDis.Add(di);
        ct.Put(diKey, DirItem.MarshalAll(existingDis));

        // 2. DIR_INDEX
        ct.Put(new DiskKey(parentIno, BtrfsConstants.DirIndexKey, dirIdx), DirItem.MarshalAll([di]));

        // 3. INODE_REF (auto-overflow to INODE_EXTREF when item payload exceeds safe leaf limit!)
        var refKey = new DiskKey(childIno, BtrfsConstants.InodeRefKey, parentIno);
        List<InodeRef> refs = ct.TryGet(refKey, out var refItem) ? InodeRef.ParseAll(refItem.Span) : [];
        refs.Add(new InodeRef(dirIdx, name));
        byte[] refRaw = InodeRef.MarshalAll(refs);
        int maxInodeRefBytes = Math.Min(3900, (int)tx.BaseSnap.Sb.NodeSize - BtrfsConstants.HeaderSize - BtrfsConstants.ItemSize - 256);

        if (refRaw.Length <= maxInodeRefBytes)
        {
            ct.Put(refKey, refRaw);
        }
        else
        {
            tx.ExtraIncompatFlags |= BtrfsConstants.IncompatExtendedIref;
            ulong extHash = Checksums.ExtRefHash(parentIno, nameBytes);
            var extKey = new DiskKey(childIno, BtrfsConstants.InodeExtRefKey, extHash);
            List<InodeExtRef> extRefs = ct.TryGet(extKey, out var extItem) ? InodeExtRef.ParseAll(extItem.Span) : [];
            extRefs.Add(new InodeExtRef(parentIno, dirIdx, name));
            ct.Put(extKey, InodeExtRef.MarshalAll(extRefs));
        }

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

        var dis = DirItem.ParseAll(item.Span);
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
            var refs = InodeRef.ParseAll(refItem.Span);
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
            ulong extHash = Checksums.ExtRefHash(parentIno, nameBytes);
            var extKey = new DiskKey(childIno, BtrfsConstants.InodeExtRefKey, extHash);
            if (ct.TryGet(extKey, out var extItem))
            {
                var extRefs = InodeExtRef.ParseAll(extItem.Span);
                var remExt = new List<InodeExtRef>(extRefs.Count);
                foreach (var er in extRefs)
                {
                    if (er.ParentObjectId == parentIno && er.Name == name && !foundIdx)
                    {
                        dirIdx = er.Index;
                        foundIdx = true;
                    }
                    else
                    {
                        remExt.Add(er);
                    }
                }
                if (foundIdx)
                {
                    if (remExt.Count == 0) ct.Delete(extKey);
                    else ct.Put(extKey, InodeExtRef.MarshalAll(remExt));
                }
            }
        }

        if (!foundIdx)
        {
            ct.ScanRange(
                new DiskKey(parentIno, BtrfsConstants.DirIndexKey, 0),
                new DiskKey(parentIno, BtrfsConstants.DirIndexKey, ulong.MaxValue),
                it =>
                {
                    foreach (var d in DirItem.ParseAll(it.Span))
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

    private void UnlinkInDirTx(BtrfsTransaction tx, ulong subvolId, CowTree ct, ulong parentIno, string name, Timespec now)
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

        // Last link removed: discard any pending writeback data for this unlinked inode.
        DiscardDirtyFileIfPresent(subvolId, childIno);

        var toDelete = new List<DiskKey>();
        ct.ScanRange(
            new DiskKey(childIno, 0, 0),
            new DiskKey(childIno, byte.MaxValue, ulong.MaxValue),
            item =>
            {
                toDelete.Add(item.Key);
                if (item.Key.Type == BtrfsConstants.ExtentDataKey)
                {
                    var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                    if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0)
                        tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolId, childIno, fe.FileOffset - fe.Offset);
                }
                return true;
            });
        foreach (var k in toDelete)
            ct.Delete(k);
    }

    private void ReadInodeRangeIntoTx(BtrfsTransaction tx, CowTree ct, ulong ino, InodeItem inode, ulong off, Span<byte> output)
    {
        output.Clear();
        ulong length = (ulong)output.Length;
        if (length == 0 || off >= inode.Size)
            return;

        ulong endOff = Math.Min(off + length, inode.Size);
        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
        bool verifyCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;

        var extents = new List<FileExtent>(4);
        if (ct.TrySearchLower(new DiskKey(ino, BtrfsConstants.ExtentDataKey, off), out var prev) &&
            prev.Key.ObjectId == ino && prev.Key.Type == BtrfsConstants.ExtentDataKey)
        {
            var fe = FileExtent.Parse(prev.Key.Offset, prev.Span);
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
                    extents.Add(FileExtent.Parse(item.Key.Offset, item.Span));
                    return true;
                });
        }

        void ReadExtentBuf(ulong logical, ulong extentGen, Span<byte> buf)
        {
            // Extents written earlier in this same tx are already on disk but their csums are not yet in BaseSnap.CsumRoot.
            if (extentGen == tx.Gen)
                tx.ActiveChunks.ReadLogical(Devices, logical, buf);
            else
                ReadExtentVerifiedSnap(tx.BaseSnap, logical, buf, verifyCsum);
        }

        foreach (var fe in extents)
        {
            ulong extStart = fe.FileOffset;
            ulong extEnd = fe.FileOffset + fe.NumBytes;
            if (extEnd <= off || extStart >= endOff) continue;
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
                        byte[] plain = fe.Generation == tx.Gen
                            ? DecompressDirectTx(tx, fe)
                            : ReadCompressedExtentCachedSnap(tx.BaseSnap, fe, verifyCsum);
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
                        int aLen = checked((int)(aEnd - aStart));
                        byte[] rented = ArrayPool<byte>.Shared.Rent(aLen);
                        try
                        {
                            Span<byte> buf = rented.AsSpan(0, aLen);
                            ReadExtentBuf(aStart, fe.Generation, buf);
                            buf.Slice((int)(logicalStart - aStart), (int)inExtLen).CopyTo(dstSlice);
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(rented);
                        }
                    }
                    break;
                }
            }
        }
    }

    private byte[] DecompressDirectTx(BtrfsTransaction tx, FileExtent fe)
    {
        int len = checked((int)fe.DiskNumBytes);
        byte[] rented = ArrayPool<byte>.Shared.Rent(len);
        try
        {
            Span<byte> s = rented.AsSpan(0, len);
            tx.ActiveChunks.ReadLogical(Devices, fe.DiskBytenr, s);
            return Compression.DecompressExtent(fe.Compression, s, checked((int)fe.RamBytes), (int)tx.BaseSnap.Sb.SectorSize);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    private static List<FileExtent> ListInodeExtentsTx(CowTree ct, ulong ino)
    {
        var list = new List<FileExtent>();
        ct.ScanRange(
            new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0),
            new DiskKey(ino, BtrfsConstants.ExtentDataKey, ulong.MaxValue),
            item =>
            {
                list.Add(FileExtent.Parse(item.Key.Offset, item.Span));
                return true;
            });
        return list;
    }

    private void PromoteInlineToRegularTx(BtrfsTransaction tx, ulong subvolId, CowTree ct, ulong ino, InodeItem inode)
    {
        if (!ct.TryGet(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), out var item))
            return;
        var fe = FileExtent.Parse(0, item.Span);
        if (fe.Type != BtrfsConstants.FileExtentInline)
            return;

        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
        byte[] plain = fe.Compression != BtrfsConstants.CompressNone
            ? Compression.DecompressExtent(fe.Compression, fe.InlineData, checked((int)fe.RamBytes), (int)sectorSize)
            : fe.InlineData;

        byte[] rented = ArrayPool<byte>.Shared.Rent((int)sectorSize);
        try
        {
            Span<byte> block = rented.AsSpan(0, (int)sectorSize);
            block.Clear();
            plain.AsSpan(0, Math.Min(plain.Length, block.Length)).CopyTo(block);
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
        finally
        {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    private void WriteInodeDataTx(
        BtrfsTransaction tx,
        ulong subvolId,
        CowTree ct,
        ulong ino,
        ReadOnlySpan<byte> data,
        ulong off,
        Timespec now,
        byte? compressionOverride = null)
    {
        var inode = GetInodeTx(ct, ino);
        ulong newSize = Math.Max(inode.Size, off + (ulong)data.Length);
        ulong maxInline = MaxInlineSizeFor(tx.BaseSnap);
        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
        byte compAlgo = EffectiveCompressionFor(inode, compressionOverride);
        bool isNoCow = (inode.Flags & (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum)) ==
                       (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum);

        var exts = ListInodeExtentsTx(ct, ino);
        bool canInline = !isNoCow && newSize <= maxInline &&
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
            data.CopyTo(buf.AsSpan(checked((int)off), data.Length));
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
        bool withCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;
        ulong maxExt = Math.Max(sectorSize, Options.MaxDataExtentBytes);

        if (winStart == off && winEnd == off + (ulong)data.Length)
        {
            if (!(isNoCow && TryWriteNoCowInPlaceTx(tx, ct, ino, exts, winStart, winEnd, data)))
            {
                TrimOverlappingExtentsTx(tx, subvolId, ct, ino, exts, winStart, winEnd);
                EmitRegularExtentsTx(tx, subvolId, ct, ino, data, winStart, withCsum, maxExt, compAlgo);
            }
        }
        else
        {
            int winLenInt = checked((int)winLen);
            byte[] winBuf = ArrayPool<byte>.Shared.Rent(winLenInt);
            try
            {
                Span<byte> winSpan = winBuf.AsSpan(0, winLenInt);
                winSpan.Clear();
                if (winStart < off)
                    ReadInodeRangeIntoTx(tx, ct, ino, inode, winStart, winSpan[..(int)sectorSize]);
                if (off + (ulong)data.Length < winEnd)
                {
                    ulong tailStart = winEnd - sectorSize;
                    ReadInodeRangeIntoTx(tx, ct, ino, inode, tailStart, winSpan.Slice((int)(tailStart - winStart), (int)sectorSize));
                }
                data.CopyTo(winSpan.Slice((int)(off - winStart), data.Length));

                if (!(isNoCow && TryWriteNoCowInPlaceTx(tx, ct, ino, exts, winStart, winEnd, winSpan)))
                {
                    TrimOverlappingExtentsTx(tx, subvolId, ct, ino, exts, winStart, winEnd);
                    EmitRegularExtentsTx(tx, subvolId, ct, ino, winSpan, winStart, withCsum, maxExt, compAlgo);
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(winBuf);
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

    private void TruncateInodeTx(BtrfsTransaction tx, ulong subvolId, CowTree ct, ulong ino, ulong newSize, Timespec now)
    {
        var inode = GetInodeTx(ct, ino);
        ulong oldSize = inode.Size;
        if (newSize == oldSize)
            return;

        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
        ulong maxInline = MaxInlineSizeFor(tx.BaseSnap);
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
            if (newSize <= maxInline)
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
                int zeroLen = checked((int)(keepEnd - newSize));
                byte[] zeros = ArrayPool<byte>.Shared.Rent(zeroLen);
                try
                {
                    zeros.AsSpan(0, zeroLen).Clear();
                    WriteInodeDataTx(tx, subvolId, ct, ino, zeros.AsSpan(0, zeroLen), newSize, now);
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(zeros);
                }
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

    private static void EnsureExplicitHolesIfNeededTx(BtrfsTransaction tx, CowTree ct, ulong ino, ulong fileSize)
    {
        if ((tx.BaseSnap.Sb.IncompatFlags & BtrfsConstants.IncompatNoHoles) != 0 || fileSize == 0)
            return;

        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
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
