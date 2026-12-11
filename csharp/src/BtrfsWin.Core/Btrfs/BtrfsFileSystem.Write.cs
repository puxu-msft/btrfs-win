using System.Buffers;
using System.Diagnostics;
using System.Text;

namespace BtrfsWin.Core.Btrfs;

public sealed partial class BtrfsFileSystem
{
    private const uint DefaultFileMode = BtrfsConstants.ModeReg | 0x1A4; // 0644
    private const uint DefaultDirMode = BtrfsConstants.ModeDir | 0x1ED;  // 0755
    internal const int SmallWriteMaxBytes = 64 * 1024;
    internal const long SmallWriteMaxFileDirtyBytes = 256 * 1024;
    internal const long SmallWriteBackpressureHeadroomBytes = 16L * 1024 * 1024;

    private static ulong MaxInlineSizeFor(FsSnapshot snap)
    {
        ulong m = Math.Min((ulong)snap.Sb.SectorSize - 1, 2048UL);
        ulong maxLeaf = (ulong)snap.Sb.NodeSize - BtrfsConstants.HeaderSize;
        ulong half = maxLeaf / 2 - 128;
        return Math.Min(m, half);
    }

    private SpaceAllocator GetOrCreateAllocatorLocked(FsSnapshot snap)
    {
        if (_persistentAllocator is not null)
            return _persistentAllocator;

        var alloc = SpaceAllocator.Create(this, snap);
        if (_preservedPinnedExtents.Count > 0)
        {
            PrunePreservedPinsLocked(Volatile.Read(ref _syncedSbGen), MinActiveReaderGeneration());
            if (_preservedPinnedExtents.Count > 0)
                alloc.RestorePinnedExtents(_preservedPinnedExtents);
        }
        _persistentAllocator = alloc;
        return alloc;
    }

    private bool ShouldSyncAfterSuperblock(WritebackTrigger trigger)
    {
        if (Options.SyncMode || Options.PostSbSync == PostSbSyncMode.Always)
            return true;
        return trigger is WritebackTrigger.ExplicitFlush or WritebackTrigger.WinFspFlush or WritebackTrigger.Unmount;
    }

    internal enum CommitLifecycleOutcome : byte
    {
        PrePublishFailed,
        PublishUncertain,
        WrittenUnsynced,
        Durable,
    }

    private void CompletePendingDiskSyncOutsideMetaLock(ulong targetSyncedGen)
    {
        try
        {
            Devices.SyncAll();
        }
        catch (Exception ex)
        {
            RecordStickyWriteError(ex);
            throw;
        }
        lock (_metaLock)
            AdvanceDurableWatermarkLocked(targetSyncedGen, releasePinsAndDiscards: true);
    }

    /// <summary>
    /// Advances the durable superblock watermark after a confirmed <see cref="DeviceSet.SyncAll"/> barrier,
    /// optionally clearing <c>_needsDiskSync</c> and releasing newly eligible pinned extents and clipped discards.
    /// Caller must hold <c>_metaLock</c>.
    /// </summary>
    private void AdvanceDurableWatermarkLocked(ulong syncedGen, bool releasePinsAndDiscards)
    {
        ulong minReaderGen = MinActiveReaderGeneration();
        AdvanceSyncedSuperblockGenLocked(syncedGen, minReaderGen);
        if (!releasePinsAndDiscards)
            return;

        if (_committedSnap.Sb.Generation <= Volatile.Read(ref _syncedSbGen))
            Volatile.Write(ref _needsDiskSync, 0);
        _persistentAllocator?.ReleasePinnedForReaders(minReaderGen, maxFreedAtGen: Volatile.Read(ref _syncedSbGen));
        FlushEligibleDiscardsLocked(minReaderGen);
    }

    /// <summary>
    /// Single source of truth for finalizing a published commit into either <see cref="CommitLifecycleOutcome.Durable"/>
    /// or <see cref="CommitLifecycleOutcome.WrittenUnsynced"/>. Shared by writeback batch commits, exclusive RunTx,
    /// and lightweight superblock-only updates (e.g. SetVolumeLabel). Caller must hold <c>_metaLock</c>.
    /// </summary>
    private CommitLifecycleOutcome FinalizePublishedCommitLocked(
        FsSnapshot nextSnap,
        ulong preSbSyncedGen,
        bool syncedAfterSb,
        BtrfsTransaction? tx,
        bool publishSnapshotRefs)
    {
        if (tx is not null && Options.DiscardOnFree && tx.FreedDataForDiscard.Count > 0)
        {
            EnqueueDeferredDiscards(tx.Gen, tx.ActiveChunks, tx.FreedDataForDiscard);
            tx.FreedDataForDiscard.Clear();
        }

        _committedSnap = nextSnap;
        if (publishSnapshotRefs)
        {
            _baseForNextTx = nextSnap;
            Volatile.Write(ref _snapshot, nextSnap);
        }

        ulong minReaderGen = MinActiveReaderGeneration();
        CommitLifecycleOutcome outcome;
        if (syncedAfterSb)
        {
            AdvanceSyncedSuperblockGenLocked(nextSnap.Sb.Generation, minReaderGen);
            if (_committedSnap.Sb.Generation <= Volatile.Read(ref _syncedSbGen))
                Volatile.Write(ref _needsDiskSync, 0);
            outcome = CommitLifecycleOutcome.Durable;
        }
        else
        {
            AdvanceSyncedSuperblockGenLocked(preSbSyncedGen, minReaderGen);
            Volatile.Write(ref _needsDiskSync, 1);
            outcome = CommitLifecycleOutcome.WrittenUnsynced;
        }

        (tx?.Alloc ?? _persistentAllocator)?.ReleasePinnedForReaders(minReaderGen, maxFreedAtGen: Volatile.Read(ref _syncedSbGen));
        FlushEligibleDiscardsLocked(minReaderGen);
        return outcome;
    }

    private void RetireInFlightData(InFlightDataState? inFlight)
    {
        if (inFlight is null)
            return;
        Interlocked.CompareExchange(ref _inFlightData, null, inFlight);
        inFlight.RetireAndWaitForReaders();
    }

    /// <summary>
    /// Single source of truth for commit failure adjudication between <see cref="CommitLifecycleOutcome.PrePublishFailed"/>
    /// and <see cref="CommitLifecycleOutcome.PublishUncertain"/>. Enforces strict lock hierarchy
    /// (<c>_commitLock -> _metaLock -> _wbLock</c>). Caller must hold <c>_metaLock</c>.
    /// </summary>
    private CommitLifecycleOutcome HandleCommitFailureLocked(
        Exception ex,
        BtrfsTransaction? tx,
        BtrfsTransaction.PreparedCommitPlan? plan,
        bool publishStarted,
        bool enteredPhase2,
        bool phase1Published,
        bool hadStaged,
        TxSavepoint? preBatchSp,
        FsSnapshot? prevStagedSnap,
        StagedNodeMap? prevStagedNodeMap,
        int prevStagedOps,
        List<DirtyFileState>? batch,
        bool recordStickyOnPrePublishFailure)
    {
        bool dependentStagedAfterPhase1 = phase1Published && _stagedTx is not null;
        if (publishStarted || dependentStagedAfterPhase1)
        {
            // Keep _inFlightNodes intact so active/subsequent read-only readers never hit dangling tree pointers.
            Volatile.Write(ref _commitIndeterminate, 1);
            RecordStickyWriteError(ex);
            _stagedTx = null;
            _stagedNodeMap = null;
            _stagedOps = 0;
            Volatile.Write(ref _hasStagedTx, 0);
            _persistentAllocator = null;
            string reason = publishStarted
                ? $"commit indeterminate after superblock publish began: {ex.Message}"
                : $"disk commit failed while subsequent staged metadata depended on it: {ex.Message}";
            ForceReadOnly(reason);
            // Always synchronize on _wbLock (even when batch is null) so concurrent WriteAtByIno/TruncateByIno/SetTimesByIno
            // re-checking ReadOnly & StickyWriteError under _wbLock can never enqueue new dirty buffers after a freeze!
            // Mark DataFence failed BEFORE retiring _inFlightData (no-op if Phase-3 data already flushed) so readers
            // of this snapshot (or dependent staged snaps) never fall back to unwritten disk bytes!
            plan?.DataFence?.MarkFailed(ex);
            lock (_wbLock)
            {
                RetireInFlightData(plan?.InFlightData);
                if (batch is not null)
                    RestoreOrDisposeBatchLocked(batch, restoreToDirty: false);
            }
            plan?.ReturnOwnedDataBuffers();
            tx?.DisposePendingDataIo();
            return CommitLifecycleOutcome.PublishUncertain;
        }

        if (recordStickyOnPrePublishFailure)
            RecordStickyWriteError(ex);

        if (!enteredPhase2)
        {
            // Fault occurred before Phase 2 touched _stagedTx or _persistentAllocator; only restore detached dirty batch.
            if (batch is not null)
            {
                lock (_wbLock)
                    RestoreOrDisposeBatchLocked(batch, restoreToDirty: true);
            }
            return CommitLifecycleOutcome.PrePublishFailed;
        }

        if (phase1Published)
        {
            // Reverse forward publication atomically under _metaLock -> _wbLock so concurrent readers see no gap.
            // Mark DataFence failed BEFORE retiring _inFlightData so any reader still holding a lease on plan.NextSnap
            // fails explicitly rather than reading unwritten disk bytes!
            plan?.DataFence?.MarkFailed(ex);
            _compressedExtentCache.Clear();
            lock (_wbLock)
            {
                if (hadStaged && tx is not null && preBatchSp is not null && prevStagedSnap is not null)
                {
                    tx.DeferDataWrites = false;
                    tx.RestoreSavepoint(preBatchSp);
                    _stagedTx = tx;
                    _stagedNodeMap = prevStagedNodeMap;
                    _stagedOps = prevStagedOps;
                    Volatile.Write(ref _hasStagedTx, 1);
                    _baseForNextTx = _committedSnap;
                    Volatile.Write(ref _snapshot, prevStagedSnap);
                }
                else
                {
                    tx?.DisposePendingDataIo();
                    _baseForNextTx = _committedSnap;
                    Volatile.Write(ref _snapshot, _committedSnap);
                    ResetAllocatorPreservingPinsLocked();
                }
                // Snapshot has reverted so no new reader will look up plan.NextSnap's uncommitted extents.
                // Drain any active lock-free reader copying from in-flight buffers BEFORE restoring batch to _dirtyFiles!
                RetireInFlightData(plan?.InFlightData);
                if (batch is not null)
                    RestoreOrDisposeBatchLocked(batch, restoreToDirty: true);
            }
            plan?.ReturnOwnedDataBuffers();
            if (tx is not null && MinActiveReaderGeneration() > tx.Gen)
                Volatile.Write(ref _inFlightNodes, null);
            return CommitLifecycleOutcome.PrePublishFailed;
        }

        if (hadStaged && tx is not null && preBatchSp is not null)
        {
            tx.DeferDataWrites = false;
            tx.RestoreSavepoint(preBatchSp);
        }
        else if (!hadStaged)
        {
            tx?.DisposePendingDataIo();
            _stagedTx = null;
            _stagedNodeMap = null;
            _stagedOps = 0;
            Volatile.Write(ref _hasStagedTx, 0);
            _baseForNextTx = _committedSnap;
            Volatile.Write(ref _snapshot, _committedSnap);
            ResetAllocatorPreservingPinsLocked();
        }
        RetireInFlightData(plan?.InFlightData);
        plan?.ReturnOwnedDataBuffers();
        if (batch is not null)
        {
            lock (_wbLock)
                RestoreOrDisposeBatchLocked(batch, restoreToDirty: true);
        }
        return CommitLifecycleOutcome.PrePublishFailed;
    }

    private void RestoreOrDisposeBatchLocked(List<DirtyFileState> batch, bool restoreToDirty)
    {
        if (restoreToDirty)
        {
            foreach (var df in batch)
            {
                if (!_dirtyFiles.TryGetValue(df.Key, out var newer))
                {
                    _dirtyFiles[df.Key] = df;
                    Volatile.Write(ref _totalDirtyBytes, _totalDirtyBytes + df.DirtyBytes);
                    Volatile.Write(ref _totalDirtyAllocatedBytes, _totalDirtyAllocatedBytes + df.AllocatedBytes);
                }
                else
                {
                    long oldAlloc = newer.AllocatedBytes;
                    long mergeDelta = newer.MergeOlderUnder(df);
                    Volatile.Write(ref _totalDirtyBytes, _totalDirtyBytes + mergeDelta);
                    Volatile.Write(ref _totalDirtyAllocatedBytes, _totalDirtyAllocatedBytes + (newer.AllocatedBytes - oldAlloc));
                    df.Dispose();
                }
            }
        }
        else
        {
            foreach (var df in batch)
                df.Dispose();
        }
        _flushingFiles = null;
        Volatile.Write(ref _flushingBytes, 0);
        Volatile.Write(ref _flushingAllocatedBytes, 0);
        if (_dirtyFiles.Count > 0)
            Volatile.Write(ref _hasDirtyData, 1);
    }

    /// <summary>
    /// Shared lightweight superblock-only publish &amp; durable advance entry point (used by SetVolumeLabel
    /// without running a full B-tree transaction, while obeying the same uncertain-publish &amp; durable state transitions).
    /// Caller must hold <c>_commitLock</c> and <c>_metaLock</c> with no active staged tx or dirty writeback data.
    /// </summary>
    internal void PublishSuperblockAndAdvanceDurableLocked(Superblock newSb, FsSnapshot nextSnap)
    {
        bool publishStarted = false;
        try
        {
            publishStarted = true;
            WriteSuperblockMirrors(newSb, nextSnap.DevItems);
            Devices.SyncAll();
            _ = FinalizePublishedCommitLocked(
                nextSnap,
                preSbSyncedGen: nextSnap.Sb.Generation,
                syncedAfterSb: true,
                tx: null,
                publishSnapshotRefs: true);
        }
        catch (Exception ex)
        {
            _ = HandleCommitFailureLocked(
                ex,
                tx: null,
                plan: null,
                publishStarted: publishStarted,
                enteredPhase2: true,
                phase1Published: false,
                hadStaged: false,
                preBatchSp: null,
                prevStagedSnap: null,
                prevStagedNodeMap: null,
                prevStagedOps: 0,
                batch: null,
                recordStickyOnPrePublishFailure: false);
            throw;
        }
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
    /// In SyncMode commits immediately; in Writeback mode coalesces into a staged COW transaction under the
    /// short-held <c>_metaLock</c> (completely unblocked by concurrent off-lock compression, tree I/O, and
    /// pre_sb_sync/post_sb_sync barriers!).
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

        bool retriedAfterPinSync = false;
        while (true)
        {
            bool needSyncStagedFlush = false;
            bool needAsyncStagedFlush = false;
            bool needPreStageHardCapFlush = false;
            bool needRetryAfterPinSync = false;
            if (!_metaLock.TryEnter())
            {
                long mlT0 = Stopwatch.GetTimestamp();
                _metaLock.Enter();
                long mlWait = Stopwatch.GetTimestamp() - mlT0;
                if (mlWait > 0) Interlocked.Add(ref Metrics.MetaLockWaitTicks, mlWait);
            }
            try
            {
                ThrowIfStickyWriteError();
                int maxOps = Options.StagedMetaMaxOps;
                int maxNodes = Options.StagedMetaMaxDirtyNodes;
                int maxRefs = Options.StagedMetaMaxDelayedRefs;

                // Pre-admission hard-cap check: if _stagedTx is ALREADY at or above the 2x hard cap (e.g., while
                // another thread is waiting on _commitLock to flush it), refuse to grow it further before flushing!
                if (_stagedTx is not null &&
                    ((long)_stagedOps >= (long)maxOps * 2 ||
                     (long)_stagedTx.DirtyNodes.Count >= (long)maxNodes * 2 ||
                     (long)_stagedTx.DelayedRefs.Count >= (long)maxRefs * 2))
                {
                    needPreStageHardCapFlush = true;
                }
                else
                {
                var baseSnap = _baseForNextTx;
                if (_stagedTx is null)
                {
                    var alloc = GetOrCreateAllocatorLocked(baseSnap);
                    _stagedTx = new BtrfsTransaction(this, baseSnap, alloc);
                    _stagedNodeMap = StagedNodeMap.Empty;
                    _stagedOps = 0;
                }

                // Capture lightweight O(touched) per-operation undo state so any mid-op failure rolls back ONLY this operation
                // without cloning all dirty nodes or all SpaceAllocator block groups on every op!
                _stagedTx.BeginOpUndo();
                try
                {
                    body(_stagedTx);
                }
                catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace && !retriedAfterPinSync && Volatile.Read(ref _needsDiskSync) != 0)
                {
                    _stagedTx.RollbackOpUndo(_stagedNodeMap);
                    needRetryAfterPinSync = true;
                }
                catch
                {
                    _stagedTx.RollbackOpUndo(_stagedNodeMap);
                    throw;
                }

                if (!needRetryAfterPinSync)
                {
                    _stagedTx.CommitOpUndo();

                    // Publish immutable clones ONLY for nodes touched in this op into the 64-shard COW StagedNodeMap.
                    var nextNodeMap = _stagedNodeMap!.WithUpdates(
                        _stagedTx.LastOpTouchedNodes,
                        _stagedTx.LastOpFreedNodes,
                        _stagedTx.DirtyNodes);
                    _stagedNodeMap = nextNodeMap;

                    var stagedSubvols = new Dictionary<ulong, RootItem>(baseSnap.Subvols);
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

                    var stagedSnap = baseSnap with
                    {
                        ChunksMap = _stagedTx.ActiveChunks,
                        Subvols = stagedSubvols,
                        StagedNodes = nextNodeMap,
                    };

                    Volatile.Write(ref _snapshot, stagedSnap);
                    Volatile.Write(ref _hasStagedTx, 1);
                    _stagedOps++;

                    // Bound memory for massive bulk creates with a two-tier threshold (aligned with Go/Zig):
                    // - At 1x soft threshold under async writeback, wake the background flusher non-blockingly so
                    //   metadata callers never stall behind an in-flight streaming commit on _commitLock.
                    // - At 2x hard cap (or when async writeback is disabled), flush synchronously to strictly bound RAM.
                    if (_stagedOps >= maxOps ||
                        _stagedTx.DirtyNodes.Count >= maxNodes ||
                        _stagedTx.DelayedRefs.Count >= maxRefs)
                    {
                        bool hitHardCap = (long)_stagedOps >= (long)maxOps * 2 ||
                                          (long)_stagedTx.DirtyNodes.Count >= (long)maxNodes * 2 ||
                                          (long)_stagedTx.DelayedRefs.Count >= (long)maxRefs * 2;
                        if (EffectiveAsyncWriteback && !hitHardCap)
                            needAsyncStagedFlush = true;
                        else
                            needSyncStagedFlush = true;
                    }
                }
                }
            }
            finally
            {
                _metaLock.Exit();
            }

            if (needPreStageHardCapFlush)
            {
                FlushInternal(WritebackTrigger.StagedMeta);
                continue;
            }

            if (needRetryAfterPinSync)
            {
                retriedAfterPinSync = true;
                FlushInternal(WritebackTrigger.ExplicitFlush, recordTrigger: false);
                continue;
            }

            // Preserve strict lock order (_commitLock -> _metaLock -> _wbLock) by releasing _metaLock first.
            if (needSyncStagedFlush)
                FlushInternal(WritebackTrigger.StagedMeta);
            else if (needAsyncStagedFlush)
                TriggerBackgroundFlush(WritebackTrigger.StagedMeta);
            return;
        }
    }

    // Test-only fault-injection hook for verifying PrepareDirtyBatchOutsideLock exception rollback safety.
    internal Action? InjectPrepareBatchFaultForTest { get; set; }

    private void CommitStagedAndDirtyAlreadyLocked(bool syncToDisk, WritebackTrigger trigger = WritebackTrigger.ExplicitFlush)
    {
        ThrowIfStickyWriteError();

        // Phase 1 (COMPLETELY OUTSIDE _metaLock):
        // Detach dirty batch into _flushingFiles and pre-compute compression + sector CSUMs in parallel across cores.
        List<DirtyFileState>? batch = null;
        long batchBytes = 0;
        long wbT0 = Stopwatch.GetTimestamp();
        lock (_wbLock)
        {
            long wbWait = Stopwatch.GetTimestamp() - wbT0;
            if (wbWait > 0) Interlocked.Add(ref Metrics.WbLockWaitTicks, wbWait);
            if (_dirtyFiles.Count > 0)
            {
                batch = new List<DirtyFileState>(_dirtyFiles.Values);
                batchBytes = _totalDirtyBytes;
                long batchAlloc = _totalDirtyAllocatedBytes;
                _flushingFiles = new Dictionary<InodeKey, DirtyFileState>(_dirtyFiles);
                _dirtyFiles.Clear();
                Volatile.Write(ref _flushingBytes, batchBytes);
                Volatile.Write(ref _totalDirtyBytes, 0);
                Volatile.Write(ref _flushingAllocatedBytes, batchAlloc);
                Volatile.Write(ref _totalDirtyAllocatedBytes, 0);
            }
        }

        if (batch is null && Volatile.Read(ref _hasStagedTx) == 0)
        {
            bool needSync = false;
            ulong targetSyncedGen = 0;
            bool stagedEmpty;
            lock (_metaLock)
            {
                stagedEmpty = _stagedTx is null;
                if (stagedEmpty)
                {
                    needSync = syncToDisk && Volatile.Read(ref _needsDiskSync) != 0;
                    targetSyncedGen = _committedSnap.Sb.Generation;
                    if (!needSync)
                    {
                        ulong minReaderGen = MinActiveReaderGeneration();
                        _persistentAllocator?.ReleasePinnedForReaders(minReaderGen, maxFreedAtGen: Volatile.Read(ref _syncedSbGen));
                        FlushEligibleDiscardsLocked(minReaderGen);
                    }
                }
            }
            if (stagedEmpty)
            {
                if (needSync)
                    CompletePendingDiskSyncOutsideMetaLock(targetSyncedGen);
                return;
            }
        }

        PreparedBatch? preparedBatch = null;
        bool committed = false;
        bool enteredPhase2 = false;
        bool phase1Published = false;
        BtrfsTransaction? tx = null;
        BtrfsTransaction.PreparedCommitPlan? plan = null;
        TxSavepoint? preBatchSp = null;
        bool hadStaged = false;
        FsSnapshot? prevStagedSnap = null;
        StagedNodeMap? prevStagedNodeMap = null;
        int prevStagedOps = 0;
        ulong emptyTargetSyncedGen = 0;

        try
        {
            if (batch is not null)
            {
                long prepT0 = Stopwatch.GetTimestamp();
                preparedBatch = PrepareDirtyBatchOutsideLock(batch);
                long prepDt = Stopwatch.GetTimestamp() - prepT0;
                if (prepDt > 0) Interlocked.Add(ref Metrics.CommitPrepTicks, prepDt);
            }

            // Phase 2 (SHORT _metaLock): apply pre-prepared dirty batch, converge B-trees in memory,
            // publish _inFlightNodes + provisional nextSnap, and release _metaLock BEFORE tree/sync/SB disk I/O!
            // If allocation hits NoSpace while reclaimable pinned_awaiting_sync ranges exist from a prior deferred
            // commit, roll back cleanly, sync the prior superblock to release those pins, and retry once before failing!
            bool retriedAfterPinSync = false;
            while (true)
            {
                bool retryAfterPinSync = false;
                ulong syncTargetGenForRetry = 0;
                long metaHoldT0 = Stopwatch.GetTimestamp();
                lock (_metaLock)
                {
                    ThrowIfStickyWriteError();
                    enteredPhase2 = true;
                    hadStaged = _stagedTx is not null;
                    tx = null;
                    plan = null;
                    preBatchSp = null;
                    prevStagedSnap = null;
                    prevStagedNodeMap = null;
                    prevStagedOps = 0;

                    if (batch is null && !hadStaged)
                    {
                        emptyTargetSyncedGen = _committedSnap.Sb.Generation;
                        ulong minReaderGen = MinActiveReaderGeneration();
                        _persistentAllocator?.ReleasePinnedForReaders(minReaderGen, maxFreedAtGen: Volatile.Read(ref _syncedSbGen));
                        FlushEligibleDiscardsLocked(minReaderGen);
                        committed = true;
                    }
                    else
                    {
                        if (hadStaged)
                        {
                            prevStagedSnap = Volatile.Read(ref _snapshot);
                            prevStagedNodeMap = _stagedNodeMap;
                            prevStagedOps = _stagedOps;
                        }
                        tx = _stagedTx ?? new BtrfsTransaction(this, _baseForNextTx, GetOrCreateAllocatorLocked(_baseForNextTx));
                        if (hadStaged)
                            preBatchSp = tx.CreateSavepoint();
                        tx.DeferDataWrites = true;

                        try
                        {
                            if (batch is not null)
                                ApplyDirtyBatchTx(tx, batch, preparedBatch);

                            plan = tx.CommitPhase1PrepareInMemory();
                        }
                        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace &&
                                                        !retriedAfterPinSync &&
                                                        Volatile.Read(ref _needsDiskSync) != 0)
                        {
                            tx.DeferDataWrites = false;
                            if (hadStaged && preBatchSp is not null)
                                tx.RestoreSavepoint(preBatchSp);
                            else
                            {
                                tx.DisposePendingDataIo();
                                ResetAllocatorPreservingPinsLocked();
                            }
                            syncTargetGenForRetry = _committedSnap.Sb.Generation;
                            // Disarm attempt rollback state BEFORE releasing _metaLock for the sync barrier:
                            // if CompletePendingDiskSyncOutsideMetaLock throws while a concurrent CreateFile
                            // stages a new _stagedTx, outer rollback must restore only the detached dirty batch!
                            enteredPhase2 = false;
                            hadStaged = false;
                            tx = null;
                            plan = null;
                            preBatchSp = null;
                            prevStagedSnap = null;
                            prevStagedNodeMap = null;
                            prevStagedOps = 0;
                            retryAfterPinSync = true;
                        }

                        if (!retryAfterPinSync)
                        {
                            // Atomically publish _inFlightData + _inFlightNodes + snapshot + clear _flushingFiles inside _wbLock
                            // so concurrent ReadAtByIno/StatByIno never observe a gap between _flushingFiles and plan.NextSnap,
                            // and any reader observing plan.NextSnap sees _inFlightData before Phase-3 data I/O completes.
                            lock (_wbLock)
                            {
                                Volatile.Write(ref _inFlightData, plan!.InFlightData);
                                Volatile.Write(ref _inFlightNodes, new InFlightNodeState(tx!.Gen, plan.InFlightNodes));
                                _stagedTx = null;
                                _stagedNodeMap = null;
                                _stagedOps = 0;
                                Volatile.Write(ref _hasStagedTx, 0);
                                _baseForNextTx = plan.NextSnap;
                                Volatile.Write(ref _snapshot, plan.NextSnap);
                                if (batch is not null)
                                {
                                    _flushingFiles = null;
                                    Volatile.Write(ref _flushingBytes, 0);
                                    if (_dirtyFiles.Count == 0)
                                        Volatile.Write(ref _hasDirtyData, 0);
                                }
                            }
                            phase1Published = true;
                        }
                    }
                }
                long metaHoldDt = Stopwatch.GetTimestamp() - metaHoldT0;
                if (metaHoldDt > 0) Interlocked.Add(ref Metrics.CommitMetaHoldTicks, metaHoldDt);

                if (retryAfterPinSync)
                {
                    retriedAfterPinSync = true;
                    CompletePendingDiskSyncOutsideMetaLock(syncTargetGenForRetry);
                    continue;
                }
                break;
            }

            if (committed || tx is null || plan is null)
            {
                if (syncToDisk && Volatile.Read(ref _needsDiskSync) != 0)
                    CompletePendingDiskSyncOutsideMetaLock(emptyTargetSyncedGen);
                return;
            }

            // Phase 3 (COMPLETELY OUTSIDE _metaLock):
            // Deferred file data writes (zero-copy for large segments), parallel non-mutating tree serialization,
            // tree writes + NodeCache warming, mandatory pre_sb_sync (never skipped), superblock writes, and
            // optional post_sb_sync. Concurrent RunMetadataTx operations run completely unblocked in parallel!
            ulong preSbFlushedGen = tx.BaseSnap.Sb.Generation;
            tx.CommitPhase2PersistToDisk(
                plan,
                onTreeNodesCached: () => Volatile.Write(ref _inFlightNodes, null),
                syncToDisk: syncToDisk,
                onPreSbSynced: () =>
                {
                    lock (_metaLock)
                        AdvanceDurableWatermarkLocked(preSbFlushedGen, releasePinsAndDiscards: false);
                },
                onDataIoFlushed: () =>
                {
                    plan.DataFence?.MarkFlushed();
                    RetireInFlightData(plan.InFlightData);
                    plan.ReturnOwnedDataBuffers();
                });

            // Phase 4 (MICROSECOND _metaLock): transition to Durable or WrittenUnsynced via unified commit state machine.
            lock (_metaLock)
            {
                _ = FinalizePublishedCommitLocked(
                    plan.NextSnap,
                    preSbSyncedGen: preSbFlushedGen,
                    syncedAfterSb: syncToDisk,
                    tx: tx,
                    publishSnapshotRefs: false);
            }

            Interlocked.Increment(ref Metrics.CommitsTotal);
            if (batch is not null)
            {
                Interlocked.Add(ref Metrics.BatchBytesTotal, batchBytes);
                Interlocked.Add(ref Metrics.BatchFilesTotal, batch.Count);
            }
            if (Options.EventLog is { } evLog)
            {
                var st = tx.LastCommitStats;
                evLog.LogSlowCommitIfExceeded(
                    trigger,
                    batchBytes,
                    batch?.Count ?? 0,
                    st.Iterations,
                    BtrfsMetrics.ToMilliseconds(st.TotalTicks),
                    BtrfsMetrics.ToMilliseconds(st.ConvergeTicks),
                    BtrfsMetrics.ToMilliseconds(st.TreeWriteTicks),
                    BtrfsMetrics.ToMilliseconds(st.PreSbSyncTicks),
                    BtrfsMetrics.ToMilliseconds(st.SbWriteTicks),
                    BtrfsMetrics.ToMilliseconds(st.PostSbSyncTicks),
                    st.DirtyNodes,
                    st.DelayedRefs);
            }
            committed = true;
        }
        catch (Exception ex)
        {
            lock (_metaLock)
            {
                _ = HandleCommitFailureLocked(
                    ex,
                    tx: tx,
                    plan: plan,
                    publishStarted: tx is not null && tx.SuperblockPublishStarted,
                    enteredPhase2: enteredPhase2,
                    phase1Published: phase1Published,
                    hadStaged: hadStaged,
                    preBatchSp: preBatchSp,
                    prevStagedSnap: prevStagedSnap,
                    prevStagedNodeMap: prevStagedNodeMap,
                    prevStagedOps: prevStagedOps,
                    batch: batch,
                    recordStickyOnPrePublishFailure: true);
            }
            throw;
        }
        finally
        {
            // Guarantee zero in-flight readers before returning any preparedBatch, plan, or batch pooled buffers!
            RetireInFlightData(plan?.InFlightData);
            plan?.ReturnOwnedDataBuffers();
            if (tx is not null && !hadStaged)
                tx.DisposePendingDataIo();
            preparedBatch?.Dispose();
            if (committed && batch is not null)
            {
                foreach (var df in batch)
                    df.Dispose();
                Volatile.Write(ref _flushingAllocatedBytes, 0);
            }
        }
        if (committed && syncToDisk && IsZoned)
            ReclaimEmptyZonedBlockGroupsAlreadyCommitLocked();
    }

    internal int ReclaimEmptyZonedBlockGroupsAlreadyCommitLocked()
    {
        if (!IsZoned || ReadOnly || Volatile.Read(ref _commitIndeterminate) != 0)
            return 0;
        if (Volatile.Read(ref _needsDiskSync) != 0)
            return 0;

        List<ulong>? emptyStarts = null;
        lock (_metaLock)
        {
            if (_stagedTx is not null || _persistentAllocator is null)
                return 0;
            int sysCnt = 0, metaCnt = 0;
            foreach (var bg in _persistentAllocator.Groups)
            {
                if ((bg.Item.Flags & BtrfsConstants.BlockGroupSystem) != 0) sysCnt++;
                if ((bg.Item.Flags & BtrfsConstants.BlockGroupMetadata) != 0) metaCnt++;
            }
            foreach (var bg in _persistentAllocator.Groups)
            {
                if (!bg.IsSequential || bg.Item.Used != 0 || bg.AllocOffset == 0)
                    continue;
                if (bg.Allocated.Count != 0 || bg.Pinned.Count != 0 || bg.PinnedByGen.Count != 0)
                    continue;
                if ((bg.Item.Flags & BtrfsConstants.BlockGroupSystem) != 0)
                {
                    if (sysCnt <= 1) continue;
                    sysCnt--;
                }
                if ((bg.Item.Flags & BtrfsConstants.BlockGroupMetadata) != 0)
                {
                    if (metaCnt <= 1) continue;
                    metaCnt--;
                }
                emptyStarts ??= [];
                emptyStarts.Add(bg.Item.Start);
            }
        }
        if (emptyStarts is null || emptyStarts.Count == 0)
            return 0;

        int reclaimed = 0;
        foreach (ulong start in emptyStarts)
        {
            bool removed = false;
            RunTxAlreadyLocked(rtx =>
            {
                var checkBg = rtx.Alloc.FindBg(start);
                if (checkBg is null || checkBg.Item.Used != 0 || checkBg.Allocated.Count != 0 ||
                    checkBg.Pinned.Count != 0 || checkBg.PinnedByGen.Count != 0)
                    return;
                rtx.RemoveEmptyChunk(start);
                removed = true;
            }, syncToDisk: true);
            if (removed) reclaimed++;
        }
        return reclaimed;
    }

    private void RunTxAlreadyLocked(Action<BtrfsTransaction> body, bool syncToDisk)
    {
        // Drain any racing staged metadata until _stagedTx is empty under _metaLock, then execute the exclusive
        // transaction and publish nextSnap ONLY AFTER all disk barriers succeed (preventing uncommitted cache pollution
        // and preventing concurrent RunMetadataTx from racing ahead of exclusive RunTx).
        bool retriedAfterPinSync = false;
        while (true)
        {
            ThrowIfStickyWriteError();
            bool needDrain;
            bool needPinSyncRetry = false;
            ulong syncTargetGenForRetry = 0;
            BtrfsTransaction.CommitTimingStats? stats = null;

            lock (_metaLock)
            {
                ThrowIfStickyWriteError();
                needDrain = _stagedTx is not null;
                if (!needDrain)
                {
                    var baseSnap = _committedSnap;
                    var alloc = GetOrCreateAllocatorLocked(baseSnap);
                    var tx = new BtrfsTransaction(this, baseSnap, alloc);
                    try
                    {
                        body(tx);
                        var plan = tx.CommitPhase1PrepareInMemory();
                        ulong preSbFlushedGen = tx.BaseSnap.Sb.Generation;
                        tx.CommitPhase2PersistToDisk(
                            plan,
                            onTreeNodesCached: null,
                            syncToDisk: true,
                            onPreSbSynced: () => AdvanceDurableWatermarkLocked(preSbFlushedGen, releasePinsAndDiscards: false));
                        _ = FinalizePublishedCommitLocked(
                            plan.NextSnap,
                            preSbSyncedGen: preSbFlushedGen,
                            syncedAfterSb: true,
                            tx: tx,
                            publishSnapshotRefs: true);
                        stats = tx.LastCommitStats;
                    }
                    catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NoSpace &&
                                                    !tx.SuperblockPublishStarted &&
                                                    !retriedAfterPinSync &&
                                                    Volatile.Read(ref _needsDiskSync) != 0)
                    {
                        ResetAllocatorPreservingPinsLocked();
                        syncTargetGenForRetry = _committedSnap.Sb.Generation;
                        needPinSyncRetry = true;
                    }
                    catch (Exception ex)
                    {
                        _ = HandleCommitFailureLocked(
                            ex,
                            tx: tx,
                            plan: null,
                            publishStarted: tx.SuperblockPublishStarted,
                            enteredPhase2: true,
                            phase1Published: false,
                            hadStaged: false,
                            preBatchSp: null,
                            prevStagedSnap: null,
                            prevStagedNodeMap: null,
                            prevStagedOps: 0,
                            batch: null,
                            recordStickyOnPrePublishFailure: false);
                        throw;
                    }
                }
            }

            if (needPinSyncRetry)
            {
                retriedAfterPinSync = true;
                CompletePendingDiskSyncOutsideMetaLock(syncTargetGenForRetry);
                continue;
            }

            if (!needDrain)
            {
                if (stats.HasValue && Options.EventLog is { } evLog)
                {
                    var st = stats.Value;
                    evLog.LogSlowCommitIfExceeded(
                        WritebackTrigger.ExplicitFlush,
                        0,
                        0,
                        st.Iterations,
                        BtrfsMetrics.ToMilliseconds(st.TotalTicks),
                        BtrfsMetrics.ToMilliseconds(st.ConvergeTicks),
                        BtrfsMetrics.ToMilliseconds(st.TreeWriteTicks),
                        BtrfsMetrics.ToMilliseconds(st.PreSbSyncTicks),
                        BtrfsMetrics.ToMilliseconds(st.SbWriteTicks),
                        BtrfsMetrics.ToMilliseconds(st.PostSbSyncTicks),
                        st.DirtyNodes,
                        st.DelayedRefs);
                }
                return;
            }

            CommitStagedAndDirtyAlreadyLocked(syncToDisk: true);
        }
    }

    /// <summary>
    /// Atomically commits all staged metadata operations and buffered writeback dirty files in one COW transaction
    /// and syncs the underlying device. Propagates any sticky async writeback failure loudly.
    /// </summary>
    public void Flush() => FlushInternal(WritebackTrigger.ExplicitFlush);

    internal void FlushInternal(WritebackTrigger trigger, bool recordTrigger = true)
    {
        ThrowIfStickyWriteError();
        if (ReadOnly)
            return;

        if (recordTrigger)
            Metrics.RecordTrigger(trigger);

        bool syncToDisk = ShouldSyncAfterSuperblock(trigger);
        long t0 = Stopwatch.GetTimestamp();
        lock (_commitLock)
        {
            long wait = Stopwatch.GetTimestamp() - t0;
            if (wait > 0) Interlocked.Add(ref Metrics.FlushingWaitTicks, wait);
            ThrowIfStickyWriteError();
            CommitStagedAndDirtyAlreadyLocked(syncToDisk: syncToDisk, trigger);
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
                Volatile.Write(ref _totalDirtyBytes, _totalDirtyBytes - removed.DirtyBytes);
                Volatile.Write(ref _totalDirtyAllocatedBytes, _totalDirtyAllocatedBytes - removed.AllocatedBytes);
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
                    if (IsZoned)
                        throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs zoned: NOCOW is not allowed on zoned Btrfs filesystems");
                    var curInode = GetInodeTx(fsTree, ino);
                    curInode.Flags |= BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum;
                    fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), curInode.Marshal());
                }
            }
            else
            {
                if (noCow && IsZoned)
                    throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs zoned: NOCOW is not allowed on zoned Btrfs filesystems");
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
    public int WriteAtByIno(ulong subvolId, ulong ino, ReadOnlySpan<byte> data, long offset) =>
        WriteAtByInoCore(subvolId, ino, string.Empty, data, offset, wantUpdatedFi: false, out _);

    /// <summary>
    /// Inode-direct WriteAt that also returns the updated <see cref="BtrfsFileInfo"/> in the same <c>_wbLock</c>
    /// acquisition, eliminating the redundant post-write B-tree <c>StatByIno</c> in WinFsp <c>CbWrite</c>.
    /// </summary>
    internal int WriteAtByInoWithStat(ulong subvolId, ulong ino, string name, ReadOnlySpan<byte> data, long offset, out BtrfsFileInfo updatedFi) =>
        WriteAtByInoCore(subvolId, ino, name, data, offset, wantUpdatedFi: true, out updatedFi);

    private int WriteAtByInoCore(ulong subvolId, ulong ino, string name, ReadOnlySpan<byte> data, long offset, bool wantUpdatedFi, out BtrfsFileInfo updatedFi)
    {
        updatedFi = default;
        if (offset < 0)
            throw new ArgumentOutOfRangeException(nameof(offset), $"btrfs: negative write offset {offset}");
        if (data.Length == 0)
        {
            if (wantUpdatedFi)
                updatedFi = StatByIno(subvolId, ino, name);
            return 0;
        }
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
            if (wantUpdatedFi)
                updatedFi = StatByIno(subvolId, ino, name);
            return copy.Length;
        }

        // Writeback buffered path (double-buffered: same-inode writes continue into _dirtyFiles while _flushingFiles commits!)
        ThrowIfStickyWriteError();
        bool asyncWb = EffectiveAsyncWriteback;
        long backpressureBytes = EffectiveBackpressureBytes;
        long smallWriteHardCap = backpressureBytes > long.MaxValue - SmallWriteBackpressureHeadroomBytes
            ? long.MaxValue
            : backpressureBytes + SmallWriteBackpressureHeadroomBytes;
        var key = new InodeKey(subvolId, ino);

        // Atomic admission & anti-starvation backpressure under _wbLock (strictly maintaining _commitLock -> _metaLock -> _wbLock):
        // - Large streaming writes (> 64 KiB, or files with > 256 KiB retained buffered memory) throttle at backpressureBytes.
        // - Small interactive writes (<= 64 KiB on files with <= 256 KiB retained buffered memory) receive a bounded
        //   +16 MiB headroom above backpressureBytes, charged against actual retained ArrayPool capacity (including
        //   Phase-3 in-flight flush buffers) so fragmented 1-byte writes cannot amplify RAM past the hard cap.
        bool needFlush;
        bool hasFastStat = false;
        while (true)
        {
            long waitLimit = 0;
            bool needBackpressure = false;
            needFlush = false;
            long wbT0 = Stopwatch.GetTimestamp();
            lock (_wbLock)
            {
                long wbWait = Stopwatch.GetTimestamp() - wbT0;
                if (wbWait > 0) Interlocked.Add(ref Metrics.WbLockWaitTicks, wbWait);
                if (ReadOnly)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
                ThrowIfStickyWriteError();

                DirtyFileState? flushingState = null;
                _flushingFiles?.TryGetValue(key, out flushingState);
                _dirtyFiles.TryGetValue(key, out var state);

                if (asyncWb)
                {
                    long retainedBuffered = Math.Max(
                        _totalDirtyBytes + Volatile.Read(ref _flushingBytes),
                        _totalDirtyAllocatedBytes + Volatile.Read(ref _flushingAllocatedBytes));
                    bool thresholdReached = _totalDirtyBytes >= Options.DirtyFlushThresholdBytes ||
                                            _totalDirtyAllocatedBytes >= Options.DirtyFlushThresholdBytes;
                    if (retainedBuffered >= backpressureBytes && thresholdReached)
                    {
                        long effectiveLimit = backpressureBytes;
                        if (data.Length <= SmallWriteMaxBytes)
                        {
                            long fileRetainedBytes = 0;
                            if (state is not null)
                                fileRetainedBytes += Math.Max(state.DirtyBytes, state.AllocatedBytes);
                            if (flushingState is not null)
                                fileRetainedBytes += Math.Max(flushingState.DirtyBytes, flushingState.AllocatedBytes);
                            if (fileRetainedBytes <= SmallWriteMaxFileDirtyBytes)
                                effectiveLimit = smallWriteHardCap;
                        }

                        if (retainedBuffered >= effectiveLimit)
                        {
                            needBackpressure = true;
                            waitLimit = effectiveLimit;
                        }
                        else
                        {
                            // Small-file headroom path: wake async flusher without blocking on _commitLock.
                            needFlush = true;
                        }
                    }
                }

                if (!needBackpressure)
                {
                    var snap = Volatile.Read(ref _snapshot);
                    if (state is null)
                    {
                        if (flushingState is not null)
                        {
                            // Same-inode double-buffering: inherit the logical size & cached base inode info from immutable flushing snapshot.
                            EnforceSimpleQuotaForBufferedWriteLocked(snap, subvolId, (ulong)offset + (ulong)data.Length, flushingState.LogicalSize);
                            state = new DirtyFileState(key, flushingState.LogicalSize)
                            {
                                CachedBaseFi = flushingState.CachedBaseFi,
                            };
                            _dirtyFiles[key] = state;
                        }
                        else
                        {
                            var committedInode = GetInodeSnap(snap, subvolId, ino);
                            if (committedInode.IsDir)
                                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: inode {ino} is a directory");
                            if ((committedInode.Flags & BtrfsConstants.InodeRoVerity) != 0)
                                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: inode {ino} is protected by fs-verity (read-only)");
                            if (snap.Subvols.TryGetValue(subvolId, out var ri) && (ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
                                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: subvolume {subvolId} is read-only");
                            EnforceSimpleQuotaForBufferedWriteLocked(snap, subvolId, (ulong)offset + (ulong)data.Length, committedInode.Size);
                            state = new DirtyFileState(key, committedInode.Size)
                            {
                                CachedBaseFi = FileInfoFromInode(subvolId, ino, string.Empty, committedInode),
                            };
                            _dirtyFiles[key] = state;
                        }
                    }
                    else
                    {
                        EnforceSimpleQuotaForBufferedWriteLocked(snap, subvolId, (ulong)offset + (ulong)data.Length, state.LogicalSize);
                    }

                    long prevAlloc = state.AllocatedBytes;
                    long delta = state.AddWrite((ulong)offset, data, DateTime.UtcNow);
                    long newTotal = _totalDirtyBytes + delta;
                    long newAllocTotal = _totalDirtyAllocatedBytes + (state.AllocatedBytes - prevAlloc);
                    Volatile.Write(ref _totalDirtyBytes, newTotal);
                    Volatile.Write(ref _totalDirtyAllocatedBytes, newAllocTotal);
                    Volatile.Write(ref _hasDirtyData, 1);
                    if (newTotal >= Options.DirtyFlushThresholdBytes || newAllocTotal >= Options.DirtyFlushThresholdBytes)
                        needFlush = true;

                    if (wantUpdatedFi && state.CachedBaseFi is { } baseFi)
                    {
                        updatedFi = baseFi with
                        {
                            Name = name,
                            Size = state.LogicalSize,
                            ATime = state.PendingATime ?? flushingState?.PendingATime ?? baseFi.ATime,
                            MTime = state.PendingMTime ?? flushingState?.PendingMTime ?? baseFi.MTime,
                            CTime = state.PendingCTime ?? flushingState?.PendingCTime ?? baseFi.CTime,
                        };
                        hasFastStat = true;
                    }
                }
            }

            if (needBackpressure)
            {
                Metrics.RecordTrigger(WritebackTrigger.Backpressure);
                TriggerBackgroundFlush(WritebackTrigger.Threshold);
                long bpT0 = Stopwatch.GetTimestamp();
                lock (_commitLock)
                {
                    long bpWait = Stopwatch.GetTimestamp() - bpT0;
                    if (bpWait > 0) Interlocked.Add(ref Metrics.FlushingWaitTicks, bpWait);
                    ThrowIfStickyWriteError();
                    // If dirty buffer is STILL at/above waitLimit after waiting for the in-flight commit, commit now.
                    if (Math.Max(Volatile.Read(ref _totalDirtyBytes), Volatile.Read(ref _totalDirtyAllocatedBytes)) >= waitLimit)
                        CommitStagedAndDirtyAlreadyLocked(syncToDisk: ShouldSyncAfterSuperblock(WritebackTrigger.Backpressure), WritebackTrigger.Backpressure);
                }
                continue;
            }
            break;
        }

        if (needFlush)
        {
            if (asyncWb)
                TriggerBackgroundFlush(WritebackTrigger.Threshold);
            else
                FlushInternal(WritebackTrigger.Threshold);
        }

        if (wantUpdatedFi && !hasFastStat)
            updatedFi = StatByIno(subvolId, ino, name);

        return data.Length;
    }

    internal void InvalidateDirtyCachedBaseFi(ulong subvolId, ulong ino)
    {
        if (Volatile.Read(ref _hasDirtyData) == 0)
            return;
        var key = new InodeKey(subvolId, ino);
        lock (_wbLock)
        {
            if (_dirtyFiles.TryGetValue(key, out var state))
                state.CachedBaseFi = null;
        }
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

        // Buffer truncate into Writeback state so Shrink + Regrow and Overwrite(0) are O(1) in-memory (double-buffer safe)!
        ThrowIfStickyWriteError();
        var key = new InodeKey(subvolId, ino);
        lock (_wbLock)
        {
            if (ReadOnly)
                throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
            ThrowIfStickyWriteError();
            var snap = Volatile.Read(ref _snapshot);
            DirtyFileState? flushing = null;
            _flushingFiles?.TryGetValue(key, out flushing);
            ulong baseSize;
            if (flushing is not null)
            {
                baseSize = flushing.LogicalSize;
            }
            else
            {
                var committedInode = GetInodeSnap(snap, subvolId, ino);
                if (committedInode.IsDir)
                    throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: inode {ino} is a directory");
                if ((committedInode.Flags & BtrfsConstants.InodeRoVerity) != 0)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: inode {ino} is protected by fs-verity (read-only)");
                if (snap.Subvols.TryGetValue(subvolId, out var ri) && (ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, $"btrfs: subvolume {subvolId} is read-only");
                baseSize = committedInode.Size;
            }

            if (!_dirtyFiles.TryGetValue(key, out var state))
            {
                if (baseSize == size)
                    return;
                state = new DirtyFileState(key, baseSize);
                _dirtyFiles[key] = state;
            }
            long prevAlloc = state.AllocatedBytes;
            long delta = state.ApplyTruncate(size, baseSize, DateTime.UtcNow);
            Volatile.Write(ref _totalDirtyBytes, _totalDirtyBytes + delta);
            Volatile.Write(ref _totalDirtyAllocatedBytes, _totalDirtyAllocatedBytes + (state.AllocatedBytes - prevAlloc));
            Volatile.Write(ref _hasDirtyData, 1);
            return;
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

    public void RenameInSubvol(ulong subvolId, string oldPath, string newPath) =>
        RenameInSubvolWithMutation(subvolId, oldPath, newPath, out _, out _, out _, out _);

    internal void RenameInSubvolWithMutation(
        ulong subvolId,
        string oldPath,
        string newPath,
        out DirMutationStamp? oldParentMut,
        out DirMutationStamp? newParentMut,
        out string outOldName,
        out string outNewName)
    {
        DirMutationStamp? localOldMut = null;
        DirMutationStamp? localNewMut = null;
        string localOldName = string.Empty;
        string localNewName = string.Empty;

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

            ulong oldParentPrevSeq = GetInodeTx(fsTree, oldParent.Ino).Sequence;
            ulong newParentPrevSeq = oldParent.Ino == newParent.Ino
                ? oldParentPrevSeq
                : GetInodeTx(fsTree, newParent.Ino).Sequence;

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

            localOldName = oldName;
            localNewName = newName;
            localOldMut = new DirMutationStamp(subvol, oldParent.Ino, oldParentPrevSeq, DirStamp.FromInode(GetInodeTx(fsTree, oldParent.Ino)));
            if (oldParent.Ino != newParent.Ino)
                localNewMut = new DirMutationStamp(subvol, newParent.Ino, newParentPrevSeq, DirStamp.FromInode(GetInodeTx(fsTree, newParent.Ino)));
        });

        oldParentMut = localOldMut;
        newParentMut = localNewMut;
        outOldName = localOldName;
        outNewName = localNewName;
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
            lock (_wbLock)
            {
                if (ReadOnly)
                    throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: filesystem is read-only");
                ThrowIfStickyWriteError();
                if (!_dirtyFiles.TryGetValue(key, out var state) &&
                    _flushingFiles is not null &&
                    _flushingFiles.TryGetValue(key, out var flushing))
                {
                    state = new DirtyFileState(key, flushing.LogicalSize);
                    _dirtyFiles[key] = state;
                    Volatile.Write(ref _hasDirtyData, 1);
                }

                if (state is not null)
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
        InvalidateDirtyCachedBaseFi(subvolId, ino);
    }

    // --- Off-Lock Batch Pre-Computation (Compression + Sector CSUMs) ---

    private sealed class PreparedSegmentWindow : IDisposable
    {
        public int GroupStart;
        public int GroupEnd;
        public ulong WinStart;
        public ulong WinEnd;
        public byte CompAlgo;
        public bool WithCsum;
        public bool AllChunksUncompressed;
        public byte[]? PrecomputedUncompCsums;
        public PreparedCompChunk[]? CompChunks;
        public byte[]? PooledWinBuf;
        public int WinBufOffset;
        public int WinLen;

        public void Dispose()
        {
            if (CompChunks is { } chunks)
            {
                CompChunks = null;
                for (int i = 0; i < chunks.Length; i++)
                {
                    if (chunks[i].CompBuf is { } cb)
                    {
                        chunks[i].CompBuf = null;
                        ArrayPool<byte>.Shared.Return(cb);
                    }
                }
            }
            if (PooledWinBuf is { } wb)
            {
                PooledWinBuf = null;
                ArrayPool<byte>.Shared.Return(wb);
            }
        }
    }

    private sealed class PreparedFileData(ulong expectedFlags) : IDisposable
    {
        public readonly ulong ExpectedFlags = expectedFlags;
        public readonly Dictionary<int, PreparedSegmentWindow> Windows = [];

        public void Dispose()
        {
            foreach (var w in Windows.Values)
                w.Dispose();
            Windows.Clear();
        }
    }

    private sealed class PreparedBatch : IDisposable
    {
        public readonly Dictionary<InodeKey, PreparedFileData> Files = [];

        public void Dispose()
        {
            foreach (var f in Files.Values)
                f.Dispose();
            Files.Clear();
        }
    }

    /// <summary>
    /// Runs completely outside <c>_metaLock</c> (under <c>_commitLock</c>) to pre-compress contiguous aligned
    /// dirty windows and compute sector checksums in parallel across cores before entering the short metadata lock.
    /// </summary>
    private PreparedBatch? PrepareDirtyBatchOutsideLock(List<DirtyFileState> batch)
    {
        var snap = CurrentSnapshot();
        ulong sectorSize = snap.Sb.SectorSize;
        int sectorSizeInt = (int)sectorSize;
        ushort csumType = snap.Sb.CsumType;
        int csumSz = Checksums.CsumSize(csumType);
        ulong maxInline = MaxInlineSizeFor(snap);
        ulong maxExtBytes = Math.Max(sectorSize, Options.MaxDataExtentBytes);
        byte defaultComp = Options.Compression;

        PreparedBatch? result = null;
        try
        {
            InjectPrepareBatchFaultForTest?.Invoke();
            foreach (var df in batch)
        {
            if (df.Segments.Count == 0 || df.LogicalSize <= maxInline)
                continue;

            ulong inodeFlags;
            try
            {
                ReadInodeHeaderFields(snap, df.Key.SubvolId, df.Key.Ino, out _, out uint mode, out inodeFlags);
                if ((mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeDir)
                    continue;
            }
            catch
            {
                continue;
            }

            bool isNoCow = (inodeFlags & (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum)) ==
                           (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum);
            if (isNoCow)
                continue;

            bool withCsum = (inodeFlags & BtrfsConstants.InodeNoDataSum) == 0;
            byte compAlgo = (inodeFlags & (BtrfsConstants.InodeNoCompress | BtrfsConstants.InodeNoDataCow)) != 0
                ? BtrfsConstants.CompressNone
                : (df.CompressionOverride ?? defaultComp);
            if (compAlgo != BtrfsConstants.CompressNone && df.LogicalSize <= sectorSize)
                continue; // Small compressible files (<= sectorSize) may be stored as compressed inline extents.
            if (compAlgo == BtrfsConstants.CompressNone && !withCsum)
                continue;

            PreparedFileData? filePrep = null;
            int segIdx = 0;
            while (segIdx < df.Segments.Count)
            {
                int groupStart = segIdx;
                ulong winStart = (df.Segments[segIdx].Offset / sectorSize) * sectorSize;
                ulong winEnd = SpaceAllocator.AlignUp(df.Segments[segIdx].End, sectorSize);
                segIdx++;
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

                if (!AreContiguousAlignedSegments(df.Segments, groupStart, segIdx, winStart, winEnd, (uint)sectorSizeInt))
                    continue;

                int winLenInt = checked((int)(winEnd - winStart));
                if (winLenInt < sectorSizeInt)
                    continue;

                if (compAlgo == BtrfsConstants.CompressNone)
                {
                    // Uncompressed aligned window: precompute sector CSUMs off-lock in a single window-level parallel dispatch.
                    int numSectors = winLenInt / sectorSizeInt;
                    byte[] csums = new byte[numSectors * csumSz];
                    long cT0 = Stopwatch.GetTimestamp();
                    Checksums.ComputeSectorCsumsSegmentsParallel(csumType, df.Segments, groupStart, segIdx, sectorSizeInt, csums, 0);
                    Interlocked.Add(ref Metrics.CsumTicks, Stopwatch.GetTimestamp() - cT0);
                    Interlocked.Add(ref Metrics.CsumBytes, winLenInt);

                    filePrep ??= new PreparedFileData(inodeFlags);
                    filePrep.Windows[groupStart] = new PreparedSegmentWindow
                    {
                        GroupStart = groupStart,
                        GroupEnd = segIdx,
                        WinStart = winStart,
                        WinEnd = winEnd,
                        CompAlgo = compAlgo,
                        WithCsum = withCsum,
                        PrecomputedUncompCsums = csums,
                        WinLen = winLenInt,
                    };
                }
                else
                {
                    // Compressed aligned window: avoid renting 8 MiB ArrayPool buffers whenever all segments
                    // are 128 KiB chunk-aligned (100% of sequential 1 MiB segments)!
                    byte[]? pooledBuf = null;
                    PreparedCompChunk[] chunks;
                    int segCount = segIdx - groupStart;
                    bool directSegs = segCount > 1 && AreSegmentsChunkAligned(df.Segments, groupStart, segIdx, Compression.MaxCompressedExtentBytes);

                    if (segCount == 1)
                    {
                        chunks = PrepareCompressedChunksParallel(
                            df.Segments[groupStart].Buffer,
                            0,
                            winLenInt,
                            winStart,
                            sectorSizeInt,
                            csumType,
                            withCsum,
                            compAlgo,
                            Metrics);
                    }
                    else if (directSegs)
                    {
                        chunks = PrepareCompressedChunksFromSegmentsParallel(
                            df.Segments,
                            groupStart,
                            segIdx,
                            winLenInt,
                            winStart,
                            sectorSizeInt,
                            csumType,
                            withCsum,
                            compAlgo,
                            Metrics);
                    }
                    else
                    {
                        pooledBuf = ArrayPool<byte>.Shared.Rent(winLenInt);
                        int dstOff = 0;
                        for (int k = groupStart; k < segIdx; k++)
                        {
                            var seg = df.Segments[k];
                            Buffer.BlockCopy(seg.Buffer, 0, pooledBuf, dstOff, seg.Length);
                            dstOff += seg.Length;
                        }
                        chunks = PrepareCompressedChunksParallel(
                            pooledBuf,
                            0,
                            winLenInt,
                            winStart,
                            sectorSizeInt,
                            csumType,
                            withCsum,
                            compAlgo,
                            Metrics);
                    }

                    bool anyCompressed = false;
                    bool anyUncompressed = false;
                    for (int i = 0; i < chunks.Length; i++)
                    {
                        if (chunks[i].IsCompressed) anyCompressed = true;
                        else anyUncompressed = true;
                    }

                    byte[]? preUncompCsums = null;
                    bool allUncomp = !anyCompressed;
                    if (allUncomp)
                    {
                        // 100% incompressible (e.g., high-entropy data skipped by micro-probe):
                        // drop temporary 8 MiB buffer (if any) and precompute sector CSUMs directly across 1 MiB segments off-lock!
                        if (pooledBuf is not null)
                        {
                            ArrayPool<byte>.Shared.Return(pooledBuf);
                            pooledBuf = null;
                        }
                        if (withCsum)
                        {
                            int numSectors = winLenInt / sectorSizeInt;
                            preUncompCsums = new byte[numSectors * csumSz];
                            long cT0 = Stopwatch.GetTimestamp();
                            Checksums.ComputeSectorCsumsSegmentsParallel(csumType, df.Segments, groupStart, segIdx, sectorSizeInt, preUncompCsums, 0);
                            Interlocked.Add(ref Metrics.CsumTicks, Stopwatch.GetTimestamp() - cT0);
                            Interlocked.Add(ref Metrics.CsumBytes, winLenInt);
                        }
                    }
                    else if (!anyUncompressed)
                    {
                        if (pooledBuf is not null)
                        {
                            ArrayPool<byte>.Shared.Return(pooledBuf);
                            pooledBuf = null;
                        }
                    }
                    else if (directSegs)
                    {
                        // Rare mixed window (both compressed & uncompressed chunks across multiple segments):
                        // coalesce once so EmitPreparedCompressedChunksTx has a single contiguous fallback source.
                        pooledBuf = ArrayPool<byte>.Shared.Rent(winLenInt);
                        int dstOff = 0;
                        for (int k = groupStart; k < segIdx; k++)
                        {
                            var seg = df.Segments[k];
                            Buffer.BlockCopy(seg.Buffer, 0, pooledBuf, dstOff, seg.Length);
                            dstOff += seg.Length;
                        }
                    }

                    filePrep ??= new PreparedFileData(inodeFlags);
                    filePrep.Windows[groupStart] = new PreparedSegmentWindow
                    {
                        GroupStart = groupStart,
                        GroupEnd = segIdx,
                        WinStart = winStart,
                        WinEnd = winEnd,
                        CompAlgo = compAlgo,
                        WithCsum = withCsum,
                        AllChunksUncompressed = allUncomp,
                        PrecomputedUncompCsums = preUncompCsums,
                        CompChunks = allUncomp ? null : chunks,
                        PooledWinBuf = pooledBuf,
                        WinBufOffset = 0,
                        WinLen = winLenInt,
                    };
                }
            }

            if (filePrep is not null)
            {
                result ??= new PreparedBatch();
                result.Files[df.Key] = filePrep;
            }
        }

        return result;
        }
        catch
        {
            result?.Dispose();
            throw;
        }
    }

    // --- Batch Writeback Commit Engine ---

    private void ApplyDirtyBatchTx(BtrfsTransaction tx, List<DirtyFileState> batch, PreparedBatch? preparedBatch = null)
    {
        foreach (var df in batch)
        {
            PreparedFileData? prep = null;
            preparedBatch?.Files.TryGetValue(df.Key, out prep);
            ApplyDirtyFileTx(tx, df, prep);
        }
    }

    private void ApplyDirtyFileTx(BtrfsTransaction tx, DirtyFileState df, PreparedFileData? preparedFile = null)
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
            if (preparedFile is not null && preparedFile.ExpectedFlags != inode.Flags)
                preparedFile = null;
            ulong oldSize = inode.Size;
            ulong curNBytes = inode.NBytes;
            ulong maxExistingExtentEnd = GetMaxExtentEndTx(fsTree, ino, out bool hasAnyExtent);
            FileExtent? inlineFeExisting = null;
            bool hasInline = hasAnyExtent && TryGetInlineExtentTx(fsTree, ino, out inlineFeExisting);

            // Fast inline path for small files staying within maxInline (or <= sectorSize when compressible).
            byte inlineCompAlgo = EffectiveCompressionFor(inode, df.CompressionOverride);
            bool canAttemptInline = (inode.Flags & BtrfsConstants.InodeNoDataCow) == 0 &&
                                    df.LogicalSize > 0 &&
                                    (!hasAnyExtent || hasInline) &&
                                    (df.LogicalSize <= maxInline ||
                                     (inlineCompAlgo != BtrfsConstants.CompressNone && df.LogicalSize <= sectorSize));
            if (canAttemptInline)
            {
                var buf = new byte[checked((int)df.LogicalSize)];
                if (hasInline && inlineFeExisting is not null)
                {
                    byte[] plain = inlineFeExisting.Compression != BtrfsConstants.CompressNone
                        ? Compression.DecompressExtent(inlineFeExisting.Compression, inlineFeExisting.InlineData, checked((int)inlineFeExisting.RamBytes), (int)sectorSize)
                        : inlineFeExisting.InlineData;
                    Buffer.BlockCopy(plain, 0, buf, 0, Math.Min(plain.Length, buf.Length));
                }
                foreach (var seg in df.Segments)
                    Buffer.BlockCopy(seg.Buffer, 0, buf, checked((int)seg.Offset), seg.Length);
                if (TryBuildInlineExtentTx(tx, buf, inode.Flags, inlineCompAlgo, out var inlineFe) && inlineFe is not null)
                {
                    fsTree.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), inlineFe.Marshal());
                    inode.Size = df.LogicalSize;
                    inode.NBytes = df.LogicalSize;
                    ApplyDirtyTimestamps(inode, df, tx.Gen);
                    fsTree.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
                    return;
                }
            }

            if (hasInline)
            {
                long promoDelta = PromoteInlineToRegularTx(tx, subvolId, fsTree, ino, inode);
                curNBytes = ApplyNBytesDelta(curNBytes, promoDelta);
                if (sectorSize > maxExistingExtentEnd)
                    maxExistingExtentEnd = sectorSize;
            }

            bool withCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;
            ulong minTouchedStart = (df.Segments[0].Offset / sectorSize) * sectorSize;
            ulong prevGroupEnd = minTouchedStart;
            bool hadPotentialHole = minTouchedStart > SpaceAllocator.AlignUp(oldSize, sectorSize);
            int segIdx = 0;
            while (segIdx < df.Segments.Count)
            {
                int groupStart = segIdx;
                ulong winStart = (df.Segments[segIdx].Offset / sectorSize) * sectorSize;
                ulong winEnd = SpaceAllocator.AlignUp(df.Segments[segIdx].End, sectorSize);
                if (winStart > prevGroupEnd)
                    hadPotentialHole = true;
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

                List<FileExtent>? overlappingExts;
                if (winStart >= maxExistingExtentEnd)
                {
                    Interlocked.Increment(ref Metrics.AppendFastPathHits);
                    overlappingExts = null;
                }
                else
                {
                    overlappingExts = ListOverlappingExtentsTx(fsTree, ino, winStart, winEnd);
                }

                PreparedSegmentWindow? prepWin = null;
                if (preparedFile is not null &&
                    preparedFile.Windows.TryGetValue(groupStart, out var candidateWin) &&
                    candidateWin.GroupEnd == segIdx &&
                    candidateWin.WinStart == winStart &&
                    candidateWin.WinEnd == winEnd)
                {
                    prepWin = candidateWin;
                }

                long groupDelta = ApplySegmentGroupTx(tx, subvolId, fsTree, ino, inode, overlappingExts, df.Segments, groupStart, segIdx, winStart, winEnd, withCsum, prepWin);
                curNBytes = ApplyNBytesDelta(curNBytes, groupDelta);
                if (winEnd > maxExistingExtentEnd)
                    maxExistingExtentEnd = winEnd;
                prevGroupEnd = winEnd;
            }

            inode = GetInodeTx(fsTree, ino);
            inode.Size = df.LogicalSize;
            if (inode.Size > oldSize && (hadPotentialHole || prevGroupEnd < SpaceAllocator.AlignUp(inode.Size, sectorSize)))
                EnsureExplicitHolesForRangeTx(tx, fsTree, ino, oldSize, inode.Size);
            inode.NBytes = curNBytes;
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

    private long ApplySegmentGroupTx(
        BtrfsTransaction tx,
        ulong subvolId,
        CowTree ct,
        ulong ino,
        InodeItem inode,
        List<FileExtent>? overlappingExts,
        List<DirtySegment> segments,
        int groupStart,
        int groupEnd,
        ulong winStart,
        ulong winEnd,
        bool withCsum,
        PreparedSegmentWindow? prepWin = null)
    {
        ulong winLen = winEnd - winStart;
        ulong maxExt = Math.Max(tx.BaseSnap.Sb.SectorSize, Options.MaxDataExtentBytes);
        byte compAlgo = EffectiveCompressionFor(inode);
        bool isNoCow = !IsZoned && (inode.Flags & (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum)) ==
                       (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum);
        bool contiguousAligned = AreContiguousAlignedSegments(segments, groupStart, groupEnd, winStart, winEnd, tx.BaseSnap.Sb.SectorSize);

        // Zero-copy aligned fast path: single or contiguous sector-aligned 1 MiB segments covering [winStart, winEnd) with zero gaps!
        if (compAlgo == BtrfsConstants.CompressNone && !isNoCow && contiguousAligned)
        {
            long trimDelta = overlappingExts is { Count: > 0 }
                ? TrimOverlappingExtentsTx(tx, subvolId, ct, ino, overlappingExts, winStart, winEnd)
                : 0;
            byte[]? preCsums = prepWin is { CompAlgo: BtrfsConstants.CompressNone } && prepWin.WithCsum == withCsum
                ? prepWin.PrecomputedUncompCsums
                : null;
            if (groupEnd - groupStart == 1)
            {
                var seg = segments[groupStart];
                EmitRegularExtentsFromArrayTx(tx, subvolId, ct, ino, seg.Buffer, 0, seg.Length, winStart, withCsum, maxExt, BtrfsConstants.CompressNone, preCsums, bufferLivesUntilPhase3: true);
            }
            else
            {
                ulong addr = tx.AllocMultiSegmentDataExtent(segments, groupStart, groupEnd, winLen, subvolId, ino, winStart, withCsum, preCsums, bufferLivesUntilPhase3: true);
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
            return trimDelta + (long)winLen;
        }

        // Pre-compressed aligned fast path (compression + CSUMs already completed off-lock in Phase 1!).
        if (prepWin is not null &&
            !isNoCow &&
            contiguousAligned &&
            prepWin.CompAlgo == compAlgo &&
            prepWin.WithCsum == withCsum)
        {
            if (prepWin.AllChunksUncompressed)
            {
                long trimDelta = overlappingExts is { Count: > 0 }
                    ? TrimOverlappingExtentsTx(tx, subvolId, ct, ino, overlappingExts, winStart, winEnd)
                    : 0;
                if (groupEnd - groupStart == 1)
                {
                    var seg = segments[groupStart];
                    EmitRegularExtentsFromArrayTx(tx, subvolId, ct, ino, seg.Buffer, 0, seg.Length, winStart, withCsum, maxExt, BtrfsConstants.CompressNone, prepWin.PrecomputedUncompCsums, bufferLivesUntilPhase3: true);
                }
                else
                {
                    ulong addr = tx.AllocMultiSegmentDataExtent(segments, groupStart, groupEnd, winLen, subvolId, ino, winStart, withCsum, prepWin.PrecomputedUncompCsums, bufferLivesUntilPhase3: true);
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
                return trimDelta + (long)winLen;
            }
            if (prepWin.CompChunks is { } preChunks)
            {
                long trimDelta = overlappingExts is { Count: > 0 }
                    ? TrimOverlappingExtentsTx(tx, subvolId, ct, ino, overlappingExts, winStart, winEnd)
                    : 0;
                byte[] uncompSrc = prepWin.PooledWinBuf ?? segments[groupStart].Buffer;
                EmitPreparedCompressedChunksTx(tx, subvolId, ct, ino, uncompSrc, preChunks, withCsum, maxExt, compAlgo, bufferLivesUntilPhase3: true);
                return trimDelta + (long)winLen;
            }
        }

        // General / compressed / unaligned / multi-segment coalesced path using ArrayPool<byte>.Shared.
        int winLenInt = checked((int)winLen);
        byte[] winBuf = ArrayPool<byte>.Shared.Rent(winLenInt);
        try
        {
            Span<byte> winSpan = winBuf.AsSpan(0, winLenInt);
            if (!contiguousAligned)
            {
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
            }

            // Overlay all dirty segments in this group.
            for (int i = groupStart; i < groupEnd; i++)
            {
                var seg = segments[i];
                seg.Buffer.AsSpan(0, seg.Length).CopyTo(winSpan.Slice((int)(seg.Offset - winStart), seg.Length));
            }

            if (isNoCow && overlappingExts is { Count: > 0 } && TryWriteNoCowInPlaceTx(tx, ct, ino, overlappingExts, winStart, winEnd, winSpan))
                return 0;

            long trimDelta = overlappingExts is { Count: > 0 }
                ? TrimOverlappingExtentsTx(tx, subvolId, ct, ino, overlappingExts, winStart, winEnd)
                : 0;
            EmitRegularExtentsFromArrayTx(tx, subvolId, ct, ino, winBuf, 0, winLenInt, winStart, withCsum, maxExt, compAlgo);
            return trimDelta + (long)winLen;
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

            // Never write directly to disk beneath an uncommitted deferred PendingDataIo write from this same tx
            // (e.g., buffered truncate COW-split a shared NOCOW tail sector into PendingDataIo, followed by a dirty write
            // to the same sector): force COW so Phase-3 FlushPendingDataIo cannot overwrite the newer bytes!
            if (fe.Generation == tx.Gen && tx.DeferDataWrites)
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

    private static ulong ExtentNBytesContribution(FileExtent fe) => fe.Type switch
    {
        BtrfsConstants.FileExtentInline => fe.RamBytes,
        BtrfsConstants.FileExtentReg => fe.DiskBytenr != 0 ? fe.NumBytes : 0UL,
        BtrfsConstants.FileExtentPrealloc => fe.NumBytes,
        _ => 0UL,
    };

    private static ulong ApplyNBytesDelta(ulong currentNBytes, long delta)
    {
        long next = (long)currentNBytes + delta;
        return next <= 0 ? 0UL : (ulong)next;
    }

    private static long TrimOverlappingExtentsTx(
        BtrfsTransaction tx,
        ulong subvolId,
        CowTree ct,
        ulong ino,
        List<FileExtent> exts,
        ulong winStart,
        ulong winEnd)
    {
        long nbytesDelta = 0;
        foreach (var fe in exts)
        {
            ulong extStart = fe.FileOffset;
            ulong extEnd = fe.FileOffset + fe.NumBytes;
            if (extEnd <= winStart || extStart >= winEnd)
                continue;
            bool isReal = (fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0;
            ulong oldContrib = ExtentNBytesContribution(fe);

            if (extStart >= winStart && extEnd <= winEnd)
            {
                ct.Delete(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart));
                if (isReal)
                    tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolId, ino, extStart - fe.Offset);
                nbytesDelta -= (long)oldContrib;
            }
            else if (extStart < winStart && extEnd <= winEnd)
            {
                var trimmed = fe.Clone();
                trimmed.Generation = tx.Gen;
                trimmed.NumBytes = winStart - extStart;
                if (!isReal) trimmed.RamBytes = trimmed.NumBytes;
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart), trimmed.Marshal());
                nbytesDelta += (long)ExtentNBytesContribution(trimmed) - (long)oldContrib;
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
                nbytesDelta += (long)ExtentNBytesContribution(trimmed) - (long)oldContrib;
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
                nbytesDelta += (long)(ExtentNBytesContribution(leftFe) + ExtentNBytesContribution(rightFe)) - (long)oldContrib;
            }
        }
        return nbytesDelta;
    }

    private struct PreparedCompChunk
    {
        public bool IsCompressed;
        public bool HeuristicSkipped;
        public bool CompressFailed;
        public byte[]? CompBuf;
        public int CompDiskLen;
        public byte[]? Csums;
        public ulong LogicalAddr;
        public ulong FileOff;
        public int BufOff;
        public int UncompLen;
    }

    private static bool AreSegmentsChunkAligned(List<DirtySegment> segments, int groupStart, int groupEnd, int step)
    {
        for (int i = groupStart; i < groupEnd - 1; i++)
        {
            if (segments[i].Length % step != 0)
                return false;
        }
        return true;
    }

    private static PreparedCompChunk[] PrepareCompressedChunksFromSegmentsParallel(
        List<DirtySegment> segments,
        int groupStart,
        int groupEnd,
        int winLenInt,
        ulong winStart,
        int sectorSize,
        ushort csumType,
        bool withCsum,
        byte compressionAlgo,
        BtrfsMetrics metrics)
    {
        int step = Compression.MaxCompressedExtentBytes;
        int numChunks = (winLenInt + step - 1) / step;
        int csumSz = withCsum ? Checksums.CsumSize(csumType) : 0;
        var chunks = new PreparedCompChunk[numChunks];

        // Build lightweight prefix-sum table of segment cumulative lengths (typically <= 8 entries).
        int segCount = groupEnd - groupStart;
        var segStarts = new int[segCount];
        int running = 0;
        for (int s = 0; s < segCount; s++)
        {
            segStarts[s] = running;
            running += segments[groupStart + s].Length;
        }

        void PrepareOne(int i)
        {
            int relOff = i * step;
            int chunkLen = Math.Min(step, winLenInt - relOff);
            ref var c = ref chunks[i];
            c.BufOff = relOff;
            c.FileOff = winStart + (ulong)relOff;
            c.UncompLen = chunkLen;

            if (chunkLen <= sectorSize)
                return;

            // Locate owning segment (every segment except possibly the last is a multiple of `step`).
            int segIdx = segCount - 1;
            for (int s = 0; s < segCount - 1; s++)
            {
                if (relOff < segStarts[s + 1])
                {
                    segIdx = s;
                    break;
                }
            }
            var seg = segments[groupStart + segIdx];
            int localOff = relOff - segStarts[segIdx];
            ReadOnlySpan<byte> src = seg.Buffer.AsSpan(localOff, chunkLen);

            if (!Compression.IsLikelyCompressible(src))
            {
                c.HeuristicSkipped = true;
                return;
            }

            byte[] compBuf = ArrayPool<byte>.Shared.Rent(chunkLen);
            if (Compression.TryCompressExtent(compressionAlgo, src, sectorSize, compBuf.AsSpan(0, chunkLen), out int compDiskLen))
            {
                c.IsCompressed = true;
                c.CompBuf = compBuf;
                c.CompDiskLen = compDiskLen;
                if (withCsum)
                {
                    var csums = new byte[(compDiskLen / sectorSize) * csumSz];
                    Checksums.ComputeSectorCsums(csumType, compBuf.AsSpan(0, compDiskLen), sectorSize, csums);
                    c.Csums = csums;
                }
            }
            else
            {
                ArrayPool<byte>.Shared.Return(compBuf);
                c.CompressFailed = true;
            }
        }

        long prepT0 = Stopwatch.GetTimestamp();
        int maxDop = Math.Min(Environment.ProcessorCount, 16);
        if (numChunks == 1 || maxDop <= 1)
        {
            for (int i = 0; i < numChunks; i++)
                PrepareOne(i);
        }
        else
        {
            Parallel.For(0, numChunks, new ParallelOptions { MaxDegreeOfParallelism = maxDop }, PrepareOne);
        }
        long prepTicks = Stopwatch.GetTimestamp() - prepT0;

        long attempts = 0, hits = 0, misses = 0, skips = 0, inBytes = 0, outBytes = 0, compCsumBytes = 0;
        for (int i = 0; i < numChunks; i++)
        {
            ref var c = ref chunks[i];
            if (c.HeuristicSkipped) skips++;
            else if (c.IsCompressed)
            {
                attempts++;
                hits++;
                inBytes += c.UncompLen;
                outBytes += c.CompDiskLen;
                if (withCsum) compCsumBytes += c.CompDiskLen;
            }
            else if (c.CompressFailed)
            {
                attempts++;
                misses++;
                inBytes += c.UncompLen;
            }
        }
        if (prepTicks > 0) Interlocked.Add(ref metrics.CompressTicks, prepTicks);
        if (attempts > 0) Interlocked.Add(ref metrics.CompressAttempts, attempts);
        if (hits > 0) Interlocked.Add(ref metrics.CompressHits, hits);
        if (misses > 0) Interlocked.Add(ref metrics.CompressMisses, misses);
        if (skips > 0) Interlocked.Add(ref metrics.CompressHeuristicSkips, skips);
        if (inBytes > 0) Interlocked.Add(ref metrics.CompressInBytes, inBytes);
        if (outBytes > 0) Interlocked.Add(ref metrics.CompressOutBytes, outBytes);
        if (compCsumBytes > 0) Interlocked.Add(ref metrics.CsumBytes, compCsumBytes);

        return chunks;
    }

    private static PreparedCompChunk[] PrepareCompressedChunksParallel(
        byte[] buf,
        int bufOffset,
        int winLenInt,
        ulong winStart,
        int sectorSize,
        ushort csumType,
        bool withCsum,
        byte compressionAlgo,
        BtrfsMetrics metrics)
    {
        int step = Compression.MaxCompressedExtentBytes;
        int numChunks = (winLenInt + step - 1) / step;
        int csumSz = withCsum ? Checksums.CsumSize(csumType) : 0;
        var chunks = new PreparedCompChunk[numChunks];

        void PrepareOne(int i)
        {
            int relOff = i * step;
            int chunkLen = Math.Min(step, winLenInt - relOff);
            ref var c = ref chunks[i];
            c.BufOff = bufOffset + relOff;
            c.FileOff = winStart + (ulong)relOff;
            c.UncompLen = chunkLen;

            if (chunkLen <= sectorSize)
                return;

            ReadOnlySpan<byte> src = buf.AsSpan(c.BufOff, chunkLen);
            if (!Compression.IsLikelyCompressible(src))
            {
                c.HeuristicSkipped = true;
                return;
            }

            byte[] compBuf = ArrayPool<byte>.Shared.Rent(chunkLen);
            if (Compression.TryCompressExtent(compressionAlgo, src, sectorSize, compBuf.AsSpan(0, chunkLen), out int compDiskLen))
            {
                c.IsCompressed = true;
                c.CompBuf = compBuf;
                c.CompDiskLen = compDiskLen;
                if (withCsum)
                {
                    var csums = new byte[(compDiskLen / sectorSize) * csumSz];
                    Checksums.ComputeSectorCsums(csumType, compBuf.AsSpan(0, compDiskLen), sectorSize, csums);
                    c.Csums = csums;
                }
            }
            else
            {
                ArrayPool<byte>.Shared.Return(compBuf);
                c.CompressFailed = true;
            }
        }

        long prepT0 = Stopwatch.GetTimestamp();
        int maxDop = Math.Min(Environment.ProcessorCount, 16);
        if (numChunks == 1 || maxDop <= 1)
        {
            for (int i = 0; i < numChunks; i++)
                PrepareOne(i);
        }
        else
        {
            Parallel.For(0, numChunks, new ParallelOptions { MaxDegreeOfParallelism = maxDop }, PrepareOne);
        }
        long prepTicks = Stopwatch.GetTimestamp() - prepT0;

        long attempts = 0, hits = 0, misses = 0, skips = 0, inBytes = 0, outBytes = 0, compCsumBytes = 0;
        for (int i = 0; i < numChunks; i++)
        {
            ref var c = ref chunks[i];
            if (c.HeuristicSkipped)
            {
                skips++;
            }
            else if (c.IsCompressed)
            {
                attempts++;
                hits++;
                inBytes += c.UncompLen;
                outBytes += c.CompDiskLen;
                if (withCsum) compCsumBytes += c.CompDiskLen;
            }
            else if (c.CompressFailed)
            {
                attempts++;
                misses++;
                inBytes += c.UncompLen;
            }
        }
        if (prepTicks > 0) Interlocked.Add(ref metrics.CompressTicks, prepTicks);
        if (attempts > 0) Interlocked.Add(ref metrics.CompressAttempts, attempts);
        if (hits > 0) Interlocked.Add(ref metrics.CompressHits, hits);
        if (misses > 0) Interlocked.Add(ref metrics.CompressMisses, misses);
        if (skips > 0) Interlocked.Add(ref metrics.CompressHeuristicSkips, skips);
        if (inBytes > 0) Interlocked.Add(ref metrics.CompressInBytes, inBytes);
        if (outBytes > 0) Interlocked.Add(ref metrics.CompressOutBytes, outBytes);
        if (compCsumBytes > 0) Interlocked.Add(ref metrics.CsumBytes, compCsumBytes);

        return chunks;
    }

    private static void EmitPreparedCompressedChunksTx(
        BtrfsTransaction tx,
        ulong subvolId,
        CowTree ct,
        ulong ino,
        byte[] buf,
        PreparedCompChunk[] chunks,
        bool withCsum,
        ulong maxExt,
        byte compressionAlgo,
        bool bufferLivesUntilPhase3 = false)
    {
        int numChunks = chunks.Length;
        int maxExtInt = checked((int)Math.Min(maxExt, (ulong)int.MaxValue));
        int idx = 0;
        while (idx < numChunks)
        {
            if (!chunks[idx].IsCompressed)
            {
                // Coalesce consecutive incompressible chunks back into a single large uncompressed extent (up to maxExt = 8 MiB)!
                int runStartBufOff = chunks[idx].BufOff;
                ulong runFileOff = chunks[idx].FileOff;
                int runLen = chunks[idx].UncompLen;
                int nextIdx = idx + 1;
                while (nextIdx < numChunks && !chunks[nextIdx].IsCompressed && runLen + chunks[nextIdx].UncompLen <= maxExtInt)
                {
                    runLen += chunks[nextIdx].UncompLen;
                    nextIdx++;
                }

                ulong addr = tx.AllocDataExtentFromArray(buf, runStartBufOff, runLen, subvolId, ino, runFileOff, withCsum, bufferLivesUntilPhase3: bufferLivesUntilPhase3);
                var fe = new FileExtent
                {
                    FileOffset = runFileOff,
                    Generation = tx.Gen,
                    RamBytes = (ulong)runLen,
                    Compression = BtrfsConstants.CompressNone,
                    Type = BtrfsConstants.FileExtentReg,
                    DiskBytenr = addr,
                    DiskNumBytes = (ulong)runLen,
                    Offset = 0,
                    NumBytes = (ulong)runLen,
                };
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, runFileOff), fe.Marshal());
                idx = nextIdx;
                continue;
            }

            // Contiguous run of compressed chunks: register extents first, then coalesce adjacent physical writes!
            int compEnd = idx + 1;
            while (compEnd < numChunks && chunks[compEnd].IsCompressed)
                compEnd++;

            for (int k = idx; k < compEnd; k++)
            {
                ref var c = ref chunks[k];
                ulong addr = tx.RegisterPreparedCompressedExtent((ulong)c.CompDiskLen, compressionAlgo, c.Csums, subvolId, ino, c.FileOff);
                c.LogicalAddr = addr;
                var fe = new FileExtent
                {
                    FileOffset = c.FileOff,
                    Generation = tx.Gen,
                    RamBytes = (ulong)c.UncompLen,
                    Compression = compressionAlgo,
                    Type = BtrfsConstants.FileExtentReg,
                    DiskBytenr = addr,
                    DiskNumBytes = (ulong)c.CompDiskLen,
                    Offset = 0,
                    NumBytes = (ulong)c.UncompLen,
                };
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, c.FileOff), fe.Marshal());
            }

            const int maxCoalescedCompWrite = 4 * 1024 * 1024;
            int p = idx;
            while (p < compEnd)
            {
                ulong runLogical = chunks[p].LogicalAddr;
                var runChunk = tx.ActiveChunks.FindChunk(runLogical, (ulong)chunks[p].CompDiskLen);
                ulong runChunkEnd = runChunk.Logical + runChunk.Length;
                ulong runLogicalEnd = runLogical + (ulong)chunks[p].CompDiskLen;
                int runWriteBytes = chunks[p].CompDiskLen;
                int q = p + 1;
                while (q < compEnd &&
                       chunks[q].LogicalAddr == runLogicalEnd &&
                       runLogicalEnd + (ulong)chunks[q].CompDiskLen <= runChunkEnd &&
                       runWriteBytes + chunks[q].CompDiskLen <= maxCoalescedCompWrite)
                {
                    runLogicalEnd += (ulong)chunks[q].CompDiskLen;
                    runWriteBytes += chunks[q].CompDiskLen;
                    q++;
                }

                if (q - p == 1)
                {
                    tx.EnqueueOrWriteData(runLogical, chunks[p].CompBuf!, 0, chunks[p].CompDiskLen, bufferLivesUntilPhase3);
                }
                else
                {
                    byte[] batchBuf = ArrayPool<byte>.Shared.Rent(runWriteBytes);
                    bool handedOff = false;
                    try
                    {
                        int dst = 0;
                        for (int k = p; k < q; k++)
                        {
                            Buffer.BlockCopy(chunks[k].CompBuf!, 0, batchBuf, dst, chunks[k].CompDiskLen);
                            dst += chunks[k].CompDiskLen;
                        }
                        handedOff = true;
                        tx.EnqueueOrWriteOwnedPooledData(runLogical, batchBuf, runWriteBytes);
                    }
                    finally
                    {
                        if (!handedOff)
                            ArrayPool<byte>.Shared.Return(batchBuf);
                    }
                }
                p = q;
            }

            idx = compEnd;
        }
    }

    /// <summary>
    /// Emits regular extents for a sector-aligned managed array window:
    /// - When uncompressed: parallel Blake2b/SHA256 sector csums (or precomputed csums) + single maxExt WriteLogical.
    /// - When compressed: runs fast entropy micro-probe + multi-core parallel compression &amp; csum calculation;
    ///   merges consecutive incompressible 128 KiB chunks back into single large uncompressed extents (up to maxExt = 8 MiB);
    ///   coalesces adjacent compressed extents into batched WriteLogical calls.
    /// </summary>
    private static void EmitRegularExtentsFromArrayTx(
        BtrfsTransaction tx,
        ulong subvolId,
        CowTree ct,
        ulong ino,
        byte[] buf,
        int bufOffset,
        int winLenInt,
        ulong winStart,
        bool withCsum,
        ulong maxExt,
        byte compressionAlgo = BtrfsConstants.CompressNone,
        byte[]? precomputedUncompCsums = null,
        bool bufferLivesUntilPhase3 = false)
    {
        if (winLenInt <= 0)
            return;

        if (compressionAlgo == BtrfsConstants.CompressNone)
        {
            int maxExtInt = checked((int)Math.Min(maxExt, (ulong)int.MaxValue));
            for (int pos = 0; pos < winLenInt; pos += maxExtInt)
            {
                int chunkLen = Math.Min(maxExtInt, winLenInt - pos);
                ulong fileOff = winStart + (ulong)pos;
                byte[]? chunkCsums = (pos == 0 && chunkLen == winLenInt) ? precomputedUncompCsums : null;
                ulong addr = tx.AllocDataExtentFromArray(buf, bufOffset + pos, chunkLen, subvolId, ino, fileOff, withCsum, chunkCsums, bufferLivesUntilPhase3);
                var fe = new FileExtent
                {
                    FileOffset = fileOff,
                    Generation = tx.Gen,
                    RamBytes = (ulong)chunkLen,
                    Compression = BtrfsConstants.CompressNone,
                    Type = BtrfsConstants.FileExtentReg,
                    DiskBytenr = addr,
                    DiskNumBytes = (ulong)chunkLen,
                    Offset = 0,
                    NumBytes = (ulong)chunkLen,
                };
                ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, fileOff), fe.Marshal());
            }
            return;
        }

        int sectorSize = (int)tx.BaseSnap.Sb.SectorSize;
        ushort csumType = tx.BaseSnap.Sb.CsumType;
        var chunks = PrepareCompressedChunksParallel(buf, bufOffset, winLenInt, winStart, sectorSize, csumType, withCsum, compressionAlgo, tx.Fs.Metrics);
        try
        {
            EmitPreparedCompressedChunksTx(tx, subvolId, ct, ino, buf, chunks, withCsum, maxExt, compressionAlgo);
        }
        finally
        {
            for (int i = 0; i < chunks.Length; i++)
            {
                if (chunks[i].CompBuf is { } cb)
                {
                    chunks[i].CompBuf = null;
                    ArrayPool<byte>.Shared.Return(cb);
                }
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
        if (alignedData.Length == 0)
            return;
        byte[] rented = ArrayPool<byte>.Shared.Rent(alignedData.Length);
        try
        {
            alignedData.CopyTo(rented);
            EmitRegularExtentsFromArrayTx(tx, subvolId, ct, ino, rented, 0, alignedData.Length, winStart, withCsum, maxExt, compressionAlgo);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(rented);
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
        ulong extraFlags = 0,
        uint uid = 0,
        uint gid = 0)
    {
        const ulong inheritableMask = BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum | BtrfsConstants.InodeNoCompress;
        var parentInode = GetInodeTx(ct, parentIno);
        ulong inheritedFlags = (parentInode.Flags & inheritableMask) | extraFlags;
        if (tx.Fs.IsZoned)
            inheritedFlags &= ~BtrfsConstants.InodeNoDataCow;

        ulong ino = AllocInodeNumberTx(ct);
        var newInode = new InodeItem
        {
            Generation = tx.Gen,
            TransId = tx.Gen,
            Size = 0,
            NBytes = 0,
            NLink = 1,
            Uid = uid,
            Gid = gid,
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
            // Extents written earlier in this same tx may still be queued in PendingDataIo (or on disk without BaseSnap csums).
            if (extentGen == tx.Gen)
            {
                if (!tx.TryReadPendingData(logical, buf))
                    tx.ActiveChunks.ReadLogical(Devices, logical, buf);
            }
            else
            {
                ReadExtentVerifiedSnap(tx.BaseSnap, logical, buf, verifyCsum);
            }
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
            if (!tx.TryReadPendingData(fe.DiskBytenr, s))
                tx.ActiveChunks.ReadLogical(Devices, fe.DiskBytenr, s);
            return Compression.DecompressExtent(fe.Compression, s, checked((int)fe.RamBytes), (int)tx.BaseSnap.Sb.SectorSize);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    private static bool TryGetInlineExtentTx(CowTree ct, ulong ino, out FileExtent? inlineFe)
    {
        if (ct.TryGet(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), out var item))
        {
            var fe = FileExtent.Parse(0, item.Span);
            if (fe.Type == BtrfsConstants.FileExtentInline)
            {
                inlineFe = fe;
                return true;
            }
        }
        inlineFe = null;
        return false;
    }

    private static ulong GetMaxExtentEndTx(CowTree ct, ulong ino, out bool hasAnyExtent)
    {
        if (ct.TrySearchLower(new DiskKey(ino, BtrfsConstants.ExtentDataKey, ulong.MaxValue), out var last) &&
            last.Key.ObjectId == ino && last.Key.Type == BtrfsConstants.ExtentDataKey)
        {
            hasAnyExtent = true;
            var fe = FileExtent.Parse(last.Key.Offset, last.Span);
            return fe.Type == BtrfsConstants.FileExtentInline ? fe.RamBytes : (fe.FileOffset + fe.NumBytes);
        }
        hasAnyExtent = false;
        return 0;
    }

    private List<FileExtent> ListOverlappingExtentsTx(CowTree ct, ulong ino, ulong winStart, ulong winEnd)
    {
        long t0 = Stopwatch.GetTimestamp();
        var list = new List<FileExtent>(4);
        long scanned = 0;

        if (winEnd > winStart)
        {
            if (ct.TrySearchLower(new DiskKey(ino, BtrfsConstants.ExtentDataKey, winStart), out var prev) &&
                prev.Key.ObjectId == ino && prev.Key.Type == BtrfsConstants.ExtentDataKey)
            {
                scanned++;
                var fe = FileExtent.Parse(prev.Key.Offset, prev.Span);
                ulong feEnd = fe.Type == BtrfsConstants.FileExtentInline ? fe.RamBytes : (fe.FileOffset + fe.NumBytes);
                if (feEnd > winStart && fe.FileOffset < winEnd)
                    list.Add(fe);
            }

            if (winStart < ulong.MaxValue)
            {
                ulong scanStart = winStart + 1;
                ulong scanEnd = winEnd == ulong.MaxValue ? ulong.MaxValue : winEnd - 1;
                if (scanEnd >= scanStart)
                {
                    ct.ScanRange(
                        new DiskKey(ino, BtrfsConstants.ExtentDataKey, scanStart),
                        new DiskKey(ino, BtrfsConstants.ExtentDataKey, scanEnd),
                        item =>
                        {
                            scanned++;
                            list.Add(FileExtent.Parse(item.Key.Offset, item.Span));
                            return true;
                        });
                }
            }
        }

        Interlocked.Add(ref Metrics.ListExtentsTicks, Stopwatch.GetTimestamp() - t0);
        Interlocked.Increment(ref Metrics.ListExtentsCalls);
        if (scanned > 0)
            Interlocked.Add(ref Metrics.ListExtentsItemsScanned, scanned);
        return list;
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

    private long PromoteInlineToRegularTx(BtrfsTransaction tx, ulong subvolId, CowTree ct, ulong ino, InodeItem inode)
    {
        if (!ct.TryGet(new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0), out var item))
            return 0;
        var fe = FileExtent.Parse(0, item.Span);
        if (fe.Type != BtrfsConstants.FileExtentInline)
            return 0;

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
            return (long)sectorSize - (long)fe.RamBytes;
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    private bool TryBuildInlineExtentTx(
        BtrfsTransaction tx,
        byte[] plain,
        ulong inodeFlags,
        byte compressAlgo,
        out FileExtent? inlineFe)
    {
        inlineFe = null;
        if (plain.Length == 0 || (inodeFlags & BtrfsConstants.InodeNoDataCow) != 0)
            return false;

        ulong plainLen = (ulong)plain.Length;
        ulong maxInline = MaxInlineSizeFor(tx.BaseSnap);
        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
        if ((inodeFlags & BtrfsConstants.InodeNoCompress) != 0)
            compressAlgo = BtrfsConstants.CompressNone;

        if (compressAlgo != BtrfsConstants.CompressNone && plain.Length > 1 && plainLen <= sectorSize)
        {
            long cT0 = Stopwatch.GetTimestamp();
            bool ok = Compression.TryCompressInline(compressAlgo, plain, (int)sectorSize, (int)maxInline, out byte[]? comp);
            long cElapsed = Stopwatch.GetTimestamp() - cT0;

            if (cElapsed > 0)
                Interlocked.Add(ref Metrics.CompressTicks, cElapsed);
            Interlocked.Increment(ref Metrics.CompressAttempts);
            Interlocked.Add(ref Metrics.CompressInBytes, plain.Length);
            if (ok && comp is not null)
            {
                Interlocked.Increment(ref Metrics.CompressHits);
                Interlocked.Increment(ref Metrics.CompressInlineHits);
                Interlocked.Add(ref Metrics.CompressOutBytes, comp.Length);

                if (compressAlgo == BtrfsConstants.CompressZstd)
                    tx.ExtraIncompatFlags |= BtrfsConstants.IncompatCompressZstd;
                else if (compressAlgo == BtrfsConstants.CompressLzo)
                    tx.ExtraIncompatFlags |= BtrfsConstants.IncompatCompressLzo;

                inlineFe = new FileExtent
                {
                    FileOffset = 0,
                    Generation = tx.Gen,
                    RamBytes = plainLen,
                    Compression = compressAlgo,
                    Type = BtrfsConstants.FileExtentInline,
                    InlineData = comp,
                };
                return true;
            }
            Interlocked.Increment(ref Metrics.CompressMisses);
        }

        if (plainLen <= maxInline)
        {
            inlineFe = new FileExtent
            {
                FileOffset = 0,
                Generation = tx.Gen,
                RamBytes = plainLen,
                Compression = BtrfsConstants.CompressNone,
                Type = BtrfsConstants.FileExtentInline,
                InlineData = plain,
            };
            return true;
        }
        return false;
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
        ulong oldSize = inode.Size;
        ulong curNBytes = inode.NBytes;
        ulong newSize = Math.Max(oldSize, off + (ulong)data.Length);
        ulong maxInline = MaxInlineSizeFor(tx.BaseSnap);
        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
        byte compAlgo = EffectiveCompressionFor(inode, compressionOverride);
        bool hasNoDataCow = !IsZoned && (inode.Flags & BtrfsConstants.InodeNoDataCow) != 0;
        bool isNoCow = !IsZoned && (inode.Flags & (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum)) ==
                       (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum);

        ulong maxExistingExtentEnd = GetMaxExtentEndTx(ct, ino, out bool hasAnyExtent);
        FileExtent? inlineFeExisting = null;
        bool hasInline = hasAnyExtent && TryGetInlineExtentTx(ct, ino, out inlineFeExisting);
        bool canAttemptInline = !hasNoDataCow &&
                                newSize > 0 &&
                                (!hasAnyExtent || hasInline) &&
                                (newSize <= maxInline || (compAlgo != BtrfsConstants.CompressNone && newSize <= sectorSize));

        if (canAttemptInline)
        {
            var buf = new byte[checked((int)newSize)];
            if (hasInline && inlineFeExisting is not null)
            {
                byte[] plain = inlineFeExisting.Compression != BtrfsConstants.CompressNone
                    ? Compression.DecompressExtent(inlineFeExisting.Compression, inlineFeExisting.InlineData, checked((int)inlineFeExisting.RamBytes), (int)sectorSize)
                    : inlineFeExisting.InlineData;
                Buffer.BlockCopy(plain, 0, buf, 0, Math.Min(plain.Length, buf.Length));
            }
            data.CopyTo(buf.AsSpan(checked((int)off), data.Length));
            if (TryBuildInlineExtentTx(tx, buf, inode.Flags, compAlgo, out var inlineFe) && inlineFe is not null)
            {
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
        }

        if (hasInline)
        {
            long promoDelta = PromoteInlineToRegularTx(tx, subvolId, ct, ino, inode);
            curNBytes = ApplyNBytesDelta(curNBytes, promoDelta);
            if (sectorSize > maxExistingExtentEnd)
                maxExistingExtentEnd = sectorSize;
        }

        ulong winStart = (off / sectorSize) * sectorSize;
        ulong winEnd = SpaceAllocator.AlignUp(off + (ulong)data.Length, sectorSize);
        ulong winLen = winEnd - winStart;
        bool withCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;
        ulong maxExt = Math.Max(sectorSize, Options.MaxDataExtentBytes);

        List<FileExtent>? overlappingExts;
        if (winStart >= maxExistingExtentEnd)
        {
            Interlocked.Increment(ref Metrics.AppendFastPathHits);
            overlappingExts = null;
        }
        else
        {
            overlappingExts = ListOverlappingExtentsTx(ct, ino, winStart, winEnd);
        }

        if (winStart == off && winEnd == off + (ulong)data.Length)
        {
            if (!(isNoCow && overlappingExts is { Count: > 0 } && TryWriteNoCowInPlaceTx(tx, ct, ino, overlappingExts, winStart, winEnd, data)))
            {
                long trimDelta = overlappingExts is { Count: > 0 }
                    ? TrimOverlappingExtentsTx(tx, subvolId, ct, ino, overlappingExts, winStart, winEnd)
                    : 0;
                EmitRegularExtentsTx(tx, subvolId, ct, ino, data, winStart, withCsum, maxExt, compAlgo);
                curNBytes = ApplyNBytesDelta(curNBytes, trimDelta + (long)winLen);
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

                if (!(isNoCow && overlappingExts is { Count: > 0 } && TryWriteNoCowInPlaceTx(tx, ct, ino, overlappingExts, winStart, winEnd, winSpan)))
                {
                    long trimDelta = overlappingExts is { Count: > 0 }
                        ? TrimOverlappingExtentsTx(tx, subvolId, ct, ino, overlappingExts, winStart, winEnd)
                        : 0;
                    EmitRegularExtentsFromArrayTx(tx, subvolId, ct, ino, winBuf, 0, winLenInt, winStart, withCsum, maxExt, compAlgo);
                    curNBytes = ApplyNBytesDelta(curNBytes, trimDelta + (long)winLen);
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(winBuf);
            }
        }

        inode.Size = newSize;
        if (inode.Size > oldSize)
            EnsureExplicitHolesForRangeTx(tx, ct, ino, oldSize, inode.Size);
        inode.NBytes = curNBytes;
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
        ulong curNBytes = inode.NBytes;

        if (newSize == 0)
        {
            var allExts = ListInodeExtentsTx(ct, ino);
            foreach (var fe in allExts)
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

        if (TryGetInlineExtentTx(ct, ino, out var inlineFeExisting) && inlineFeExisting is not null)
        {
            byte truncAlgo = Options.Compression != BtrfsConstants.CompressNone
                ? Options.Compression
                : inlineFeExisting.Compression;
            if ((inode.Flags & (BtrfsConstants.InodeNoCompress | BtrfsConstants.InodeNoDataCow)) != 0)
                truncAlgo = BtrfsConstants.CompressNone;

            if (newSize <= maxInline || (truncAlgo != BtrfsConstants.CompressNone && newSize <= sectorSize))
            {
                byte[] plain = inlineFeExisting.Compression != BtrfsConstants.CompressNone
                    ? Compression.DecompressExtent(inlineFeExisting.Compression, inlineFeExisting.InlineData, checked((int)inlineFeExisting.RamBytes), (int)sectorSize)
                    : inlineFeExisting.InlineData;
                var buf = new byte[checked((int)newSize)];
                Buffer.BlockCopy(plain, 0, buf, 0, Math.Min(plain.Length, buf.Length));
                if (TryBuildInlineExtentTx(tx, buf, inode.Flags, truncAlgo, out var fe) && fe is not null)
                {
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
            }
            long promoDelta = PromoteInlineToRegularTx(tx, subvolId, ct, ino, inode);
            curNBytes = ApplyNBytesDelta(curNBytes, promoDelta);
            inode.NBytes = curNBytes;
            ct.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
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
                inode = GetInodeTx(ct, ino);
                curNBytes = inode.NBytes;
            }

            var tailExts = ListOverlappingExtentsTx(ct, ino, keepEnd, ulong.MaxValue);
            foreach (var fe in tailExts)
            {
                ulong extStart = fe.FileOffset;
                ulong extEnd = fe.FileOffset + fe.NumBytes;
                bool isReal = (fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) && fe.DiskBytenr != 0;
                ulong oldContrib = ExtentNBytesContribution(fe);
                if (extStart >= keepEnd)
                {
                    ct.Delete(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart));
                    if (isReal)
                        tx.QueueDataFree(fe.DiskBytenr, fe.DiskNumBytes, subvolId, ino, extStart - fe.Offset);
                    curNBytes = ApplyNBytesDelta(curNBytes, -(long)oldContrib);
                }
                else if (extEnd > keepEnd)
                {
                    var trimmed = fe.Clone();
                    trimmed.Generation = tx.Gen;
                    trimmed.NumBytes = keepEnd - extStart;
                    if (!isReal) trimmed.RamBytes = trimmed.NumBytes;
                    ct.Put(new DiskKey(ino, BtrfsConstants.ExtentDataKey, extStart), trimmed.Marshal());
                    curNBytes = ApplyNBytesDelta(curNBytes, (long)ExtentNBytesContribution(trimmed) - (long)oldContrib);
                }
            }
        }

        inode.Size = newSize;
        if (inode.Size > oldSize)
            EnsureExplicitHolesForRangeTx(tx, ct, ino, oldSize, inode.Size);
        inode.NBytes = curNBytes;
        inode.TransId = tx.Gen;
        inode.Sequence++;
        inode.MTime = now;
        inode.CTime = now;
        ct.Put(new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
    }

    private void EnsureExplicitHolesForRangeTx(BtrfsTransaction tx, CowTree ct, ulong ino, ulong oldSize, ulong fileSize)
    {
        if ((tx.BaseSnap.Sb.IncompatFlags & BtrfsConstants.IncompatNoHoles) != 0 || fileSize <= oldSize)
            return;

        ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
        ulong targetEnd = SpaceAllocator.AlignUp(fileSize, sectorSize);
        if (TryGetInlineExtentTx(ct, ino, out _))
            return;

        ulong checkStart = SpaceAllocator.AlignUp(oldSize, sectorSize);
        if (checkStart >= targetEnd)
            return;

        var exts = ListOverlappingExtentsTx(ct, ino, checkStart, targetEnd);
        ulong cur = checkStart;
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
