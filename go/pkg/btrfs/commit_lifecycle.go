package btrfs

import (
	"fmt"
	"sort"
	"time"
)

// commitBatchState tracks the strict lifecycle of a single COW commit batch under fs.commitMu.
type commitBatchState uint8

const (
	commitBatchInit commitBatchState = iota
	commitBatchSwapped
	commitBatchProvisional
	commitBatchRolledBack
	commitBatchBroken
	commitBatchNoOp
	commitBatchWrittenUnsynced
	commitBatchDurable
)

// autoCommitDecision records whether a write/metadata operation requires a synchronous
// FlushInternal call immediately after releasing fs.mu.
type autoCommitDecision struct {
	needed  bool
	trigger WritebackTrigger
}

// runWithWriteLock executes fn under fs.mu.Lock() and performs any requested synchronous
// auto-commit without ever dropping and re-acquiring fs.mu mid-operation:
//   - In SyncMode, acquires commitMu -> fs.mu up front and commits under both locks so the
//     mutation and its commit are atomic (preventing concurrent writes/SetTimes from racing
//     with an already-swapped older batch).
//   - In writeback mode, releases fs.mu before calling FlushInternal(dec.trigger).
func (fs *FS) runWithWriteLock(fn func() (autoCommitDecision, error)) error {
	if fs.syncMode.Load() {
		fs.commitMu.Lock()
		defer fs.commitMu.Unlock()
		fs.mu.Lock()
		defer fs.mu.Unlock()
		dec, err := fn()
		if err != nil {
			return err
		}
		if dec.needed {
			fs.metrics.RecordTrigger(dec.trigger)
			return fs.commitUnderCommitAndMuLocked(dec.trigger)
		}
		return nil
	}
	fs.mu.Lock()
	dec, err := fn()
	fs.mu.Unlock()
	if err != nil {
		return err
	}
	if dec.needed {
		return fs.FlushInternal(dec.trigger)
	}
	return nil
}

// commitBatch coordinates the shared lifecycle of both commit lock strategies:
//   - commitStagedAndDirtyUnderCommitMu (4-phase lock-decoupled: Phase 1 prep + Phase 3 disk I/O outside fs.mu)
//   - commitUnderCommitAndMuLocked      (caller already holds commitMu -> fs.mu for atomic multi-step ops)
//
// Both paths execute the exact same state transitions for swapping dirtyFiles -> flushingFiles,
// pre-publish rollback, ambiguous-publish latching, flushingFiles clearing, pooled dirtySeg
// buffer release, metrics counters, and slow-commit event logging.
type commitBatch struct {
	fs         *FS
	trigger    WritebackTrigger
	syncToDisk bool
	decoupled  bool

	state    commitBatchState
	files    map[inodeKey]*dirtyFile
	bytes    int64
	tx       *tx
	plan     *preparedCommitPlan
	preState *preCommitFSState
}

func newCommitBatch(fs *FS, trigger WritebackTrigger, syncToDisk bool, decoupled bool) *commitBatch {
	return &commitBatch{
		fs:         fs,
		trigger:    trigger,
		syncToDisk: syncToDisk,
		decoupled:  decoupled,
		state:      commitBatchInit,
	}
}

// swapDirtyUnderWbMu atomically detaches dirtyFiles into flushingFiles under short wbMu.
// Caller must hold fs.commitMu.
func (b *commitBatch) swapDirtyUnderWbMu() {
	wbT0 := time.Now()
	b.fs.wbMu.Lock()
	if wait := time.Since(wbT0).Nanoseconds(); wait > 0 {
		b.fs.metrics.WbLockWaitNs.Add(wait)
	}
	if len(b.fs.dirtyFiles) > 0 {
		b.files = b.fs.dirtyFiles
		b.bytes = int64(b.fs.totalDirtyBytes)
		b.fs.flushingFiles = b.files
		b.fs.dirtyFiles = make(map[inodeKey]*dirtyFile)
		b.fs.totalDirtyBytes = 0
		b.fs.dirtyAtomic.Store(0)
		b.fs.flushingAtomic.Store(b.bytes)
	}
	b.fs.wbMu.Unlock()
	b.state = commitBatchSwapped
}

// prepareTxLocked validates FS state, flushes the swapped dirty batch into activeTx, and runs
// pure in-memory B-tree convergence + node marshaling under fs.mu.Lock().
// Returns ready=true when b.plan is populated and ready for disk persistence, or ready=false
// for a clean no-op / empty batch (where the caller may still flush needsDiskSync).
func (b *commitBatch) prepareTxLocked(prep map[preparedSegKey]*preparedSegResult) (ready bool, needPendingSync bool, err error) {
	fs := b.fs
	if fs.commitBroken {
		brokenErr := fs.commitBrokenErr
		b.abortPrePublishLocked(brokenErr, false)
		return false, false, brokenErr
	}
	if serr := fs.getStickyWriteError(); serr != nil {
		b.abortPrePublishLocked(serr, false)
		return false, false, serr
	}
	if fs.readOnly {
		b.abortPrePublishLocked(nil, false)
		return false, false, nil
	}
	if len(b.files) == 0 && fs.activeTx == nil {
		b.state = commitBatchNoOp
		return false, b.syncToDisk && fs.needsDiskSync.Load(), nil
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		b.abortPrePublishLocked(err, true)
		return false, false, err
	}

	if len(b.files) > 0 {
		keys := make([]inodeKey, 0, len(b.files))
		for k := range b.files {
			keys = append(keys, k)
		}
		sort.Slice(keys, func(i, j int) bool {
			if keys[i].subvolID != keys[j].subvolID {
				return keys[i].subvolID < keys[j].subvolID
			}
			return keys[i].ino < keys[j].ino
		})
		for _, k := range keys {
			df := b.files[k]
			if err := fs.flushDirtyFileLockedWithPrep(t, k, df, prep); err != nil {
				b.abortPrePublishLocked(err, true)
				return false, false, err
			}
		}
	}

	plan, err := t.commitPhase1PrepareInMemory()
	if err != nil {
		b.abortPrePublishLocked(err, true)
		return false, false, err
	}
	if plan == nil {
		fs.activeTx = nil
		fs.dirtyMetaOps = 0
		b.clearFlushingUnderWbMu()
		b.state = commitBatchNoOp
		return false, b.syncToDisk && fs.needsDiskSync.Load(), nil
	}

	b.tx = t
	b.plan = plan
	return true, false, nil
}

// publishProvisionalLocked publishes provisional roots and inFlightNodes under fs.mu.Lock()
// so Phase 3 disk I/O can run completely outside fs.mu while readers see consistent trees.
func (b *commitBatch) publishProvisionalLocked() {
	fs := b.fs
	b.preState = fs.capturePreCommitStateLocked()
	fs.inFlightNodes = b.tx.dirtyNodes
	fs.inFlightCommitActive.Store(true)
	b.tx.publishProvisionalStateLocked(b.plan)
	b.tx.alloc.promotePinnedToInFlight(b.tx.gen)
	fs.activeTx = nil
	fs.dirtyMetaOps = 0
	b.state = commitBatchProvisional
}

// handlePersistErrorLocked transitions a failed Phase 3 disk persistence into either
// commitBatchBroken (ambiguous SB publish; latches forced read-only and never recycles buffers)
// or commitBatchRolledBack (clean pre-publish failure; restores state and merges batch back).
// Caller must hold fs.mu.Lock().
func (b *commitBatch) handlePersistErrorLocked(cause error) error {
	fs := b.fs
	if b.decoupled {
		fs.inFlightCommitActive.Store(false)
	}
	if b.tx.sbPublishAmbiguous || (b.decoupled && fs.activeTx != nil) {
		// Preserve fs.inFlightNodes so concurrent/subsequent read-only readers never hit dangling pointers,
		// and NEVER return pooled dirtySeg buffers from an ambiguous commit.
		fs.latchCommitBrokenLocked(cause)
		b.files = nil
		b.state = commitBatchBroken
		return fs.commitBrokenErr
	}
	if b.decoupled {
		fs.restorePreCommitStateLocked(b.preState)
		fs.inFlightNodes = nil
	}
	b.abortPrePublishLocked(cause, true)
	return cause
}

// finalizeCommittedLocked warms nodeCache, updates pinned/discard/synced-SB-gen state,
// clears inFlightNodes and flushingFiles under fs.mu.Lock(), and transitions to either
// commitBatchDurable or commitBatchWrittenUnsynced.
func (b *commitBatch) finalizeCommittedLocked() {
	fs := b.fs
	if b.decoupled {
		b.tx.commitPhase3FinalizeInMemory(b.plan, false, b.syncToDisk)
		fs.inFlightNodes = nil
		fs.inFlightCommitActive.Store(false)
	} else {
		fs.dirtyMetaOps = 0
		b.tx.publishProvisionalStateLocked(b.plan)
		b.tx.commitPhase3FinalizeInMemory(b.plan, true, b.syncToDisk)
		fs.activeTx = nil
	}
	fs.flushingTimeOverrides = nil
	b.clearFlushingUnderWbMu()
	if b.syncToDisk && b.plan.postSbSynced {
		b.state = commitBatchDurable
	} else {
		b.state = commitBatchWrittenUnsynced
	}
}

// abortPrePublishLocked records optional sticky error, merges un-committed batch back into
// dirtyFiles (never returning buffers to sync.Pool), and transitions to commitBatchRolledBack.
// Caller must hold fs.mu.Lock().
func (b *commitBatch) abortPrePublishLocked(cause error, recordSticky bool) {
	if recordSticky && cause != nil {
		b.fs.recordStickyWriteError(cause)
	}
	failed := b.files
	b.files = nil
	b.fs.flushingTimeOverrides = nil
	b.fs.rollbackFailedCommitBatchLocked(failed)
	b.state = commitBatchRolledBack
}

func (b *commitBatch) clearFlushingUnderWbMu() {
	b.fs.wbMu.Lock()
	b.fs.flushingFiles = nil
	b.fs.flushingAtomic.Store(0)
	b.fs.hasDirtyAtomic.Store(len(b.fs.dirtyFiles) > 0)
	b.fs.wbMu.Unlock()
}

// releaseBuffers safely returns pooled dirtySeg buffers ONLY after flushingFiles has been
// cleared under wbMu (and pendingDataIO cleared in Phase 3), strictly once.
func (b *commitBatch) releaseBuffers() {
	if b.state != commitBatchDurable && b.state != commitBatchWrittenUnsynced && b.state != commitBatchNoOp {
		return
	}
	batch := b.files
	b.files = nil
	releaseDirtyBatch(batch)
}

// completeAfterFinalize releases pooled dirtySeg buffers and records commit metrics & slow-commit logs.
func (b *commitBatch) completeAfterFinalize() {
	fileCount := len(b.files)
	b.releaseBuffers()
	if b.state != commitBatchDurable && b.state != commitBatchWrittenUnsynced {
		return
	}
	b.fs.metrics.CommitsTotal.Add(1)
	if fileCount > 0 {
		b.fs.metrics.BatchBytesTotal.Add(b.bytes)
		b.fs.metrics.BatchFilesTotal.Add(int64(fileCount))
	}
	if b.fs.opts.EventLog != nil && b.tx != nil {
		st := b.tx.lastCommitStats
		b.fs.opts.EventLog.LogSlowCommitIfExceeded(
			b.trigger,
			b.bytes,
			fileCount,
			st.iterations,
			float64(st.totalNs)/1e6,
			float64(st.convergeNs)/1e6,
			float64(st.treeWriteNs)/1e6,
			float64(st.preSbSyncNs)/1e6,
			float64(st.sbWriteNs)/1e6,
			float64(st.postSbSyncNs)/1e6,
			st.dirtyNodes,
			st.delayedRefs,
		)
	}
}

// commitStagedAndDirtyUnderCommitMu executes the 4-phase lock-decoupled COW commit under commitMu:
//   Phase 1 (OUTSIDE fs.mu): swap dirtyFiles -> flushingFiles & pre-compress/pre-csum in parallel.
//   Phase 2 (SHORT fs.mu):   apply batch, converge B-trees, marshal nodes, publish provisional state.
//   Phase 3 (OUTSIDE fs.mu): write coalesced data/tree blocks, mandatory pre-SB SyncAll, SB mirrors, optional post-SB SyncAll.
//   Phase 4 (SHORT fs.mu):   finalize cache/pins/discards, clear flushingFiles, then release pool buffers & record metrics.
func (fs *FS) commitStagedAndDirtyUnderCommitMu(trigger WritebackTrigger, syncToDisk bool) error {
	if fs.hasStickyErr.Load() {
		return fs.getStickyWriteError()
	}

	b := newCommitBatch(fs, trigger, syncToDisk, true)
	b.swapDirtyUnderWbMu()

	var prepBatch map[preparedSegKey]*preparedSegResult
	if len(b.files) > 0 {
		prepBatch = fs.prepareDirtyBatchOutsideLock(b.files)
	}

	fs.mu.Lock()
	ready, needPendingSync, err := b.prepareTxLocked(prepBatch)
	if err != nil {
		fs.mu.Unlock()
		releasePreparedBatch(prepBatch)
		return err
	}
	if !ready {
		fs.mu.Unlock()
		releasePreparedBatch(prepBatch)
		b.releaseBuffers()
		if needPendingSync {
			return fs.syncPendingSuperblockUnderCommitMu()
		}
		return nil
	}
	b.publishProvisionalLocked()
	fs.mu.Unlock()
	// Any pooled buffers not transferred into b.tx.pooledCompBufs (e.g. skipped/deleted inode) can be returned now.
	releasePreparedBatch(prepBatch)

	if err := b.tx.commitPhase2PersistToDisk(b.plan, syncToDisk); err != nil {
		fs.mu.Lock()
		outErr := b.handlePersistErrorLocked(err)
		fs.mu.Unlock()
		return outErr
	}

	fs.mu.Lock()
	b.finalizeCommittedLocked()
	if fs.zoned && b.state == commitBatchDurable {
		_, _ = fs.reclaimEmptyZonedBGsLocked()
	}
	fs.mu.Unlock()

	b.completeAfterFinalize()
	return nil
}

// commitUnderCommitAndMuLocked executes a synchronous commit while the caller ALREADY holds BOTH
// fs.commitMu and fs.mu.Lock() in strict commitMu -> fs.mu order (never drops fs.mu).
func (fs *FS) commitUnderCommitAndMuLocked(trigger WritebackTrigger) error {
	if fs.commitBroken {
		return fs.commitBrokenErr
	}
	if err := fs.getStickyWriteError(); err != nil {
		return err
	}
	if fs.readOnly {
		return nil
	}

	syncToDisk := fs.shouldSyncPostSb(trigger)
	b := newCommitBatch(fs, trigger, syncToDisk, false)
	b.swapDirtyUnderWbMu()

	ready, needPendingSync, err := b.prepareTxLocked(nil)
	if err != nil {
		return err
	}
	if !ready {
		b.releaseBuffers()
		if needPendingSync {
			postT0 := time.Now()
			if err := fs.devices.SyncAll(); err != nil {
				fs.recordStickyWriteError(err)
				return fmt.Errorf("btrfs: sync pending superblock: %w", err)
			}
			if fs.metrics != nil {
				fs.metrics.PostSbSyncNs.Add(time.Since(postT0).Nanoseconds())
			}
			fs.onSuperblocksSyncedUpToLocked(fs.lastWrittenSbGen)
		}
		return nil
	}

	if err := b.tx.commitPhase2PersistToDisk(b.plan, syncToDisk); err != nil {
		return b.handlePersistErrorLocked(err)
	}

	b.finalizeCommittedLocked()
	if fs.zoned && b.state == commitBatchDurable {
		_, _ = fs.reclaimEmptyZonedBGsLocked()
	}
	b.completeAfterFinalize()
	return nil
}

// checkAutoCommitLocked evaluates whether the caller should schedule a background flush or
// invoke FlushInternal after releasing fs.mu. Caller must hold fs.mu.Lock().
func (fs *FS) checkAutoCommitLocked() autoCommitDecision {
	fs.lastDirtyTime = time.Now()
	if fs.syncMode.Load() {
		return autoCommitDecision{needed: true, trigger: TriggerExplicitFlush}
	}
	if fs.dirtyMetaOps >= fs.opts.StagedMetaMaxOps ||
		(fs.activeTx != nil && (len(fs.activeTx.dirtyNodes) >= fs.opts.StagedMetaMaxDirtyNodes || len(fs.activeTx.delayedRefs) >= fs.opts.StagedMetaMaxDelayedRefs)) {
		if fs.effectiveAsyncWriteback() &&
			fs.dirtyMetaOps < fs.opts.StagedMetaMaxOps*2 &&
			(fs.activeTx == nil || (len(fs.activeTx.dirtyNodes) < fs.opts.StagedMetaMaxDirtyNodes*2 && len(fs.activeTx.delayedRefs) < fs.opts.StagedMetaMaxDelayedRefs*2)) {
			fs.triggerBackgroundFlush(TriggerStagedMeta)
			return autoCommitDecision{}
		}
		return autoCommitDecision{needed: true, trigger: TriggerStagedMeta}
	}
	dirtyBytes := uint64(fs.dirtyAtomic.Load())
	if dirtyBytes >= fs.dirtyByteLimit {
		if fs.effectiveAsyncWriteback() {
			fs.triggerBackgroundFlush(TriggerThreshold)
			return autoCommitDecision{}
		}
		return autoCommitDecision{needed: true, trigger: TriggerThreshold}
	}
	return autoCommitDecision{}
}
